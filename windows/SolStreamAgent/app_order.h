// app_order.h -- the order the applications are listed in, and which of two by
// one name is kept.
//
// The all-users and the personal Start Menu overlap heavily, so most names
// come twice. The Mac knows an application by its path: which of the two is
// kept must not depend on the order they were found in, or on what else is
// installed, or the application loses its remembered place and its launcher.

#pragma once

#include <string.h>
#include <wchar.h>

#include <algorithm>
#include <vector>

namespace solstream {

/// Sort by name, whatever its case, and leave one of each: the one whose path
/// sorts first. `Entry` has a `std::string name` and a `std::wstring path`.
template <typename Entry>
void SortAndKeepOneOfEach(std::vector<Entry>& apps) {
    std::sort(apps.begin(), apps.end(), [](const Entry& a, const Entry& b) {
        const int order = _stricmp(a.name.c_str(), b.name.c_str());
        return order != 0 ? order < 0 : _wcsicmp(a.path.c_str(), b.path.c_str()) < 0;
    });
    apps.erase(std::unique(apps.begin(), apps.end(), [](const Entry& a, const Entry& b) {
        return _stricmp(a.name.c_str(), b.name.c_str()) == 0;
    }), apps.end());
}

}  // namespace solstream
