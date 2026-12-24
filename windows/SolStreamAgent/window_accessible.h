// window_accessible.h -- the painted window, as a screen reader reaches it.
//
// WM_GETOBJECT comes to every window, from much more than Narrator, in the
// process that streams. So this is as little COM as will do:
//
// IAccessible rather than UI Automation. One object with numbered children is
// the whole of it, and UI Automation reads it through Windows' own bridge. A
// provider of its own would be an object per control, each with a lifetime,
// four or five interfaces and arrays to hand over.
//
// The object is never freed, so nobody can hold one that has been. It knows
// only a copy of what was last painted, swapped whole, so any thread may ask
// it anything and no answer waits for the window. What a client asks to be
// done is posted to the window, which does it as it does a key.

#pragma once

#include <windows.h>

#include "window_access.h"

namespace solstream {

/// What a client asked for: the wparam of the message AccessAttach was given,
/// with the child's number in lparam.
enum class AccessAsk : WPARAM { Press = 1, Focus = 2 };

/// Start answering for `window`. `token_edit` is the one real control in it,
/// or null; `ask_message` is posted to the window with an AccessAsk. On the
/// window's thread, with COM up.
void AccessAttach(HWND window, HWND token_edit, UINT ask_message);

/// WM_GETOBJECT for OBJID_CLIENT. 0 when there is nothing of ours to give,
/// and Windows' own object is the answer.
LRESULT AccessObject(WPARAM wparam);

/// What the window shows now, and tell whoever listens what changed.
/// `focus_came` when the window has just been given the keyboard, so the
/// control in it with the focus is said again. On the window's thread, holding
/// no lock: a listener may run inside this call, and ask.
void AccessPublish(AccessScreen screen, bool focus_came);

/// The window is going, in its WM_DESTROY: every client still holding the
/// object is refused from here on.
void AccessRetire();

}  // namespace solstream
