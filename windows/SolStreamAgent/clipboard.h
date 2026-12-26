// clipboard.h — what the clipboard's text needs on its way between the Mac and
// Windows, apart from the JSON it travels in.
//
// Two things. The machines end a line differently, and each side's
// applications expect their own. And an application can mark what it copies
// as not for clipboard tools, which is how a password manager keeps a password
// out of clipboard history -- and has to keep it off the Mac too.
//
// Kept out of main.cpp so the tests can reach it, and the transfer with it:
// the replies to the Mac's `clipboard` command, and the lock around Windows'
// clipboard they take.

#pragma once

#include <windows.h>

#include <cstddef>
#include <optional>
#include <string>

namespace solstream {

// Transport and payload budgets. These have to be picked together, and together
// with the matching pair in AgentConnection.swift, because the clipboard is the
// one command whose payload is sized by the user rather than by the protocol.
//
// JSON escaping can expand text sixfold — a control byte becomes \u00xx — so the
// line limit must clear six times the payload cap at both ends. Getting this
// wrong is not a truncated clipboard: whichever side hits its line cap first
// tears down the control channel mid-session.
constexpr size_t kMaxClipboardBytes = 256 * 1024;
constexpr size_t kMaxLineBytes = 4 * 1024 * 1024;
// A set from the Mac is cut to the cap while its lines still end in LF, then
// given Windows' CRs, which can double it -- and is taken at whatever size it
// arrives. So the line limit has to clear six times that as well.
// Formatted text travels beside the plain text, HTML and RTF each up to this.
// Bigger, and only the plain text goes: what people copy formatted is a
// paragraph or a table, and a whole document is not this channel's to carry.
constexpr size_t kMaxRichClipboardBytes = 64 * 1024;
static_assert(6 * (2 * kMaxClipboardBytes + 2 * kMaxRichClipboardBytes) < kMaxLineBytes,
              "a clipboard set with its formatting, escaped at worst, must fit in a line");

/// Text as Windows keeps it on the clipboard: every line ending CRLF.
///
/// A Mac line ends in a bare LF, and a classic multi-line edit control --
/// WinForms' TextBox and most dialogs -- shows a bare LF as no line break at
/// all, so a pasted paragraph arrives as one long line. An LF that already
/// follows a CR is left alone, so converting twice changes nothing.
std::string ToWindowsLineEndings(const std::string& text);

/// Text as the Mac keeps it: CRLF folded to LF, and with it any run of CRs
/// before an LF -- what an edit control's soft line break, or a CRLF converted
/// twice, leaves. So what comes out holds no CRLF, and folding it again changes
/// nothing.
///
/// Left as CRLF, every line pasted into a terminal or a code editor carries a
/// stray CR. A CR not followed by an LF is not a Windows line ending and is
/// left alone.
std::string ToMacLineEndings(const std::string& text);

/// The formats Windows defines for an application to say "clipboard tools,
/// leave this alone". Password managers set them on everything they copy.
struct ClipboardMarkers {
    /// "ExcludeClipboardContentFromMonitorProcessing": present at all means
    /// it is not to be read by anything watching the clipboard.
    bool exclude_from_monitors = false;
    /// "Clipboard Viewer Ignore": the older convention clipboard managers
    /// honour, meaning the same.
    bool viewer_ignore = false;
    /// "CanIncludeInClipboardHistory" and "CanUploadToCloudClipboard": a
    /// DWORD, 0 to refuse and 1 to allow. Absent says nothing either way.
    std::optional<DWORD> history;
    std::optional<DWORD> cloud;
};

/// Whether the markers keep the clipboard on this PC.
///
/// The Mac is another device, so an application refusing the cloud clipboard
/// -- which carries a copy to the user's other PCs -- is refusing the Mac as
/// well.
bool ClipboardIsPrivate(const ClipboardMarkers& markers);

/// The DWORD held in a clipboard format's data, or nothing when the handle is
/// null or holds fewer than four bytes.
std::optional<DWORD> ClipboardDword(HANDLE data);

/// Read the markers off the clipboard. The caller must have it open.
ClipboardMarkers ReadClipboardMarkers();

/// Global memory holding one DWORD, as a marker's data is handed to
/// SetClipboardData; null when it cannot be had.
HGLOBAL ClipboardDwordData(DWORD value);

/// Mark what is on the clipboard the way a password manager does: not for
/// clipboard tools -- this host's own sync to the Mac among them -- nor for
/// Windows' clipboard history or its cloud clipboard. The caller must have the
/// clipboard open and own it, having emptied it.
void MarkClipboardPrivate();

/// Bumped by Windows whenever anything changes the clipboard, so the Mac can poll
/// for "has it changed" without transferring the contents every time.
DWORD ClipboardSequence();

/// Whether the program that owns the clipboard answers, if one does. Asked
/// before anything on it is read: what a program has copied but not yet made --
/// all that goes through OLE -- Windows asks it for then, and waits 30 seconds
/// for one that hangs. The Mac gave the connection up after ten, and the next
/// one was held up in the same place. The clipboard is not to be open: other
/// programs would be kept from it meanwhile.
bool ClipboardOwnerAnswers();

/// The HTML in Windows' "HTML Format": a header of byte offsets, then the
/// document. The document from StartHTML to EndHTML, or the fragment wrapped
/// in one when only that is marked; empty when the offsets don't hold up.
std::string HtmlFromCfHtml(const std::string& cf_html);

/// HTML as Windows' "HTML Format" wants it: the header, then the document
/// with its fragment marked. A document that marks its own fragment keeps
/// it; one with a body has the body marked; anything else is the fragment.
std::string CfHtmlFromHtml(const std::string& html);

/// Formatted text that can travel: within kMaxRichClipboardBytes, and for RTF
/// plain ASCII, which RTF is when written by anything current -- characters
/// beyond it are escapes. Anything else is left behind and the plain text
/// goes alone.
bool RichTextTravels(const std::string& text, bool ascii_only);

/// The reply to a `clipboard` that asks what is there: its text in the Mac's
/// line endings, cut to kMaxClipboardBytes, or none when it is private; and
/// beside it, when the copy has them and they travel, its HTML and RTF.
/// `since` is the sequence number the Mac has, or -1; see ClipboardLook.
std::string ClipboardGetJson(long long since = -1);

/// Whether what is on the clipboard, under `number`, is the text that was there
/// at `since`, and only the program that made it is gone. Nothing when the
/// clipboard cannot be read just now. Takes the clipboard's lock.
std::optional<bool> ClipboardOnlyLeft(DWORD since, DWORD* number);

/// Look at what is there, if it has not been since it was copied, so that it
/// is known when the program that made it is closed. Takes the clipboard's lock.
void ClipboardLookOnce();

/// The reply to a `clipboard` that carries text, having put it on Windows'
/// clipboard in Windows' line endings, with its HTML and RTF when given.
/// `mark` is put beside it; see SetClipboardMark.
std::string ClipboardSetJson(const std::string& text, const std::string& html = {},
                             const std::string& rtf = {}, const std::string& mark = {});

/// Whose copy the clipboard holds: put beside what a Mac writes, in a format of
/// SolStream's own, and given back with every read. Whatever copies next empties
/// the clipboard first, and the mark goes with the rest. The sequence number
/// cannot say this: it moves again as the write itself is closed, so a Mac read
/// its own copy back as if it had been made here, and could not tell the same
/// words copied here with other formatting from that.
///
/// The Mac's word, which means nothing to this host. None when it sent none.
/// The caller must have the clipboard open, and own it to set one.
void SetClipboardMark(const std::string& mark);

/// The field a read's reply carries it in, comma first: empty when the
/// clipboard has none, so that a Mac can tell this host from one that never
/// says. The caller must have the clipboard open.
std::string ClipboardMarkField();

/// The reply to a `clipboard` that asks what is there, from a Mac that knows
/// what was at `since`: that nothing changed, or what is there now.
std::string ClipboardAnswerJson(long long since);

}  // namespace solstream
