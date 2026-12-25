// app_icons.h — the icons the Mac's picker and its Dock launchers show.
//
// The picker is answered at 64 pixels, and the icon handles Windows gives out
// for a shortcut or a window are 32 on a PC at 100% scaling: stretched, they
// were a blur beside the Mac's own. The shell keeps the same icons at 48 and
// 256, so the reply is drawn from those where they are the real thing. The
// size and the format of the reply are what they always were.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <string>
#include <vector>

namespace solstream {

/// Whether a path is on a drive of this PC's. A program run from a network
/// share is not worth reading again for its icon or its name: a share that has
/// gone holds the call, and everything behind it, until Windows gives up.
bool IsOnThisPc(const std::wstring& path);

/// What the picker is answered with, pixels square.
constexpr int kIconSize = 64;
/// For a launcher in the Mac's Dock, which draws icons up to 256 points.
constexpr int kLargeIconSize = 256;

/// Render an HICON into a premultiplied BGRA buffer, `size` pixels square.
bool IconToBgra(HICON icon, int size, std::vector<unsigned char>& out);

/// The shell's icon for a file from one of its image lists -- SHIL_JUMBO is
/// 256 pixels, a shortcut's target's as Explorer shows it at its largest. An
/// application with nothing that big comes back drawn small in the corner of
/// the 256 square, which the Mac trims. Null when the shell has no such icon;
/// otherwise the caller's to destroy.
HICON ShellImageListIcon(const std::wstring& path, int image_list);

/// Whether the picture drawn in this square is as big as the square, or near
/// enough: false for a small icon the shell has set in a large empty frame,
/// which drawn down to the picker's size would be a speck. Its longer side
/// counts, so a tall thin picture still fills it.
bool FillsItsFrame(const std::vector<unsigned char>& bgra, int size);

/// `bgra`, `size` pixels square, made `factor` times smaller, every pixel the
/// average of the square of them it replaces. Averaged here rather than by
/// DrawIconEx, which skips pixels when it draws an icon this much smaller.
std::vector<unsigned char> DrawnDown(const std::vector<unsigned char>& bgra, int size, int factor);

/// Pixels square both pictures are drawn at to be compared.
constexpr int kCompareSize = 32;

/// Whether two icons, each drawn kCompareSize square, are the same picture.
/// Compared as an 8x8 mosaic of averages: the same artwork scaled by somebody
/// else's code differs in every pixel and in no tile, and a badge in one
/// corner, or another icon altogether, differs in whole tiles.
bool SamePicture(const std::vector<unsigned char>& a, const std::vector<unsigned char>& b);

/// The icon of a shortcut or a program at kIconSize, drawn from artwork larger
/// than the 32 pixels ExtractIconEx gives. False when the shell has none that
/// is really larger, or only the blank icon it shows for a program that has
/// none or a file it cannot reach.
bool SharpIcon(const std::wstring& path, std::vector<unsigned char>& out);

/// The same for a window, from the program that owns it: `own` is the icon the
/// window shows, and `image` its process's path. False wherever the two are not
/// the same picture, and the window's own is then the one to send, small as it
/// is. An app installed from a browser runs as the browser and a Java or Python
/// program as its interpreter, and the program's icon would name the wrong
/// thing for either; nothing but the picture tells them all apart from a window
/// that simply wears its program's icon.
bool SharpWindowIcon(HICON own, const std::wstring& image, std::vector<unsigned char>& out);

}  // namespace solstream
