// buttons.h — which of the PC's mouse buttons one of the Mac's is.
//
// The Mac says what a button is for: 1 is the one that clicks, 3 the one that
// opens menus, whichever side of the mouse they are on there. SendInput takes
// the button of a mouse instead, and Windows then swaps the two on a PC set up
// for the left hand -- so every click there opened a menu, and every
// right-click clicked.

#pragma once

namespace solstream::media {

/// Buttons 1 (left), 2 (middle), 3 (right), 4 and 5 (back and forward).
class ButtonMap {
public:
    /// The button to hand SendInput for `button` going down or up. `swapped`
    /// is GetSystemMetrics(SM_SWAPBUTTON) now. A release lets go of what its
    /// press put down, whatever the setting has become since.
    unsigned char Physical(unsigned char button, bool down, bool swapped) {
        if (button != 1 && button != 3) { return button; }
        unsigned char& pressed = pressedAs_[button == 3];
        const unsigned char now = swapped ? (unsigned char) (4 - button) : button;
        if (down) {
            pressed = now;
            return now;
        }
        const unsigned char as = pressed != 0 ? pressed : now;
        pressed = 0;
        return as;
    }

private:
    unsigned char pressedAs_[2] = {};  ///< for buttons 1 and 3; 0 when up
};

}  // namespace solstream::media
