// window_access.h -- what a screen reader finds in the setup, uninstall and
// host windows, and what it is told when that changes.
//
// Every control but the pairing token's field is painted, so Windows has
// nothing to show Narrator or NVDA. host_window.cpp answers for them with one
// IAccessible, and this is everything that object knows: a plain list worked
// out from what was last painted, apart from it so it can be tested.
//
// Every child there can ever be has a number of its own, and the list always
// holds all of them, in reading order. One that is not on the screen says it
// is invisible, as Windows' own window object does for a scroll bar a window
// does not have. So a number never comes to mean something else while a client
// holds it, and there is no enumerator to write.

#pragma once

#include <string>
#include <utility>
#include <vector>

namespace solstream {

/// The children by number, in reading order; 0 is the window itself. Only one
/// kind of window is ever open in a process, so the three share one list.
enum AccessId : long {
    kAccessWindow = 0,
    kAccessHeadline,
    kAccessDetail,
    kAccessProgress,
    kAccessLog,
    // The host window: the banner, and the rows under it.
    kAccessBanner,
    kAccessBannerDetail,
    kAccessBannerButton,
    kAccessRow,
    kAccessRowLast = kAccessRow + 5,
    kAccessTokenLabel,
    kAccessToken,  ///< the EDIT, which answers for itself
    kAccessCopyToken,
    // Setup's summary, each line before its button.
    kAccessDoneHost,
    kAccessDoneDisplay,
    kAccessDoneAway,
    kAccessGetTailscale,
    kAccessNext,
    kAccessStepGet,
    kAccessGetMacApp,
    kAccessStepOpen,
    kAccessStepToken,
    // Setup and uninstall, while there is a choice to make.
    kAccessBullet,
    kAccessBulletLast = kAccessBullet + 7,
    kAccessAlso,
    kAccessCheckDisplay,
    kAccessCheckDesktop,
    kAccessCheckStartMenu,
    kAccessCheckLogon,
    kAccessWhere,
    kAccessAboutDisplay,
    kAccessInstall,
    kAccessRemove,
    kAccessRetry,
    kAccessShowLog,
    kAccessOpenApp,
    kAccessCancel,
    kAccessClose,
    kAccessVersion,
    kAccessEnd,
};
/// How many children there are, on the screen or not.
constexpr long kAccessCount = kAccessEnd - 1;

enum class AccessRole { None, Text, Progress, Button, CheckBox, Field };

/// One child. Its place is in pixels of the window's client area.
struct AccessChild {
    AccessRole role = AccessRole::None;  ///< None: not on the screen
    std::wstring name;
    bool checked = false;
    long left = 0, top = 0, right = 0, bottom = 0;

    bool shown() const { return role != AccessRole::None; }
    bool operator==(const AccessChild&) const = default;
};

/// Everything the accessible object answers from.
struct AccessScreen {
    std::vector<AccessChild> children;  ///< child `id` is at id - 1
    long focus = kAccessWindow;         ///< the control the focus is drawn for

    /// The child `id`, or nullptr when there is no such number.
    const AccessChild* Find(long id) const {
        return id > 0 && id <= (long) children.size() ? &children[(size_t) id - 1] : nullptr;
    }
    bool operator==(const AccessScreen&) const = default;
};

/// The list for what was painted: `drawn` in any order, and the control with
/// the focus. A number that is not one, and a focus left on a control that is
/// no longer there, are dropped.
inline AccessScreen MakeAccessScreen(std::vector<std::pair<long, AccessChild>> drawn,
                                     long focus) {
    AccessScreen screen;
    screen.children.resize((size_t) kAccessCount);
    for (auto& [id, child] : drawn) {
        if (id > 0 && id <= kAccessCount) {
            screen.children[(size_t) id - 1] = std::move(child);
        }
    }
    const AccessChild* focused = screen.Find(focus);
    screen.focus = focused != nullptr
                           && (focused->role == AccessRole::Button
                               || focused->role == AccessRole::CheckBox)
                       ? focus : (long) kAccessWindow;
    return screen;
}

/// The next child on the screen after `from`, or before it; from the window
/// itself, the first or the last. 0 when there is none.
inline long AccessStep(const AccessScreen& screen, long from, bool forward) {
    const long count = (long) screen.children.size();
    long id = from == kAccessWindow ? (forward ? 1 : count) : from + (forward ? 1 : -1);
    for (; id >= 1 && id <= count; id += forward ? 1 : -1) {
        if (screen.children[(size_t) id - 1].shown()) {
            return id;
        }
    }
    return 0;
}

/// Text a person is told of as it changes, wherever they are in the window:
/// how it is going, and how it went.
inline bool AccessIsLive(long id) {
    return id == kAccessHeadline || id == kAccessDetail || id == kAccessBanner
        || id == kAccessBannerDetail;
}

enum class AccessEvent {
    Children,  ///< something came or went
    Focus,
    Name,
    State,
    Announce,  ///< a live text says something new
};

struct AccessChange {
    AccessEvent event;
    long id;
    bool operator==(const AccessChange&) const = default;
};

/// What to tell a screen reader between one painting and the next. The focus
/// ahead of the announcements: speaking the focus cuts off what is being said.
inline std::vector<AccessChange> AccessChanges(const AccessScreen& before,
                                               const AccessScreen& after) {
    std::vector<AccessChange> changes, names, announcements;
    bool moved = false;
    for (long id = 1; id <= (long) after.children.size(); ++id) {
        static const AccessChild absent;
        const AccessChild* old = before.Find(id);
        const AccessChild& was = old != nullptr ? *old : absent;
        const AccessChild& now = after.children[(size_t) id - 1];
        moved = moved || was.shown() != now.shown();
        if (!now.shown()) {
            continue;
        }
        if (was.shown() && was.name != now.name) {
            names.push_back({AccessEvent::Name, id});
        }
        if (was.shown() && was.checked != now.checked) {
            names.push_back({AccessEvent::State, id});
        }
        if (AccessIsLive(id) && was.name != now.name) {
            announcements.push_back({AccessEvent::Announce, id});
        }
    }
    if (moved) {
        changes.push_back({AccessEvent::Children, kAccessWindow});
    }
    if (before.focus != after.focus) {
        changes.push_back({AccessEvent::Focus, after.focus});
    }
    changes.insert(changes.end(), names.begin(), names.end());
    changes.insert(changes.end(), announcements.begin(), announcements.end());
    return changes;
}

}  // namespace solstream
