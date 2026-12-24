// MSVC's windows.h would otherwise make std::min and std::max its own macros.
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include "app_icons.h"

#include <objbase.h>
#include <commctrl.h>
#include <commoncontrols.h>
#include <shellapi.h>
#include <shlobj.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <utility>

#include "app_ids.h"

namespace solstream {

namespace {

/// COM for the image lists, scoped to one icon as in Launch: the client
/// thread's apartment belongs to the media path's WinRT calls.
class ComScope {
public:
    ComScope() : result_(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)) {}
    ~ComScope() {
        if (SUCCEEDED(result_)) {
            CoUninitialize();
        }
    }
    ComScope(const ComScope&) = delete;
    ComScope& operator=(const ComScope&) = delete;

private:
    HRESULT result_;
};

/// Where the shell keeps this file's icon in its image lists, the same place
/// in each of them, or -1. Asked for once and used for every size wanted:
/// finding it is the slow part, a shortcut's target having to be read.
///
/// The place is the plain icon's. The arrow Explorer draws on a shortcut is a
/// second picture laid over it, which only SHGFI_ICON bakes in.
///
/// A Store application's shell:AppsFolder path is no file, so it is parsed
/// into the shell's own name for the item first, and its icon is the one the
/// Start menu shows.
int ShellIconIndex(const std::wstring& path) {
    SHFILEINFOW info{};
    bool indexed = false;
    if (IsAppsFolderPath(path)) {
        PIDLIST_ABSOLUTE item = nullptr;
        if (SUCCEEDED(SHParseDisplayName(path.c_str(), nullptr, &item, 0, nullptr)) && item) {
            indexed = SHGetFileInfoW(reinterpret_cast<const wchar_t*>(item), 0, &info,
                                     sizeof(info), SHGFI_PIDL | SHGFI_SYSICONINDEX) != 0;
            CoTaskMemFree(item);
        }
    } else {
        indexed = SHGetFileInfoW(path.c_str(), 0, &info, sizeof(info), SHGFI_SYSICONINDEX) != 0;
    }
    return indexed ? info.iIcon : -1;
}

/// The icon at that place in one list, and how large that list's are.
HICON ListIcon(int index, int image_list, int* size = nullptr) {
    HICON icon = nullptr;
    IImageList* list = nullptr;
    if (index >= 0 && SUCCEEDED(SHGetImageList(image_list, IID_PPV_ARGS(&list))) && list) {
        int width = 0, height = 0;
        if (SUCCEEDED(list->GetIcon(index, ILD_TRANSPARENT, &icon)) && size
            && SUCCEEDED(list->GetIconSize(&width, &height))) {
            *size = width;
        }
        list->Release();
    }
    return icon;
}

/// Whether that place holds the blank icon of a program without one, or of a
/// file the shell knows nothing about -- which is also what it shows for a
/// program on a drive this process cannot see. It is perfectly sharp and says
/// nothing, so whatever else can be found is better.
bool IsBlankIcon(int index) {
    for (const SHSTOCKICONID id : {SIID_APPLICATION, SIID_DOCNOASSOC}) {
        SHSTOCKICONINFO stock{};
        stock.cbSize = sizeof(stock);
        if (SUCCEEDED(SHGetStockIconInfo(id, SHGSI_SYSICONINDEX, &stock))
            && stock.iSysImageIndex == index) {
            return true;
        }
    }
    return false;
}

/// The 256-pixel artwork drawn down, else the 48 (more on a scaled PC) drawn
/// up. A list with nothing of its size sets a smaller icon in an empty frame,
/// so each is looked at before it is believed.
bool SharpIconAt(int index, std::vector<unsigned char>& out) {
    std::vector<unsigned char> drawn;
    int size = 0;
    if (HICON jumbo = ListIcon(index, SHIL_JUMBO, &size)) {
        const bool ok = size == kLargeIconSize && IconToBgra(jumbo, kLargeIconSize, drawn);
        DestroyIcon(jumbo);
        if (ok && FillsItsFrame(drawn, kLargeIconSize)) {
            out = DrawnDown(drawn, kLargeIconSize, kLargeIconSize / kIconSize);
            return true;
        }
    }
    if (HICON large = ListIcon(index, SHIL_EXTRALARGE)) {
        const bool ok = IconToBgra(large, kIconSize, drawn);
        DestroyIcon(large);
        if (ok && FillsItsFrame(drawn, kIconSize)) {
            out = std::move(drawn);
            return true;
        }
    }
    return false;
}

/// How wide an icon's own bitmap is, or 0. GetIconInfo hands over copies of
/// both its bitmaps, to be deleted here.
int IconWidth(HICON icon) {
    ICONINFO info{};
    if (!GetIconInfo(icon, &info)) {
        return 0;
    }
    BITMAP bitmap{};
    GetObjectW(info.hbmColor ? info.hbmColor : info.hbmMask, sizeof(bitmap), &bitmap);
    if (info.hbmColor) {
        DeleteObject(info.hbmColor);
    }
    if (info.hbmMask) {
        DeleteObject(info.hbmMask);
    }
    return static_cast<int>(bitmap.bmWidth);
}

/// Whether a path is on a drive of this PC's. A program run from a network
/// share is not worth reading again for its icon: a share that has gone holds
/// the call, and every command behind it, until Windows gives up on it.
bool IsOnThisPc(const std::wstring& path) {
    if (path.size() < 3 || path[1] != L':') {
        return false;
    }
    const UINT type = GetDriveTypeW(path.substr(0, 3).c_str());
    return type != DRIVE_REMOTE && type != DRIVE_UNKNOWN && type != DRIVE_NO_ROOT_DIR;
}

}  // namespace

/// Icons come back from Windows as two bitmaps — colour and mask — and the colour
/// one is only sometimes 32-bit with real alpha. Drawing onto a black DIB and
/// taking the mask into account handles both cases, which matters because the
/// 16-colour icons some old executables still carry would otherwise come out as
/// solid rectangles.
bool IconToBgra(HICON icon, int size, std::vector<unsigned char>& out) {
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = size;
    info.bmiHeader.biHeight = -size;  // top-down
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;

    HDC screen = GetDC(nullptr);
    if (!screen) {
        return false;
    }
    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    HDC memory = CreateCompatibleDC(screen);
    ReleaseDC(nullptr, screen);
    if (!bitmap || !memory || !bits) {
        if (bitmap) DeleteObject(bitmap);
        if (memory) DeleteDC(memory);
        return false;
    }
    HGDIOBJ previous = SelectObject(memory, bitmap);
    std::memset(bits, 0, static_cast<size_t>(size) * size * 4);
    const BOOL drawn = DrawIconEx(memory, 0, 0, icon, size, size, 0, nullptr, DI_NORMAL);
    SelectObject(memory, previous);

    if (drawn) {
        out.assign(static_cast<unsigned char*>(bits),
                   static_cast<unsigned char*>(bits) + static_cast<size_t>(size) * size * 4);
        // DrawIconEx leaves alpha at zero for icons without an alpha channel, which
        // would make them invisible. If nothing is opaque, treat any coloured pixel
        // as solid.
        bool anyAlpha = false;
        for (size_t i = 3; i < out.size(); i += 4) {
            if (out[i] != 0) { anyAlpha = true; break; }
        }
        if (!anyAlpha) {
            for (size_t i = 0; i < out.size(); i += 4) {
                const bool coloured = out[i] || out[i + 1] || out[i + 2];
                out[i + 3] = coloured ? 0xFF : 0x00;
            }
        }
    }
    DeleteObject(bitmap);
    DeleteDC(memory);
    return drawn != FALSE;
}

HICON ShellImageListIcon(const std::wstring& path, int image_list) {
    const ComScope com;
    return ListIcon(ShellIconIndex(path), image_list);
}

bool FillsItsFrame(const std::vector<unsigned char>& bgra, int size) {
    if (size <= 0 || bgra.size() != static_cast<size_t>(size) * size * 4) {
        return false;
    }
    // Fainter than this is the tail of a shadow, not the picture.
    constexpr unsigned char kSeen = 16;
    int left = size, right = -1, top = size, bottom = -1;
    for (int y = 0; y < size; ++y) {
        for (int x = 0; x < size; ++x) {
            if (bgra[(static_cast<size_t>(y) * size + x) * 4 + 3] >= kSeen) {
                left = std::min(left, x);
                right = std::max(right, x);
                top = std::min(top, y);
                bottom = std::max(bottom, y);
            }
        }
    }
    if (right < 0) {
        return false;
    }
    // Three quarters: a 32-pixel icon in a 48 frame is two thirds of it, and
    // artwork made for the frame leaves less of a margin than that.
    return std::max(right - left, bottom - top) + 1 >= size * 3 / 4;
}

std::vector<unsigned char> DrawnDown(const std::vector<unsigned char>& bgra, int size,
                                     int factor) {
    if (size <= 0 || factor <= 0 || size % factor != 0
        || bgra.size() != static_cast<size_t>(size) * size * 4) {
        return {};
    }
    const int smaller = size / factor;
    const unsigned count = static_cast<unsigned>(factor) * factor;
    std::vector<unsigned char> out(static_cast<size_t>(smaller) * smaller * 4);
    for (int y = 0; y < smaller; ++y) {
        for (int x = 0; x < smaller; ++x) {
            // Colours already carry their alpha, so each channel averages on
            // its own and an edge gains no dark fringe.
            unsigned sum[4] = {};
            for (int row = y * factor; row < (y + 1) * factor; ++row) {
                const unsigned char* from =
                    &bgra[(static_cast<size_t>(row) * size + x * factor) * 4];
                for (int i = 0; i < factor * 4; ++i) {
                    sum[i % 4] += from[i];
                }
            }
            for (int channel = 0; channel < 4; ++channel) {
                out[(static_cast<size_t>(y) * smaller + x) * 4 + channel] =
                    static_cast<unsigned char>((sum[channel] + count / 2) / count);
            }
        }
    }
    return out;
}

bool SamePicture(const std::vector<unsigned char>& a, const std::vector<unsigned char>& b) {
    // Out of 255, for one channel of one tile. Two scalings of one icon stay
    // well inside it; a badge covering a quarter of a tile does not.
    constexpr int kTolerance = 40;
    const std::vector<unsigned char> tiles_a = DrawnDown(a, kCompareSize, 4);
    const std::vector<unsigned char> tiles_b = DrawnDown(b, kCompareSize, 4);
    if (tiles_a.empty() || tiles_a.size() != tiles_b.size()) {
        return false;
    }
    for (size_t i = 0; i < tiles_a.size(); ++i) {
        if (std::abs(static_cast<int>(tiles_a[i]) - static_cast<int>(tiles_b[i])) > kTolerance) {
            return false;
        }
    }
    return true;
}

bool SharpIcon(const std::wstring& path, std::vector<unsigned char>& out) {
    const ComScope com;
    const int index = ShellIconIndex(path);
    return index >= 0 && !IsBlankIcon(index) && SharpIconAt(index, out);
}

bool SharpWindowIcon(HICON own, const std::wstring& image, std::vector<unsigned char>& out) {
    // A window that gives an icon as large as the reply needs no other, and
    // one that gives none leaves nothing to compare the program's with.
    const int width = own ? IconWidth(own) : 0;
    if (width == 0 || width >= kIconSize || !IsOnThisPc(image)) {
        return false;
    }
    const ComScope com;
    const int index = ShellIconIndex(image);
    if (index < 0 || IsBlankIcon(index)) {
        return false;
    }
    // Compared with the program's at about the size the window's is: icons are
    // often drawn again, simpler, for 16 pixels.
    HICON program = ListIcon(index, width <= GetSystemMetrics(SM_CXSMICON) ? SHIL_SMALL
                                                                           : SHIL_LARGE);
    if (!program) {
        return false;
    }
    std::vector<unsigned char> shown, held;
    const bool drawn = IconToBgra(own, kCompareSize, shown)
                    && IconToBgra(program, kCompareSize, held);
    DestroyIcon(program);
    return drawn && SamePicture(shown, held) && SharpIconAt(index, out);
}

}  // namespace solstream
