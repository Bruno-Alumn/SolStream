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
    /// owns what it copies. That is told by there having been none before
    /// either, or none for a while. `now` is in milliseconds.
    bool Left(DWORD number, long long since, bool owned, size_t body, unsigned long long now) {
        if (seen_ && owned_ && !owned && body == body_ && number != to_
            && (alone_ == 0 || now - alone_ <= kSteps)) {
            to_ = number;
        } else if (!seen_ || number != to_) {
            seen_ = true;
            owned_ = false;
            from_ = to_ = number;
            body_ = body;
        }
        looked_ = true;
        last_ = number;
        Same(number, owned, now);
        // Counted from the first, as the numbers start again from 0.
        return since >= 0 && static_cast<DWORD>(since) != number
            && static_cast<DWORD>(since) - from_ < to_ - from_;
    }

    /// Asked by a Mac that has what is there already.
    void Same(DWORD number, bool owned, unsigned long long now) {
        if (!seen_ || number != to_) {
            return;
        }
        if (owned) {
            owned_ = true;
            alone_ = 0;
        } else if (alone_ == 0) {
            alone_ = now;
        }
    }

    /// What is there does not go to the Mac at all.
    void Forget(DWORD number) {
        seen_ = false;
        looked_ = true;
        last_ = number;
    }

    /// Whether what is there has not been looked at: a Mac can know it from
    /// before the host was started again.
    bool New(DWORD number) const { return !looked_ || number != last_; }

private:
    /// How long the number may go on moving once the owner is gone.
    static constexpr unsigned long long kSteps = 2000;

    bool looked_ = false;
    DWORD last_ = 0;
    bool seen_ = false;
    bool owned_ = false;
    /// When it was first seen without an owner; 0 while it has one.
    unsigned long long alone_ = 0;
    DWORD from_ = 0;
    DWORD to_ = 0;
    size_t body_ = 0;
};

}  // namespace solstream
