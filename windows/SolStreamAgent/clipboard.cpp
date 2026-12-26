#include "clipboard.h"

#include <algorithm>
#include <cstring>
#include <cwchar>
#include <functional>
#include <initializer_list>
#include <mutex>

#include "clipboard_look.h"
#include "transfer.h"
#include "util.h"

namespace solstream {

namespace {

/// Registered once: the same name always answers the same format for the life
/// of the session, and registering is a trip to the atom table.
struct MarkerFormats {
    UINT exclude = RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing");
    UINT ignore = RegisterClipboardFormatW(L"Clipboard Viewer Ignore");
    UINT history = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory");
    UINT cloud = RegisterClipboardFormatW(L"CanUploadToCloudClipboard");
};

const MarkerFormats& Formats() {
    static const MarkerFormats formats;
    return formats;
}

/// The clipboard is a shared, contended resource: another process can hold it
/// open, and OpenClipboard fails rather than waiting.
class ClipboardLock {
public:
    ClipboardLock() {
        for (int attempt = 0; attempt < 10 && !held_; ++attempt) {
            held_ = OpenClipboard(nullptr) != FALSE;
            if (!held_) {
                Sleep(20);
            }
        }
    }
    ~ClipboardLock() {
        if (held_) {
            CloseClipboard();
        }
    }
    bool held() const { return held_; }

    ClipboardLock(const ClipboardLock&) = delete;
    ClipboardLock& operator=(const ClipboardLock&) = delete;

private:
    bool held_ = false;
};

}  // namespace

// Both work on UTF-8 bytes. CR and LF are ASCII, and no byte of a multi-byte
// UTF-8 sequence falls in the ASCII range, so neither can be found inside a
// character or cut one in half.

std::string ToWindowsLineEndings(const std::string& text) {
    std::string out;
    out.reserve(text.size() + text.size() / 16);
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == '\n' && (i == 0 || text[i - 1] != '\r')) {
            out.push_back('\r');
        }
        out.push_back(text[i]);
    }
    return out;
}

std::string ToMacLineEndings(const std::string& text) {
    std::string out;
    out.reserve(text.size());
    for (const char c : text) {
        // The CRs at the end of what is out so far are the ones right before
        // this LF.
        if (c == '\n') {
            while (!out.empty() && out.back() == '\r') {
                out.pop_back();
            }
        }
        out.push_back(c);
    }
    return out;
}

bool ClipboardIsPrivate(const ClipboardMarkers& markers) {
    return markers.exclude_from_monitors || markers.viewer_ignore
           || markers.history == DWORD{0} || markers.cloud == DWORD{0};
}

std::optional<DWORD> ClipboardDword(HANDLE data) {
    if (!data || GlobalSize(data) < sizeof(DWORD)) {
        return std::nullopt;
    }
    const void* bytes = GlobalLock(data);
    if (!bytes) {
        return std::nullopt;
    }
    DWORD value = 0;
    std::memcpy(&value, bytes, sizeof(value));
    GlobalUnlock(data);
    return value;
}

ClipboardMarkers ReadClipboardMarkers() {
    const MarkerFormats& formats = Formats();
    ClipboardMarkers markers;
    markers.exclude_from_monitors =
        formats.exclude != 0 && IsClipboardFormatAvailable(formats.exclude);
    markers.viewer_ignore = formats.ignore != 0 && IsClipboardFormatAvailable(formats.ignore);
    if (formats.history != 0 && IsClipboardFormatAvailable(formats.history)) {
        markers.history = ClipboardDword(GetClipboardData(formats.history));
    }
    if (formats.cloud != 0 && IsClipboardFormatAvailable(formats.cloud)) {
        markers.cloud = ClipboardDword(GetClipboardData(formats.cloud));
    }
    return markers;
}

HGLOBAL ClipboardDwordData(DWORD value) {
    HGLOBAL data = GlobalAlloc(GMEM_MOVEABLE, sizeof(value));
    if (!data) {
        return nullptr;
    }
    void* bytes = GlobalLock(data);
    if (!bytes) {
        GlobalFree(data);
        return nullptr;
    }
    std::memcpy(bytes, &value, sizeof(value));
    GlobalUnlock(data);
    return data;
}

void MarkClipboardPrivate() {
    const MarkerFormats& formats = Formats();
    // 0 refuses history and the cloud. The first format says what it says by
    // being there at all, so its 0 is only there to be some data.
    // And Clipboard Viewer Ignore, which clipboard managers that predate the
    // other three still honour.
    for (const UINT format : {formats.exclude, formats.history, formats.cloud, formats.ignore}) {
        if (format == 0) {
            continue;
        }
        HGLOBAL data = ClipboardDwordData(0);
        if (data && !SetClipboardData(format, data)) {
            // Ownership only transfers on success; on failure it is still ours.
            GlobalFree(data);
        }
    }
}

namespace {

/// The number after `name` in a CF_HTML header, or -1.
long long HeaderNumber(const std::string& cf_html, const char* name) {
    const size_t header_end = (std::min)(cf_html.size(), static_cast<size_t>(512));
    const size_t at = cf_html.find(name);
    if (at == std::string::npos || at >= header_end) {
        return -1;
    }
    size_t i = at + std::strlen(name);
    bool negative = false;
    if (i < cf_html.size() && cf_html[i] == '-') {
        negative = true;
        ++i;
    }
    long long value = 0;
    size_t digits = 0;
    while (i < cf_html.size() && cf_html[i] >= '0' && cf_html[i] <= '9' && digits < 12) {
        value = value * 10 + (cf_html[i] - '0');
        ++i;
        ++digits;
    }
    return (digits == 0 || negative) ? -1 : value;
}

constexpr char kStartFragment[] = "<!--StartFragment-->";
constexpr char kEndFragment[] = "<!--EndFragment-->";

/// A registered clipboard format's bytes, up to `cap` and the first NUL, or
/// nothing when it is absent or longer than `cap`. The caller has the
/// clipboard open.
std::optional<std::string> ClipboardBytes(const wchar_t* format, size_t cap) {
    const UINT id = RegisterClipboardFormatW(format);
    HANDLE handle = id ? GetClipboardData(id) : nullptr;
    if (!handle) {
        return std::nullopt;
    }
    const size_t size = GlobalSize(handle);
    const auto* bytes = static_cast<const char*>(GlobalLock(handle));
    if (!bytes) {
        return std::nullopt;
    }
    // Never further than one past the cap: a format the size of the whole
    // clipboard was scanned end to end only to be turned down.
    const size_t length = strnlen(bytes, (std::min)(size, cap + 1));
    std::optional<std::string> read;
    if (length <= cap) {
        read = std::string(bytes, length);
    }
    GlobalUnlock(handle);
    return read;
}

/// Put `bytes`, NUL-terminated, on the clipboard as a registered format.
/// Best effort: the plain text is already there. The caller holds it.
void SetClipboardBytes(const wchar_t* format, const std::string& bytes) {
    const UINT id = RegisterClipboardFormatW(format);
    HGLOBAL memory = id ? GlobalAlloc(GMEM_MOVEABLE, bytes.size() + 1) : nullptr;
    if (!memory) {
        return;
    }
    if (void* target = GlobalLock(memory)) {
        std::memcpy(target, bytes.c_str(), bytes.size() + 1);
        GlobalUnlock(memory);
        if (SetClipboardData(id, memory)) {
            return;
        }
    }
    GlobalFree(memory);
}

}  // namespace

std::string HtmlFromCfHtml(const std::string& cf_html) {
    const long long size = static_cast<long long>(cf_html.size());
    const long long start = HeaderNumber(cf_html, "StartHTML:");
    const long long end = HeaderNumber(cf_html, "EndHTML:");
    if (start >= 0 && start < end && end <= size) {
        return cf_html.substr(static_cast<size_t>(start), static_cast<size_t>(end - start));
    }
    // StartHTML may be -1, which says only the fragment is marked.
    const long long fragment_start = HeaderNumber(cf_html, "StartFragment:");
    const long long fragment_end = HeaderNumber(cf_html, "EndFragment:");
    if (fragment_start >= 0 && fragment_start <= fragment_end && fragment_end <= size) {
        return std::string("<html><body>") + kStartFragment
             + cf_html.substr(static_cast<size_t>(fragment_start),
                              static_cast<size_t>(fragment_end - fragment_start))
             + kEndFragment + "</body></html>";
    }
    return {};
}

std::string CfHtmlFromHtml(const std::string& html) {
    std::string document;
    // Marked already, and in order: an end marker before the start would make
    // a header Word and Excel refuse, so that is wrapped like an unmarked one.
    const size_t marked_start = html.find(kStartFragment);
    const size_t marked_end = marked_start == std::string::npos
        ? std::string::npos : html.find(kEndFragment, marked_start);
    if (marked_end != std::string::npos) {
        document = html;
    } else {
        // Any stray marker goes, so the ones added below are the only ones.
        std::string clean = html;
        for (const char* marker : {kStartFragment, kEndFragment}) {
            for (size_t at = clean.find(marker); at != std::string::npos; at = clean.find(marker)) {
                clean.erase(at, std::strlen(marker));
            }
        }
        // The body's contents are the fragment when there is a body; a Mac
        // copy is often a whole document without the markers.
        std::string lower = clean;
        for (char& c : lower) {
            c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        }
        const size_t body = lower.find("<body");
        const size_t body_open_end = body == std::string::npos ? body : lower.find('>', body);
        const size_t body_close = lower.rfind("</body>");
        if (body_open_end != std::string::npos && body_close != std::string::npos
            && body_close > body_open_end) {
            document = clean.substr(0, body_open_end + 1) + kStartFragment
                     + clean.substr(body_open_end + 1, body_close - body_open_end - 1)
                     + kEndFragment + clean.substr(body_close);
        } else {
            document = std::string("<html><body>") + kStartFragment + clean + kEndFragment
                     + "</body></html>";
        }
    }
    // Fixed-width numbers, so the header's own length is known before them.
    constexpr char kHeader[] =
        "Version:0.9\r\nStartHTML:%010zu\r\nEndHTML:%010zu\r\n"
        "StartFragment:%010zu\r\nEndFragment:%010zu\r\n";
    char probe[160];
    const int header_length = std::snprintf(probe, sizeof(probe), kHeader,
                                             size_t{0}, size_t{0}, size_t{0}, size_t{0});
    const size_t start = static_cast<size_t>(header_length);
    const size_t fragment_start =
        start + document.find(kStartFragment) + std::strlen(kStartFragment);
    const size_t fragment_end =
        start + document.find(kEndFragment, document.find(kStartFragment));
    char header[160];
    std::snprintf(header, sizeof(header), kHeader, start, start + document.size(),
                  fragment_start, fragment_end);
    return header + document;
}

bool RichTextTravels(const std::string& text, bool ascii_only) {
    if (text.empty() || text.size() > kMaxRichClipboardBytes) {
        return false;
    }
    if (ascii_only) {
        for (const char c : text) {
            if (static_cast<unsigned char>(c) >= 0x80) {
                return false;
            }
        }
    }
    return true;
}

namespace {
constexpr wchar_t kMarkFormat[] = L"SolStream Copy";
/// A Mac's mark is 32 characters; longer is not one.
constexpr size_t kMaxMarkBytes = 64;
}  // namespace

void SetClipboardMark(const std::string& mark) {
    if (!mark.empty() && mark.size() <= kMaxMarkBytes) {
        SetClipboardBytes(kMarkFormat, mark);
    }
}

std::string ClipboardMarkField() {
    return ",\"mark\":\"" + JsonEscape(ClipboardBytes(kMarkFormat, kMaxMarkBytes).value_or(""))
         + "\"";
}

DWORD ClipboardSequence() {
    return GetClipboardSequenceNumber();
}

bool ClipboardOwnerAnswers() {
    HWND owner = GetClipboardOwner();
    if (!owner) {
        return true;
    }
    DWORD_PTR result = 0;
    return !IsHungAppWindow(owner)
        && SendMessageTimeoutW(owner, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 250, &result) != 0;
}

namespace {
std::mutex g_look_mutex;
ClipboardLook g_look;
constexpr char kLeft[] = ",\"left\":true";

/// `"left"` when the copy the Mac has already seen is still there, and only the
/// program that made it is gone. The caller must have the clipboard open.
std::string ClipboardLeftField(long long since, const std::string& body) {
    std::lock_guard<std::mutex> guard(g_look_mutex);
    return g_look.Left(ClipboardSequence(), since, GetClipboardOwner() != nullptr,
                       std::hash<std::string>{}(body), GetTickCount64())
        ? kLeft : "";
}
}  // namespace

std::optional<bool> ClipboardOnlyLeft(DWORD since, DWORD* number) {
    *number = ClipboardSequence();
    const std::string answer = ClipboardGetJson(since);
    // No text can hold any of these: a quote in one is escaped.
    const auto says = [&answer](const char* what) { return answer.find(what) != std::string::npos; };
    if (says("\"ok\":false")) {
        return std::nullopt;
    }
    // One picture is not told from another here, nor are files.
    return says(kLeft) && !says(",\"image\":") && ClipboardSequence() == *number;
}

void ClipboardLookOnce() {
    static DWORD tried = 0;
    static int tries = 0;
    {
        const DWORD number = ClipboardSequence();
        std::lock_guard<std::mutex> guard(g_look_mutex);
        if (!g_look.New(number)) {
            return;
        }
        tries = number == tried ? tries + 1 : 1;
        tried = number;
        // Its owner does not answer, and is not waited for at every poll.
        if (tries > 3) {
            return;
        }
    }
    ClipboardGetJson();
}

std::string ClipboardGetJson(long long since) {
    constexpr char kBusy[] = "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"clipboard busy\"}";
    if (!ClipboardOwnerAnswers()) {
        return kBusy;
    }
    ClipboardLock lock;
    if (!lock.held()) {
        return kBusy;
    }
    // A password manager marks what it copies as not for clipboard tools, and
    // this sync is one. On the Mac a password would go on into clipboard
    // history and across to the user's other Apple devices, and nothing would
    // clear it when the password manager clears this clipboard. Said as no
    // text, which every Mac already leaves alone, with "private" for one that
    // wants to say why.
    if (ClipboardIsPrivate(ReadClipboardMarkers())) {
        {
            std::lock_guard<std::mutex> guard(g_look_mutex);
            g_look.Forget(ClipboardSequence());
        }
        return "{\"type\":\"clipboard\",\"ok\":true,\"private\":true,\"text\":\"\",\"seq\":"
             + std::to_string(ClipboardSequence()) + "}";
    }
    HANDLE handle = GetClipboardData(CF_UNICODETEXT);
    if (!handle) {
        // Not an error: the clipboard may hold an image, or nothing. Which, a
        // Mac that fetches pictures is told; one that does not reads no text,
        // as it always has.
        const std::string body = std::string(ClipboardHoldsImage() ? "true" : "false")
             // Files, say: nothing that travels, but somebody copied it.
             + ",\"empty\":" + (CountClipboardFormats() == 0 ? "true" : "false")
             + ClipboardMarkField();
        return "{\"type\":\"clipboard\",\"ok\":true,\"text\":\"\",\"image\":" + body
             + ClipboardLeftField(since, body) + ",\"seq\":" + std::to_string(ClipboardSequence()) + "}";
    }
    auto* wide = static_cast<const wchar_t*>(GlobalLock(handle));
    if (!wide) {
        return "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"could not lock\"}";
    }
    // Read within the block and no further than this channel could send.
    // Windows does not promise the text ends in a NUL, and reading to one ran
    // past the block; and a 100 MB log was converted whole, with the clipboard
    // held -- every other program's copy and paste failing meanwhile -- for
    // all but the first 256 KB to be thrown away. Twice the budget, since the
    // CRLFs taken out below can halve it.
    const size_t cap = kMaxClipboardBytes * 2 + 2;
    const size_t units = (std::min)(GlobalSize(handle) / sizeof(wchar_t), cap);
    size_t length = wcsnlen(wide, units);
    bool truncated = length == cap;
    // Not half a character at the cut.
    if (truncated && length > 0 && wide[length - 1] >= 0xD800 && wide[length - 1] <= 0xDBFF) {
        --length;
    }
    const std::wstring read(wide, length);
    GlobalUnlock(handle);
    // In the Mac's line endings, so every Mac gets them whatever its version.
    // Before the size check, which then counts what is actually sent.
    std::string text = ToMacLineEndings(ToUtf8(read));

    // A clipboard can hold a whole document; this channel is for text people
    // copy, not for bulk transfer.
    if (text.size() > kMaxClipboardBytes) {
        // Cut between codepoints, not at a byte offset. resize() alone can slice
        // a multi-byte character in half, and the Mac rejects the whole line as
        // malformed JSON — losing the reply, not just the tail of the text.
        size_t cut = kMaxClipboardBytes;
        while (cut > 0 && (static_cast<unsigned char>(text[cut]) & 0xC0) == 0x80) {
            --cut;
        }
        text.resize(cut);
        truncated = true;
    }
    // Formatting only with the whole text: cut, it would say more than the
    // text it travels with. Read while the clipboard is still held.
    // And not for a copy whose text is already past the formatting's budget:
    // the formatting is never smaller than its text, and asking for it makes
    // the app that copied -- Excel, Word -- render it all while this holds the
    // clipboard, for nothing.
    std::string rich;
    if (!truncated && text.size() <= kMaxRichClipboardBytes) {
        // Read a little past the cap: the header and the document around the
        // fragment are not what is measured.
        if (auto cf_html = ClipboardBytes(L"HTML Format", kMaxRichClipboardBytes + 4096)) {
            const std::string html = HtmlFromCfHtml(*cf_html);
            if (RichTextTravels(html, false)) {
                rich += ",\"html\":\"" + JsonEscape(html) + "\"";
            }
        }
        if (auto rtf = ClipboardBytes(L"Rich Text Format", kMaxRichClipboardBytes)) {
            if (RichTextTravels(*rtf, true)) {
                rich += ",\"rtf\":\"" + JsonEscape(*rtf) + "\"";
            }
        }
    }
    const std::string body = ClipboardMarkField() + ",\"truncated\":" + (truncated ? "true" : "false")
         + ",\"text\":\"" + JsonEscape(text) + "\"" + rich;
    return "{\"type\":\"clipboard\",\"ok\":true,\"seq\":" + std::to_string(ClipboardSequence())
         + ClipboardLeftField(since, body) + body + "}";
}

std::string ClipboardSetJson(const std::string& text, const std::string& html,
                             const std::string& rtf, const std::string& mark) {
    // Windows' line endings whatever the Mac sent: one from before it learned
    // to convert sends bare LF. No echo follows from changing the text: the
    // Mac adopts the sequence number this write produces, so it never reads
    // the converted copy back as a change of its own. Not cut to
    // kMaxClipboardBytes: a Mac cuts its text to that before adding the CRs,
    // so a full one arrives up to twice as long.
    const std::wstring wide = ToWide(ToWindowsLineEndings(text));
    const size_t bytes = (wide.size() + 1) * sizeof(wchar_t);
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (!memory) {
        return "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"out of memory\"}";
    }
    if (void* target = GlobalLock(memory)) {
        std::memcpy(target, wide.c_str(), bytes);
        GlobalUnlock(memory);
    } else {
        GlobalFree(memory);
        return "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"could not lock\"}";
    }

    ClipboardLock lock;
    if (!lock.held()) {
        GlobalFree(memory);
        return "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"clipboard busy\"}";
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, memory)) {
        // Ownership only transfers on success; on failure it is still ours.
        GlobalFree(memory);
        return "{\"type\":\"clipboard\",\"ok\":false,\"message\":\"clipboard rejected it\"}";
    }
    // The formatting beside it, for an app that pastes formatted. An app that
    // can't takes the plain text, which is already there.
    if (RichTextTravels(html, false)) {
        SetClipboardBytes(L"HTML Format", CfHtmlFromHtml(html));
    }
    if (RichTextTravels(rtf, true)) {
        SetClipboardBytes(L"Rich Text Format", rtf);
    }
    SetClipboardMark(mark);
    return "{\"type\":\"clipboard\",\"ok\":true,\"seq\":"
         + std::to_string(ClipboardSequence()) + "}";
}

std::string ClipboardAnswerJson(long long since) {
    const auto unchanged = [since] {
        return since >= 0 && static_cast<DWORD>(since) == ClipboardSequence();
    };
    if (unchanged()) {
        // This can wait for whoever has the clipboard open, to copy something
        // perhaps. Said under its own number, that would never come.
        ClipboardLookOnce();
    }
    if (!unchanged()) {
        return ClipboardGetJson(since);
    }
    {
        std::lock_guard<std::mutex> guard(g_look_mutex);
        g_look.Same(static_cast<DWORD>(since), GetClipboardOwner() != nullptr, GetTickCount64());
    }
    return "{\"type\":\"clipboard\",\"ok\":true,\"unchanged\":true,\"seq\":"
         + std::to_string(since) + "}";
}

}  // namespace solstream
