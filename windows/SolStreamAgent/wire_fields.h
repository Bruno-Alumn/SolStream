// wire_fields.h — reading a field out of a request the Mac sent.
//
// The command set is small and fixed, so a full JSON parser would be more
// surface area than the protocol itself. Extract by key instead.
//
// This reads what a peer sent before it has proved anything, the auth line
// included, so it is a header with nothing of Windows in it: updater_tests.cpp
// hands it the lines a Mac would never send.

#pragma once

#include <cerrno>
#include <cstddef>
#include <cstdlib>
#include <string>
#include <string_view>
#include <utility>

namespace solstream {

/// Exactly four hex digits at `at` in `text`, either case, as a JSON \u escape
/// carries them. False when there are fewer than four or one is not hex.
inline bool ParseHex4(std::string_view text, size_t at, unsigned& out) {
    if (at + 3 >= text.size()) {
        return false;
    }
    unsigned code = 0;
    for (int k = 0; k < 4; ++k) {
        const char digit = text[at + k];
        code <<= 4;
        if (digit >= '0' && digit <= '9') {
            code |= static_cast<unsigned>(digit - '0');
        } else if (digit >= 'a' && digit <= 'f') {
            code |= static_cast<unsigned>(digit - 'a' + 10);
        } else if (digit >= 'A' && digit <= 'F') {
            code |= static_cast<unsigned>(digit - 'A' + 10);
        } else {
            return false;
        }
    }
    out = code;
    return true;
}

/// Append one code point to `out` as UTF-8. The caller has already replaced
/// surrogates and anything past U+10FFFF.
inline void AppendUtf8(std::string& out, unsigned code) {
    if (code < 0x80) {
        out.push_back(static_cast<char>(code));
    } else if (code < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (code >> 6)));
        out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
    } else if (code < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (code >> 12)));
        out.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (code >> 18)));
        out.push_back(static_cast<char>(0x80 | ((code >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
    }
}

/// Extract a JSON string value, honouring escapes.
///
/// The escape handling is not decoration. Every string the Mac sends us is full
/// of backslashes — Windows device names like \\.\DISPLAY7 and shortcut paths
/// like C:\Users\... — and JSON doubles every one of them on the wire. Taking the
/// raw substring gives back the doubled form, and it also stops at the first
/// quote, so any window title containing one truncates.
///
/// Path arguments survived that for a while because Windows collapses duplicate
/// separators, so C:\\Users\\x opens the same file as C:\Users\x. Device names do
/// not: they are matched literally, and \\\\.\\DISPLAY7 resolves to nothing at
/// all.
inline bool FieldString(const std::string& json, const char* key, std::string& out) {
    const std::string needle = std::string("\"") + key + "\"";
    size_t at = json.find(needle);
    while (at != std::string::npos) {
        // A key is "key": ... ; a value that happens to contain the same
        // bytes is followed by a comma, a closing brace, or more string, not
        // by a colon. This keeps "cmd" from matching inside "cmd2" or a
        // window title.
        size_t colon = at + needle.size();
        while (colon < json.size()
               && (json[colon] == ' ' || json[colon] == '\t')) {
            ++colon;
        }
        if (colon < json.size() && json[colon] == ':') {
            break;
        }
        at = json.find(needle, at + 1);
    }
    if (at == std::string::npos) {
        return false;
    }
    // The value must be a string itself: the next quote after a null or a
    // number is the following key's, and taking that as the value made
    // {"text":null,"seq":3} set the clipboard to "seq".
    at += needle.size();
    while (at < json.size() && (json[at] == ' ' || json[at] == '\t' || json[at] == ':')) {
        ++at;
    }
    if (at >= json.size() || json[at] != '"') {
        return false;
    }

    std::string value;
    for (size_t i = at + 1; i < json.size(); ++i) {
        const char c = json[i];
        if (c == '"') {
            out = std::move(value);
            return true;
        }
        if (c != '\\') {
            // A run with no quote or escape in it, copied whole: a transfer
            // chunk's base64 is ~700 KB with neither.
            const size_t end = json.find_first_of("\"\\", i);
            if (end == std::string::npos) {
                return false;  // no closing quote, as the byte loop would find
            }
            value.append(json, i, end - i);
            i = end - 1;  // the loop's ++i lands on the quote or backslash
            continue;
        }
        if (++i >= json.size()) {
            return false;
        }
        switch (json[i]) {
            case '"':  value.push_back('"');  break;
            case '\\': value.push_back('\\'); break;
            case '/':  value.push_back('/');  break;
            case 'b':  value.push_back('\b'); break;
            case 'f':  value.push_back('\f'); break;
            case 'n':  value.push_back('\n'); break;
            case 'r':  value.push_back('\r'); break;
            case 't':  value.push_back('\t'); break;
            case 'u': {
                unsigned code = 0;
                if (!solstream::ParseHex4(json, i + 1, code)) {
                    return false;
                }
                i += 4;
                // Reassemble surrogate pairs. This used to say that nothing we
                // parse carries characters outside the basic multilingual
                // plane, which stopped being true once the clipboard began
                // carrying whatever the user had copied: an emoji arrives as
                // two \u escapes, and encoding each half separately produces
                // two invalid sequences instead of one character.
                if (code >= 0xD800 && code <= 0xDBFF) {
                    unsigned low = 0;
                    if (i + 6 < json.size() && json[i + 1] == '\\' && json[i + 2] == 'u'
                        && solstream::ParseHex4(json, i + 3, low)
                        && low >= 0xDC00 && low <= 0xDFFF) {
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                        i += 6;
                    } else {
                        code = 0xFFFD;  // unpaired high surrogate
                    }
                } else if (code >= 0xDC00 && code <= 0xDFFF) {
                    code = 0xFFFD;      // stray low surrogate
                }
                solstream::AppendUtf8(value, code);
                break;
            }
            default:
                return false;
        }
    }
    return false;
}

inline bool FieldNumber(const std::string& json, const char* key, long long& out) {
    const std::string needle = std::string("\"") + key + "\"";
    size_t at = json.find(needle);
    while (at != std::string::npos) {
        size_t colon = at + needle.size();
        while (colon < json.size()
               && (json[colon] == ' ' || json[colon] == '\t')) {
            ++colon;
        }
        if (colon < json.size() && json[colon] == ':') {
            break;
        }
        at = json.find(needle, at + 1);
    }
    if (at == std::string::npos) {
        return false;
    }
    at = json.find(':', at + needle.size());
    if (at == std::string::npos) {
        return false;
    }
    ++at;
    while (at < json.size() && (json[at] == ' ' || json[at] == '\t')) {
        ++at;
    }
    size_t end = at;
    if (end < json.size() && (json[end] == '-' || json[end] == '+')) {
        ++end;
    }
    while (end < json.size() && json[end] >= '0' && json[end] <= '9') {
        ++end;
    }
    if (end == at) {
        return false;
    }
    // std::stoll throws on a sign with no digits and on values that do not fit,
    // and an uncaught exception here would terminate the agent on one malformed
    // line. strtoll reports both cases through errno instead.
    const std::string digits = json.substr(at, end - at);
    errno = 0;
    char* stop = nullptr;
    const long long value = std::strtoll(digits.c_str(), &stop, 10);
    if (errno == ERANGE || stop == digits.c_str()) {
        return false;
    }
    out = value;
    return true;
}

}  // namespace solstream
