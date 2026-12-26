// held_place.h -- where a streamed window is held.
//
// Apart from main.cpp so that updater_tests.cpp can check it. Nothing here
// calls Windows: the facts come in, the answer goes out.

#pragma once

namespace solstream {

/// Whether a window being locked is held where a `place` said it belongs
/// (`has_place`), rather than where it is.
///
/// Where it is is no place to hold it at when un-maximising has just moved it
/// to another display, while a `place` it did not answer is still owed, or
/// while it is minimised, which is off every display.
constexpr bool HoldsWherePlaced(bool has_place, bool was_zoomed, bool place_owed, bool minimised) {
    return has_place && (was_zoomed || place_owed || minimised);
}

/// What becomes of a `place` while the window's app does not answer.
enum class UnansweredPlace {
    Nothing,   ///< It answered, or keeps its own size: placed in the ordinary way.
    Owed,      ///< The watcher puts it there once it answers.
    Stays,     ///< It is held where it was, which the Mac goes on showing.
};

/// A window held somewhere already stays there, but not where the display has
/// moved away from under it, as when a monitor beside it is turned off:
/// nothing would be shown at all.
constexpr UnansweredPlace WhenUnanswered(bool answers, bool fixed_size, bool was_held,
                                         bool held_on_that_display) {
    if (answers || fixed_size) {
        return UnansweredPlace::Nothing;
    }
    return was_held && held_on_that_display ? UnansweredPlace::Stays : UnansweredPlace::Owed;
}

}  // namespace solstream
