// clipboard_look.h -- when the clipboard's number moved with nothing copied.
//
// Apart from clipboard.cpp so that updater_tests.cpp can check it.

#pragma once

#include <windows.h>

#include <cstddef>

namespace solstream {

/// What the clipboard held as it was last looked at, and under which numbers.
///
/// A program that copied something owns the clipboard until another does. One
/// that makes its copies as they are asked for, as all do that go through OLE,
/// puts what it copied there for good as it is closed, and the number moves
/// again. The Mac took that for a copy made just then, and a password or files
/// copied there since were lost under words copied on the PC long before.
class ClipboardLook {
public:
    /// Whether what is there now is what was there at `since`, whose owner has
    /// gone. `body` tells what is there from anything else, and `owned` is
    /// whether it has an owner.
    ///
    /// Without one it could have been copied again by a program that never
    /// owns what it copies. That is told only by there having been none before
    /// either.
    bool Left(DWORD number, long long since, bool owned, size_t body) {
        if (seen_ && number == to_) {
            owned_ = owned_ || owned;
        } else if (seen_ && owned_ && !owned && body == body_) {
            to_ = number;
        } else {
            seen_ = true;
            owned_ = owned;
            from_ = to_ = number;
            body_ = body;
        }
        // Counted from the first, as the numbers start again from 0.
        return since >= 0 && static_cast<DWORD>(since) != number
            && static_cast<DWORD>(since) - from_ < to_ - from_;
    }

    /// What is there does not go to the Mac at all.
    void Forget() { seen_ = false; }

private:
    bool seen_ = false;
    bool owned_ = false;
    DWORD from_ = 0;
    DWORD to_ = 0;
    size_t body_ = 0;
};

}  // namespace solstream
