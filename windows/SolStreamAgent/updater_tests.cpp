// updater_tests.cpp — the Windows updater's own tests (docs/updates.md).
//
//     SolStreamUpdaterTests <path to tests/update-vector>
//
// Includes updater.cpp rather than linking it: the parsers, the host allow-list,
// the download's hold and the anti-rollback check live in its anonymous
// namespace, deliberately, and this is the one place that needs to reach them.
//
// No network, and nothing outside a temporary folder: %LOCALAPPDATA% is pointed
// at one before anything runs, so the real Updates folder is never touched. The
// one exception is a volatile registry key of its own under HKCU, for the
// virtual display's records, deleted again at the end. The fetching
// itself (Get and the redirects) needs a server and is not covered here.
//
// It also carries the tests of a few pieces outside the updater that need no
// hardware: how commands are started, the install options, what uninstall
// takes of the virtual display and its settings, when its device is waiting
// for a restart or switched off, which adapter is Tailscale's, the
// clipboard's privacy markers and line endings, when the sound capture opens
// its device again, when the encoder spends a frame id, when a Mac may take
// back the session it left behind, how a key the Mac sends by position is
// pressed here, which media packets the replay window turns away, which lost
// video is sent again and how much of it, how a
// request's fields are read, which icon the picker is sent, and the other decisions of the host's that are
// kept in small headers of their own so that they can be checked here.

#include "updater.cpp"

#include <sddl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <oleacc.h>
#include <winioctl.h>
#include <cfgmgr32.h>
#include <setupapi.h>

#include <atomic>
#include <cctype>
#include <cstdio>
#include <map>
#include <set>
#include <stdexcept>
#include <thread>
#include <cstring>

#include "agent_crypto.h"
#include "app_icons.h"
#include "capture_display.h"
#include "clipboard.h"
#include "clipboard_look.h"
#include "crash_report.h"
#include "display_mode.h"
#include "display_setup.h"
#include "transfer.h"
#include "app_ids.h"
#include "app_order.h"
#include "wake.h"
#include "driver_install.h"
#include "foreground.h"
#include "full_screen.h"
#include "own_size.h"
#include "held_place.h"
#include "host_theme.h"
#include "window_fit.h"
#include "media/audio_reopen.h"
#include "media/hardware_return.h"
#include "media/pass_plan.h"
#include "media/conversion_failures.h"
#include "media/audio_source.h"
#include "media/audio_downmix.h"
#include "media/resampler.h"
#include "media/audio_tree.h"
#include "media/encoder_order.h"
#include "media/feed_ledger.h"
#include "media/host_stat.h"
#include "media/media_foundation.h"
#include "media/overflow_gate.h"
#include "media/receive_errors.h"
#include "media/release_doubts.h"
#include "media/silent_client.h"
#include "media/smt.h"
#include "media/video_codec.h"
#include "media/video_payload.h"
#include "media/video_resend.h"
#include "quit_app.h"
#include "links.h"
#include "send_to_mac.h"
#include "session_takeover.h"
#include "token_store.h"
#include "tray_tip.h"
#include "startup_trouble.h"
#include "banner_advice.h"
#include "window_access.h"
#include "window_accessible.h"
#include "window_keys.h"
#include "stranded.h"
#include "follow.h"
#include "media/buttons.h"
#include "media/keys.h"
#include "media/pointer_math.h"
#include "mouse_fence.h"
#include "keyboard_holder.h"
#include "left_down.h"
#include "occlusion.h"
#include "agent_rules.h"
#include "lan_address.h"
#include "tailscale.h"
#include "vdd.h"
#include "window_restore.h"
#include "wire_fields.h"

namespace {

using namespace solstream;
using namespace solstream::update;

int g_checks = 0;
int g_failures = 0;

#define CHECK(condition)                                                    \
    do {                                                                    \
        ++g_checks;                                                         \
        if (!(condition)) {                                                 \
            ++g_failures;                                                   \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
        }                                                                   \
    } while (0)

bool UnderWine() {
    const HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    return ntdll && GetProcAddress(ntdll, "wine_get_version") != nullptr;
}

std::string ReadVector(const std::wstring& dir, const wchar_t* name) {
    std::string text;
    if (!ReadSmallFile((dir + L"\\" + name).c_str(), 64 * 1024, text)) {
        std::printf("FAIL: could not read %s from the test vector\n", ToUtf8(name).c_str());
        ++g_failures;
    }
    return text;
}

bool WriteAll(const std::wstring& path, const std::string& bytes) {
    HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return false;
    }
    DWORD written = 0;
    const bool ok = WriteFile(file, bytes.data(), (DWORD) bytes.size(), &written, nullptr)
                    && written == bytes.size();
    CloseHandle(file);
    return ok;
}

bool Exists(const std::wstring& path) {
    return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
}

/// Both handles open the same file: same volume, same file index.
bool SameFile(HANDLE a, HANDLE b) {
    BY_HANDLE_FILE_INFORMATION x{};
    BY_HANDLE_FILE_INFORMATION y{};
    return GetFileInformationByHandle(a, &x) && GetFileInformationByHandle(b, &y)
           && x.dwVolumeSerialNumber == y.dwVolumeSerialNumber
           && x.nFileIndexHigh == y.nFileIndexHigh && x.nFileIndexLow == y.nFileIndexLow;
}

/// `link`, a new empty folder, made a junction to `target` -- what something
/// running as the same user can do to %LOCALAPPDATA%\SolStream\Updates.
bool MakeJunction(const std::wstring& link, const std::wstring& target) {
    if (!CreateDirectoryW(link.c_str(), nullptr)) {
        return false;
    }
    HANDLE folder = CreateFileW(link.c_str(), GENERIC_WRITE, 0, nullptr, OPEN_EXISTING,
                                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                                nullptr);
    if (folder == INVALID_HANDLE_VALUE) {
        return false;
    }
    // REPARSE_DATA_BUFFER's mount-point form, which user-mode headers leave
    // out: tag, length, reserved, then the two names' offsets and lengths.
    const std::wstring substitute = L"\\??\\" + target;
    const WORD substitute_bytes = (WORD) (substitute.size() * sizeof(wchar_t));
    const WORD print_bytes = (WORD) (target.size() * sizeof(wchar_t));
    const WORD names = (WORD) (substitute_bytes + sizeof(wchar_t) + print_bytes
                               + sizeof(wchar_t));
    std::vector<unsigned char> buffer(16 + names, 0);
    auto put16 = [&buffer](size_t at, WORD value) { std::memcpy(&buffer[at], &value, 2); };
    const DWORD tag = IO_REPARSE_TAG_MOUNT_POINT;
    std::memcpy(&buffer[0], &tag, 4);
    put16(4, (WORD) (8 + names));
    put16(8, 0);
    put16(10, substitute_bytes);
    put16(12, (WORD) (substitute_bytes + sizeof(wchar_t)));
    put16(14, print_bytes);
    std::memcpy(&buffer[16], substitute.c_str(), substitute_bytes);
    std::memcpy(&buffer[16 + substitute_bytes + sizeof(wchar_t)], target.c_str(), print_bytes);
    DWORD returned = 0;
    const bool ok = DeviceIoControl(folder, FSCTL_SET_REPARSE_POINT, buffer.data(),
                                    (DWORD) buffer.size(), nullptr, 0, &returned, nullptr)
                    != FALSE;
    CloseHandle(folder);
    if (!ok) {
        RemoveDirectoryW(link.c_str());
    }
    return ok;
}

// ── Pieces ───────────────────────────────────────────────────────────────────

void TestVersions() {
    Version v;
    CHECK(ParseVersion("1.0.0", v) && v.parts[0] == 1 && v.parts[1] == 0 && v.parts[2] == 0);
    CHECK(ParseVersion("v10.20.30", v) && v.parts[0] == 10 && v.parts[2] == 30);
    CHECK(ParseVersion("0.0.0", v));
    CHECK(ParseVersion("999999999.0.1", v));
    CHECK(!ParseVersion("1000000000.0.1", v));
    CHECK(!ParseVersion("", v));
    CHECK(!ParseVersion("v", v));
    CHECK(!ParseVersion("1.0", v));
    CHECK(!ParseVersion("1.0.0.0", v));
    CHECK(!ParseVersion("1.0.0-beta", v));
    CHECK(!ParseVersion("01.0.0", v));
    CHECK(!ParseVersion("1..0", v));
    CHECK(!ParseVersion(" 1.0.0", v));
    CHECK(!ParseVersion("V1.0.0", v));
    CHECK(!ParseVersion("vv1.0.0", v));
    Version a;
    Version b;
    CHECK(ParseVersion("1.0.10", a) && ParseVersion("1.0.9", b));
    CHECK(CompareVersions(a, b) > 0);  // numbers, not text
    CHECK(ParseVersion("2.0.0", a) && ParseVersion("1.99.99", b));
    CHECK(CompareVersions(a, b) > 0);
    CHECK(CompareVersions(b, a) < 0);
    CHECK(CompareVersions(a, a) == 0);
    CHECK(VersionText(a) == "2.0.0");
    // What this build compares against has to be a version at all.
    CHECK(ParseVersion(SOLSTREAM_VERSION_STRING, v));
}

void TestBase64() {
    std::vector<unsigned char> out;
    CHECK(DecodeBase64("TWFu", out) && out.size() == 3 && out[0] == 'M');
    CHECK(DecodeBase64("TWE=", out) && out.size() == 2);
    CHECK(DecodeBase64("TQ==", out) && out.size() == 1 && out[0] == 'M');
    CHECK(!DecodeBase64("TQ=", out));
    CHECK(!DecodeBase64("T===", out));
    CHECK(!DecodeBase64("TQ=A", out));
    CHECK(!DecodeBase64("TQ==TWFu", out));
    CHECK(!DecodeBase64("TW-u", out));
    CHECK(!DecodeBase64("", out));
    CHECK(!DecodeBase64("TWFu\n", out));
}

void TestSignature(const std::wstring& dir) {
    const std::string sums = ReadVector(dir, L"SHA256SUMS");
    const std::string signature = ReadVector(dir, L"SHA256SUMS.sig");
    const std::string key = ReadVector(dir, L"test-key.pub.b64");
    CHECK(sums.size() == 183);
    std::string error;
    CHECK(VerifySumsSignature(sums, signature, key, error));
    // Under the production key it must not verify.
    CHECK(!VerifySumsSignature(sums, signature, kPublicKey, error));
    // Nor with any one bit of any byte changed.
    int refused = 0;
    for (size_t i = 0; i < sums.size(); ++i) {
        std::string tampered = sums;
        tampered[i] = (char) (tampered[i] ^ 1);
        if (!VerifySumsSignature(tampered, signature, key, error)) {
            ++refused;
        }
    }
    CHECK(refused == (int) sums.size());
    CHECK(!VerifySumsSignature(sums + "x", signature, key, error));
    CHECK(!VerifySumsSignature(sums.substr(0, sums.size() - 1), signature, key, error));
    CHECK(!VerifySumsSignature(sums, "AAAA", key, error));
    CHECK(!VerifySumsSignature(sums, "", key, error));
    CHECK(!VerifySumsSignature(sums, "!!!!", key, error));
    CHECK(!VerifySumsSignature(sums, std::string(86, 'A') + "==", key, error));
    // A key that is not a point on the curve.
    CHECK(!VerifySumsSignature(sums, signature, "BA" + std::string(85, 'A') + "=", error));
    // Whitespace around the key, as a file holding it has.
    CHECK(VerifySumsSignature(sums, signature, "  " + Trim(key) + "\r\n", error));
}

void TestVouch(const std::wstring& dir) {
    const std::string sums = ReadVector(dir, L"SHA256SUMS");
    const std::string signature = ReadVector(dir, L"SHA256SUMS.sig");
    const std::string key = ReadVector(dir, L"test-key.pub.b64");
    std::string sha256;
    std::string error;
    CHECK(VouchFor(sums, signature, key, "SolStreamSetup-9.9.9.exe", sha256, error)
          == Vouched::Yes);
    CHECK(sha256 == "a0b1c2d3e4f5061728394a5b6c7d8e9fa0b1c2d3e4f5061728394a5b6c7d8e9f");
    // The anti-rollback check: 9.9.9's genuine, signed sums served under a
    // newer tag do not vouch for that tag's installer.
    CHECK(VouchFor(sums, signature, key, "SolStreamSetup-10.0.0.exe", sha256, error)
          == Vouched::NotListed);
    CHECK(sha256.empty());
    // The Mac's asset is listed, and is not the Windows installer.
    CHECK(VouchFor(sums, signature, key, "SolStreamSetup-9.9.9.exe.zip", sha256, error)
          == Vouched::NotListed);
    std::string tampered = sums;
    tampered[0] = tampered[0] == '3' ? '4' : '3';
    CHECK(VouchFor(tampered, signature, key, "SolStreamSetup-9.9.9.exe", sha256, error)
          == Vouched::NotSigned);
    CHECK(VouchFor(sums, signature, kPublicKey, "SolStreamSetup-9.9.9.exe", sha256, error)
          == Vouched::NotSigned);
}

void TestSums(const std::wstring& dir) {
    std::vector<std::pair<std::string, std::string>> entries;
    std::string error;
    CHECK(ParseSums(ReadVector(dir, L"SHA256SUMS"), entries, error));
    CHECK(entries.size() == 2 && entries[1].first == "SolStreamSetup-9.9.9.exe");
    const std::string hex(64, 'a');
    CHECK(ParseSums(hex + "  A.exe\n", entries, error));
    CHECK(!ParseSums(hex + "  A.exe", entries, error));                     // no newline
    CHECK(!ParseSums(hex + "  A.exe\r\n", entries, error));                 // CRLF
    CHECK(!ParseSums(std::string(64, 'A') + "  A.exe\n", entries, error));  // uppercase
    CHECK(!ParseSums(hex + " *A.exe\n", entries, error));                   // binary marker
    CHECK(!ParseSums(hex + "  \n", entries, error));                        // no name
    CHECK(!ParseSums(hex + "  a/b.exe\n", entries, error));                 // a path
    CHECK(!ParseSums(hex + "  ..\\b.exe\n", entries, error));               // a path
    CHECK(!ParseSums(hex + "  A.exe\n" + hex + "  A.exe\n", entries, error));
    CHECK(!ParseSums("\n", entries, error));
    CHECK(!ParseSums("", entries, error));
    CHECK(!ParseSums(hex.substr(1) + "  A.exe\n", entries, error));
}

void TestRelease() {
    ReleaseInfo info;
    std::string error;
    const std::string good = R"({
  "url": "https://api.github.com/repos/Bruno-Alumn/SolStream/releases/1",
  "tag_name": "v1.2.3",
  "draft": false,
  "prerelease": false,
  "body": "Fixes \"tag_name\": \"v99.0.0\", and {\"tag_name\":\"v98.0.0\"} é 😀 \ud800 lone",
  "author": {"login": "x", "tag_name": "v97.0.0", "id": 1.5e3},
  "assets": [
    {"url": "https://api.github.com/repos/Bruno-Alumn/SolStream/releases/assets/10",
     "name": "SolStreamSetup-1.2.3.exe", "size": 612345,
     "browser_download_url": "https:\/\/github.com\/Bruno-Alumn\/SolStream\/releases\/download\/v1.2.3\/SolStreamSetup-1.2.3.exe",
     "uploader": {"tag_name": "nope", "size": 1}},
    {"url": "https://api.github.com/repos/Bruno-Alumn/SolStream/releases/assets/11",
     "name": "SHA256SUMS", "size": 183,
     "browser_download_url": "https://github.com/Bruno-Alumn/SolStream/releases/download/v1.2.3/SHA256SUMS"}
  ],
  "nested": [[[[]]]], "nul": null, "neg": -0.5E-3
})";
    CHECK(ParseRelease(good, info, error));
    CHECK(info.tag == "v1.2.3" && !info.draft && !info.prerelease);
    CHECK(info.assets.size() == 2);
    if (info.assets.size() == 2) {
        CHECK(info.assets[0].name == "SolStreamSetup-1.2.3.exe");
        CHECK(info.assets[0].size == 612345);
        CHECK(info.assets[0].download_url
              == "https://github.com/Bruno-Alumn/SolStream/releases/download/v1.2.3/"
                 "SolStreamSetup-1.2.3.exe");
        CHECK(info.assets[1].size == 183);
    }
    // A key inside a string is only text. These literals stay outside CHECK:
    // MSVC cannot stringize a raw string that holds backslashes (C2017).
    const std::string quoted_key = R"({"body":"\"tag_name\":\"v9.9.9\"","tag_name":"v1.0.0"})";
    const std::string only_quoted_key = R"({"body":"\"tag_name\":\"v9.9.9\""})";
    CHECK(ParseRelease(quoted_key, info, error) && info.tag == "v1.0.0");
    CHECK(!ParseRelease(only_quoted_key, info, error));
    // A field named twice is not chosen between.
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","tag_name":"v9.0.0"})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","draft":false,"draft":true})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":1})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","draft":"false"})", info, error));
    CHECK(ParseRelease(R"({"tag_name":"v1.0.0","draft":true})", info, error) && info.draft);
    CHECK(ParseRelease(R"({"tag_name":"v1.0.0","prerelease":true})", info, error)
          && info.prerelease);
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":{}})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":[{"name":"a","size":-1}]})", info,
                        error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":[{"name":"a","size":1.0}]})", info,
                        error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":[{"name":"a","size":"1"}]})", info,
                        error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":[{"name":"a"}]})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","assets":[{"size":1}]})", info, error));
    // Not JSON.
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0")", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0"} x)", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0",})", info, error));
    CHECK(!ParseRelease(R"({'tag_name':"v1.0.0"})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","x":01})", info, error));
    CHECK(!ParseRelease(R"({"tag_name":"v1.0.0","x":tru})", info, error));
    const std::string bad_escape = R"({"tag_name":"v1.0.0","x":"\q"})";
    CHECK(!ParseRelease(bad_escape, info, error));
    CHECK(!ParseRelease(std::string("{\"tag_name\":\"v1\n.0.0\"}"), info, error));
    CHECK(!ParseRelease(R"(["tag_name","v1.0.0"])", info, error));
    CHECK(!ParseRelease("", info, error));
    // Deep enough for anything real; a hostile depth is refused, not recursed.
    std::string deep = "{\"tag_name\":\"v1.0.0\",\"x\":";
    deep += std::string(64, '[') + std::string(64, ']') + "}";
    CHECK(ParseRelease(deep, info, error));
    std::string deeper = "{\"tag_name\":\"v1.0.0\",\"x\":";
    deeper += std::string(100000, '[') + std::string(100000, ']') + "}";
    CHECK(!ParseRelease(deeper, info, error));
    Json root;
    const std::string lone_surrogate = R"({"s":"é😀\ud800x"})";
    CHECK(JsonReader(lone_surrogate).Document(root));
    CHECK(root.values.size() == 1
          && root.values[0].text == "\xC3\xA9\xF0\x9F\x98\x80\xEF\xBF\xBDx");
}

void TestResolve() {
    Target target;
    std::string error;
    CHECK(Resolve(L"https://api.github.com/repos/a/b/releases/latest", target, error)
          && target.host == L"api.github.com" && target.path == L"/repos/a/b/releases/latest");
    CHECK(Resolve(L"https://GitHub.com/x?y=1&z", target, error) && target.path == L"/x?y=1&z");
    CHECK(Resolve(L"https://release-assets.githubusercontent.com/a?sig=1", target, error));
    CHECK(Resolve(L"https://objects.githubusercontent.com/", target, error));
    CHECK(Resolve(L"https://github.com:443/x", target, error));
    CHECK(!Resolve(L"http://github.com/x", target, error));
    CHECK(!Resolve(L"https://github.com:8443/x", target, error));
    CHECK(!Resolve(L"https://evil.example/x", target, error));
    CHECK(!Resolve(L"https://github.com.evil.example/x", target, error));
    CHECK(!Resolve(L"https://evilgithub.com/x", target, error));
    CHECK(!Resolve(L"https://user:pw@github.com/x", target, error));
    CHECK(!Resolve(L"https://raw.githubusercontent.com/x", target, error));
    CHECK(!Resolve(L"ftp://github.com/x", target, error));
    CHECK(!Resolve(L"github.com/x", target, error));
}

void TestCommandLine(const std::wstring& dir, const std::wstring& scratch) {
    std::wstring sums = dir + L"\\SHA256SUMS";
    std::wstring signature = dir + L"\\SHA256SUMS.sig";
    std::wstring key = ToWide(Trim(ReadVector(dir, L"test-key.pub.b64")));
    std::wstring key_file = dir + L"\\test-key.pub.b64";
    {
        wchar_t* argv[] = {sums.data(), signature.data(), key.data()};
        CHECK(VerifySignatureCommand(3, argv) == 0);
    }
    {
        wchar_t* argv[] = {sums.data(), signature.data(), key_file.data()};
        CHECK(VerifySignatureCommand(3, argv) == 0);
    }
    {
        // The compiled-in production key.
        wchar_t* argv[] = {sums.data(), signature.data()};
        CHECK(VerifySignatureCommand(2, argv) == 1);
    }
    {
        // What CI does: one byte of a copy changed.
        std::string bytes = ReadVector(dir, L"SHA256SUMS");
        bytes[0] = (char) (bytes[0] ^ 1);
        std::wstring tampered = scratch + L"\\SHA256SUMS";
        CHECK(WriteAll(tampered, bytes));
        wchar_t* argv[] = {tampered.data(), signature.data(), key.data()};
        CHECK(VerifySignatureCommand(3, argv) == 1);
    }
    {
        std::wstring missing = scratch + L"\\no-such-file";
        wchar_t* argv[] = {missing.data(), signature.data(), key.data()};
        CHECK(VerifySignatureCommand(3, argv) == 1);
    }
    {
        wchar_t* argv[] = {sums.data()};
        CHECK(VerifySignatureCommand(1, argv) == 2);
    }
}

/// Never sideways or down, whatever the pretend version says: the guard is
/// against the version this copy was built as, and it stops before anything is
/// downloaded or run.
void TestNoDowngrade() {
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", L"0.0.1");
    for (const char* version : {SOLSTREAM_VERSION_STRING, "0.0.2", "0.9.9"}) {
        Release release;
        release.version = version;
        InstallOptions options;
        std::string error;
        bool stepped = false;
        const bool ran = InstallUpdate(release, nullptr, options,
                                       [&](const std::wstring&) { stepped = true; },
                                       [] { return true; }, nullptr, error);
        CHECK(!ran);
        CHECK(!stepped);
        CHECK(error == "This copy of SolStream is already up to date.");
    }
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", nullptr);
}

/// Every elevated command runs its System32 program, whatever paths its
/// arguments carry: a ':' in an argument used to skip the rewrite, so the
/// setup's tar and netsh were searched for beside the setup in Downloads.
void TestQualifyCommand() {
    wchar_t dir[MAX_PATH] = {0};
    GetSystemDirectoryW(dir, MAX_PATH);
    const std::wstring sys = L"\"" + std::wstring(dir) + L"\\";
    const std::wstring tar = L"tar.exe -xf \"C:\\ProgramData\\x\\d.zip\" -C \"C:\\ProgramData\\x\"";
    CHECK(QualifySystemCommand(tar)
          == sys + L"tar.exe\" -xf \"C:\\ProgramData\\x\\d.zip\" -C \"C:\\ProgramData\\x\"");
    const std::wstring netsh = L"netsh.exe advfirewall firewall add rule program=\"C:\\Program Files\\S.exe\"";
    CHECK(QualifySystemCommand(netsh).rfind(sys + L"netsh.exe\" advfirewall", 0) == 0);
    CHECK(QualifySystemCommand(L"schtasks.exe /run") == sys + L"schtasks.exe\" /run");
    CHECK(QualifySystemCommand(L"\"pnputil.exe\" /enum-drivers") == sys + L"pnputil.exe\" /enum-drivers");
    CHECK(QualifySystemCommand(L"whoami") == sys + L"whoami.exe\"");
    // Windows PowerShell is under System32, not in it; named as plain
    // System32\powershell.exe it never started, and the installer's stop and
    // firewall sweep silently did nothing.
    CHECK(QualifySystemCommand(L"powershell.exe -NoProfile -Command \"Stop-Process C:\\x\"")
          == sys + L"WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -Command \"Stop-Process C:\\x\"");
    CHECK(QualifySystemCommand(L"PowerShell.EXE -c x").rfind(sys + L"WindowsPowerShell\\v1.0\\PowerShell.EXE\"", 0) == 0);
    // Given by path, it is left alone.
    const std::wstring quoted = L"\"C:\\Program Files\\SolStream\\SolStream.exe\" --x";
    CHECK(QualifySystemCommand(quoted) == quoted);
    CHECK(QualifySystemCommand(L"C:\\Tools\\a.exe b") == L"C:\\Tools\\a.exe b");
    CHECK(QualifySystemCommand(L"sub\\a.exe b") == L"sub\\a.exe b");
    CHECK(CommandProgram(quoted) == L"C:\\Program Files\\SolStream\\SolStream.exe");
    CHECK(CommandProgram(tar) == L"tar.exe");
}

/// Everything the host writes into a JSON line reaches the Mac as UTF-8, or it
/// costs the connection: the Mac refuses a whole line over one bad byte.
void TestJsonEscape() {
    const std::string fffd = "\xEF\xBF\xBD";
    // Text from the wide APIs passes through untouched, whatever its script.
    const std::string french = ToUtf8(L"Sécurité Windows — Paramètres");
    CHECK(JsonEscape(french) == french);
    const std::string japanese = ToUtf8(L"Windows セキュリティ");
    CHECK(JsonEscape(japanese) == japanese);
    const std::string emoji = ToUtf8(L"JÜRGEN-PC \U0001F600");
    CHECK(JsonEscape(emoji) == emoji);
    // What the escaping was always for.
    CHECK(JsonEscape("say \"hi\"\\\n\r\t") == "say \\\"hi\\\"\\\\\\n\\r\\t");
    CHECK(JsonEscape(std::string("a\x01" "b", 3)) == "a\\u0001b");
    CHECK(JsonEscape("") == "");
    // The same title read with the ANSI call on a Western PC: é is a lone 0xE9
    // in code page 1252, and an em dash is 0x97.
    CHECK(JsonEscape("S" "\xE9" "curit" "\xE9" " " "\x97" " x")
          == "S" + fffd + "curit" + fffd + " " + fffd + " x");
    // Code page 932: "セ" is 0x83 0x5A, which is no UTF-8 at all; the
    // trailing byte is plain ASCII and survives.
    CHECK(JsonEscape("\x83" "Z") == fffd + "Z");
    // One replacement per broken sequence, not per byte: an unfinished
    // three-byte sequence before ASCII, and one cut off at the end.
    CHECK(JsonEscape("\xE2\x82" "A") == fffd + "A");
    CHECK(JsonEscape("A" "\xE2\x82") == "A" + fffd);
    CHECK(JsonEscape("\xE2(" "\xA1") == fffd + "(" + fffd);
    // Forms a strict parser refuses: a stray continuation byte, an overlong
    // '/', an encoded surrogate, and a code point past U+10FFFF.
    CHECK(JsonEscape("\x80") == fffd);
    CHECK(JsonEscape("\xC0\xAF") == fffd + fffd);
    CHECK(JsonEscape("\xED\xA0\x80") == fffd + fffd + fffd);
    CHECK(JsonEscape("\xF4\x90\x80\x80") == fffd + fffd + fffd + fffd);
    // The edges of what is allowed stay allowed.
    CHECK(JsonEscape("\xF4\x8F\xBF\xBF") == "\xF4\x8F\xBF\xBF");
    CHECK(JsonEscape("\xEF\xBF\xBD") == fffd);
}

/// The \u escape helpers the command parser decodes with.
void TestJsonUnicode() {
    unsigned code = 0;
    CHECK(solstream::ParseHex4("\\u00e9", 2, code) && code == 0xE9);
    CHECK(solstream::ParseHex4("D83D", 0, code) && code == 0xD83D);
    CHECK(!solstream::ParseHex4("00e", 0, code));
    CHECK(!solstream::ParseHex4("00g0", 0, code));
    CHECK(!solstream::ParseHex4("0000", 1, code));
    std::string out;
    solstream::AppendUtf8(out, 0x41);
    solstream::AppendUtf8(out, 0xE9);
    solstream::AppendUtf8(out, 0x2014);
    solstream::AppendUtf8(out, 0x1F600);
    CHECK(out == ToUtf8(L"A\u00e9\u2014\U0001F600"));
}

/// A string read out of a request by its key (wire_fields.h). What a peer sends
/// before it has proved the token goes through here, so the cases are the ones
/// no Mac sends as much as the ones it does.
void TestWireStrings() {
    // `key` reads as `want` in `json`, "<none>" being no string there -- with
    // the output left alone, which callers with a default in it count on.
    const auto text = [](const std::string& json, const char* key, const std::string& want) {
        std::string out = "<none>";
        const bool found = FieldString(json, key, out);
        const bool as_wanted = out == want && found == (want != "<none>");
        CHECK(as_wanted);
        if (!as_wanted) {
            std::printf("  \"%s\" in %.200s\n", key, json.c_str());
        }
    };
    const std::string fffd = "\xEF\xBF\xBD";

    text(R"({"cmd":"ping"})", "cmd", "ping");
    text(R"({"cmd":""})", "cmd", "");
    text(R"({"cmd":"ping"})", "op", "<none>");
    text("", "cmd", "<none>");
    text(R"({"cmd")", "cmd", "<none>");
    text(R"({"cmd":)", "cmd", "<none>");

    // A key's name is not a key where it is a value, or inside one: clipboard
    // text that reads like a request stays text.
    text(R"({"text":"cmd","cmd":"clipboard"})", "cmd", "clipboard");
    text(R"({"text":"cmd"})", "cmd", "<none>");
    text(R"({"text":"{\"cmd\":\"quit\"}","cmd":"clipboard"})", "cmd", "clipboard");
    text(R"({"text":"{\"cmd\":\"quit\"}","cmd":"clipboard"})", "text",
         R"({"cmd":"quit"})");
    // Nor where it is only part of one.
    text(R"({"cmd2":"quit"})", "cmd", "<none>");
    text(R"({"cmd2":"quit","cmd":"ping"})", "cmd", "ping");
    text(R"({"xcmd":"quit"})", "cmd", "<none>");
    text(R"({"cmd":"ping"})", "cmd2", "<none>");

    // A value that is no string is none, not the next string along.
    text(R"({"text":null,"seq":3})", "text", "<none>");
    text(R"({"text":5,"name":"x"})", "text", "<none>");
    text(R"({"text":["x"]})", "text", "<none>");

    // Spaces and tabs round the colon.
    text("{\"cmd\" \t: \t\"ping\"}", "cmd", "ping");

    // No closing quote is no value, wherever the line stopped.
    text(R"({"cmd":"pin)", "cmd", "<none>");
    text(R"({"cmd":")", "cmd", "<none>");
    text(R"({"cmd":"ping\)", "cmd", "<none>");
    text(R"({"cmd":"ping\"})", "cmd", "<none>");

    // Escapes: a device name comes back as Windows spells it.
    text(R"({"display":"\\\\.\\DISPLAY7"})", "display", R"(\\.\DISPLAY7)");
    text(R"({"t":"\"\\\/\b\f\n\r\t"})", "t", "\"\\/\b\f\n\r\t");
    text(R"({"t":"a\"b","u":"c"})", "t", "a\"b");
    text(R"({"t":"\x41"})", "t", "<none>");

    // \u, in either case, and cut off at the end of the line.
    text(R"({"t":"caf\u00e9 \u2014 \u00C9"})", "t",
         ToUtf8(L"caf\u00e9 \u2014 \u00c9"));
    text(R"({"t":"\u00zz"})", "t", "<none>");
    for (const char* cut : {R"({"t":"\u)", R"({"t":"\u0)", R"({"t":"\u00e)", R"({"t":"\u00e9)"}) {
        text(cut, "t", "<none>");
    }
    // A NUL is a byte like another, and does not end the string.
    text(R"({"t":"a\u0000b"})", "t", std::string("a\0b", 3));

    // A surrogate pair is one character; half of one is U+FFFD, and what
    // follows it is still read.
    text(R"({"t":"\ud83d\ude00!"})", "t", ToUtf8(L"\U0001F600!"));
    text(R"({"t":"\ud83d"})", "t", fffd);
    text(R"({"t":"\ude00"})", "t", fffd);
    text(R"({"t":"\ud83dx"})", "t", fffd + "x");
    text(R"({"t":"\ud83d\n"})", "t", fffd + "\n");
    text(R"({"t":"\ud83d\u0041"})", "t", fffd + "A");
    text(R"({"t":"\ud83d\ud83d\ude00"})", "t", fffd + ToUtf8(L"\U0001F600"));
    text(R"({"t":"\ude00\ud83d"})", "t", fffd + fffd);
    text(R"({"t":"\ud83d\ude0)", "t", "<none>");
    text(R"({"t":"\ud83d\ude00)", "t", "<none>");

    // The first of two is the one read.
    text(R"({"cmd":"ping","cmd":"quit"})", "cmd", "ping");

    // A transfer's chunk: some 700 KB with nothing to unescape, whole, and
    // the fields either side of it still found.
    const std::string run(700 * 1024, 'A');
    const std::string chunk = R"({"cmd":"upload","data":")" + run + R"(","total":716800})";
    text(chunk, "data", run);
    text(chunk, "cmd", "upload");
    long long total = 0;
    CHECK(FieldNumber(chunk, "total", total) && total == 716800);
    text(R"({"data":")" + run, "data", "<none>");
    text(R"({"data":")" + run + R"(\n)" + run + "\"}", "data", run + "\n" + run);
}

/// A number read out of a request by its key.
void TestWireNumbers() {
    // `key` reads as `want` in `json`, kNone being no number there, with the
    // output left alone.
    constexpr long long kNone = -99;
    const auto number = [](const std::string& json, const char* key, long long want) {
        long long out = kNone;
        const bool found = FieldNumber(json, key, out);
        const bool as_wanted = out == want && found == (want != kNone);
        CHECK(as_wanted);
        if (!as_wanted) {
            std::printf("  \"%s\" in %.200s\n", key, json.c_str());
        }
    };

    number(R"({"id":42})", "id", 42);
    number(R"({"id":42,"x":7})", "x", 7);
    number(R"({"id":0})", "id", 0);
    number(R"({"id":42})", "x", kNone);
    number(R"({"id":)", "id", kNone);
    number(R"({"id")", "id", kNone);
    number("{\"id\" \t: \t42 }", "id", 42);

    // Signs, and a sign with nothing after it.
    number(R"({"x":-1920})", "x", -1920);
    number(R"({"x":+5})", "x", 5);
    number(R"({"x":-})", "x", kNone);
    number(R"({"x":--5})", "x", kNone);

    // Quoted, it is a string, and not this. Nor is anything else.
    number(R"({"id":"42"})", "id", kNone);
    number(R"({"id":null,"x":3})", "id", kNone);
    number(R"({"id":true})", "id", kNone);

    // The largest that fits, and one past either end: refused, not clamped,
    // and no exception out of it.
    number(R"({"id":9223372036854775807})", "id", 9223372036854775807LL);
    number(R"({"id":9223372036854775808})", "id", kNone);
    number(R"({"id":-9223372036854775809})", "id", kNone);
    number(R"({"id":)" + std::string(400, '9') + "}", "id", kNone);

    // Whole numbers only: a fraction or an exponent is where the reading
    // stops. The Mac sends neither.
    number(R"({"x":1.5})", "x", 1);
    number(R"({"x":5e3})", "x", 5);

    // Keys as for a string: not a value, not part of another, the first of two.
    number(R"({"text":"id","id":42})", "id", 42);
    number(R"({"text":"{\"id\":1}","id":42})", "id", 42);
    number(R"({"id2":1})", "id", kNone);
    number(R"({"id":1,"id":2})", "id", 1);
}

/// The host's small files: written whole, and read back no further than asked.
void TestSmallFiles(const std::wstring& scratch) {
    const std::wstring path = scratch + L"\\small.txt";
    CHECK(solstream::WriteWholeFile(path, "0123456789"));
    std::string text;
    CHECK(solstream::ReadSmallFile(path, 64, text) && text == "0123456789");
    // A longer file is cut, as the token and the media counter always were.
    CHECK(solstream::ReadSmallFile(path, 4, text) && text == "0123");
    // Written again, it is replaced rather than added to.
    CHECK(solstream::WriteWholeFile(path, "ab"));
    CHECK(solstream::ReadSmallFile(path, 64, text) && text == "ab");
    CHECK(solstream::WriteWholeFile(path, ""));
    CHECK(solstream::ReadSmallFile(path, 64, text) && text.empty());
    CHECK(!solstream::ReadSmallFile(scratch + L"\\no-such-file", 64, text));
    DeleteFileW(path.c_str());
}

/// The display driver is the one install option named for what it turns ON:
/// absent must mean "download nothing", for anybody typing --install by hand.
void TestInstallOptions() {
    auto round_trip = [](const InstallOptions& options) {
        const std::wstring line = L"SolStream.exe --install" + OptionArguments(options);
        int argc = 0;
        wchar_t** argv = CommandLineToArgvW(line.c_str(), &argc);
        InstallOptions parsed = OptionsFromArguments(argc, argv);
        LocalFree(argv);
        return parsed;
    };
    InstallOptions plain;
    CHECK(!plain.display_driver);
    CHECK(OptionArguments(plain).find(L"--with-display-driver") == std::wstring::npos);
    CHECK(!round_trip(plain).display_driver);

    InstallOptions chosen;
    chosen.display_driver = true;
    chosen.start_at_logon = false;
    const InstallOptions parsed = round_trip(chosen);
    CHECK(parsed.display_driver);
    CHECK(!parsed.start_at_logon);
    CHECK(parsed.desktop_shortcut);
    // The setup screen's ticks and an update's are the whole of it.
    CHECK(parsed.chosen && round_trip(plain).chosen);

    // An upgrade with nothing said leaves what is there as it is, and turns
    // off only what it is told to.
    wchar_t name[] = L"SolStream.exe", install[] = L"--install", no_menu[] = L"--no-start-menu";
    wchar_t* bare[] = {name, install};
    wchar_t* some[] = {name, install, no_menu};
    InstallOptions there;
    there.start_at_logon = false;
    InstallOptions kept = KeepingInstalled(OptionsFromArguments(2, bare), there);
    CHECK(!kept.chosen && !kept.start_at_logon && kept.desktop_shortcut
          && kept.start_menu_shortcut && !kept.display_driver);
    kept = KeepingInstalled(OptionsFromArguments(3, some), there);
    CHECK(!kept.start_at_logon && !kept.start_menu_shortcut && kept.desktop_shortcut);
}

/// The elevated halves of setup log to the install log and never through the
/// user's %LOCALAPPDATA%; the host, and anything unelevated, keeps its own log.
void TestHostLogSink() {
    CHECK(HostLogSink(true, true) == LogSink::Install);
    CHECK(HostLogSink(true, false) == LogSink::PerUser);
    CHECK(HostLogSink(false, true) == LogSink::PerUser);
    CHECK(HostLogSink(false, false) == LogSink::PerUser);
    // This program is neither, and was never told otherwise.
    CHECK(!HostLogGoesToInstallLog());
}

/// What a failed download of the display driver says: only a PC with no
/// answer at all is sent to its network, and a download that fails the same
/// way every time says where to get the driver by hand.
void TestDriverDownloadFailure() {
    using solstream::update::PinnedFailure;
    const std::string offline = DriverDownloadFailure(PinnedFailure::Unreachable);
    CHECK(offline.find("online") != std::string::npos);
    CHECK(offline.find(ManualInstallAdvice()) == std::string::npos);
    for (PinnedFailure why : {PinnedFailure::Refused, PinnedFailure::WrongBytes}) {
        const std::string said = DriverDownloadFailure(why);
        CHECK(said.find("online") == std::string::npos);
        CHECK(said.find(ManualInstallAdvice()) != std::string::npos);
    }
    CHECK(DriverDownloadFailure(PinnedFailure::Refused)
          != DriverDownloadFailure(PinnedFailure::WrongBytes));
}

/// "Then choose Set up again." only after a failure that leaves it to say.
void TestDisplayEnd() {
    CHECK(DisplayEndOf("") == DisplayEnd::None);
    CHECK(DisplayEndOf(DisplayDriverResult(true, false, false, "", "")) == DisplayEnd::Ready);
    CHECK(DisplayEndOf(DisplayDriverResult(true, true, false, "Attached.", ""))
          == DisplayEnd::Ready);
    const std::string restart = DisplayDriverResult(true, false, true, "Restart.", "");
    CHECK(DisplayEndOf(restart) == DisplayEnd::Restart);
    const std::string failed = DisplayDriverResult(false, false, false, "", "No.");
    CHECK(DisplayEndOf(failed) == DisplayEnd::Failed);
    // HDR still on: still "ready" to whatever asks only that, and its note kept.
    const std::string hdr = HdrLeftOn(DisplayDriverResult(true, false, false, "Attached.", ""));
    CHECK(DisplayEndOf(hdr) == DisplayEnd::HdrOn && hdr == "ready-hdr Attached.");
    CHECK(hdr.rfind("ready", 0) == 0);
    // Nothing else is turned into it.
    CHECK(HdrLeftOn(restart) == restart && HdrLeftOn(failed) == failed);
    CHECK(HdrLeftOn("").empty());
}

/// A window that can be resized but no longer goes as small as it is held.
void TestRefusesHeldSize() {
    using namespace solstream;
    const RECT held{100, 50, 900, 650}, grown{100, 50, 1200, 650};
    OwnSizeWatch watch{false, {}, 192};
    CHECK(!RefusesHeldSize(watch, held, held, 192));
    // Asked at the third look at one size, and then seldom.
    int asked = 0;
    for (int i = 1; i <= 100; ++i) {
        // As the watcher looks: first whether it is in place.
        CHECK(!InPlace(watch, grown, held));
        const bool asks = RefusesHeldSize(watch, grown, held, 192);
        CHECK(!asks || i % kRefusalsBetweenAsking == kRefusalsBeforeAsking);
        asked += asks;
    }
    CHECK(asked == 3);
    // Put back in between, or another size every time: not asked. The watcher
    // counts from nothing again when it finds the window where it belongs.
    for (int i = 0; i < 20; ++i) {
        CHECK(InPlace(watch, held, held));
        CHECK(!InPlace(watch, grown, held));
        CHECK(!RefusesHeldSize(watch, grown, held, 192));
        CHECK(!RefusesHeldSize(watch, grown, held, 192));
    }
    CHECK(RefusesHeldSize(watch, grown, held, 192));  // and then one that stays
    for (int i = 0; i < 20; ++i) {
        CHECK(!RefusesHeldSize(watch, RECT{0, 0, 900 + i, 600}, held, 192));
    }
    // Smaller, at another scaling, or a fixed window, which has its own rule.
    OwnSizeWatch fixed{true, {}, 192};
    for (int i = 0; i < 10; ++i) {
        CHECK(!RefusesHeldSize(watch, RECT{0, 0, 700, 500}, held, 192));
        CHECK(!RefusesHeldSize(watch, grown, held, 96));
        CHECK(!RefusesHeldSize(fixed, grown, held, 192));
    }
    // Only where its smallest size is the reason, on the side that grew.
    CHECK(NeedsMoreThanHeld(grown, held, POINT{1100, 300}));
    CHECK(NeedsMoreThanHeld(grown, held, POINT{1000, 1}));
    CHECK(!NeedsMoreThanHeld(grown, held, POINT{800, 600}));
    CHECK(!NeedsMoreThanHeld(grown, held, POINT{1, 900}));
}

/// A window let go of in full screen loses the frame bits again coming out.
void TestFrameLostAgain() {
    using namespace solstream;
    const LONG_PTR framed = WS_CAPTION | WS_VISIBLE, bare = WS_POPUP | WS_VISIBLE;
    const RECT monitor{0, 0, 1920, 1080}, held{0, 0, 800, 600};
    FullScreenWatch watch;
    CHECK(!FrameLostAgain(watch, bare));  // never had a caption
    NextFullScreen(watch, framed, held, monitor, held);
    CHECK(!FrameLostAgain(watch, framed));
    CHECK(FrameLostAgain(watch, bare));  // gone since the last look
    CHECK(NextFullScreen(watch, bare, monitor, monitor, held) == FullScreenChange::Entered);
    CHECK(FrameLostAgain(watch, bare));
    CHECK(!FrameLostAgain(watch, framed));
}

void TestInsideWatch() {
    using namespace solstream;
    const RECT parent{0, 0, 800, 600}, dialog{100, 100, 500, 400}, big{100, 100, 500, 700};
    InsideWatch watch;
    for (int i = 0; i < 10; ++i) { CHECK(!watch.Left(dialog, parent)); }
    // Grown past the edge, and left there.
    CHECK(!watch.Left(big, parent));
    CHECK(!watch.Left(big, parent) && !watch.Left(big, parent));
    CHECK(watch.Left(big, parent));
    // The parent made smaller, a step at every look: not until it stops.
    watch = {};
    for (int width = 600; width > 400; width -= 10) {
        CHECK(!watch.Left(dialog, RECT{0, 0, width, 600}));
    }
    const RECT narrow{0, 0, 410, 600};
    CHECK(!watch.Left(dialog, narrow) && !watch.Left(dialog, narrow));
    CHECK(watch.Left(dialog, narrow));
    // Back inside, it starts over.
    CHECK(!watch.Left(dialog, parent) && !watch.Left(dialog, narrow));
}

void TestMeasuredFurniture() {
    const auto is = [](SIZE size, LONG cx, LONG cy) { return size.cx == cx && size.cy == cy; };
    // Windows' own title bar and borders, and an app that draws its own.
    CHECK(is(MeasuredFurniture({100, 100, 916, 739}, {0, 0, 800, 600}), 16, 39));
    CHECK(is(MeasuredFurniture({100, 100, 916, 708}, {0, 0, 800, 600}), 16, 8));
    CHECK(is(MeasuredFurniture({0, 0, 800, 600}, {0, 0, 800, 600}), 0, 0));
    // Not of one window: no client area, or resized in between.
    CHECK(is(MeasuredFurniture({0, 0, 160, 28}, {0, 0, 0, 0}), -1, -1));
    CHECK(is(MeasuredFurniture({0, 0, 700, 600}, {0, 0, 800, 500}), -1, -1));
}

void TestPlaceFitted() {
    const FitArea work{0, 0, 1920, 1040};
    const auto at = [&](int left, int top, int had, int width, int height) {
        return PlaceFitted(left, top, had, width, height, &work);
    };
    // A line more leaves it where it was put, off the side included.
    FitPlace place = at(-100, 200, 500, 500, 600);
    CHECK(place.left == -100 && place.top == 200);
    // A new width goes to both sides.
    place = at(400, 200, 500, 600, 600);
    CHECK(place.left == 350 && place.top == 200);
    place = PlaceFitted(400, 900, 500, 600, 600, nullptr);
    CHECK(place.left == 350 && place.top == 900);
    // Moved up from the bottom edge: whole on the screen, sides too, or most
    // of it could be on the screen beside this one, at another scale.
    place = at(1600, 700, 500, 500, 600);
    CHECK(place.left == 1420 && place.top == 440);
    // Too tall or too wide for the screen: from its top left corner.
    place = at(300, 700, 500, 2000, 1200);
    CHECK(place.left == 0 && place.top == 0);
    // Whatever moves it, it is then where asking again leaves it.
    for (int left = -600; left <= 2200; left += 70) {
        for (int top = -300; top <= 1200; top += 70) {
            for (const int had : {500, 625, 750}) {
                const FitPlace once = at(left, top, had, 625, 700);
                const FitPlace twice = at(once.left, once.top, 625, 625, 700);
                CHECK(twice.left == once.left && twice.top == once.top);
            }
        }
    }
}

/// Windows ends a sound with a packet marked silent, or by sending nothing.
void TestSoundEnd() {
    using solstream::media::SoundEnd;
    SoundEnd sound;
    // Nothing has played: nothing ends.
    CHECK(!sound.Silent());
    CHECK(!sound.NothingCame(0) && !sound.NothingCame(1000));
    sound.Heard();
    CHECK(sound.Silent() && !sound.Silent());
    CHECK(!sound.NothingCame(2000) && !sound.NothingCame(3000));
    // Nothing comes: over after 40 ms of it, and once.
    sound.Heard();
    CHECK(!sound.NothingCame(5000) && !sound.NothingCame(5039));
    CHECK(sound.NothingCame(5040) && !sound.NothingCame(5050) && !sound.Silent());
    // A gap between two packets is no end, however many there are.
    for (uint64_t now = 6000; now < 7000; now += 40) {
        sound.Heard();
        CHECK(!sound.NothingCame(now) && !sound.NothingCame(now + 30));
    }
}

void TestFittedDpi() {
    // Room enough: the screen's own scale.
    CHECK(FittedDpi(96, 560.0f, 1000) == 96);
    CHECK(FittedDpi(144, 672.0f, 1008) == 144);
    CHECK(FittedDpi(144, 560.0f, 0) == 144);
    // Too tall, on every usual scale of a 1080p and a 768-line screen: it
    // fits, to the pixel, and is not made smaller than it has to be.
    for (const int dpi : {96, 120, 144, 168, 192}) {
        for (const int room : {690, 980}) {
            for (float wanted = 480.0f; wanted <= 800.0f; wanted += 1.0f) {
                const int fitted = FittedDpi(dpi, wanted, room);
                CHECK(fitted <= dpi && fitted >= 72);
                CHECK(std::lround(wanted * (float) fitted / 96.0f) <= room);
                CHECK(fitted == dpi || wanted * (float) (fitted + 1) / 96.0f > (float) room);
                // Asked again of the window it made, it is no smaller.
                const float have = (float) std::lround(wanted * (float) fitted / 96.0f)
                                 * 96.0f / (float) fitted;
                CHECK(!ShouldRefit(fitted, FittedDpi(dpi, have, room)));
            }
        }
    }
    CHECK(FittedDpi(96, 5000.0f, 700) == 72);

    CHECK(!ShouldRefit(144, 144));
    CHECK(ShouldRefit(144, 143));
    CHECK(!ShouldRefit(140, 144));
    CHECK(ShouldRefit(130, 144));
}

void TestSetUpFailureText() {
    // The prompt was closed: its own words already say to try again.
    const std::string closed = "Nothing changed, because Windows' permission prompt was "
                               "closed. Try again, and choose Yes when Windows asks.";
    CHECK(SetUpFailureText(closed, false) == closed);
    // The text says when to choose Set up.
    const std::string restart = "Windows hasn't started the virtual display yet. Restart "
                                "this PC, then choose Set up in SolStream if it still "
                                "streams your main display.";
    CHECK(SetUpFailureText(restart, true) == restart);
    CHECK(SetUpFailureText("Couldn't unpack the virtual display driver. Restart this PC.", true)
          == "Couldn't unpack the virtual display driver. Restart this PC. Then choose Set "
             "up again.");
    CHECK(SetUpFailureText("", true).empty());
}

/// One box for a selection of files that all fail for the same reason.
void TestSendRefusalSaidOnce() {
    using solstream::FirstToSay;
    using solstream::SendRefusalIsShared;
    // No host, a host not answering, no Mac, and no room: the same for all.
    CHECK(SendRefusalIsShared(-1));
    CHECK(SendRefusalIsShared(-2));
    CHECK(SendRefusalIsShared(0));
    CHECK(SendRefusalIsShared(2));
    // This file in particular.
    CHECK(!SendRefusalIsShared(3));
    const std::wstring what = L"Test." + std::to_wstring(GetCurrentProcessId());
    CHECK(FirstToSay(what + L".a"));
    CHECK(!FirstToSay(what + L".a"));
    CHECK(FirstToSay(what + L".b"));
}

/// The task that starts the installed host. Task Scheduler cannot be asked
/// here, so these read the definition it would be handed.
void TestLogonTask() {
    const std::wstring at_logon = LogonTaskXml(L"PC\\me", L"C:\\Program Files\\SolStream", true);
    const std::wstring on_demand = LogonTaskXml(L"PC\\me", L"C:\\Program Files\\SolStream", false);
    // Normal priority, inside <Settings>. Left out, Task Scheduler's default
    // of 7 ran the host below normal, and every application the Mac opened
    // inherited it.
    for (const std::wstring& xml : {at_logon, on_demand}) {
        const size_t settings = xml.find(L"<Settings>");
        const size_t priority = xml.find(L"<Priority>4</Priority>");
        CHECK(settings != std::wstring::npos);
        CHECK(priority != std::wstring::npos);
        CHECK(priority > settings && priority < xml.find(L"</Settings>"));
        CHECK(xml.find(L"<Command>C:\\Program Files\\SolStream\\SolStream.exe</Command>")
              != std::wstring::npos);
        CHECK(xml.find(L"<RunLevel>LeastPrivilege</RunLevel>") != std::wstring::npos);
        CHECK(xml.find(L"<LogonType>InteractiveToken</LogonType>") != std::wstring::npos);
    }
    // At this account's logon only: a trigger naming nobody fires for every
    // account on the PC, and restarted the host in the installer's session
    // whenever somebody else logged on.
    CHECK(at_logon.find(L"<LogonTrigger><Enabled>true</Enabled><UserId>PC\\me</UserId>"
                        L"</LogonTrigger>")
          != std::wstring::npos);
    CHECK(at_logon.find(L"<Principal id=\"Author\">\r\n    <UserId>PC\\me</UserId>")
          != std::wstring::npos);
    CHECK(LogonTaskXml(L"S-1-5-21-1-2-3-1001", L"C:\\x", true)
              .find(L"<UserId>S-1-5-21-1-2-3-1001</UserId></LogonTrigger>")
          != std::wstring::npos);
    CHECK(LogonTaskXml(L"PC\\R&D", L"C:\\x", true)
              .find(L"<UserId>PC\\R&amp;D</UserId></LogonTrigger>")
          != std::wstring::npos);
    CHECK(on_demand.find(L"<LogonTrigger>") == std::wstring::npos);
    CHECK(on_demand.find(L"<Triggers />") != std::wstring::npos);
    // An & is legal in a Windows user name, and unescaped it made the whole
    // definition malformed.
    CHECK(LogonTaskXml(L"PC\\R&D", L"C:\\x", false).find(L"<UserId>PC\\R&amp;D</UserId>")
          != std::wstring::npos);
}

/// Who the logon task is registered for: the account a SID names, spelled as
/// Windows names it and then as the SID. Never a guess -- the computer's name
/// pasted in front of a user name named nobody on a domain PC.
void TestLogonTaskAccounts() {
    CHECK(LogonTaskAccounts(L"").empty());
    CHECK(LogonTaskAccounts(L"PC\\me").empty());
    CHECK(LogonTaskAccounts(L"S-1-5-18 & <x>").empty());

    const std::vector<std::wstring> system = LogonTaskAccounts(L"S-1-5-18");
    CHECK(!system.empty() && system.back() == L"S-1-5-18");
    for (const std::wstring& account : system) {
        CHECK(!account.empty());
    }
    if (system.size() == 2) {
        CHECK(system.front().rfind(L"S-1-", 0) != 0);
    }

    // This process's own account, which is the candidate when no SID was
    // passed: whatever Windows calls it, the SID itself is always offered.
    HANDLE token = nullptr;
    std::wstring own;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        alignas(TOKEN_USER) unsigned char buffer[256] = {0};
        DWORD size = sizeof(buffer);
        wchar_t* text = nullptr;
        if (GetTokenInformation(token, TokenUser, buffer, size, &size)
            && ConvertSidToStringSidW(((TOKEN_USER*) buffer)->User.Sid, &text)) {
            own = text;
            LocalFree(text);
        }
        CloseHandle(token);
    }
    CHECK(!own.empty());
    const std::vector<std::wstring> mine = LogonTaskAccounts(own);
    CHECK(!mine.empty() && mine.back() == own);
}

/// Who the task goes to when more than one could: whoever asked for the
/// install, then whoever is signed in to this session, and only then the
/// account the install runs as -- which, elevated with another
/// administrator's name and password, is that administrator, whose logon was
/// never going to start SolStream for anybody. Each is asked for only when
/// those before it named nobody.
void TestLogonTaskAccountOrder() {
    std::vector<std::string> asked;
    auto sid = [&asked](const char* who, const wchar_t* value) {
        return [&asked, who, value] {
            asked.push_back(who);
            return std::wstring(value);
        };
    };
    std::vector<std::wstring> accounts;

    CHECK(ChooseLogonTaskAccounts(sid("passed", L"S-1-5-18"), sid("session", L"S-1-5-19"),
                                  sid("process", L"S-1-5-20"), accounts)
          == TaskAccountFrom::Passed);
    CHECK(!accounts.empty() && accounts.back() == L"S-1-5-18");
    CHECK(asked.size() == 1 && asked.back() == "passed");

    // Nothing passed: whoever is at this desktop, not the account this runs as.
    asked.clear();
    CHECK(ChooseLogonTaskAccounts(sid("passed", L""), sid("session", L"S-1-5-19"),
                                  sid("process", L"S-1-5-20"), accounts)
          == TaskAccountFrom::Session);
    CHECK(!accounts.empty() && accounts.back() == L"S-1-5-19");
    CHECK(asked.size() == 2 && asked.back() == "session");

    // What was passed is not a SID: as good as nothing.
    CHECK(ChooseLogonTaskAccounts(sid("passed", L"PC\\me"), sid("session", L"S-1-5-19"),
                                  sid("process", L"S-1-5-20"), accounts)
          == TaskAccountFrom::Session);

    // Nobody signed in to this session, as in session 0: this process's own.
    asked.clear();
    CHECK(ChooseLogonTaskAccounts(sid("passed", L""), sid("session", L""),
                                  sid("process", L"S-1-5-20"), accounts)
          == TaskAccountFrom::Process);
    CHECK(!accounts.empty() && accounts.back() == L"S-1-5-20");
    CHECK(asked.size() == 3 && asked.back() == "process");

    CHECK(ChooseLogonTaskAccounts(sid("passed", L""), sid("session", L""),
                                  sid("process", L""), accounts)
          == TaskAccountFrom::Nobody);
    CHECK(accounts.empty());
}

/// The rules the installer writes. Every profile: on a PC at its
/// company's office Windows uses the Domain profile, and a rule for only
/// Private and Public left the Mac unanswered there.
void TestFirewallRule() {
    const std::wstring rule = FirewallRuleCommand(
        L"SolStream - agent", L"C:\\Program Files\\SolStream\\SolStream.exe", L"TCP", L"47630");
    CHECK(rule.rfind(L"netsh.exe advfirewall firewall add rule", 0) == 0);
    CHECK(rule.find(L" profile=any ") != std::wstring::npos);
    CHECK(rule.find(L"private,public") == std::wstring::npos);
    // Still narrow: the one program, the one protocol, the named ports.
    CHECK(rule.find(L" program=\"C:\\Program Files\\SolStream\\SolStream.exe\" ")
          != std::wstring::npos);
    CHECK(rule.find(L" dir=in action=allow ") != std::wstring::npos);
    CHECK(rule.find(L" protocol=TCP localport=47630 ") != std::wstring::npos);
    // Open to anyone who can reach it, unless told otherwise.
    CHECK(rule.find(L"remoteip") == std::wstring::npos);
    // Discovery answers this PC's own networks only.
    const std::wstring discovery = FirewallRuleCommand(
        L"SolStream - discovery", L"C:\\Program Files\\SolStream\\SolStream.exe", L"UDP",
        L"47629", L"localsubnet");
    CHECK(discovery.find(L" protocol=UDP localport=47629 remoteip=localsubnet ")
          != std::wstring::npos);
    CHECK(discovery.find(L" profile=any ") != std::wstring::npos);
}

/// The uninstall's sweep of rules pointing into the install folder: one query
/// over the program filters rather than one per rule on the PC, and only
/// inside the folder, not beside it.
void TestFirewallSweep() {
    const std::wstring sweep = FirewallSweepCommand(L"C:\\Program Files\\SolStream");
    CHECK(sweep.rfind(L"powershell.exe -NoProfile ", 0) == 0);
    // The prefix ends in a backslash, so "SolStreamOld" beside it is not
    // matched.
    CHECK(sweep.find(L"$dir = 'C:\\Program Files\\SolStream\\';") != std::wstring::npos);
    // Filters first, all at once, then only the rules behind the matches.
    const size_t filters = sweep.find(L"Get-NetFirewallApplicationFilter");
    const size_t rules = sweep.find(L"Get-NetFirewallRule");
    const size_t remove = sweep.find(L"Remove-NetFirewallRule");
    CHECK(filters != std::wstring::npos && rules != std::wstring::npos
          && remove != std::wstring::npos);
    CHECK(filters < rules && rules < remove);
    CHECK(sweep.find(L"ForEach-Object") == std::wstring::npos);
    // No wildcard match: a folder name is not a pattern.
    CHECK(sweep.find(L"-like") == std::wstring::npos);
    CHECK(sweep.find(L"OrdinalIgnoreCase") != std::wstring::npos);
    // One quoted -Command, closed at the very end.
    CHECK(sweep.back() == L'"');
    CHECK(std::count(sweep.begin(), sweep.end(), L'"') == 2);
}

/// Each spelling of the task's account in turn until Task Scheduler takes one:
/// a domain account whose controller is out of reach cannot be named, and the
/// task still has to register, under the SID.
void TestRegisterUnderAccounts() {
    const std::vector<std::wstring> accounts = {L"PC\\me", L"S-1-5-21-1-2-3-1001"};
    std::vector<std::wstring> tried;
    std::string error;

    // The name refused: the SID is tried next, and taken.
    auto name_refused = [&tried](const std::wstring& account, std::string& failure) {
        tried.push_back(account);
        if (account == L"PC\\me") {
            failure = "Could not register the task (0x80070534).";
            return false;
        }
        return true;
    };
    CHECK(RegisterUnderAccounts(accounts, name_refused, error) == 1);
    CHECK(tried == accounts);

    // Both refused: what is reported is the name's failure, the form that has
    // always worked, not the SID's.
    tried.clear();
    auto both_refused = [&tried](const std::wstring& account, std::string& failure) {
        tried.push_back(account);
        failure = account == L"PC\\me" ? "the name was refused" : "the SID was refused";
        return false;
    };
    CHECK(RegisterUnderAccounts(accounts, both_refused, error) == -1);
    CHECK(tried == accounts);
    CHECK(error == "the name was refused");

    // The name taken: nothing else is tried.
    tried.clear();
    error.clear();
    auto name_taken = [&tried](const std::wstring& account, std::string&) {
        tried.push_back(account);
        return true;
    };
    CHECK(RegisterUnderAccounts(accounts, name_taken, error) == 0);
    CHECK(tried.size() == 1);
    CHECK(error.empty());
}

/// The end of an install starts the host through its task even when the task
/// would not register: on an update the one an earlier install registered
/// names the same path, and skipping it left the PC with no SolStream until
/// the next logon.
void TestHostTaskStart() {
    const std::vector<std::string> both = {"register", "run"};
    std::vector<std::string> steps;
    auto refused = [&steps](std::string& failure) {
        steps.push_back("register");
        failure = "Could not register the task (0x80070005).";
        return false;
    };
    auto started = [&steps] {
        steps.push_back("run");
        return 0ul;
    };
    const HostTaskResult unregistered = RegisterAndRunHostTask(refused, started);
    CHECK(steps == both);
    CHECK(!unregistered.registered);
    CHECK(unregistered.register_error == "Could not register the task (0x80070005).");
    CHECK(unregistered.started == 0);

    // Registered, and the run's answer carried back as it came, so a failed
    // start can be warned about.
    steps.clear();
    auto registered = [&steps](std::string&) {
        steps.push_back("register");
        return true;
    };
    auto not_started = [&steps] {
        steps.push_back("run");
        return 1ul;
    };
    const HostTaskResult result = RegisterAndRunHostTask(registered, not_started);
    CHECK(steps == both);
    CHECK(result.registered);
    CHECK(result.register_error.empty());
    CHECK(result.started == 1);
}

void TestEnvironment() {
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", L"0.9.0");
    CHECK(CurrentVersion() == "0.9.0");
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", L"v2.3.4");
    CHECK(CurrentVersion() == "2.3.4");
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", L"banana");
    CHECK(CurrentVersion() == SOLSTREAM_VERSION_STRING);
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", nullptr);
    CHECK(CurrentVersion() == SOLSTREAM_VERSION_STRING);
}

// ── The download ─────────────────────────────────────────────────────────────

/// A release whose "installer" is `bytes`, already in Updates, so
/// PrepareInstaller reuses it and never reaches for the network: its download
/// URL is not set, and that fails before anything is sent.
Release LocalRelease(const std::string& bytes) {
    unsigned char digest[32] = {0};
    Sha256((const unsigned char*) bytes.data(), bytes.size(), digest);
    Release release;
    release.version = "9.9.9";
    release.installer.name = "SolStreamSetup-9.9.9.exe";
    release.installer.size = bytes.size();
    release.sha256 = ToHex(digest, sizeof(digest));
    return release;
}

void TestDownload() {
    const std::wstring updates = UpdatesDirectory(true);
    CHECK(!updates.empty());
    const std::string bytes = "MZ not really an installer, but bytes with a known hash";
    const Release release = LocalRelease(bytes);
    const std::wstring installer = updates + L"\\SolStreamSetup-9.9.9.exe";
    CHECK(WriteAll(installer, bytes));
    // What an earlier update and an interrupted download leave, and the note
    // an install leaves for the copy after it.
    CHECK(WriteAll(updates + L"\\SolStreamSetup-0.0.1.exe", "old"));
    CHECK(WriteAll(updates + L"\\junk.partial", "half"));
    WriteInstallNote("9.9.9");

    auto step = [](const std::wstring&) {};
    HANDLE held = INVALID_HANDLE_VALUE;
    std::wstring path;
    std::string error;
    CHECK(PrepareInstaller(release, step, held, path, error));
    CHECK(held != INVALID_HANDLE_VALUE);
    if (held == INVALID_HANDLE_VALUE) {
        std::printf("  PrepareInstaller: %s\n", error.c_str());
        return;
    }
    CHECK(!Exists(updates + L"\\SolStreamSetup-0.0.1.exe"));
    CHECK(!Exists(updates + L"\\junk.partial"));
    CHECK(Exists(InstallNotePath()));

    // The path it starts from is where the hold is, spelled out in full.
    CHECK(path.rfind(L"\\\\?\\", 0) != 0);
    CHECK(path.size() > 3 && path[1] == L':' && path[2] == L'\\');
    CHECK(FoldCase(path).size() >= 24
          && FoldCase(path).compare(path.size() - 24, 24, L"solstreamsetup-9.9.9.exe") == 0);
    HANDLE again = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                               OPEN_EXISTING, 0, nullptr);
    CHECK(again != INVALID_HANDLE_VALUE && SameFile(held, again));
    if (again != INVALID_HANDLE_VALUE) {
        CloseHandle(again);
    }

    // While held: no writer, no rename, no delete -- but a reader the way
    // CreateProcess opens an image, the installer's own hold on itself, and
    // its copy into Program Files by path all still work.
    HANDLE writer = CreateFileW(path.c_str(), GENERIC_WRITE,
                                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                                OPEN_EXISTING, 0, nullptr);
    CHECK(writer == INVALID_HANDLE_VALUE);
    if (writer != INVALID_HANDLE_VALUE) {
        CloseHandle(writer);
    }
    CHECK(!MoveFileW(path.c_str(), (path + L".moved").c_str()));
    CHECK(!DeleteFileW(path.c_str()));
    HANDLE image = CreateFileW(path.c_str(), GENERIC_READ | FILE_EXECUTE,
                               FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, 0,
                               nullptr);
    CHECK(image != INVALID_HANDLE_VALUE);
    HANDLE self = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                              OPEN_EXISTING, 0, nullptr);
    CHECK(self != INVALID_HANDLE_VALUE);
    CHECK(CopyFileW(path.c_str(), (updates + L"\\copied.bin").c_str(), FALSE));
    DeleteFileW((updates + L"\\copied.bin").c_str());
    if (self != INVALID_HANDLE_VALUE) {
        CloseHandle(self);
    }
    if (image != INVALID_HANDLE_VALUE) {
        CloseHandle(image);
    }
    // Nor can the folder it is in be moved out from under the path. Wine keeps
    // POSIX rules for folders, so this one is Windows' word only.
    if (!UnderWine()) {
        CHECK(!MoveFileW(updates.c_str(), (updates + L"-moved").c_str()));
    }
    CloseHandle(held);

    // A file that no longer matches the signed checksum is thrown away, and
    // with nowhere to download from, nothing takes its place.
    Release wrong = release;
    wrong.sha256[0] = wrong.sha256[0] == 'a' ? 'b' : 'a';
    CHECK(!PrepareInstaller(wrong, step, held, path, error));
    CHECK(held == INVALID_HANDLE_VALUE);
    CHECK(!Exists(installer));
    CHECK(!Exists(installer + L".partial"));

    // Nor is one of the wrong size, hash unread.
    CHECK(WriteAll(installer, bytes + "x"));
    CHECK(!PrepareInstaller(release, step, held, path, error));
    CHECK(!Exists(installer));

    // A scheduler that sampled false just before preparation began must not
    // delete the file that preparation is about to rename or open.
    const std::wstring interrupted = updates + L"\\interrupted.partial";
    CHECK(WriteAll(interrupted, "complete"));
    g_preparing = true;
    CleanDownloads(L"");
    CHECK(Exists(interrupted));
    g_preparing = false;
    CleanDownloads(L"");
    CHECK(!Exists(interrupted));

    DeleteFileW(InstallNotePath().c_str());
}

/// The download's folder swapped for a junction to somewhere else: the
/// installer is held where the junction led, and started from THERE, by a path
/// with no junction left in it to re-point.
void TestJunction(const std::wstring& scratch) {
    const std::wstring updates = UpdatesDirectory(false);
    const std::wstring elsewhere = scratch + L"\\elsewhere";
    CHECK(CreateDirectoryW(elsewhere.c_str(), nullptr));
    RemoveTree(updates);
    if (!MakeJunction(updates, elsewhere)) {
        std::printf("  (junction test skipped: could not make a junction here)\n");
        return;
    }
    const std::string bytes = "the genuine installer";
    const Release release = LocalRelease(bytes);
    CHECK(WriteAll(updates + L"\\SolStreamSetup-9.9.9.exe", bytes));
    HANDLE held = INVALID_HANDLE_VALUE;
    std::wstring path;
    std::string error;
    CHECK(PrepareInstaller(release, [](const std::wstring&) {}, held, path, error));
    if (held != INVALID_HANDLE_VALUE) {
        const std::wstring folded = FoldCase(path);
        CHECK(folded.find(L"\\elsewhere\\solstreamsetup-9.9.9.exe") != std::wstring::npos);
        CHECK(folded.find(L"\\updates\\") == std::wstring::npos);
        CloseHandle(held);
    }
    RemoveDirectoryW(updates.c_str());
}

// ── The note an install leaves ───────────────────────────────────────────────

void TestInstallNote() {
    Version running;
    CHECK(ParseVersion(SOLSTREAM_VERSION_STRING, running));
    Version newer = running;
    ++newer.parts[2];

    CHECK(TakeInstallNote().kind == InstallNote::Kind::None);

    WriteInstallNote(SOLSTREAM_VERSION_STRING);
    InstallNote note = TakeInstallNote();
    CHECK(note.kind == InstallNote::Kind::Installed);
    CHECK(note.version == SOLSTREAM_VERSION_STRING);
    CHECK(note.recent);
    // Said once.
    CHECK(!Exists(InstallNotePath()));
    CHECK(TakeInstallNote().kind == InstallNote::Kind::None);

    WriteInstallNote(VersionText(newer));
    note = TakeInstallNote();
    CHECK(note.kind == InstallNote::Kind::NotInstalled);
    CHECK(note.version == VersionText(newer));
    // With the installer's result token beside it, as an update writes it: the
    // version still reads, and with no result written there is no reason.
    // Not hex, so no result file is looked for: this program touches nothing
    // outside its own folders.
    WriteInstallNote(VersionText(newer), L"not-a-token");
    note = TakeInstallNote();
    CHECK(note.kind == InstallNote::Kind::NotInstalled);
    CHECK(note.version == VersionText(newer));
    CHECK(note.reason.empty());

    // Older than this copy: something newer was installed since, some other
    // way, and an old note is not news.
    if (running.parts[0] + running.parts[1] + running.parts[2] > 0) {
        WriteInstallNote("0.0.0");
        CHECK(TakeInstallNote().kind == InstallNote::Kind::None);
    }

    WriteInstallNote("not a version");
    CHECK(TakeInstallNote().kind == InstallNote::Kind::None);
    CHECK(!Exists(InstallNotePath()));

    // Written an hour ago: still said, but nobody is waiting at the screen.
    WriteInstallNote(SOLSTREAM_VERSION_STRING);
    HANDLE file = CreateFileW(InstallNotePath().c_str(), FILE_WRITE_ATTRIBUTES, 0, nullptr,
                              OPEN_EXISTING, 0, nullptr);
    CHECK(file != INVALID_HANDLE_VALUE);
    if (file != INVALID_HANDLE_VALUE) {
        FILETIME now{};
        GetSystemTimeAsFileTime(&now);
        ULARGE_INTEGER then{};
        then.LowPart = now.dwLowDateTime;
        then.HighPart = now.dwHighDateTime;
        then.QuadPart -= 60ull * 60ull * 10000000ull;
        FILETIME old{};
        old.dwLowDateTime = then.LowPart;
        old.dwHighDateTime = then.HighPart;
        CHECK(SetFileTime(file, nullptr, nullptr, &old));
        CloseHandle(file);
    }
    note = TakeInstallNote();
    CHECK(note.kind == InstallNote::Kind::Installed);
    CHECK(!note.recent);
}

// ── The virtual display's settings, at uninstall ─────────────────────────────

/// HKCU\`key`, made new and empty for one test, or null. Volatile, so it goes
/// at logoff even if this stops before deleting it -- and deleted first, so a
/// key that a stopped run left is never read back. The name carries this
/// process's ID, which Wine hands out the same on every run.
HKEY FreshRecordsKey(const std::wstring& key) {
    RegDeleteKeyW(HKEY_CURRENT_USER, key.c_str());
    HKEY records = nullptr;
    DWORD disposition = 0;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, key.c_str(), 0, nullptr, REG_OPTION_VOLATILE,
                        KEY_SET_VALUE | KEY_QUERY_VALUE, nullptr, &records, &disposition)
        != ERROR_SUCCESS) {
        return nullptr;
    }
    if (disposition != REG_CREATED_NEW_KEY) {
        RegCloseKey(records);
        return nullptr;
    }
    return records;
}

/// A settings folder SolStream made goes with the files it and the driver keep
/// there -- the backup of the settings among them, which once kept the folder
/// on the PC for good while its record was let go. One that holds anything
/// else stays, and says so, so its record can stay too.
void TestDriverSettingsFolder(const std::wstring& scratch) {
    const std::wstring folder = scratch + L"\\VirtualDisplayDriver";
    auto make = [&folder](std::initializer_list<const wchar_t*> files) {
        CHECK(CreateDirectoryW(folder.c_str(), nullptr));
        for (const wchar_t* file : files) {
            CHECK(WriteAll(folder + L"\\" + file, "x"));
        }
    };

    make({L"vdd_settings.xml", L"vdd_settings.xml.solstream-backup", L"option.txt",
          L"adapter.txt"});
    CHECK(RemoveDriverSettingsFolder(folder));
    CHECK(!Exists(folder));
    // Already gone is gone.
    CHECK(RemoveDriverSettingsFolder(folder));

    make({L"vdd_settings.xml", L"somebody-else.txt"});
    CHECK(!RemoveDriverSettingsFolder(folder));
    CHECK(Exists(folder + L"\\somebody-else.txt"));
    CHECK(!Exists(folder + L"\\vdd_settings.xml"));
    RemoveTree(folder);
}

/// In a folder that is somebody else's, the settings file SolStream wrote and
/// its backup go, and nothing else does -- whatever the record names.
void TestDriverSettingsFile(const std::wstring& scratch) {
    const std::wstring folder = scratch + L"\\TheirSettings";
    CHECK(CreateDirectoryW(folder.c_str(), nullptr));
    for (const wchar_t* file : {L"vdd_settings.xml", L"vdd_settings.xml.solstream-backup",
                                L"theirs.xml"}) {
        CHECK(WriteAll(folder + L"\\" + file, "x"));
    }
    CHECK(RemoveDriverSettingsFile(folder + L"\\vdd_settings.xml"));
    CHECK(!Exists(folder + L"\\vdd_settings.xml"));
    CHECK(RemoveDriverSettingsFile(folder + L"\\VDD_Settings.xml.SolStream-Backup"));
    CHECK(!Exists(folder + L"\\vdd_settings.xml.solstream-backup"));
    // Already gone is gone.
    CHECK(RemoveDriverSettingsFile(folder + L"\\vdd_settings.xml"));
    CHECK(!RemoveDriverSettingsFile(folder + L"\\theirs.xml"));
    CHECK(Exists(folder + L"\\theirs.xml"));
    CHECK(Exists(folder));
    RemoveTree(folder);
}

/// Never through a link: these run elevated, and anybody can make the folder
/// at C:\ first.
void TestDriverSettingsJunction(const std::wstring& scratch) {
    const std::wstring folder = scratch + L"\\LinkedSettings";
    const std::wstring elsewhere = scratch + L"\\settings-elsewhere";
    CHECK(CreateDirectoryW(elsewhere.c_str(), nullptr));
    CHECK(WriteAll(elsewhere + L"\\vdd_settings.xml", "x"));
    if (!MakeJunction(folder, elsewhere)) {
        std::printf("  (settings junction test skipped: could not make a junction here)\n");
        RemoveTree(elsewhere);
        return;
    }
    CHECK(!RemoveDriverSettingsFolder(folder));
    CHECK(!RemoveDriverSettingsFile(folder + L"\\vdd_settings.xml"));
    CHECK(Exists(elsewhere + L"\\vdd_settings.xml"));
    RemoveDirectoryW(folder.c_str());
    RemoveTree(elsewhere);
}

/// RemoveTree takes a folder and everything under it, and a junction inside
/// it as itself: uninstall runs it elevated over the install folder, and the
/// download over a folder of its own, and neither may reach through a link.
void TestRemoveTree(const std::wstring& scratch) {
    const std::wstring folder = scratch + L"\\Tree";
    CHECK(CreateDirectoryW(folder.c_str(), nullptr));
    CHECK(CreateDirectoryW((folder + L"\\inner").c_str(), nullptr));
    CHECK(WriteAll(folder + L"\\top.txt", "x"));
    CHECK(WriteAll(folder + L"\\inner\\deep.txt", "x"));
    CHECK(SetFileAttributesW((folder + L"\\top.txt").c_str(), FILE_ATTRIBUTE_READONLY));
    const std::wstring elsewhere = scratch + L"\\tree-elsewhere";
    CHECK(CreateDirectoryW(elsewhere.c_str(), nullptr));
    CHECK(WriteAll(elsewhere + L"\\keep.txt", "x"));
    const bool linked = MakeJunction(folder + L"\\link", elsewhere);
    RemoveTree(folder);
    CHECK(!Exists(folder));
    if (linked) {
        CHECK(Exists(elsewhere + L"\\keep.txt"));
    } else {
        std::printf("  (tree junction test skipped: could not make a junction here)\n");
    }
    RemoveTree(elsewhere);
    CHECK(!Exists(elsewhere));
}

/// Uninstall lets a settings record go only with what it names. A folder that
/// still holds somebody's file is left, and so is its record, or nothing would
/// say again that the folder was SolStream's; the same for a settings file
/// that couldn't be deleted, and for a record naming anything but the
/// settings. The records are in a key of this test's own under HKCU, named at
/// the call, so SolStream's real ones in HKLM are never read.
void TestDriverSettingsRecords(const std::wstring& scratch) {
    const std::wstring key =
        L"Software\\SolStreamUpdaterTests-" + std::to_wstring(GetCurrentProcessId());
    HKEY records = FreshRecordsKey(key);
    if (records == nullptr) {
        std::printf("FAIL: could not make a registry key for the settings records\n");
        ++g_failures;
        return;
    }
    auto record = [records](const wchar_t* name, const std::wstring& value) {
        CHECK(RegSetValueExW(records, name, 0, REG_SZ, (const BYTE*) value.c_str(),
                             (DWORD) ((value.size() + 1) * sizeof(wchar_t)))
              == ERROR_SUCCESS);
    };
    auto recorded = [records](const wchar_t* name) {
        return RegQueryValueExW(records, name, nullptr, nullptr, nullptr, nullptr)
            == ERROR_SUCCESS;
    };
    std::string note;
    bool all_gone = false;
    auto take_back = [&key, &note, &all_gone] {
        note.clear();
        all_gone = RemoveRecordedDriverSettings(HKEY_CURRENT_USER, key.c_str(), note);
    };

    // A folder SolStream made, where somebody has since put a file the
    // driver reads.
    const std::wstring folder = scratch + L"\\RecordedSettings";
    CHECK(CreateDirectoryW(folder.c_str(), nullptr));
    CHECK(WriteAll(folder + L"\\vdd_settings.xml", "x"));
    CHECK(WriteAll(folder + L"\\user_edid.bin", "x"));
    record(L"DisplayDriverSettingsFolder", folder);
    take_back();
    CHECK(Exists(folder + L"\\user_edid.bin"));
    CHECK(recorded(L"DisplayDriverSettingsFolder"));
    CHECK(note.find("Left the display driver's settings folder") != std::string::npos);
    CHECK(!all_gone);
    // With theirs gone, the folder goes, and its record with it.
    CHECK(DeleteFileW((folder + L"\\user_edid.bin").c_str()));
    take_back();
    CHECK(!Exists(folder));
    CHECK(!recorded(L"DisplayDriverSettingsFolder"));
    CHECK(note.empty());
    CHECK(all_gone);

    // The settings file written into somebody else's folder, held open so it
    // can't be deleted, beside a record that names their own file.
    const std::wstring theirs = scratch + L"\\TheirRecordedSettings";
    CHECK(CreateDirectoryW(theirs.c_str(), nullptr));
    const std::wstring settings = theirs + L"\\vdd_settings.xml";
    CHECK(WriteAll(settings, "x"));
    CHECK(WriteAll(theirs + L"\\theirs.xml", "x"));
    record(L"DisplayDriverSettingsFile", settings);
    record(L"DisplayDriverSettingsBackup", theirs + L"\\theirs.xml");
    HANDLE held = CreateFileW(settings.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    CHECK(held != INVALID_HANDLE_VALUE);
    take_back();
    CHECK(Exists(settings));
    CHECK(recorded(L"DisplayDriverSettingsFile"));
    CHECK(!all_gone);
    CloseHandle(held);
    take_back();
    CHECK(!Exists(settings));
    CHECK(!recorded(L"DisplayDriverSettingsFile"));
    // Not the settings: kept, and its record with it, however often asked.
    CHECK(Exists(theirs + L"\\theirs.xml"));
    CHECK(recorded(L"DisplayDriverSettingsBackup"));
    CHECK(note.find("theirs.xml") != std::string::npos);
    CHECK(!all_gone);

    RegCloseKey(records);
    RegDeleteKeyW(HKEY_CURRENT_USER, key.c_str());
    RemoveTree(theirs);
}

/// What uninstall makes of Windows' answers when it removes SolStream's
/// device. A removal Windows puts off to the restart says yes to DIF_REMOVE
/// as well, and was taken for done; and only a definite "no such device" is
/// gone, while access denied leaves the device there and SolStream's.
void TestRemovalClassification() {
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .removed = true})
          == DeviceRemoval::Removed);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .removed = true,
                           .install_flags = DI_NEEDREBOOT})
          == DeviceRemoval::RemovedAtRestart);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .removed = true,
                           .install_flags = DI_NEEDRESTART | DI_QUIETINSTALL})
          == DeviceRemoval::RemovedAtRestart);
    // Flags that say nothing about a restart.
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .removed = true,
                           .install_flags = DI_QUIETINSTALL})
          == DeviceRemoval::Removed);
    // Refused, whatever the flags say.
    CHECK(ClassifyRemoval({.opened = true, .drivers = true}) == DeviceRemoval::Failed);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .install_flags = DI_NEEDREBOOT})
          == DeviceRemoval::Failed);
    // The instance ID names some other device now, which is never asked to go.
    CHECK(ClassifyRemoval({.opened = true}) == DeviceRemoval::NotDrivers);
    CHECK(ClassifyRemoval({.open_error = ERROR_CLASS_MISMATCH}) == DeviceRemoval::NotDrivers);
    CHECK(ClassifyRemoval({.open_error = ERROR_NO_SUCH_DEVINST}) == DeviceRemoval::Gone);
    CHECK(ClassifyRemoval({.open_error = ERROR_INVALID_DEVINST_NAME}) == DeviceRemoval::Gone);
    CHECK(ClassifyRemoval({.open_error = ERROR_ACCESS_DENIED}) == DeviceRemoval::Failed);
    CHECK(ClassifyRemoval({.open_error = ERROR_GEN_FAILURE}) == DeviceRemoval::Failed);
    CHECK(ClassifyRemoval({}) == DeviceRemoval::Failed);
}

/// Whose the device at a recorded instance ID is. The ID alone is not enough:
/// once SolStream's device is gone, Windows gives it to the next device made,
/// often somebody's own of the same driver, and uninstall removed that one, its
/// package and its settings as SolStream's. The mark SolStream gave its device
/// is what says it is the same one.
void TestRecordedDevice() {
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .recorded_mark = L"m1",
                               .device_mark = L"m1"})
          == RecordedDevice::Ours);
    // Another device at the ID: a different mark, or none at all.
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .recorded_mark = L"m1",
                               .device_mark = L"m2"})
          == RecordedDevice::Somebodys);
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .recorded_mark = L"m1"})
          == RecordedDevice::Somebodys);
    // A record from before marks is taken at its word, as it always was.
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true}) == RecordedDevice::Ours);
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .device_mark = L"m2"})
          == RecordedDevice::Ours);
    // Not the driver's, whatever the marks.
    CHECK(JudgeRecordedDevice({.opened = true, .recorded_mark = L"m1", .device_mark = L"m1"})
          == RecordedDevice::Somebodys);
    // Absent, or unknown.
    CHECK(JudgeRecordedDevice({.open_error = ERROR_NO_SUCH_DEVINST, .recorded_mark = L"m1"})
          == RecordedDevice::Gone);
    CHECK(JudgeRecordedDevice({.open_error = ERROR_ACCESS_DENIED, .recorded_mark = L"m1"})
          == RecordedDevice::Unknown);
    // A mark Windows wouldn't read is not a missing one: taken for missing,
    // SolStream's own device was somebody else's and its records were let go.
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .recorded_mark = L"m1",
                               .device_mark_unknown = true})
          == RecordedDevice::Unknown);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .recorded_mark = L"m1",
                           .device_mark_unknown = true})
          == DeviceRemoval::Failed);
    // With no mark recorded, there is nothing to read.
    CHECK(JudgeRecordedDevice({.opened = true, .drivers = true, .device_mark_unknown = true})
          == RecordedDevice::Ours);

    // And what uninstall makes of it: only its own device is removed.
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .recorded_mark = L"m1",
                           .device_mark = L"m1", .removed = true})
          == DeviceRemoval::Removed);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .recorded_mark = L"m1",
                           .device_mark = L"m2"})
          == DeviceRemoval::NotDrivers);
    CHECK(ClassifyRemoval({.opened = true, .drivers = true, .recorded_mark = L"m1"})
          == DeviceRemoval::NotDrivers);
}

/// Uninstall lets the device's records go only once the device is gone, and
/// takes a device for SolStream's only while it carries SolStream's mark. One
/// Windows refused to remove is still there and still using its driver and its
/// settings: its record, the package's and the settings' all stay. One removed
/// only at the restart keeps its package and settings the same way, but not
/// its instance ID, which the restart hands to the next device. And the
/// settings never go from under another device of the driver's, which reads
/// the same folder. Against a PC made of devices in a map, in a key of this
/// test's own, as for the settings.
void TestDriverRecords(const std::wstring& scratch) {
    const std::wstring key =
        L"Software\\SolStreamUpdaterTests-" + std::to_wstring(GetCurrentProcessId());
    HKEY records = FreshRecordsKey(key);
    if (records == nullptr) {
        std::printf("FAIL: could not make a registry key for the device records\n");
        ++g_failures;
        return;
    }
    auto record = [records](const wchar_t* name, const std::wstring& value) {
        CHECK(RegSetValueExW(records, name, 0, REG_SZ, (const BYTE*) value.c_str(),
                             (DWORD) ((value.size() + 1) * sizeof(wchar_t)))
              == ERROR_SUCCESS);
    };
    auto recorded = [records](const wchar_t* name) {
        return RegQueryValueExW(records, name, nullptr, nullptr, nullptr, nullptr)
            == ERROR_SUCCESS;
    };
    auto value = [records](const wchar_t* name) {
        wchar_t text[MAX_PATH] = {0};
        DWORD size = sizeof(text) - sizeof(wchar_t);
        RegQueryValueExW(records, name, nullptr, nullptr, (BYTE*) text, &size);
        return std::wstring(text);
    };

    // The PC: the present devices of the driver's, by instance ID, each with
    // its mark (none when empty) and the package it was installed from.
    struct Device {
        std::wstring mark;
        std::wstring package;
    };
    std::map<std::wstring, Device> present;
    bool refuse = false;    // Windows won't remove anything
    bool postpone = false;  // Windows removes it only at the restart
    std::vector<std::wstring> removed;
    std::vector<std::wstring> uninstalled;
    int looked_up = 0;
    DeviceRemoval outcome = DeviceRemoval::Failed;
    DriverRemovalSteps steps;
    steps.remove = [&](const std::wstring& device, const std::wstring& mark, DWORD& code) {
        RemovalAnswers answers;
        answers.recorded_mark = mark;
        const auto found = present.find(device);
        answers.opened = found != present.end();
        if (!answers.opened) {
            answers.open_error = ERROR_NO_SUCH_DEVINST;
        } else {
            answers.drivers = true;
            answers.device_mark = found->second.mark;
        }
        code = 0;
        if (JudgeRecordedDevice(answers) == RecordedDevice::Ours && !refuse) {
            answers.removed = true;
            removed.push_back(device);
            if (postpone) {
                answers.install_flags = DI_NEEDREBOOT;
            } else {
                present.erase(found);
            }
        } else if (refuse) {
            code = ERROR_ACCESS_DENIED;
        }
        outcome = ClassifyRemoval(answers);
        return outcome;
    };
    // Unforced: refused while a device uses it.
    steps.uninstall = [&](const std::wstring& package) {
        for (const auto& [id, device] : present) {
            if (device.package == package) {
                return false;
            }
        }
        uninstalled.push_back(package);
        return true;
    };
    steps.devices_using = [&](const std::wstring& package) {
        ++looked_up;
        std::vector<std::wstring> using_package;
        for (const auto& [id, device] : present) {
            if (device.package == package) {
                using_package.push_back(id);
            }
        }
        return using_package;
    };
    steps.other_device_present = [&](const std::wstring& except) {
        for (const auto& [id, device] : present) {
            if (id != except) {
                return true;
            }
        }
        return false;
    };

    // What an install that made all three leaves: the device, marked; the
    // package; and a settings folder with the driver's file in it.
    const std::wstring instance = L"ROOT\\DISPLAY\\0000";
    const std::wstring folder = scratch + L"\\DeviceSettings";
    const std::wstring settings = folder + L"\\vdd_settings.xml";
    auto install = [&](const std::wstring& mark) {
        present.clear();
        present[instance] = {mark, L"oem42.inf"};
        CreateDirectoryW(folder.c_str(), nullptr);
        CHECK(WriteAll(settings, "x"));
        record(L"DisplayDriverDevice", instance);
        if (!mark.empty()) {
            record(L"DisplayDriverDeviceMark", mark);
        }
        record(L"DisplayDriverInf", L"oem42.inf");
        record(L"DisplayDriverSettingsFolder", folder);
        refuse = postpone = false;
    };
    std::string note;
    bool all_gone = false;
    auto uninstall = [&] {
        removed.clear();
        uninstalled.clear();
        note.clear();
        looked_up = 0;
        all_gone = RemoveRecordedDriver(HKEY_CURRENT_USER, key.c_str(), steps, note);
    };

    // Its own, by its mark: removed, and everything with it.
    install(L"m1");
    uninstall();
    CHECK(removed.size() == 1 && removed.front() == instance);
    CHECK(!recorded(L"DisplayDriverDevice") && !recorded(L"DisplayDriverDeviceMark"));
    CHECK(!recorded(L"DisplayDriverInf") && !recorded(L"DisplayDriverSettingsFolder"));
    CHECK(uninstalled.size() == 1 && uninstalled.front() == L"oem42.inf");
    CHECK(!Exists(folder));
    CHECK(all_gone);

    // A record from before marks: taken at its word, as it always was.
    install(L"");
    uninstall();
    CHECK(removed.size() == 1);
    CHECK(!recorded(L"DisplayDriverDevice"));
    CHECK(all_gone);

    // Refused: everything stays, its record and mark included.
    install(L"m1");
    refuse = true;
    uninstall();
    CHECK(value(L"DisplayDriverDevice") == instance);
    CHECK(value(L"DisplayDriverDeviceMark") == L"m1");
    CHECK(recorded(L"DisplayDriverInf") && recorded(L"DisplayDriverSettingsFolder"));
    CHECK(uninstalled.empty());
    CHECK(Exists(settings));
    CHECK(note.find("still recorded as SolStream's") != std::string::npos);
    CHECK(!all_gone);

    // Removed at the restart: everything stays, recorded, with a way to
    // finish. The ID too, with its mark: the next device there has none.
    install(L"m1");
    postpone = true;
    uninstall();
    CHECK(removed.size() == 1);
    CHECK(outcome == DeviceRemoval::RemovedAtRestart);
    CHECK(value(L"DisplayDriverDevice") == instance);
    CHECK(value(L"DisplayDriverDeviceMark") == L"m1");
    CHECK(recorded(L"DisplayDriverInf") && recorded(L"DisplayDriverSettingsFolder"));
    CHECK(uninstalled.empty());
    CHECK(Exists(settings));
    CHECK(note.find("restarts") != std::string::npos);
    CHECK(note.find("pnputil /delete-driver oem42.inf") != std::string::npos);
    CHECK(!all_gone);

    // Set up and removed again before the restart: still SolStream's, still
    // going at the restart, and nothing of it is let go -- its own display,
    // there until then, is no other display's reason to keep the settings.
    uninstall();
    CHECK(removed.size() == 1 && removed.front() == instance);
    CHECK(outcome == DeviceRemoval::RemovedAtRestart);
    CHECK(value(L"DisplayDriverDevice") == instance);
    CHECK(value(L"DisplayDriverDeviceMark") == L"m1");
    CHECK(recorded(L"DisplayDriverInf") && recorded(L"DisplayDriverSettingsFolder"));
    CHECK(uninstalled.empty());
    CHECK(Exists(settings));
    CHECK(!all_gone);

    // The restart, and then somebody installs the driver for themselves: the
    // same ID, the same package, their own settings in the same folder. They
    // set SolStream up again, which records nothing, and remove it again.
    // The ID is theirs now, which stays, and so do its package and settings.
    present.clear();
    present[instance] = {L"", L"oem42.inf"};
    postpone = false;
    uninstall();
    CHECK(removed.empty());
    CHECK(outcome == DeviceRemoval::NotDrivers);
    CHECK(looked_up == 0);
    CHECK(present.count(instance) == 1);
    CHECK(uninstalled.empty());
    CHECK(Exists(settings));
    CHECK(!recorded(L"DisplayDriverDevice") && !recorded(L"DisplayDriverDeviceMark"));
    CHECK(!recorded(L"DisplayDriverInf") && !recorded(L"DisplayDriverSettingsFolder"));
    CHECK(!all_gone);

    // The same with a record from before marks: nothing could tell their
    // device from SolStream's at that ID, so the restart's removal lets the
    // ID go, and the package can't lead uninstall to theirs either.
    install(L"");
    postpone = true;
    uninstall();
    CHECK(outcome == DeviceRemoval::RemovedAtRestart);
    CHECK(recorded(L"DisplayDriverDevice") && value(L"DisplayDriverDevice").empty());
    CHECK(recorded(L"DisplayDriverInf") && recorded(L"DisplayDriverSettingsFolder"));
    present.clear();
    present[instance] = {L"", L"oem42.inf"};
    postpone = false;
    uninstall();
    CHECK(removed.empty());
    CHECK(looked_up == 0);
    CHECK(present.count(instance) == 1);
    CHECK(Exists(settings));
    CHECK(!recorded(L"DisplayDriverDevice") && !recorded(L"DisplayDriverInf")
          && !recorded(L"DisplayDriverSettingsFolder"));

    // Absent, with nothing else of the driver's here: the rest goes.
    install(L"m1");
    present.clear();
    uninstall();
    CHECK(removed.empty());
    CHECK(!recorded(L"DisplayDriverDevice") && !recorded(L"DisplayDriverDeviceMark"));
    CHECK(uninstalled.size() == 1 && uninstalled.front() == L"oem42.inf");
    CHECK(!Exists(folder));
    CHECK(all_gone);

    // An earlier build's records, the package and no device record at all:
    // its device is the one installed from that package.
    install(L"");
    CHECK(RegDeleteValueW(records, L"DisplayDriverDevice") == ERROR_SUCCESS);
    uninstall();
    CHECK(looked_up == 1);
    CHECK(removed.size() == 1 && removed.front() == instance);

    // A package Windows keeps -- some other device uses it -- is somebody's
    // now: its record goes, and the window says it stayed.
    install(L"m1");
    present[L"ROOT\\DISPLAY\\0001"] = {L"", L"oem42.inf"};
    uninstall();
    CHECK(removed.size() == 1);
    CHECK(!recorded(L"DisplayDriverInf"));
    CHECK(note.find("Windows kept the virtual display driver package (oem42.inf)")
          != std::string::npos);
    // And that device reads the settings, which stay.
    CHECK(Exists(settings));
    CHECK(note.find("another virtual display on this PC uses them") != std::string::npos);
    CHECK(!all_gone);

    RegCloseKey(records);
    RegDeleteKeyW(HKEY_CURRENT_USER, key.c_str());
    RemoveTree(folder);
}

/// A device Windows starts at the next restart is an install it has not
/// finished, not a driver somebody switched off -- which is what the window
/// once called SolStream's own new device, sending somebody to Device Manager
/// for an Enable that isn't there.
void TestWaitsForRestart() {
    CHECK(WaitsForRestart(DN_HAS_PROBLEM, CM_PROB_NEED_RESTART));
    CHECK(WaitsForRestart(0, CM_PROB_NEED_RESTART));
    // Failed to start, and Windows says a restart is what it needs.
    CHECK(WaitsForRestart(DN_HAS_PROBLEM | DN_NEED_RESTART, CM_PROB_FAILED_START));
    // Running: there is a display now, whatever the restart would change.
    CHECK(!WaitsForRestart(DN_STARTED, 0));
    CHECK(!WaitsForRestart(DN_STARTED | DN_NEED_RESTART, 0));
    // Switched off, before a restart and after it.
    CHECK(!WaitsForRestart(DN_HAS_PROBLEM, CM_PROB_DISABLED));
    CHECK(!WaitsForRestart(DN_HAS_PROBLEM | DN_NEED_RESTART, CM_PROB_DISABLED));
    // Failing, with nothing said about a restart.
    CHECK(!WaitsForRestart(DN_HAS_PROBLEM, CM_PROB_FAILED_START));
}

/// Only a device switched off in Device Manager is one to turn on there. One
/// that is switched on and didn't start -- SolStream's own, after a set-up
/// whose driver failed -- was told the same, and sent looking for an Enable
/// that isn't there.
void TestSwitchedOff() {
    CHECK(IsSwitchedOff(CM_PROB_DISABLED));
    CHECK(!IsSwitchedOff(0));
    // Code 10, 43 and 52: failing, with nothing to turn on.
    CHECK(!IsSwitchedOff(CM_PROB_FAILED_START));
    CHECK(!IsSwitchedOff(CM_PROB_FAILED_POST_START));
    CHECK(!IsSwitchedOff(CM_PROB_UNSIGNED_DRIVER));
    CHECK(!IsSwitchedOff(CM_PROB_NEED_RESTART));
}

/// Only SolStream's own displays are restarted after its settings change. With
/// none of its own present, every display was restarted -- Parsec's,
/// spacedesk's -- blanking them for a file that was not theirs.
void TestSolStreamDisplays() {
    const auto display = [](const wchar_t* name) {
        VirtualDisplay d;
        d.friendly_name = name;
        d.instance_id = std::wstring(L"ROOT\\DISPLAY\\") + name;
        return d;
    };
    CHECK(IsSolStreamDisplayDriver(L"Virtual Display Driver"));
    // The sample driver other products ship is theirs, not SolStream's.
    CHECK(!IsSolStreamDisplayDriver(L"IddSampleDriver Device"));
    CHECK(IsSolStreamDisplayDriver(L"VDD by MTT"));
    CHECK(!IsSolStreamDisplayDriver(L"Parsec Virtual Display Adapter"));
    CHECK(!IsSolStreamDisplayDriver(L"spacedesk Graphics Adapter"));

    CHECK(SolStreamDisplays({}).empty());
    CHECK(SolStreamDisplays({display(L"Parsec Virtual Display Adapter"),
                             display(L"spacedesk Graphics Adapter")}).empty());
    const auto ours = SolStreamDisplays({display(L"Parsec Virtual Display Adapter"),
                                         display(L"Virtual Display Driver"),
                                         display(L"spacedesk Graphics Adapter")});
    CHECK(ours.size() == 1);
    CHECK(!ours.empty() && ours[0].friendly_name == L"Virtual Display Driver");
}

/// Quit closes every window of the app that nothing owns, so an app with two
/// windows quits rather than losing one -- except Explorer, whose process is
/// also the taskbar and the desktop: only the streamed window. The shell's own
/// windows are never closed.
void TestWindowsToClose() {
    const HWND main = reinterpret_cast<HWND>(0x10);
    const HWND second = reinterpret_cast<HWND>(0x20);
    const HWND dialog = reinterpret_cast<HWND>(0x30);
    const HWND hidden = reinterpret_cast<HWND>(0x40);
    const HWND tray = reinterpret_cast<HWND>(0x50);
    const HWND desktop = reinterpret_cast<HWND>(0x60);
    const std::vector<QuitCandidate> windows = {
        {main, L"Notepad", true, false},
        {second, L"Notepad", true, false},
        {dialog, L"#32770", true, true},
        {hidden, L"Notepad", false, false},
        {tray, L"Shell_TrayWnd", true, false},
        {desktop, L"Progman", true, false},
    };
    const auto notepad = WindowsToClose(windows, main, L"notepad.exe");
    CHECK(notepad.size() == 2);
    CHECK(notepad.size() == 2 && notepad[0] == main && notepad[1] == second);

    const auto explorer = WindowsToClose(windows, second, L"EXPLORER.EXE");
    CHECK(explorer.size() == 1 && explorer[0] == second);
    // Even named as the streamed window, the shell's own are left alone.
    CHECK(WindowsToClose(windows, tray, L"explorer.exe").empty());
    CHECK(WindowsToClose({}, main, L"notepad.exe").empty());
    // Every Store app's frame belongs to ApplicationFrameHost: only the one
    // being streamed, never Calculator's and Photos' together.
    const HWND calculator = reinterpret_cast<HWND>(0x70);
    const HWND photos = reinterpret_cast<HWND>(0x80);
    const auto frames = WindowsToClose({{calculator, L"ApplicationFrameWindow", true, false},
                                        {photos, L"ApplicationFrameWindow", true, false}},
                                       photos, L"ApplicationFrameHost.exe");
    CHECK(frames.size() == 1 && frames[0] == photos);
    // A main window owned by a hidden one of the app's own, as Delphi and VB6
    // make them, or a tool window: still closed when it is the one streamed.
    const HWND owner = reinterpret_cast<HWND>(0x90);
    const HWND owned_main = reinterpret_cast<HWND>(0xA0);
    const auto delphi = WindowsToClose({{owner, L"TApplication", false, false},
                                        {owned_main, L"TForm1", true, true}},
                                       owned_main, L"legacy.exe");
    CHECK(delphi.size() == 1 && delphi[0] == owned_main);
    const auto palette = WindowsToClose({{owned_main, L"Tool", false, false}}, owned_main,
                                        L"tool.exe");
    CHECK(palette.size() == 1 && palette[0] == owned_main);

    // A browser with a web app installed from it, all in one process: quitting
    // the app leaves the browser, and quitting the browser leaves the app. A
    // window that names no application goes with either, as before.
    const HWND mail = reinterpret_cast<HWND>(0xB0);
    const HWND tabs = reinterpret_cast<HWND>(0xC0);
    const HWND more_tabs = reinterpret_cast<HWND>(0xD0);
    const HWND unnamed = reinterpret_cast<HWND>(0xE0);
    const std::vector<QuitCandidate> browser = {
        {mail, L"Chrome_WidgetWin_1", true, false, L"Browser._crx_mail"},
        {tabs, L"Chrome_WidgetWin_1", true, false, L"Browser"},
        {more_tabs, L"Chrome_WidgetWin_1", true, false, L"BROWSER"},
        {unnamed, L"Chrome_WidgetWin_1", true, false, L""},
    };
    CHECK((WindowsToClose(browser, mail, L"browser.exe") == std::vector<HWND>{mail, unnamed}));
    CHECK((WindowsToClose(browser, tabs, L"browser.exe")
           == std::vector<HWND>{tabs, more_tabs, unnamed}));
    CHECK(WindowsToClose(browser, unnamed, L"browser.exe").size() == 4);
}

/// Force Quit ends the app's process, but never this host, another user's
/// app, a critical Windows process or Explorer, which is the shell.
void TestForceQuitRefusal() {
    CHECK(ForceQuitRefusal(42, 7, 1, 1, false, L"notepad.exe").empty());
    CHECK(!ForceQuitRefusal(7, 7, 1, 1, false, L"SolStream.exe").empty());
    CHECK(!ForceQuitRefusal(0, 7, 1, 1, false, L"").empty());
    CHECK(!ForceQuitRefusal(42, 7, 2, 1, false, L"notepad.exe").empty());
    CHECK(!ForceQuitRefusal(42, 7, 1, 1, true, L"svchost.exe").empty());
    CHECK(!ForceQuitRefusal(42, 7, 1, 1, false, L"Explorer.EXE").empty());
    CHECK(!ForceQuitRefusal(42, 7, 1, 1, false, L"ApplicationFrameHost.exe").empty());
    CHECK(ForceQuitRefusal(42, 7, 1, 1, false, L"CalculatorApp.exe").empty());
}

/// A window that can't be resized is followed when it changes its own size.
void TestOwnSize() {
    using solstream::NextOwnSize;
    using solstream::OwnSize;
    const RECT held{100, 50, 500, 350};
    const RECT grown{100, 50, 500, 600};
    const RECT moved{140, 90, 540, 390};
    solstream::OwnSizeWatch watch{true, {}, 192};
    CHECK(NextOwnSize(watch, held, held, 192) == OwnSize::None);
    CHECK(NextOwnSize(watch, moved, held, 192) == OwnSize::None);  // moved only: put back
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Taken);
    CHECK(NextOwnSize(watch, grown, grown, 192) == OwnSize::None);  // held to it from here
    // Growing in steps: not before it stops.
    CHECK(NextOwnSize(watch, RECT{100, 50, 500, 400}, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, RECT{100, 50, 500, 500}, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Taken);
    // Seen once, then back as it was: the next change is seen from the start.
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, held, held, 192) == OwnSize::None);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Changing);
    // Got onto a monitor at 100%, where Windows halves it: put back, however
    // long it is there, and its own again once it is back at 200%.
    const RECT halved{2000, 50, 2200, 200};
    CHECK(NextOwnSize(watch, halved, held, 96) == OwnSize::None);
    CHECK(NextOwnSize(watch, halved, held, 96) == OwnSize::None);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Changing);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::Taken);
    // Rounding, a window with nothing in it, and one that can be resized.
    CHECK(NextOwnSize(watch, RECT{100, 50, 502, 349}, held, 192) == OwnSize::None);
    CHECK(NextOwnSize(watch, RECT{100, 50, 100, 50}, held, 192) == OwnSize::None);
    watch.fixed = false;
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::None);
    CHECK(NextOwnSize(watch, grown, held, 192) == OwnSize::None);
}

/// The pushes a Mac lists when it proves the token, as bits: names it
/// doesn't know are ignored, and a Mac that lists none gets none of them.
void TestPushFeatures() {
    CHECK(PushFeaturesFrom("") == 0);
    CHECK(PushFeaturesFrom("title") == kPushTitle);
    CHECK(PushFeaturesFrom("title inputBlocked") == (kPushTitle | kPushInputBlocked));
    CHECK(PushFeaturesFrom("title attention") == (kPushTitle | kPushAttention));
    CHECK(PushFeaturesFrom("openURL,title") == (kPushOpenUrl | kPushTitle));
    CHECK(PushFeaturesFrom("titles attention nonsense") == kPushAttention);
    CHECK(PushFeaturesFrom("  title  ") == kPushTitle);
    CHECK(PushFeaturesFrom("windowOpened") == 64);
    CHECK(PushFeaturesFrom("title fullScreen inputBlocked windowOpened")
          == (kPushTitle | kPushFullScreen | kPushInputBlocked | kPushWindowOpened));
    CHECK(PushFeaturesFrom("windowopened") == 0);
    CHECK(PushFeaturesFrom("title displaysChanged") == (kPushTitle | kPushDisplaysChanged));
    CHECK(PushFeaturesFrom("keyboardElsewhere title") == (kPushKeyboardElsewhere | kPushTitle));
    CHECK(PushFeaturesFrom("title resized") == (kPushTitle | kPushResized));
    // The list itself is a reply, and is never pushed by that name.
    CHECK(PushFeaturesFrom("displays") == 0);
}

/// A window shown while something is streamed, as the watcher sees it: a
/// plain application window, not held, nothing excluding it.
FollowFacts PlainNewWindow() {
    FollowFacts f;
    f.top_level = true;
    f.now = 100000;
    f.shown_at = 99500;
    f.watching_since = 1;
    return f;
}

/// Which new windows go with the stream: owned by a held window, or brought to
/// the front by the Mac's press into one -- never by the process alone, never
/// after the PC's own input, and never Earshot.
void TestFollowDecision() {
    // Owned by a held window: follows whatever has the foreground.
    FollowFacts owned = PlainNewWindow();
    owned.owner_reaches_held = true;
    CHECK(DecideFollow(owned) == FollowReason::Owned);
    // A palette the app owns follows too; only rule (b) turns tool windows away.
    owned.tool_window = true;
    CHECK(DecideFollow(owned) == FollowReason::Owned);

    // Not owned, and in front, but nothing the Mac did brought it: the PC's
    // own, or the app's process alone -- which is never enough.
    FollowFacts front = PlainNewWindow();
    front.foreground = true;
    CHECK(DecideFollow(front) == FollowReason::None);
    CHECK(!NeverFollows(front));

    // In front a second after the Mac clicked in a held window: a sign-in page
    // opening in the browser that was already running.
    FollowFacts opened = PlainNewWindow();
    opened.foreground = true;
    opened.press_was_on_held = true;
    opened.mac_press_at = 99000;
    CHECK(DecideFollow(opened) == FollowReason::OpenedByMac);
    // Not yet in front: not yet, but it may still come.
    FollowFacts behind = opened;
    behind.foreground = false;
    CHECK(DecideFollow(behind) == FollowReason::None);
    CHECK(!NeverFollows(behind));
    // Too long after the press.
    FollowFacts late = opened;
    late.mac_press_at = late.now - kFollowAfterMacInputMs - 1;
    late.shown_at = late.mac_press_at + 10;
    CHECK(DecideFollow(late) == FollowReason::None);
    late.mac_press_at = late.now - kFollowAfterMacInputMs;
    CHECK(DecideFollow(late) == FollowReason::OpenedByMac);
    // Already showing before the press: the press did not open it.
    FollowFacts earlier = opened;
    earlier.shown_at = earlier.mac_press_at - 1000;
    CHECK(DecideFollow(earlier) == FollowReason::None);
    // The press went somewhere other than a held window.
    FollowFacts elsewhere = opened;
    elsewhere.press_was_on_held = false;
    CHECK(DecideFollow(elsewhere) == FollowReason::None);
    // The Mac never pressed anything.
    FollowFacts never = opened;
    never.mac_press_at = 0;
    CHECK(DecideFollow(never) == FollowReason::None);
    // A tool window or a tooltip it brought up is not a window of its own.
    FollowFacts tool = opened;
    tool.tool_window = true;
    CHECK(DecideFollow(tool) == FollowReason::None);
    FollowFacts tip = opened;
    tip.tooltip = true;
    CHECK(DecideFollow(tip) == FollowReason::None);
    CHECK(NeverFollows(tip));

    // ── Pop-ups, which the Mac must never give the keyboard ──
    CHECK(IsPopupClass(L"#32768"));
    CHECK(IsPopupClass(L"tooltips_class32"));
    CHECK(IsPopupClass(L"WindowsForms10.tooltips_class32.app.0.1"));
    CHECK(IsPopupClass(L"ComboLBox"));
    CHECK(IsPopupClass(L"Xaml_WindowedPopupClass"));
    CHECK(IsPopupClass(L"Microsoft.UI.Content.PopupWindowSiteBridge"));
    CHECK(!IsPopupClass(L"#32770"));  // a dialog: Save As, a message box
    CHECK(!IsPopupClass(L"Notepad"));
    CHECK(!IsPopupClass(L"Chrome_WidgetWin_1"));
    CHECK(IsPopupWindow(L"Notepad", WS_EX_TOOLWINDOW));
    CHECK(IsPopupWindow(L"#32768", 0));
    CHECK(!IsPopupWindow(L"#32770", WS_EX_DLGMODALFRAME | WS_EX_TOPMOST));
    // An owned pop-up still follows: the Mac is told, and leaves it alone.
    FollowFacts owned_menu = owned;
    owned_menu.tooltip = true;
    owned_menu.tool_window = true;
    CHECK(DecideFollow(owned_menu) == FollowReason::Owned);

    // ── The PC's own input ──
    // Opened by the Mac only on a PC nobody has pressed anything at for
    // kPcIdleForMacOpenMs.
    FollowFacts idle = opened;
    idle.pc_input_at = idle.now - kPcIdleForMacOpenMs - 1;
    CHECK(DecideFollow(idle) == FollowReason::OpenedByMac);
    CHECK(!PcInputRulesOut(idle));
    // A press at the PC just before the window showed, after the Mac's press.
    FollowFacts local = opened;
    local.pc_input_at = 99400;
    CHECK(DecideFollow(local) == FollowReason::None);
    CHECK(NeverFollows(local));
    // A click at the PC after the window showed: ruled out at that look.
    FollowFacts clicked_after = opened;
    clicked_after.pc_input_at = 99800;
    CHECK(DecideFollow(clicked_after) == FollowReason::None);
    CHECK(NeverFollows(clicked_after));
    // Something started at the PC BEFORE the Mac's press, its window showing
    // just after it: ruled out by the PC not being idle.
    FollowFacts launched = opened;
    launched.pc_input_at = launched.mac_press_at - 3000;
    CHECK(DecideFollow(launched) == FollowReason::None);
    CHECK(NeverFollows(launched));
    launched.pc_input_at = launched.now - kPcIdleForMacOpenMs;
    CHECK(DecideFollow(launched) == FollowReason::None);
    // A window ruled out is dropped at that look -- NeverFollows says so for
    // every case above -- so no later look, with the PC gone quiet and the
    // rule satisfied on paper, can let it follow this sighting.
    FollowFacts quiet_again = clicked_after;
    quiet_again.pc_input_at = 0;
    CHECK(DecideFollow(quiet_again) == FollowReason::OpenedByMac);
    CHECK(NeverFollows(clicked_after) && NeverFollows(launched) && NeverFollows(local));

    // Not until the PC has been heard for kPcIdleForMacOpenMs, and never when
    // it is not heard at all: a quiet PC nobody listened to says nothing.
    FollowFacts just_started = opened;
    just_started.watching_since = just_started.now - kPcIdleForMacOpenMs + 1;
    CHECK(DecideFollow(just_started) == FollowReason::None);
    CHECK(NeverFollows(just_started));
    just_started.watching_since = just_started.now - kPcIdleForMacOpenMs;
    CHECK(DecideFollow(just_started) == FollowReason::OpenedByMac);
    FollowFacts deaf = opened;
    deaf.watching_since = 0;
    CHECK(DecideFollow(deaf) == FollowReason::None);
    CHECK(PcInputRulesOut(deaf));

    // Owned windows follow whatever the PC's own hand did, and whether or not
    // it is heard: the Mac's Save As must not be left where nobody sees it.
    for (const uint64_t at : {99300ull, 99600ull, 100000ull}) {
        FollowFacts owned_busy = owned;
        owned_busy.pc_input_at = at;
        CHECK(DecideFollow(owned_busy) == FollowReason::Owned);
        CHECK(!NeverFollows(owned_busy));
        owned_busy.watching_since = 0;
        CHECK(DecideFollow(owned_busy) == FollowReason::Owned);
    }

    // What counts as a press at the PC: anything not marked as the Mac's --
    // a device or none, since a touchpad, pen, touch and the on-screen
    // keyboard have none -- and only presses, not movement.
    {
        const auto mouse = [](USHORT flags, ULONG extra, bool device) {
            RAWINPUT raw{};
            raw.header.dwType = RIM_TYPEMOUSE;
            raw.header.hDevice = device ? reinterpret_cast<HANDLE>(static_cast<uintptr_t>(0x10045))
                                        : nullptr;
            raw.data.mouse.usButtonFlags = flags;
            raw.data.mouse.ulExtraInformation = extra;
            return raw;
        };
        const auto key = [](USHORT flags, ULONG extra) {
            RAWINPUT raw{};
            raw.header.dwType = RIM_TYPEKEYBOARD;
            raw.data.keyboard.Flags = flags;
            raw.data.keyboard.ExtraInformation = extra;
            return raw;
        };
        // The Mac's, tagged: never, whatever it is.
        CHECK(!IsPcPress(mouse(RI_MOUSE_LEFT_BUTTON_DOWN, kMacInputSignature, false)));
        CHECK(!IsPcPress(key(RI_KEY_MAKE, kMacInputSignature)));
        CHECK(!IsPcPress(mouse(RI_MOUSE_WHEEL, kMacInputSignature, true)));
        // Untagged with no device -- a touchpad tap, the on-screen keyboard:
        // the PC is in use.
        CHECK(IsPcPress(mouse(RI_MOUSE_LEFT_BUTTON_DOWN, 0, false)));
        CHECK(IsPcPress(key(RI_KEY_MAKE, 0)));
        CHECK(IsPcPress(mouse(RI_MOUSE_RIGHT_BUTTON_DOWN, 7, true)));
        CHECK(IsPcPress(mouse(RI_MOUSE_WHEEL, 0, true)));
        CHECK(IsPcPress(mouse(RI_MOUSE_HWHEEL, 0, true)));
        CHECK(IsPcPress(mouse(RI_MOUSE_BUTTON_4_DOWN, 0, true)));
        CHECK(IsPcPress(key(RI_KEY_E0, 0)));
        // Movement and releases are not presses.
        CHECK(!IsPcPress(mouse(0, 0, true)));
        CHECK(!IsPcPress(mouse(RI_MOUSE_LEFT_BUTTON_UP, 0, true)));
        CHECK(!IsPcPress(key(RI_KEY_BREAK, 0)));
        CHECK(!MousePresses(0));
        RAWINPUT hid{};
        hid.header.dwType = RIM_TYPEHID;
        CHECK(!IsPcPress(hid));

        // The Mac's pointer moving, and its tagged clicks, after a press at
        // the PC do not hide that press.
        uint64_t pc_at = 0;
        const struct { uint64_t at; RAWINPUT raw; } events[] = {
            {99300, mouse(RI_MOUSE_LEFT_BUTTON_DOWN, 0, true)},
            {99350, mouse(0, kMacInputSignature, false)},
            {99400, mouse(RI_MOUSE_LEFT_BUTTON_DOWN, kMacInputSignature, false)},
            {99600, mouse(0, 0, true)},
            {99900, key(RI_KEY_MAKE, kMacInputSignature)},
        };
        for (const auto& event : events) {
            if (IsPcPress(event.raw)) {
                pc_at = event.at;
            }
        }
        CHECK(pc_at == 99300);
        FollowFacts moved = opened;
        moved.pc_input_at = pc_at;
        CHECK(DecideFollow(moved) == FollowReason::None);
    }

    // Game controllers: a packet number that moves, on a pad in use.
    {
        PadSlot slot;
        XINPUT_STATE state{};
        state.dwPacketNumber = 10;
        CHECK(!PadUsed(slot, true, state));          // first seen: nothing to compare
        CHECK(!PadUsed(slot, true, state));          // the same packet
        state.dwPacketNumber = 11;
        state.Gamepad.wButtons = XINPUT_GAMEPAD_A;
        CHECK(PadUsed(slot, true, state));           // A went down
        state.dwPacketNumber = 12;
        state.Gamepad.wButtons = 0;
        CHECK(PadUsed(slot, true, state));           // and came up
        state.dwPacketNumber = 13;
        state.Gamepad.sThumbLX = 300;                // a resting stick drifting
        CHECK(!PadUsed(slot, true, state));
        state.dwPacketNumber = 14;
        state.Gamepad.sThumbLX = 20000;              // pushed
        CHECK(PadUsed(slot, true, state));
        state.dwPacketNumber = 15;
        state.Gamepad.sThumbLX = 0;
        state.Gamepad.bRightTrigger = 200;           // a trigger pulled
        CHECK(PadUsed(slot, true, state));
        // Gone, then back with a new packet: says nothing until it changes.
        CHECK(!PadUsed(slot, false, state));
        state.dwPacketNumber = 99;
        CHECK(!PadUsed(slot, true, state));
        CHECK(PadAtRest(XINPUT_GAMEPAD{}));
    }

    // The shell and tooltips are turned away only when nothing owns them:
    // an owned one is Windows saying it belongs to the application.
    FollowFacts owned_tip = owned;
    owned_tip.tooltip = true;
    CHECK(DecideFollow(owned_tip) == FollowReason::Owned);
    CHECK(!NeverFollows(owned_tip));
    FollowFacts owned_shell = owned;
    owned_shell.shell = true;
    CHECK(DecideFollow(owned_shell) == FollowReason::Owned);

    // Never these, whatever opened them.
    const auto refused = [](FollowFacts f) {
        CHECK(DecideFollow(f) == FollowReason::None);
        CHECK(NeverFollows(f));
    };
    FollowFacts ear = opened;
    ear.owner_reaches_held = true;
    ear.earshot = true;
    refused(ear);
    FollowFacts shell = opened;
    shell.shell = true;
    refused(shell);
    FollowFacts self = owned;
    self.own_process = true;
    refused(self);
    FollowFacts held = opened;
    held.held = true;
    refused(held);
    FollowFacts hidden = owned;
    hidden.top_level = false;
    CHECK(DecideFollow(hidden) == FollowReason::None);

    // Earshot by its image, in any case; Start, search and the switcher by
    // their process or their class.
    CHECK(IsEarshotImage(L"C:\\Program Files\\Earshot\\Earshot.exe"));
    CHECK(IsEarshotImage(L"C:\\Users\\me\\AppData\\Local\\EARSHOT-beta\\app.exe"));
    CHECK(!IsEarshotImage(L"C:\\Windows\\notepad.exe"));
    CHECK(!IsEarshotImage(L""));
    CHECK(IsShellImage(L"C:\\Windows\\SystemApps\\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\\StartMenuExperienceHost.exe"));
    CHECK(IsShellImage(L"SearchHost.exe"));
    CHECK(!IsShellImage(L"C:\\Windows\\explorer.exe"));
    CHECK(!IsShellImage(L""));
    CHECK(IsShellClass(L"Shell_TrayWnd"));
    CHECK(IsShellClass(L"XamlExplorerHostIslandWindow"));
    CHECK(!IsShellClass(L"Chrome_WidgetWin_1"));
    CHECK(IsTooltipClass(L"tooltips_class32"));
    CHECK(IsTooltipClass(L"HwndWrapper[App;;ToolTip]"));
    CHECK(!IsTooltipClass(L"#32770"));

    // A menu over its window is in its picture; one hanging off the edge is not.
    const RECT parent{0, 0, 800, 600};
    CHECK(WhollyInside(RECT{10, 10, 200, 300}, parent));
    CHECK(WhollyInside(parent, parent));
    CHECK(!WhollyInside(RECT{700, 10, 900, 300}, parent));
}

/// Only web and mail links cross to the Mac, and only ones nothing could
/// read as more than a link.
void TestForwardableLinks() {
    CHECK(IsForwardableLink("https://example.com/a?b=c#d"));
    CHECK(IsForwardableLink("HTTP://example.com"));
    CHECK(IsForwardableLink("mailto:someone@example.com?subject=Hi"));
    CHECK(!IsForwardableLink(""));
    CHECK(!IsForwardableLink("https://"));
    CHECK(!IsForwardableLink("mailto:"));
    CHECK(!IsForwardableLink("file:///C:/Windows/System32/calc.exe"));
    CHECK(!IsForwardableLink("javascript:alert(1)"));
    CHECK(!IsForwardableLink("ms-settings:display"));
    CHECK(!IsForwardableLink("https//example.com"));
    CHECK(!IsForwardableLink("https://example.com/a b"));
    CHECK(!IsForwardableLink("https://example.com/\nx"));
    CHECK(!IsForwardableLink("https://example.com/" + std::string(8200, 'a')));
    // As an address bar takes it: a space inside encoded, the ends trimmed,
    // line breaks and tabs dropped.
    CHECK(CleanLink("https://example.com/a b c") == "https://example.com/a%20b%20c");
    CHECK(IsForwardableLink(CleanLink("https://example.com/a b")));
    CHECK(CleanLink("  https://example.com/page \r\n") == "https://example.com/page");
    CHECK(CleanLink("https://exam\nple.com/\ta") == "https://example.com/a");
    CHECK(CleanLink("mailto:a@b?subject=a b") == "mailto:a@b?subject=a%20b");
    CHECK(CleanLink("https://example.com/a%20b") == "https://example.com/a%20b");
    CHECK(CleanLink("").empty() && CleanLink("   ").empty());
    // The scheme in any case: a "Mailto:" with no Mac must not go to Edge,
    // which hands it straight back.
    CHECK(IsMailLink("mailto:a@b") && IsMailLink("Mailto:a@b") && IsMailLink("MAILTO:a@b"));
    CHECK(!IsMailLink("mailto") && !IsMailLink("https://mailto:x") && !IsMailLink(""));
    CHECK(IsWebLink("https://x") && IsWebLink("HtTp://x") && !IsWebLink("httpx://x"));
    CHECK(!IsWebLink("file:///C:/x") && !IsWebLink("https") && !IsWebLink("mailto:x"));
}

/// A paired Mac can't fill the PC's disk: no file over 8 GB, and none that
/// would leave less than 2 GB free.
void TestUploadRefusal() {
    const unsigned long long gb = 1024ull * 1024 * 1024;
    CHECK(UploadRefusal(100, 500 * gb).empty());
    CHECK(UploadRefusal(kMaxUploadBytes, 500 * gb).empty());
    CHECK(!UploadRefusal(kMaxUploadBytes + 1, 500 * gb).empty());
    CHECK(UploadRefusal(gb, 3 * gb).empty());
    CHECK(!UploadRefusal(gb + 1, 3 * gb).empty());
    CHECK(!UploadRefusal(1, gb).empty());
    CHECK(!UploadRefusal(0, 0).empty());
}

/// The pairing token, encrypted for this account: made once and read back the
/// same, a plain one from before moved in and its plain file gone, and an
/// unreadable one set aside for a new token rather than read as garbage.
void TestTokenStore() {
    wchar_t base[MAX_PATH] = {0};
    GetEnvironmentVariableW(L"LOCALAPPDATA", base, MAX_PATH);
    const std::wstring folder = std::wstring(base) + L"\\TokenStore";
    CreateDirectoryW(folder.c_str(), nullptr);
    const std::wstring plain = folder + L"\\agent.token";
    const std::wstring sealed = folder + L"\\agent.token.dpapi";
    auto exists = [](const std::wstring& path) {
        return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
    };

    // Round trip, and the blob holds no copy of the token in the clear.
    std::string blob, back;
    CHECK(ProtectToken("0123456789abcdef0123456789abcdef", blob));
    CHECK(blob.find("0123456789abcdef") == std::string::npos);
    CHECK(UnprotectToken(blob, back) && back == "0123456789abcdef0123456789abcdef");
    CHECK(!UnprotectToken("not a blob at all", back));

    // Made the first time, encrypted, and the same the next.
    const std::string made = LoadOrCreateToken(folder);
    CHECK(made.size() == 32 && IsTokenText(made));
    CHECK(exists(sealed) && !exists(plain));
    CHECK(LoadOrCreateToken(folder) == made);

    // A plain token from before is moved in, and its file goes.
    DeleteFileW(sealed.c_str());
    CHECK(WriteWholeFile(plain, "fedcba9876543210fedcba9876543210\r\n"));
    CHECK(LoadOrCreateToken(folder) == "fedcba9876543210fedcba9876543210");
    CHECK(exists(sealed) && !exists(plain));
    CHECK(LoadOrCreateToken(folder) == "fedcba9876543210fedcba9876543210");

    // Damaged, and only asked what the token is: nothing answered, and the
    // file, which may be fine in another session, left exactly as it was.
    CHECK(WriteWholeFile(sealed, "damaged"));
    auto set_aside = [&sealed] {
        WIN32_FIND_DATAW aside{};
        HANDLE any = FindFirstFileW((sealed + L".unreadable-*").c_str(), &aside);
        if (any == INVALID_HANDLE_VALUE) {
            return false;
        }
        FindClose(any);
        return true;
    };
    const bool aside_before = set_aside();
    CHECK(LoadOrCreateToken(folder, false).empty());
    std::string untouched;
    CHECK(ReadSmallFile(sealed, 4096, untouched) && untouched == "damaged");
    CHECK(set_aside() == aside_before && !exists(plain));

    // Damaged: set aside, not read as a token, and a new one made.
    const std::string fresh = LoadOrCreateToken(folder);
    CHECK(IsTokenText(fresh) && fresh != "fedcba9876543210fedcba9876543210");
    WIN32_FIND_DATAW found{};
    HANDLE search = FindFirstFileW((sealed + L".unreadable-*").c_str(), &found);
    CHECK(search != INVALID_HANDLE_VALUE);
    if (search != INVALID_HANDLE_VALUE) {
        FindClose(search);
    }

    CHECK(!IsTokenText("short"));
    CHECK(!IsTokenText("has a space in it, sadly"));
    CHECK(IsTokenText("ABCDEF0123456789-old-style"));
}

/// The small decisions main.cpp makes (agent_rules.h).
void TestAgentRules() {
    using namespace solstream;
    // An installed host listens on every interface unless told where to, and
    // told loopback is told.
    CHECK(ListenAddress(true, false, "127.0.0.1") == "0.0.0.0");
    CHECK(ListenAddress(true, true, "127.0.0.1") == "127.0.0.1");
    CHECK(ListenAddress(true, true, "100.64.0.7") == "100.64.0.7");
    CHECK(ListenAddress(true, true, "0.0.0.0") == "0.0.0.0");
    CHECK(ListenAddress(false, false, "127.0.0.1") == "127.0.0.1");
    CHECK(ListenAddress(false, true, "192.168.1.20") == "192.168.1.20");
    // Its port taken: worth a wait, unless somebody is there to be told.
    CHECK(solstream::PortPatience(true, false) == 150);
    CHECK(solstream::PortPatience(true, true) == 150);
    CHECK(solstream::PortPatience(false, true) == 15);
    CHECK(solstream::PortPatience(false, false) == 0);

    // Discovery is answered only where the control socket can be reached.
    CHECK(AnswersDiscovery("0.0.0.0", "192.168.1.20"));
    CHECK(AnswersDiscovery("0.0.0.0", ""));
    CHECK(!AnswersDiscovery("127.0.0.1", "192.168.1.20"));
    CHECK(!AnswersDiscovery("127.0.0.1", ""));
    CHECK(AnswersDiscovery("192.168.1.20", "192.168.1.20"));
    CHECK(!AnswersDiscovery("100.64.0.7", "192.168.1.20"));
    // Windows would not say which address: answered, as it always was.
    CHECK(AnswersDiscovery("192.168.1.20", ""));

    // A launch is not answered with a stream window the Mac itself clicked
    // into since asking; one that came forward on its own still is.
    CHECK(ForegroundIsMacsOwnDoing(true, 5200, 5000));
    CHECK(ForegroundIsMacsOwnDoing(true, 5000, 5000));
    CHECK(!ForegroundIsMacsOwnDoing(true, 4900, 5000));
    CHECK(!ForegroundIsMacsOwnDoing(true, 0, 5000));
    CHECK(!ForegroundIsMacsOwnDoing(false, 5200, 5000));

    // A Store application's window is not held back for a match by process
    // that cannot come; one whose process is known, a splash screen, and any
    // shortcut's, waits.
    using solstream::LaunchSettleMs;
    CHECK(LaunchSettleMs(true, 0, WS_OVERLAPPEDWINDOW | WS_VISIBLE) == 500);
    CHECK(LaunchSettleMs(true, 0, WS_POPUP | WS_VISIBLE) == 3000);
    CHECK(LaunchSettleMs(true, 0, WS_POPUP | WS_BORDER) == 3000);
    CHECK(LaunchSettleMs(true, 0, 0) == 3000);
    CHECK(LaunchSettleMs(true, 4711, WS_OVERLAPPEDWINDOW) == 3000);
    CHECK(LaunchSettleMs(false, 0, WS_OVERLAPPEDWINDOW) == 3000);
    CHECK(LaunchSettleMs(false, 4711, WS_OVERLAPPEDWINDOW) == 3000);

    // Asked again for an application whose administrator prompt is still up:
    // answered at once, not started again behind it. Any other application,
    // one whose prompt was answered, and one waited on too long start anew.
    CHECK(LaunchStillWaiting(true, true, false, 12000));
    CHECK(!LaunchStillWaiting(false, true, false, 12000));
    CHECK(!LaunchStillWaiting(true, false, false, 12000));
    CHECK(!LaunchStillWaiting(true, true, true, 12000));
    CHECK(LaunchStillWaiting(true, true, false, kWaitingLaunchRememberedMs - 1));
    CHECK(!LaunchStillWaiting(true, true, false, kWaitingLaunchRememberedMs));

    // Lines any connection can cause: the first always written, twenty in ten
    // seconds, the rest counted and said with the next one that is.
    {
        LogBudget budget;
        unsigned missed = 99;
        CHECK(budget.Spend(1000, missed) && missed == 0);
        for (int i = 1; i < 20; ++i) {
            CHECK(budget.Spend(1000 + i, missed) && missed == 0);
        }
        for (int i = 0; i < 500; ++i) {
            CHECK(!budget.Spend(2000 + i, missed));
        }
        CHECK(!budget.Spend(10999, missed));
        CHECK(budget.Spend(11000, missed) && missed == 501);
        CHECK(budget.Spend(11001, missed) && missed == 0);
        // A quiet host is never limited, whenever it started counting.
        LogBudget quiet;
        for (uint64_t now = 0; now < 600000; now += 1000) {
            CHECK(quiet.Spend(now, missed) && missed == 0);
        }
    }
}

/// Of two shortcuts by one name the same is listed however they were found and
/// whatever else is installed. Enough others that a sort moves equal names.
void TestAppOrder() {
    struct App {
        std::string name;
        std::wstring path;
    };
    const App all_users{"Paint", L"C:\\ProgramData\\Start\\Paint.lnk"};
    const App personal{"paint", L"C:\\Users\\me\\Start\\Paint.lnk"};
    for (int others = 0; others < 200; ++others) {
        for (const bool personal_first : {false, true}) {
            std::vector<App> apps;
            apps.push_back(personal_first ? personal : all_users);
            for (int i = 0; i < others; ++i) {
                const int n = (i * 7919) % 211;
                apps.push_back({"App " + std::to_string(n), L"C:\\" + std::to_wstring(n) + L".lnk"});
            }
            apps.push_back(personal_first ? all_users : personal);
            SortAndKeepOneOfEach(apps);
            CHECK(apps.size() == static_cast<size_t>(others) + 1);
            CHECK(apps.back().path == all_users.path);
        }
    }
}

/// A file sent to the Mac: offered by path, fetched only by its offer's
/// number, a chunk at a time, and closed after its last chunk. Folders and
/// missing files are refused with a reason a person can act on.
void TestFileOffers() {
    wchar_t base[MAX_PATH] = {0};
    GetEnvironmentVariableW(L"LOCALAPPDATA", base, MAX_PATH);
    const std::wstring folder = std::wstring(base) + L"\\Offers";
    CreateDirectoryW(folder.c_str(), nullptr);
    const std::wstring file = folder + L"\\report.txt";
    std::string body(kTransferChunkBytes + 10, 'r');
    CHECK(WriteWholeFile(file, body));

    std::string error;
    CHECK(AddFileOffer(folder, error) == 0 && error.find("folder") != std::string::npos);
    CHECK(AddFileOffer(folder + L"\\missing.txt", error) == 0 && !error.empty());

    const uint64_t id = AddFileOffer(file, error);
    CHECK(id != 0 && error.empty());
    const std::string offer = FileOfferJson(id);
    CHECK(offer.find("\"name\":\"report.txt\"") != std::string::npos);
    CHECK(offer.find("\"size\":" + std::to_string(body.size())) != std::string::npos);

    // Only by number, and only within the file.
    CHECK(DownloadJson(static_cast<long long>(id) + 1000, 0).find("\"ok\":false") != std::string::npos);
    CHECK(DownloadJson(static_cast<long long>(id), -1).find("\"ok\":false") != std::string::npos);
    CHECK(DownloadJson(static_cast<long long>(id), static_cast<long long>(body.size()))
              .find("\"ok\":false") != std::string::npos);

    std::string fetched;
    long long offset = 0;
    for (int chunk = 0; chunk < 4 && offset < static_cast<long long>(body.size()); ++chunk) {
        const std::string reply = DownloadJson(static_cast<long long>(id), offset);
        CHECK(reply.find("\"ok\":true") != std::string::npos);
        // Base64 holds no quote, so the field ends at the next one.
        const size_t from = reply.find("\"data\":\"");
        CHECK(from != std::string::npos);
        const std::string data = from == std::string::npos
            ? std::string() : reply.substr(from + 8, reply.find('"', from + 8) - (from + 8));
        std::vector<unsigned char> bytes;
        CHECK(Base64Decode(data, bytes));
        fetched.append(bytes.begin(), bytes.end());
        offset += static_cast<long long>(bytes.size());
    }
    CHECK(fetched == body);
    // The last chunk closed the offer, but can be asked for again: its answer
    // may have been lost.
    static unsigned long long clock_ms;
    clock_ms = GetTickCount64();
    SetOfferClock([]() -> unsigned long long { return clock_ms; });
    CHECK(FileOfferJson(id).empty());
    CHECK(DownloadJson(static_cast<long long>(id), kTransferChunkBytes).find("\"ok\":true")
          != std::string::npos);
    // Then from the start, which takes as long as it takes.
    clock_ms += 25 * 60 * 1000;
    CHECK(DownloadJson(static_cast<long long>(id), 0).find("\"ok\":true") != std::string::npos);
    CHECK(!FileOfferJson(id).empty());
    clock_ms += 25 * 60 * 1000;
    CHECK(DownloadJson(static_cast<long long>(id), kTransferChunkBytes).find("\"ok\":true")
          != std::string::npos);
    clock_ms += 31 * 60 * 1000;
    CHECK(DownloadJson(static_cast<long long>(id), kTransferChunkBytes).find("\"ok\":false")
          != std::string::npos);

    // Fifteen the Mac quit on run out, though later ones go on being fetched;
    // those queued behind the one being fetched do not, and one fetched whole
    // holds no slot.
    {
        std::vector<uint64_t> left;
        for (int i = 0; i < 15; ++i) {
            left.push_back(AddFileOffer(file, error));
            CHECK(left.back() != 0);
        }
        const uint64_t large = AddFileOffer(file, error);
        CHECK(large != 0);
        bool no_room = false;
        CHECK(AddFileOffer(file, error, &no_room) == 0 && no_room);
        clock_ms += 20 * 60 * 1000;
        CHECK(DownloadJson(static_cast<long long>(large), 0).find("\"ok\":true") != std::string::npos);
        clock_ms += 20 * 60 * 1000;
        CHECK(DownloadJson(static_cast<long long>(large), 0).find("\"ok\":true") != std::string::npos);
        std::vector<uint64_t> queued;
        for (int i = 0; i < 15; ++i) {
            queued.push_back(AddFileOffer(file, error));
            CHECK(queued.back() != 0);
        }
        CHECK(FileOfferJson(left.front()).empty() && FileOfferJson(left.back()).empty());
        for (int i = 0; i < 3; ++i) {
            clock_ms += 20 * 60 * 1000;
            CHECK(DownloadJson(static_cast<long long>(large), 0).find("\"ok\":true")
                  != std::string::npos);
        }
        CHECK(!FileOfferJson(queued.back()).empty());
        CHECK(DownloadJson(static_cast<long long>(large), kTransferChunkBytes).find("\"ok\":true")
              != std::string::npos);
        const uint64_t next = AddFileOffer(file, error);
        CHECK(next != 0);
        ForgetFileOffer(next);
        for (const uint64_t offered : queued) {
            ForgetFileOffer(offered);
        }
    }
    SetOfferClock(nullptr);

    // An empty file is one empty chunk.
    const std::wstring empty = folder + L"\\empty.txt";
    CHECK(WriteWholeFile(empty, ""));
    const uint64_t none = AddFileOffer(empty, error);
    CHECK(none != 0);
    CHECK(DownloadJson(static_cast<long long>(none), 0).find("\"ok\":true") != std::string::npos);

    // Saved over since it was offered, same size: refused, and the offer
    // withdrawn. Then swapped for another file: the same.
    const uint64_t saved = AddFileOffer(file, error);
    CHECK(saved != 0);
    {
        HANDLE handle = CreateFileW(file.c_str(), FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ, nullptr,
                                    OPEN_EXISTING, 0, nullptr);
        CHECK(handle != INVALID_HANDLE_VALUE);
        FILETIME later{};
        GetFileTime(handle, nullptr, nullptr, &later);
        later.dwHighDateTime += 1;
        CHECK(SetFileTime(handle, nullptr, nullptr, &later));
        CloseHandle(handle);
    }
    CHECK(DownloadJson(static_cast<long long>(saved), 0).find("changed") != std::string::npos);
    CHECK(FileOfferJson(saved).empty());
    const uint64_t swapped = AddFileOffer(file, error);
    CHECK(swapped != 0);
    const std::wstring other = folder + L"\\other.txt";
    CHECK(WriteWholeFile(other, body));
    CHECK(MoveFileExW(other.c_str(), file.c_str(), MOVEFILE_REPLACE_EXISTING));
    CHECK(DownloadJson(static_cast<long long>(swapped), 0).find("changed") != std::string::npos);
    CHECK(FileOfferJson(swapped).empty());
    // Gone: withdrawn too.
    const std::wstring doomed = folder + L"\\doomed.txt";
    CHECK(WriteWholeFile(doomed, "x"));
    const uint64_t gone = AddFileOffer(doomed, error);
    CHECK(gone != 0 && DeleteFileW(doomed.c_str()));
    CHECK(DownloadJson(static_cast<long long>(gone), 0).find("\"ok\":false") != std::string::npos);
    CHECK(FileOfferJson(gone).empty());
    // The cap says so.
    bool full = true;
    CHECK(AddFileOffer(folder, error, &full) == 0 && !full);

    // Forgotten -- the Mac gave up -- and gone at once.
    const uint64_t dropped = AddFileOffer(file, error);
    CHECK(dropped != 0);
    ForgetFileOffer(dropped);
    CHECK(FileOfferJson(dropped).empty());
    CHECK(DownloadJson(static_cast<long long>(dropped), 0).find("\"ok\":false") != std::string::npos);

    CHECK(PushFeaturesFrom("fileOffer") == kPushFileOffer);
    CHECK(PushFeaturesFrom("title fullScreen") == (kPushTitle | kPushFullScreen));
}

// ── Tailscale ────────────────────────────────────────────────────────────────

/// 100.64.0.0/10 is where Tailscale's addresses are, but other VPNs hand out
/// addresses there too; only Tailscale's own adapter counts.
void TestTailscaleAdapter() {
    CHECK(IsTailscaleAdapter(L"Tailscale", L"Tailscale Tunnel", false));
    // Renamed, but still described as itself.
    CHECK(IsTailscaleAdapter(L"Ethernet 4", L"Tailscale Tunnel", false));
    // Named nothing like it, but carrying one of its addresses.
    CHECK(IsTailscaleAdapter(L"vpn", L"Wintun Userspace Tunnel", true));
    CHECK(!IsTailscaleAdapter(L"CloudflareWARP", L"Cloudflare WARP Interface Tunnel", false));
    CHECK(!IsTailscaleAdapter(L"wt0", L"WireGuard Tunnel", false));
    CHECK(!IsTailscaleAdapter(L"Ethernet", L"Realtek PCIe GbE Family Controller", false));

    unsigned char address[16] = {0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0, 0xab, 0x12,
                                 0, 0, 0, 0, 0, 0, 0, 1};
    CHECK(IsTailscaleIpv6(address));
    // The next /48 along.
    address[5] = 0xe1;
    CHECK(!IsTailscaleIpv6(address));
    // Any other unique-local address.
    const unsigned char other[16] = {0xfd, 0x12, 0x34, 0x56, 0x78, 0x9a, 0, 0,
                                     0, 0, 0, 0, 0, 0, 0, 1};
    CHECK(!IsTailscaleIpv6(other));
}

/// The address in the window is the home network's while a VPN carries
/// everything, not the VPN's, which no Mac at home can reach.
void TestPickLanAddress() {
    const LanAdapter ethernet{{"192.168.1.20"}, true, true, true, false, true, 25};
    const LanAdapter wifi{{"192.168.1.30"}, true, true, true, false, true, 45};
    // WireGuard's tunnel, and OpenVPN's, which says it is Ethernet.
    const LanAdapter wireguard{{"10.8.0.2"}, true, false, false, false, true, 5};
    const LanAdapter tap{{"10.9.0.6"}, true, true, false, false, true, 5};
    const LanAdapter wsl{{"172.28.0.1"}, true, true, false, true, false, 15};

    CHECK(PickLanAddress({wireguard, ethernet}, "10.8.0.2") == "192.168.1.20");
    CHECK(PickLanAddress({tap, ethernet}, "10.9.0.6") == "192.168.1.20");
    CHECK(PickLanAddress({tap, wifi, ethernet}, "10.9.0.6") == "192.168.1.20");
    // No VPN: the one Windows leaves by, whatever the metrics say.
    CHECK(PickLanAddress({ethernet, wifi, wsl}, "192.168.1.30") == "192.168.1.30");
    // Hyper-V's switch over the card has the address then; one with no way
    // out is WSL's or Docker's.
    const LanAdapter over_card{{"192.168.1.40"}, true, true, false, true, true, 25};
    CHECK(PickLanAddress({wsl, over_card, tap}, "10.9.0.6") == "192.168.1.40");
    CHECK(PickLanAddress({over_card, ethernet}, "192.168.1.40") == "192.168.1.20");
    // Unplugged, no gateway, or DHCP silent: not the network a Mac is on.
    LanAdapter off = ethernet;
    off.up = false;
    LanAdapter alone = ethernet;
    alone.gateway = false;
    LanAdapter silent = ethernet;
    silent.addresses = {"169.254.10.2"};
    CHECK(PickLanAddress({off, alone, silent, wifi}, "10.8.0.2") == "192.168.1.30");
    // A card with two addresses: the one Windows uses, or past a VPN the
    // first that is one.
    LanAdapter two = ethernet;
    two.addresses = {"169.254.10.2", "10.0.0.5", "192.168.1.20"};
    CHECK(PickLanAddress({two}, "192.168.1.20") == "192.168.1.20");
    CHECK(PickLanAddress({wireguard, two}, "10.8.0.2") == "10.0.0.5");
    // Nothing better: what Windows said.
    CHECK(PickLanAddress({off, wireguard}, "10.8.0.2") == "10.8.0.2");
    CHECK(PickLanAddress({}, "").empty());
}

/// The choice among adapters, which the checks above don't reach: a WARP or
/// NetBird address listed first, or an address of Tailscale's on some other
/// adapter, must never be taken for Tailscale's.
void TestPickTailscaleAddress() {
    using Ipv4 = std::array<unsigned char, 4>;
    using Ipv6 = std::array<unsigned char, 16>;
    const Ipv6 tailscale_v6{0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0, 0xab, 0x12,
                            0, 0, 0, 0, 0x4f, 0x01, 0x22, 0x07};
    const Ipv6 link_local{0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x5d, 0x1c, 0x22, 0xa7, 0, 0, 0, 0x12};
    const Ipv6 warp_v6{0x26, 0x06, 0x47, 0x00, 0x01, 0x10, 0x8a, 0x36,
                       0, 0, 0, 0, 0, 0, 0, 0x02};

    // What each one looks like on a PC: Tailscale's tunnel, Cloudflare WARP
    // (which hands out 100.96.0.0/12 now), NetBird's WireGuard tunnel, and an
    // ordinary network card.
    const NetworkAdapter tailscale{L"Tailscale", L"Tailscale Tunnel", true,
                                   {Ipv4{100, 101, 102, 103}}, {tailscale_v6, link_local}};
    const NetworkAdapter warp{L"CloudflareWARP", L"Cloudflare WARP Interface Tunnel", true,
                              {Ipv4{100, 96, 0, 2}}, {warp_v6, link_local}};
    const NetworkAdapter netbird{L"wt0", L"WireGuard Tunnel", true, {Ipv4{100, 92, 14, 7}},
                                 {link_local}};
    const NetworkAdapter ethernet{L"Ethernet", L"Realtek PCIe GbE Family Controller", true,
                                  {Ipv4{192, 168, 1, 20}}, {link_local}};

    // Tailscale's own, past the others listed ahead of it.
    CHECK(PickTailscaleAddress({ethernet, warp, netbird, tailscale}) == L"100.101.102.103");
    CHECK(PickTailscaleAddress({tailscale, warp}) == L"100.101.102.103");
    // Without it, no address is Tailscale's, whatever range it is in.
    CHECK(PickTailscaleAddress({ethernet, warp}).empty());
    CHECK(PickTailscaleAddress({netbird}).empty());
    CHECK(PickTailscaleAddress({warp, netbird, ethernet}).empty());
    CHECK(PickTailscaleAddress({}).empty());

    // Tailscale's IPv6 prefix on one adapter says nothing about another's
    // 100.x, before it in the list or after.
    const NetworkAdapter v6_only{L"vpn", L"Wintun Userspace Tunnel", true, {}, {tailscale_v6}};
    CHECK(PickTailscaleAddress({v6_only, warp}).empty());
    CHECK(PickTailscaleAddress({warp, v6_only}).empty());
    // On the adapter itself it does: Tailscale's tunnel under another name.
    const NetworkAdapter renamed{L"vpn", L"Wintun Userspace Tunnel", true,
                                 {Ipv4{100, 70, 1, 2}}, {tailscale_v6}};
    CHECK(PickTailscaleAddress({warp, renamed}) == L"100.70.1.2");

    // Down is not connected.
    NetworkAdapter down = tailscale;
    down.up = false;
    CHECK(PickTailscaleAddress({down}).empty());
    CHECK(PickTailscaleAddress({down, warp}).empty());

    // Tailscale's adapter, but only with an address outside the range -- one
    // Windows gave it while it comes up -- and then with one inside it.
    NetworkAdapter starting{L"Tailscale", L"Tailscale Tunnel", true,
                            {Ipv4{169, 254, 83, 107}}, {}};
    CHECK(PickTailscaleAddress({starting}).empty());
    starting.ipv4.push_back(Ipv4{100, 64, 0, 1});
    CHECK(PickTailscaleAddress({starting}) == L"100.64.0.1");

    // The /10's edges.
    for (const Ipv4& outside :
         {Ipv4{100, 63, 255, 255}, Ipv4{100, 128, 0, 0}, Ipv4{101, 64, 0, 1}}) {
        CHECK(PickTailscaleAddress(
                  {NetworkAdapter{L"Tailscale", L"Tailscale Tunnel", true, {outside}, {}}})
                  .empty());
    }
    CHECK(PickTailscaleAddress({NetworkAdapter{L"Tailscale", L"Tailscale Tunnel", true,
                                               {Ipv4{100, 127, 255, 254}}, {}}})
          == L"100.127.255.254");
}

// ── The clipboard ────────────────────────────────────────────────────────────
//
// Here because this is the one C++ test program. Nothing below touches the real
// clipboard: under Wine on a Mac, that is the Mac's own.

/// Global memory holding `size` bytes copied from `bytes`, the way an
/// application hands a format's data to SetClipboardData.
HGLOBAL GlobalBytes(const void* bytes, size_t size) {
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, size);
    if (memory && size > 0) {
        if (void* target = GlobalLock(memory)) {
            std::memcpy(target, bytes, size);
            GlobalUnlock(memory);
        }
    }
    return memory;
}

/// Windows' "HTML Format" carries byte offsets in a header; the Mac's HTML is
/// the document alone. Each way, and back again.
void TestClipboardHtml() {
    // A body without markers: the body's contents become the fragment.
    const std::string document = "<html><body><b>bold</b> text</body></html>";
    const std::string cf = CfHtmlFromHtml(document);
    CHECK(cf.rfind("Version:0.9\r\n", 0) == 0);
    CHECK(cf.find("<!--StartFragment--><b>bold</b> text<!--EndFragment-->") != std::string::npos);
    const std::string back = HtmlFromCfHtml(cf);
    CHECK(back.find("<b>bold</b> text") != std::string::npos);
    CHECK(back.rfind("<html><body>", 0) == 0);
    // The offsets in the header point where they say.
    const size_t start_fragment = cf.find("StartFragment:") + 14;
    const size_t fragment = std::stoul(cf.substr(start_fragment, 10));
    CHECK(cf.compare(fragment, 11, "<b>bold</b>") == 0);
    const size_t end_html = std::stoul(cf.substr(cf.find("EndHTML:") + 8, 10));
    CHECK(end_html == cf.size());

    // A bare fragment is wrapped, and one that marks itself kept as it is.
    CHECK(HtmlFromCfHtml(CfHtmlFromHtml("<i>x</i>")).find("<!--StartFragment--><i>x</i><!--EndFragment-->")
          != std::string::npos);
    const std::string marked = "<html><body><p><!--StartFragment-->y<!--EndFragment--></p></body></html>";
    CHECK(HtmlFromCfHtml(CfHtmlFromHtml(marked)) == marked);
    // Markers out of order -- the end first -- are dropped and the body
    // marked afresh: a header with EndFragment before StartFragment is one
    // Word and Excel refuse.
    const std::string backwards =
        "<html><body><!--EndFragment-->w<!--StartFragment--></body></html>";
    const std::string wrapped = CfHtmlFromHtml(backwards);
    CHECK(wrapped.find("<body><!--StartFragment-->w<!--EndFragment--></body>") != std::string::npos);
    const size_t from = std::stoul(wrapped.substr(wrapped.find("StartFragment:") + 14, 10));
    const size_t to = std::stoul(wrapped.substr(wrapped.find("EndFragment:") + 12, 10));
    CHECK(from < to && wrapped.compare(from, to - from, "w") == 0);
    // Upper-case tags find the body too.
    CHECK(CfHtmlFromHtml("<HTML><BODY>z</BODY></HTML>").find("<BODY><!--StartFragment-->z<!--EndFragment--></BODY>")
          != std::string::npos);

    // StartHTML of -1 says only the fragment is marked.
    const std::string fragment_only =
        "Version:0.9\r\nStartHTML:-1\r\nEndHTML:-1\r\nStartFragment:0000000089\r\n"
        "EndFragment:0000000093\r\nabcd";
    CHECK(fragment_only.size() == 93);
    CHECK(HtmlFromCfHtml(fragment_only) == "<html><body><!--StartFragment-->abcd<!--EndFragment--></body></html>");
    // Offsets past the end, or none at all: nothing, never a read past it.
    CHECK(HtmlFromCfHtml("Version:0.9\r\nStartHTML:0000000010\r\nEndHTML:0000099999\r\n").empty());
    CHECK(HtmlFromCfHtml("not a header").empty());
    CHECK(HtmlFromCfHtml("").empty());
}

/// Formatting travels within its budget, and RTF only as the ASCII it is.
void TestRichTextTravels() {
    CHECK(RichTextTravels("{\\rtf1 hi}", true));
    CHECK(!RichTextTravels("", true));
    CHECK(!RichTextTravels("{\\rtf1 caf\xc3\xa9}", true));
    CHECK(RichTextTravels("<p>caf\xc3\xa9</p>", false));
    CHECK(RichTextTravels(std::string(kMaxRichClipboardBytes, 'a'), false));
    CHECK(!RichTextTravels(std::string(kMaxRichClipboardBytes + 1, 'a'), false));
}

void TestClipboardLineEndings() {
    // A Mac's lines become Windows' lines.
    CHECK(ToWindowsLineEndings("one\ntwo\n") == "one\r\ntwo\r\n");
    CHECK(ToWindowsLineEndings("\n") == "\r\n");
    CHECK(ToWindowsLineEndings("\n\n") == "\r\n\r\n");
    // What is already Windows' is left alone, so a Mac that converts and a
    // host that converts again agree with either one doing it alone.
    CHECK(ToWindowsLineEndings("one\r\ntwo") == "one\r\ntwo");
    CHECK(ToWindowsLineEndings(ToWindowsLineEndings("a\nb\r\nc")) == "a\r\nb\r\nc");
    // A CR on its own is not a line ending either side converts.
    CHECK(ToWindowsLineEndings("a\rb") == "a\rb");

    // Windows' lines become a Mac's.
    CHECK(ToMacLineEndings("one\r\ntwo\r\n") == "one\ntwo\n");
    CHECK(ToMacLineEndings("one\ntwo") == "one\ntwo");
    CHECK(ToMacLineEndings("a\rb") == "a\rb");
    CHECK(ToMacLineEndings("ends in a CR\r") == "ends in a CR\r");
    CHECK(ToMacLineEndings("a\r\rb") == "a\r\rb");
    // A run of CRs before an LF -- an edit control's soft line break, or a
    // CRLF converted twice -- is one line ending, and folds to one LF. So
    // nothing folded holds a CRLF, and folding it again changes nothing: an
    // old Mac, which does not fold, and a new one get the same text.
    CHECK(ToMacLineEndings("\r\r\n") == "\n");
    CHECK(ToMacLineEndings("a\r\r\nb\r\r\r\nc") == "a\nb\nc");
    for (const std::string text : {"a\r\r\nb", "\r\r\r\n", "a\r\n\r\nb\r", "\r\ra\r\r",
                                   "one\r\ntwo\n\rthree"}) {
        const std::string once = ToMacLineEndings(text);
        CHECK(ToMacLineEndings(once) == once);
        CHECK(once.find("\r\n") == std::string::npos);
    }

    // There and back again is the Mac's text as it was.
    const std::string mac = "first line\nsecond, with a tab\there\n\nafter a blank line";
    CHECK(ToMacLineEndings(ToWindowsLineEndings(mac)) == mac);

    // Characters beyond ASCII pass through untouched.
    const std::string accented = "caf\xC3\xA9\n\xE6\xBC\xA2\xE5\xAD\x97\n\xF0\x9F\x87\xAA\xF0\x9F\x87\xB8";
    CHECK(ToWindowsLineEndings(accented)
          == "caf\xC3\xA9\r\n\xE6\xBC\xA2\xE5\xAD\x97\r\n\xF0\x9F\x87\xAA\xF0\x9F\x87\xB8");
    CHECK(ToMacLineEndings(ToWindowsLineEndings(accented)) == accented);

    CHECK(ToWindowsLineEndings("").empty());
    CHECK(ToMacLineEndings("").empty());
}

ClipboardMarkers Markers(bool exclude_from_monitors, bool viewer_ignore,
                         std::optional<DWORD> history, std::optional<DWORD> cloud) {
    ClipboardMarkers markers;
    markers.exclude_from_monitors = exclude_from_monitors;
    markers.viewer_ignore = viewer_ignore;
    markers.history = history;
    markers.cloud = cloud;
    return markers;
}

void TestClipboardMarkers() {
    constexpr std::optional<DWORD> absent;
    constexpr DWORD refuse = 0;
    constexpr DWORD allow = 1;

    // An ordinary copy, marked with nothing, crosses to the Mac.
    CHECK(!ClipboardIsPrivate(ClipboardMarkers{}));

    // Either of the two presence formats keeps it here on its own.
    CHECK(ClipboardIsPrivate(Markers(true, false, absent, absent)));
    CHECK(ClipboardIsPrivate(Markers(false, true, absent, absent)));

    // The two DWORD formats keep it here only when they hold 0. 1 is an
    // application saying, explicitly, that history and the cloud are welcome.
    CHECK(ClipboardIsPrivate(Markers(false, false, refuse, absent)));
    CHECK(ClipboardIsPrivate(Markers(false, false, absent, refuse)));
    CHECK(!ClipboardIsPrivate(Markers(false, false, allow, allow)));
    // Out of history but allowed to the cloud is still not for the Mac: the
    // history refusal is what a password manager sets.
    CHECK(ClipboardIsPrivate(Markers(false, false, refuse, allow)));

    // What KeePass puts beside every password it copies.
    CHECK(ClipboardIsPrivate(Markers(true, true, refuse, refuse)));
    // What the host puts beside the pairing token (MarkClipboardPrivate):
    // all four since 11-03, as KeePass does above; and what a host before
    // that put, without Clipboard Viewer Ignore, still private.
    CHECK(ClipboardIsPrivate(Markers(true, false, refuse, refuse)));

    // Reading the DWORD out of a format's data.
    const DWORD zero = 0;
    const DWORD one = 1;
    HGLOBAL data = GlobalBytes(&zero, sizeof(zero));
    CHECK(ClipboardDword(data) == DWORD{0});
    GlobalFree(data);
    data = GlobalBytes(&one, sizeof(one));
    CHECK(ClipboardDword(data) == DWORD{1});
    GlobalFree(data);
    // Only the first four bytes are the value.
    const unsigned char longer[8] = {1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF};
    data = GlobalBytes(longer, sizeof(longer));
    CHECK(ClipboardDword(data) == DWORD{1});
    GlobalFree(data);
    // Nothing to read is no answer, not a 0 -- which would read as a refusal.
    CHECK(!ClipboardDword(nullptr).has_value());
    data = GlobalAlloc(GMEM_MOVEABLE, 0);
    CHECK(!ClipboardDword(data).has_value());
    GlobalFree(data);

    // What the host hands the clipboard beside the pairing token reads back
    // as the refusal it means: a DWORD, holding 0.
    data = ClipboardDwordData(0);
    CHECK(data != nullptr);
    CHECK(GlobalSize(data) >= sizeof(DWORD));
    CHECK(ClipboardDword(data) == DWORD{0});
    GlobalFree(data);
    data = ClipboardDwordData(1);
    CHECK(ClipboardDword(data) == DWORD{1});
    GlobalFree(data);
}

// ── The sound capture opening its device again ───────────────────────────────

// Here because this is the one C++ test program; audio.cpp itself builds only
// with MSVC. See media/audio_reopen.h.

void TestSoundReadTrouble() {
    using media::kPersistentFailureMs;
    using media::ReadTrouble;

    // A device that has gone, or an audio service that has stopped, is given
    // up on at the first failed read: waiting brings neither back.
    ReadTrouble gone;
    CHECK(gone.GiveUp(AUDCLNT_E_DEVICE_INVALIDATED, 1000));
    CHECK(gone.GiveUp(AUDCLNT_E_SERVICE_NOT_RUNNING, 1000));

    // Any other failure only once it has gone on that long.
    ReadTrouble other;
    CHECK(!other.GiveUp(E_FAIL, 1000));
    CHECK(!other.GiveUp(E_FAIL, 1000 + kPersistentFailureMs - 1));
    CHECK(other.GiveUp(E_FAIL, 1000 + kPersistentFailureMs));
    // Giving up ends the run, so the capture opened next starts afresh.
    CHECK(!other.GiveUp(E_FAIL, 2000));

    // A read that works in between ends the run too.
    ReadTrouble interrupted;
    CHECK(!interrupted.GiveUp(E_FAIL, 0));
    interrupted.Worked();
    CHECK(!interrupted.GiveUp(E_FAIL, kPersistentFailureMs + 10));
    CHECK(!interrupted.GiveUp(E_FAIL, 2 * kPersistentFailureMs + 9));
    CHECK(interrupted.GiveUp(E_FAIL, 2 * kPersistentFailureMs + 10));

    // A device going in the middle of other failures is still given up on at once.
    ReadTrouble mixed;
    CHECK(!mixed.GiveUp(E_FAIL, 0));
    CHECK(mixed.GiveUp(AUDCLNT_E_DEVICE_INVALIDATED, 1));
}

void TestSoundReopener() {
    using media::kReopenRetryMs;
    using media::kRepeatQuietMs;
    using media::kSteadyMs;
    using media::Reopener;
    const HRESULT gone = AUDCLNT_E_DEVICE_INVALIDATED;
    const HRESULT noDevice = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);

    // Opened at once the first time, and then never more than twice a
    // second, counting an open that worked as well as one that did not.
    Reopener timing;
    CHECK(timing.Due(0));
    CHECK(timing.OpenFailed(noDevice, 0));
    CHECK(!timing.Due(kReopenRetryMs - 1));
    CHECK(timing.Due(kReopenRetryMs));
    CHECK(timing.Opened(kReopenRetryMs));
    CHECK(!timing.Due(2 * kReopenRetryMs - 1));
    CHECK(timing.Due(2 * kReopenRetryMs));

    // An open that timed out -- an app's activation left unanswered by a
    // wedged audio service -- is not started again for much longer, and an
    // open that fails or works the ordinary way afterwards goes back to the
    // half second.
    const HRESULT timedOut = HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    Reopener wedged;
    CHECK(wedged.Due(0));
    CHECK(wedged.OpenFailed(timedOut, 2000));
    CHECK(!wedged.Due(2000 + kReopenRetryMs));
    CHECK(!wedged.Due(2000 + media::kTimedOutRetryMs - 1));
    CHECK(wedged.Due(2000 + media::kTimedOutRetryMs));
    CHECK(!wedged.OpenFailed(timedOut, 2000 + media::kTimedOutRetryMs));
    CHECK(!wedged.Due(2000 + 2 * media::kTimedOutRetryMs - 1));
    const uint64_t later = 2000 + 2 * media::kTimedOutRetryMs;
    CHECK(wedged.OpenFailed(noDevice, later));
    CHECK(wedged.Due(later + kReopenRetryMs));
    CHECK(wedged.OpenFailed(timedOut, later + kReopenRetryMs));
    CHECK(wedged.Opened(later + kReopenRetryMs + media::kTimedOutRetryMs));
    CHECK(wedged.Due(later + 2 * kReopenRetryMs + media::kTimedOutRetryMs));

    // The first open is said, as the line that gives the device's format.
    // So is losing a device that had been working, and opening the next one.
    Reopener change;
    CHECK(change.Opened(0));
    CHECK(change.Lost(gone, 60000));
    CHECK(change.Due(60000));
    CHECK(change.Opened(60000));
    // A second change soon after, once the new device has worked a while, is
    // said again: it is new trouble, not a repeat.
    CHECK(change.Lost(gone, 60000 + kSteadyMs));
    CHECK(change.Opened(60000 + kSteadyMs));
    // Another device becoming the default is said the same way.
    CHECK(change.Lost(S_OK, 60000 + 2 * kSteadyMs));
    CHECK(change.Opened(60000 + 2 * kSteadyMs));

    // A device that opens and fails at once, over and over, is said once a
    // minute rather than twice a second. In 130 rounds, 65 seconds, that is
    // the first opening again, then the loss a minute on and the opening
    // after it.
    Reopener flapping;
    CHECK(flapping.Opened(0));
    CHECK(flapping.Lost(gone, 10));
    int lines = 0;
    uint64_t at = 0;
    for (int round = 1; round <= 130; ++round) {
        at = (uint64_t) round * kReopenRetryMs;
        CHECK(flapping.Due(at));
        if (flapping.Opened(at)) { ++lines; }
        if (flapping.Lost(gone, at + 10)) { ++lines; }
    }
    CHECK(lines == 3);
    // A different error is said whenever it comes.
    CHECK(flapping.Due(at + kReopenRetryMs));
    CHECK(flapping.OpenFailed(noDevice, at + kReopenRetryMs));

    // A PC whose one sound device is a monitor that has been switched off: the
    // loss is said, then the first failed open, then a repeat once a minute,
    // and the open that finally works.
    Reopener off;
    CHECK(off.Opened(0));
    CHECK(off.Lost(gone, 10000));
    lines = 0;
    int tries = 0;
    for (uint64_t now = 10000; now < 10000 + 3 * kRepeatQuietMs; now += kReopenRetryMs) {
        if (!off.Due(now)) { continue; }
        ++tries;
        if (off.OpenFailed(noDevice, now)) { ++lines; }
    }
    CHECK(tries == (int) (3 * kRepeatQuietMs / kReopenRetryMs));
    CHECK(lines == 3);
    CHECK(off.Opened(10000 + 3 * kRepeatQuietMs));
    // Nothing more to say until the next trouble.
    CHECK(!off.Opened(10000 + 3 * kRepeatQuietMs + kReopenRetryMs));
}

void TestSoundDefaultDevice() {
    using media::DefaultDeviceMoved;
    const std::wstring speakers = L"{0.0.0.00000000}.{speakers}";
    const std::wstring headset = L"{0.0.0.00000000}.{headset}";
    CHECK(!DefaultDeviceMoved(speakers, speakers));
    CHECK(DefaultDeviceMoved(speakers, headset));
    // No default device at all, or no answer, is not a move: the open
    // device's own reads say whether it has gone.
    CHECK(!DefaultDeviceMoved(speakers, L""));
    // Nor is anything, when the open device's id was never known.
    CHECK(!DefaultDeviceMoved(L"", headset));
}

/// The Mac is told of a PC with no output device only once it has lasted: a
/// headset taking over from the speakers leaves none for a moment.
void TestSoundDeviceAbsence() {
    using media::DeviceAbsence;
    using media::kNoDeviceMs;

    // None from the start.
    DeviceAbsence none;
    CHECK(!none.Looked(false, 1000));
    CHECK(!none.Looked(false, 1000 + kNoDeviceMs - 1));
    CHECK(none.Looked(false, 1000 + kNoDeviceMs));
    CHECK(none.Looked(false, 1000 + 10 * kNoDeviceMs));
    // One appears: over at once, and the next absence is timed from its own start.
    CHECK(!none.Looked(true, 1000 + 11 * kNoDeviceMs));
    CHECK(!none.Looked(false, 1000 + 12 * kNoDeviceMs));
    CHECK(!none.Looked(false, 1000 + 13 * kNoDeviceMs - 1));
    CHECK(none.Looked(false, 1000 + 13 * kNoDeviceMs));

    // Switch after switch is never one long absence.
    DeviceAbsence switching;
    for (uint64_t at = 0; at < 10 * kNoDeviceMs; at += 1000) {
        CHECK(!switching.Looked(at % 3000 == 0, at));
    }
}

/// An app that has the output to itself is not a PC without one: the open fails
/// for as long as it plays.
void TestSoundDeviceTaken() {
    using media::DeviceAbsence;
    using media::kNoDeviceMs;
    using media::OutputDeviceThere;

    const auto told = [](HRESULT opened, bool there) {
        DeviceAbsence absence;
        bool missing = false;
        for (uint64_t at = 0; at <= 2 * kNoDeviceMs; at += 500) {
            missing = absence.Looked(OutputDeviceThere(opened, [&] { return there; }), at);
        }
        return missing;
    };
    CHECK(!told(AUDCLNT_E_DEVICE_IN_USE, true));
    CHECK(told(HRESULT_FROM_WIN32(ERROR_NOT_FOUND), false));
    // One that opened is there, and not looked for.
    int looks = 0;
    CHECK(OutputDeviceThere(S_OK, [&] { ++looks; return false; }) && looks == 0);
}

/// Pictures that will not convert, one after another, are the encoder's
/// failure, said once; now and then one is not.
void TestConversionFailures() {
    using media::ConversionFailures;
    using media::kUnconvertedFrames;

    const auto failures = [](ConversionFailures& run, int frames) {
        int said = 0;
        for (int i = 0; i < frames; ++i) {
            said += run.Failed() ? 1 : 0;
        }
        return said;
    };
    ConversionFailures run;
    CHECK(failures(run, kUnconvertedFrames - 1) == 0);
    run.Worked();
    CHECK(failures(run, kUnconvertedFrames - 1) == 0);
    CHECK(run.Failed());
    CHECK(failures(run, 1000) == 0);
    // Rebuilt, and no better.
    run.Worked();
    CHECK(failures(run, 1000) == 1);
}

/// The report to the Mac, byte for byte: every Mac released reads the
/// acknowledgement at 4, and SMTTests.swift reads these same bytes.
void TestHostStat() {
    using namespace media;
    unsigned char stat[kHostStatBytes];
    std::memset(stat, 0xEE, sizeof(stat));
    PackHostStat(stat, false, false, 0, 0x01020304, 0x1122334455667788);
    const unsigned char well[] = {0x41, 0, 0, 0, 1, 2, 3, 4,
                                  0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88};
    static_assert(sizeof(well) == kHostStatBytes);
    CHECK(std::memcmp(stat, well, sizeof(well)) == 0);
    PackHostStat(stat, true, false, 0, 7, 0);
    CHECK(stat[1] == 0x01);
    PackHostStat(stat, false, true, 0, 7, 0);
    CHECK(stat[1] == 0x02);
    PackHostStat(stat, true, true, 0, 7, 0);
    CHECK(stat[1] == 0x03);
    CHECK(stat[2] == 0 && stat[3] == 0 && stat[7] == 7);
    PackHostStat(stat, false, false, 0x0102, 7, 0);
    CHECK(stat[1] == 0 && stat[2] == 1 && stat[3] == 2 && stat[7] == 7);
}

/// When a quiet Mac's keys are let go of, and when it is asked for them.
void TestSilentClient() {
    using namespace media;
    // The Mac forgets a release it could not say after 5 s (owedNanos), and
    // opens a new session after 5 s of hearing nothing.
    static_assert(kInputLostAfterMs < 5000.0 && kHeldThroughSilenceMs > 5000.0);
    SilentClient client;
    CHECK(!client.Heard(0));
    // A gap its input outlives changes nothing.
    CHECK(!client.Quiet(200) && !client.Quiet(4700));
    CHECK(!client.Heard(4750));
    // Longer, it does, whenever the socket was last looked at.
    CHECK(!client.Quiet(4790));
    CHECK(client.Heard(5010));
    CHECK(!client.Heard(10));
    // Gone: let go of once while it lasts, and asked for when it is back.
    CHECK(!client.Quiet(6000));
    CHECK(client.Quiet(6200));
    CHECK(!client.Quiet(6400));
    CHECK(client.Heard(6500));
    // And the next silence is a new one.
    CHECK(!client.Quiet(200) && !client.Heard(250));
    CHECK(client.Quiet(6200) && client.Heard(6250));
}

/// A shortcut pressed in the silence is one, though its Ctrl was let go of.
void TestLostModifiers() {
    using media::LostModifiers;
    constexpr uint16_t c = 0x2E;
    LostModifiers lost;
    CHECK(lost.Needed(c, true, true, 0x02) == 0);
    lost.LetGo();
    CHECK(lost.Needed(c, true, true, 0) == 0);
    CHECK(lost.Needed(c, true, false, 0x02) == 0);
    // Not Caps Lock, nor the bit that says a letter names its key.
    CHECK(lost.Needed(c, true, true, 0x02 | 0x10 | 0x20) == LostModifiers::kControl);
    CHECK(lost.Needed(c, true, true, 0x03) == (LostModifiers::kShift | LostModifiers::kControl));
    // Said anew, either way and on either side, it is the Mac's.
    CHECK(lost.Needed(0xE01D, true, true, 0x02) == 0);
    CHECK(lost.Needed(c, true, true, 0x03) == LostModifiers::kShift);
    CHECK(lost.Needed(0xA0, false, false, 0) == 0);
    CHECK(lost.Needed(0x43, false, true, 0x07) == LostModifiers::kAlt);
    lost.Reset();
    CHECK(lost.Needed(c, true, true, 0x07) == 0);
}

// ── The encoder's frame ids ──────────────────────────────────────────────────

/// The Mac reads a jump in frame ids as a picture lost whole and freezes for a
/// keyframe, so an id may only be spent on a frame the encoder took, and a
/// keyframe request a refused feed was carrying must not be lost with it.
void TestFeedLedger() {
    media::FeedLedger ledger;
    CHECK(ledger.NextFrameId() == 1);
    CHECK(!ledger.IdrPending());

    // Accepted: the id is spent.
    CHECK(!ledger.TakeIdr(false));
    ledger.Accepted();
    CHECK(ledger.NextFrameId() == 2);

    // Refused: the next feed carries the same id, so the ids the Mac sees stay
    // consecutive.
    CHECK(!ledger.TakeIdr(false));
    ledger.Refused(false);
    CHECK(ledger.NextFrameId() == 2);
    CHECK(!ledger.IdrPending());
    ledger.Accepted();
    CHECK(ledger.NextFrameId() == 3);

    // A requested keyframe is taken by one feed only...
    ledger.RequestIdr();
    CHECK(ledger.IdrPending());
    CHECK(ledger.TakeIdr(false));
    CHECK(!ledger.IdrPending());
    // ...and handed back when that feed is refused, so the next one is it.
    ledger.Refused(true);
    CHECK(ledger.IdrPending());
    CHECK(ledger.NextFrameId() == 3);
    CHECK(ledger.TakeIdr(false));
    ledger.Accepted();
    CHECK(!ledger.IdrPending());
    CHECK(ledger.NextFrameId() == 4);

    // A keyframe the caller forces is one too, and owed again if refused.
    CHECK(ledger.TakeIdr(true));
    ledger.Refused(true);
    CHECK(ledger.TakeIdr(false));
    ledger.Accepted();

    // Accepted, a keyframe is not owed again.
    ledger.RequestIdr();
    CHECK(ledger.TakeIdr(false));
    ledger.Accepted();
    CHECK(!ledger.IdrPending());
    CHECK(!ledger.TakeIdr(false));
}

/// A retarget is a new encoder on the same session, and the Mac keeps the ids
/// it has finished: the second pass's ids carry on from the first's, so its
/// first picture is not taken for a straggler of the first pass.
void TestFeedLedgerAcrossPasses() {
    media::FeedLedger first;
    for (int i = 0; i < 300; ++i) {
        first.TakeIdr(i == 0);
        first.Accepted();
    }
    // A feed refused as the pass ends does not spend an id.
    first.TakeIdr(false);
    first.Refused(false);
    CHECK(first.NextFrameId() == 301);

    media::FeedLedger second;
    second.StartAt(first.NextFrameId());
    CHECK(second.NextFrameId() == 301);
    CHECK(!second.IdrPending());
    second.TakeIdr(true);
    second.Accepted();
    CHECK(second.NextFrameId() == 302);

    // And a third pass from the second, however short the second was.
    media::FeedLedger third;
    third.StartAt(second.NextFrameId());
    CHECK(third.NextFrameId() == 302);
}

// The picture bytes in one video datagram, for the interface's MTU.
void TestVideoPayload() {
    using namespace media;
    // What every host before this sent, and what smt.h has room for.
    static_assert(kMaxVideoPayload == 1432);
    static_assert(kMaxVideoPayload == smt::kMaxPlaintext - kVideoHeader);
    static_assert(kVideoDatagramOverhead == 28 + smt::kOverhead + kVideoHeader);
    // Ethernet and Wi-Fi are unchanged, and so is an MTU nobody could read.
    CHECK(VideoPayloadForMtu(1500) == 1432);
    CHECK(VideoPayloadForMtu(0) == 1432);
    // Tailscale: the whole datagram is one 1280-byte packet.
    CHECK(VideoPayloadForMtu(1280) == 1212);
    CHECK(VideoPayloadForMtu(1280) + kVideoDatagramOverhead == 1280);
    CHECK(VideoPayloadForMtu(1499) == 1431);
    // Never more than the plaintext holds: jumbo frames, and loopback's
    // 4294967295.
    CHECK(VideoPayloadForMtu(9000) == 1432);
    CHECK(VideoPayloadForMtu(0xFFFFFFFFul) == 1432);
    // And never less than IPv4's 576, whatever an interface claims.
    CHECK(VideoPayloadForMtu(576) == 508);
    CHECK(VideoPayloadForMtu(577) == 509);
    CHECK(VideoPayloadForMtu(68) == 508);
    CHECK(VideoPayloadForMtu(1) == 508);
}

void TestOverflowGate() {
    using Gate = media::OverflowGate;
    {
        // Pictures go straight through while the queue has room.
        Gate gate;
        Gate::Decision d = gate.Picture(false, false, 0.0);
        CHECK(d.send && !d.clear && !d.askIdr);
        d = gate.Picture(true, false, 16.0);
        CHECK(d.send && !d.clear && !d.askIdr);
        CHECK(!gate.Waiting());
    }
    {
        // A P-frame finds the queue full: the backlog goes, so does the P-frame,
        // and a keyframe is asked for once.
        Gate gate;
        Gate::Decision d = gate.Picture(false, true, 100.0);
        CHECK(d.clear && !d.send && d.askIdr);
        CHECK(gate.Waiting());
        // Every P-frame until the keyframe is dropped, and nothing more asked,
        // with the queue full or not.
        d = gate.Picture(false, false, 116.0);
        CHECK(!d.send && !d.clear && !d.askIdr);
        d = gate.Picture(false, true, 132.0);
        CHECK(!d.send && !d.clear && !d.askIdr);
        // The keyframe goes, and ends the wait.
        d = gate.Picture(true, false, 148.0);
        CHECK(d.send && !d.clear && !d.askIdr);
        CHECK(!gate.Waiting());
        d = gate.Picture(false, false, 164.0);
        CHECK(d.send && !d.askIdr);
    }
    {
        // A keyframe that finds the queue full goes, over the backlog, and
        // asks for nothing: asking made a second keyframe straight after it.
        Gate gate;
        Gate::Decision d = gate.Picture(true, true, 0.0);
        CHECK(d.clear && d.send && !d.askIdr);
        CHECK(!gate.Waiting());
    }
    {
        // An encoder that ignores the request: the wait gives up, the picture
        // is sent, and the keyframe is asked for again.
        Gate gate;
        gate.Picture(false, true, 1000.0);
        Gate::Decision d = gate.Picture(false, false, 1000.0 + Gate::kGiveUpMs);
        CHECK(!d.send && !d.askIdr);
        d = gate.Picture(false, false, 1001.0 + Gate::kGiveUpMs);
        CHECK(d.send && !d.clear && d.askIdr);
        CHECK(!gate.Waiting());
        // A full queue at that moment is an overflow again, and the wait
        // starts over.
        Gate again;
        again.Picture(false, true, 0.0);
        d = again.Picture(false, true, 1.0 + Gate::kGiveUpMs);
        CHECK(d.clear && !d.send && d.askIdr);
        CHECK(again.Waiting());
    }
}

/// The takeover proof, against the same frozen vector the Mac's tests check
/// (AgentReconnectTests.swift): if either end changes what it HMACs, one of
/// the two fails here rather than every takeover failing on a real PC.
void TestTakeoverProof() {
    const std::string token = "00112233445566778899aabbccddeeff";
    const std::string challenge =
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    const std::string cnonce =
        "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
    const std::string id = "0123456789abcdef0123456789abcdef";
    const std::string proof =
        "2e9724ecddb956360f9455f33d31d1157c2a3d13aac41a4c8085879862b2bc38";

    CHECK(ToHex(TakeoverHmac(FromHex(token),
                             TakeoverProofMessage(FromHex(challenge), FromHex(cnonce), id)))
          == proof);
    CHECK(TakeoverProofMatches(token, challenge, cnonce, id, proof));
    // Upper-case hex is the same bytes.
    std::string shouted = proof;
    std::transform(shouted.begin(), shouted.end(), shouted.begin(),
                   [](char c) { return (char) std::toupper((unsigned char) c); });
    CHECK(TakeoverProofMatches(token, challenge, cnonce, id, shouted));

    // The id is inside the proof: the same proof under another id is no proof.
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, "fedcba9876543210fedcba9876543210",
                                proof));
    // Nor is the auth v2 proof over the same challenge and nonce, which a
    // listener on the wire would have seen.
    CHECK(!TakeoverProofMatches(
        token, challenge, cnonce, id,
        "8088d61292cfe919910042d796548189e271424c40025e35719b0e6369c3eacc"));
    // Another token, challenge or nonce.
    CHECK(!TakeoverProofMatches("ffeeddccbbaa99887766554433221100", challenge, cnonce, id, proof));
    CHECK(!TakeoverProofMatches(token, cnonce, challenge, id, proof));
    std::string flipped = proof;
    flipped[0] = flipped[0] == '2' ? '3' : '2';
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, id, flipped));

    // Malformed in every way the wire can deliver.
    CHECK(!TakeoverProofMatches("", challenge, cnonce, id, proof));
    CHECK(!TakeoverProofMatches(token, challenge.substr(2), cnonce, id, proof));
    CHECK(!TakeoverProofMatches(token, challenge, cnonce + "00", id, proof));
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, id, proof.substr(0, 62)));
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, id, ""));
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, "", proof));
    CHECK(!TakeoverProofMatches(token, "zz" + challenge.substr(2), cnonce, id, proof));
}

/// The proof that names the connection too, against the vector the Mac's tests
/// check; and that neither proof stands in for the other.
void TestTakeoverSessionProof() {
    const std::string token = "00112233445566778899aabbccddeeff";
    const std::string challenge =
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    const std::string cnonce =
        "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
    const std::string id = "0123456789abcdef0123456789abcdef";
    const std::string session = "8899aabbccddeeff0011223344556677";
    const std::string proof =
        "24303b36e0411dfed25e3abdef0a502ff43d566040c0fabca477e83679ad90c6";
    const std::string v1 =
        "2e9724ecddb956360f9455f33d31d1157c2a3d13aac41a4c8085879862b2bc38";

    CHECK(ToHex(TakeoverHmac(FromHex(token),
                             TakeoverSessionProofMessage(FromHex(challenge), FromHex(cnonce), id,
                                                         session)))
          == proof);
    CHECK(TakeoverSessionProofMatches(token, challenge, cnonce, id, session, proof));

    // Another connection's name, or another Mac's id, under the same proof.
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id,
                                       "8899aabbccddeeff0011223344556678", proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce,
                                       "fedcba9876543210fedcba9876543210", session, proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, session, id, proof));

    // A v1 proof with a name put beside it on the way, and a v2 one with its
    // name taken out: neither is a proof of anything.
    CHECK(TakeoverProofMatches(token, challenge, cnonce, id, v1));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id, session, v1));
    CHECK(!TakeoverProofMatches(token, challenge, cnonce, id, proof));
    // Nor is the auth proof.
    CHECK(!TakeoverSessionProofMatches(
        token, challenge, cnonce, id, session,
        "8088d61292cfe919910042d796548189e271424c40025e35719b0e6369c3eacc"));

    // Another token, challenge or nonce, and everything malformed.
    CHECK(!TakeoverSessionProofMatches("ffeeddccbbaa99887766554433221100", challenge, cnonce, id,
                                       session, proof));
    CHECK(!TakeoverSessionProofMatches(token, cnonce, challenge, id, session, proof));
    CHECK(!TakeoverSessionProofMatches("", challenge, cnonce, id, session, proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge.substr(2), cnonce, id, session, proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce + "00", id, session, proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id, session, ""));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id, session, proof.substr(2)));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, "", session, proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id, "", proof));
    CHECK(!TakeoverSessionProofMatches(token, challenge, cnonce, id,
                                       "8899AABBCCDDEEFF0011223344556677", proof));
}

void TestClientId() {
    CHECK(IsClientId("0123456789abcdef0123456789abcdef"));
    CHECK(IsClientId("00000000000000000000000000000000"));
    CHECK(!IsClientId(""));
    CHECK(!IsClientId("0123456789abcdef0123456789abcde"));
    CHECK(!IsClientId("0123456789abcdef0123456789abcdef0"));
    // Lowercase only: the Mac never sends anything else, and one spelling is
    // what lets the host compare two ids as strings.
    CHECK(!IsClientId("0123456789ABCDEF0123456789ABCDEF"));
    CHECK(!IsClientId("0123456789abcdef0123456789abcdeg"));
    CHECK(!IsClientId("0123456789abcdef\"123456789abcdef"));
}

/// Who may take a session over. Above all: never a Mac other than the one
/// that holds it, and never the session of a Mac that did not say who it was.
void TestDecideTakeover() {
    const std::string mine = "0123456789abcdef0123456789abcdef";
    const std::string theirs = "fedcba9876543210fedcba9876543210";
    const unsigned long long quiet = kTakeoverSilenceMs;
    const unsigned long long live = kTakeoverSilenceMs - 1;

    // The same Mac, and its session has missed a heartbeat: it may have it.
    CHECK(DecideTakeover(true, mine, true, mine, quiet) == TakeoverVerdict::Take);
    CHECK(DecideTakeover(true, mine, true, mine, 10 * 60 * 1000) == TakeoverVerdict::Take);
    // The same Mac, but the session was heard from recently: not yet.
    CHECK(DecideTakeover(true, mine, true, mine, live) == TakeoverVerdict::NotYet);
    CHECK(DecideTakeover(true, mine, true, mine, 0) == TakeoverVerdict::NotYet);

    // Another Mac, however long the session has been quiet.
    CHECK(DecideTakeover(true, theirs, true, mine, quiet) == TakeoverVerdict::Another);
    CHECK(DecideTakeover(true, theirs, true, mine, 10 * 60 * 1000) == TakeoverVerdict::Another);
    CHECK(DecideTakeover(true, theirs, true, mine, 0) == TakeoverVerdict::Another);
    // A session whose Mac gave no id -- every Mac built before this -- is
    // nobody's to take, even with an id that is empty too.
    CHECK(DecideTakeover(true, mine, true, "", quiet) == TakeoverVerdict::Another);
    CHECK(DecideTakeover(true, "", true, "", quiet) == TakeoverVerdict::Another);
    // A knock with a malformed id cannot be anybody's holder.
    CHECK(DecideTakeover(true, "MINE", true, "MINE", quiet) == TakeoverVerdict::Another);

    // Without the token, nothing -- and nothing said about whose session it is.
    CHECK(DecideTakeover(false, mine, true, mine, quiet) == TakeoverVerdict::Refused);
    CHECK(DecideTakeover(false, theirs, true, mine, quiet) == TakeoverVerdict::Refused);
    CHECK(DecideTakeover(false, mine, false, "", quiet) == TakeoverVerdict::Refused);

    // The session ended while the request was on its way: a Mac with the token
    // may have the free slot, as it would have on its next knock.
    CHECK(DecideTakeover(true, mine, false, "", 0) == TakeoverVerdict::Take);
    CHECK(DecideTakeover(true, theirs, false, "", 0) == TakeoverVerdict::Take);
}

/// The connection whose own socket died has its session back at once, and
/// nobody else does.
void TestSameConnection() {
    const std::string mac = "0123456789abcdef0123456789abcdef";
    const std::string other_mac = "fedcba9876543210fedcba9876543210";
    const std::string mine = "8899aabbccddeeff0011223344556677";
    const std::string second_copy = "7766554433221100ffeeddccbbaa9988";

    CHECK(SameConnection(mine, mine, 5000, 1000));
    // A second copy of the app on the same Mac, and a holder or a knock that
    // named no connection -- two of those are not one connection.
    CHECK(!SameConnection(second_copy, mine, 5000, 1000));
    CHECK(!SameConnection(mine, "", 5000, 1000));
    CHECK(!SameConnection("", mine, 5000, 1000));
    CHECK(!SameConnection("", "", 5000, 1000));
    CHECK(!SameConnection("mine", "mine", 5000, 1000));
    // A request that was so long on its way that the connection has been back
    // since: the holder is the newer socket, and is not ended for the older.
    CHECK(!SameConnection(mine, mine, 5000, 6000));
    CHECK(!SameConnection(mine, mine, 5000, 5000));

    // At once, however lately the session was heard from.
    CHECK(DecideTakeover(true, mac, true, mac, 0, true) == TakeoverVerdict::Take);
    CHECK(DecideTakeover(true, mac, true, mac, kTakeoverSilenceMs - 1, true)
          == TakeoverVerdict::Take);
    // Without it, the wait stands.
    CHECK(DecideTakeover(true, mac, true, mac, 0, false) == TakeoverVerdict::NotYet);
    // It stands in for neither the proof nor the id.
    CHECK(DecideTakeover(false, mac, true, mac, 0, true) == TakeoverVerdict::Refused);
    CHECK(DecideTakeover(false, mac, true, mac, kTakeoverSilenceMs, true)
          == TakeoverVerdict::Refused);
    CHECK(DecideTakeover(true, other_mac, true, mac, 0, true) == TakeoverVerdict::Another);
    CHECK(DecideTakeover(true, mac, true, "", 0, true) == TakeoverVerdict::Another);
    CHECK(DecideTakeover(true, "", true, "", 0, true) == TakeoverVerdict::Another);
}

/// What a Mac with the token does about whoever is in the one place.
void TestPlaceWait() {
    const unsigned long long since = 50000;
    const unsigned long long grace = kOccupantGraceMs;

    // Nobody: about to be free.
    CHECK(DecidePlaceWait(false, false, false, 0, since) == PlaceWait::Wait);
    // A connection that has proved nothing is let be while it may be a paired
    // Mac about to, and no longer.
    CHECK(DecidePlaceWait(false, false, true, since, since) == PlaceWait::Wait);
    CHECK(DecidePlaceWait(false, false, true, since, since + grace - 1) == PlaceWait::Wait);
    CHECK(DecidePlaceWait(false, false, true, since, since + grace) == PlaceWait::Retire);
    CHECK(DecidePlaceWait(false, false, true, since, since + 120000) == PlaceWait::Retire);
    // A clock behind the stamp is no time at all, not an enormous one.
    CHECK(DecidePlaceWait(false, false, true, since, since - 1) == PlaceWait::Wait);
    // The session a takeover has ended is on its way out.
    CHECK(DecidePlaceWait(true, true, false, 0, since) == PlaceWait::Wait);
    // One that proved the token meanwhile has won, however long it took.
    CHECK(DecidePlaceWait(true, false, false, 0, since) == PlaceWait::Lost);
    CHECK(DecidePlaceWait(true, false, true, since, since + grace) == PlaceWait::Lost);
}

/// When the session's Mac counts as heard from, through a long command that
/// stops the serving thread reading. Times in ms; the session authenticated at
/// 1000, and a launch runs from 2000 to 62000.
void TestHolderHearing() {
    const unsigned long long ping = 24;

    // A live Mac pings every ten seconds and the pings pile up unread. Each
    // knock that finds more waiting than the last hears it; the session is
    // never silent for kTakeoverSilenceMs.
    {
        HolderHearing h = HeardFresh(1000);
        h.heard_at = 2000;  // the launch request, read as it arrived
        CHECK(HearingSilentMs(h, 0, 9000) == 7000);
        CHECK(HearingSilentMs(h, ping, 13000) == 0);       // first ping, first look
        CHECK(HearingSilentMs(h, ping, 20000) == 7000);
        CHECK(HearingSilentMs(h, 2 * ping, 23000) == 0);   // the next one
        CHECK(HearingSilentMs(h, 2 * ping, 32000) == 9000);
        CHECK(HearingSilentMs(h, 3 * ping, 33000) == 0);
        CHECK(HearingSilentMs(h, 3 * ping, 42000) < kTakeoverSilenceMs);
    }

    // The Mac's network goes at 13000, after one ping. Knocks from its new
    // address find that ping waiting and nothing more: it is taken over 15
    // seconds after the first of them, well inside the Mac's 45, though the
    // launch runs on for another 40.
    {
        HolderHearing h = HeardFresh(1000);
        h.heard_at = 2000;
        CHECK(HearingSilentMs(h, ping, 16000) == 0);
        CHECK(HearingSilentMs(h, ping, 25000) == 9000);
        CHECK(HearingSilentMs(h, ping, 30999) < kTakeoverSilenceMs);
        CHECK(HearingSilentMs(h, ping, 31000) >= kTakeoverSilenceMs);
        CHECK(HearingSilentMs(h, ping, 40000) >= kTakeoverSilenceMs);
    }

    // The same, but the launch returns at 62000 before the Mac knocks again.
    // The serving thread reads the old ping then: it was waiting when the
    // thread came out, so it is said to have been sent by 2000, when the
    // launch began. The silence is not started again by reading it.
    {
        HolderHearing h = HeardFresh(1000);
        h.heard_at = 2000;
        CHECK(HearingSilentMs(h, ping, 16000) == 0);
        HearingRead(h, 2000, 0);
        CHECK(HearingSilentMs(h, 0, 63000) == 47000);
        CHECK(HearingSilentMs(h, 0, 63000) >= kTakeoverSilenceMs);
    }

    // Read with nothing having been looked at during the launch: still the
    // launch's start, so the silence counts from there.
    {
        HolderHearing h = HeardFresh(1000);
        h.heard_at = 2000;
        HearingRead(h, 2000, 0);
        CHECK(HearingSilentMs(h, 0, 62500) == 60500);
    }

    // What arrives while the thread is waiting is heard when it is read.
    {
        HolderHearing h = HeardFresh(1000);
        HearingRead(h, 70000, 0);
        CHECK(HearingSilentMs(h, 0, 75000) == 5000);
        // And an older stamp never moves it back.
        HearingRead(h, 2000, 0);
        CHECK(HearingSilentMs(h, 0, 75000) == 5000);
    }

    // A read resets the baseline: the next command piling up the same number
    // of bytes again is the Mac heard from, not nothing new.
    {
        HolderHearing h = HeardFresh(1000);
        CHECK(HearingSilentMs(h, ping, 5000) == 0);
        HearingRead(h, 5000, 0);
        CHECK(HearingSilentMs(h, ping, 30000) == 0);
        // And what a read left behind is not growth either.
        HearingRead(h, 30000, ping);
        CHECK(HearingSilentMs(h, ping, 50000) == 20000);
    }

    // A clock that has not moved past the stamp is no silence at all.
    {
        HolderHearing h = HeardFresh(9000);
        CHECK(HearingSilentMs(h, 0, 8000) == 0);
    }
}

void TestPortTaken() {
    const std::wstring self = L"C:\\Program Files\\SolStream\\SolStream.exe";
    CHECK(ClassifyHolder(self, self) == PortHolder::SolStream);
    CHECK(ClassifyHolder(L"C:\\Users\\b\\SOLSTREAM.EXE", self) == PortHolder::SolStream);
    CHECK(ClassifyHolder(L"C:\\Tools\\other.exe", self) == PortHolder::Other);
    CHECK(ClassifyHolder(L"", self) == PortHolder::Unknown);
    CHECK(ClassifyHolder(L"", self, false) == PortHolder::Nobody);
    CHECK(ClassifyHolder(L"C:/x/solstreamagent.exe", self) == PortHolder::SolStream);
    const std::wstring log = L"C:\\Users\\b\\AppData\\Local\\SolStream\\solstream.log";
    StartupTrouble nobody = PortTakenMessage(47630, PortHolder::Nobody, L"", log);
    CHECK(nobody.detail.find(L"isn't free yet") != std::wstring::npos);
    CHECK(nobody.detail.find(L"Another program") == std::wstring::npos);
    StartupTrouble mine = PortTakenMessage(47630, PortHolder::SolStream, self, log);
    CHECK(mine.detail.find(L"already running") != std::wstring::npos);
    CHECK(mine.detail.find(L"47630") != std::wstring::npos);
    CHECK(mine.detail.find(log) != std::wstring::npos);
    StartupTrouble other = PortTakenMessage(47630, PortHolder::Other, L"C:\\Tools\\other.exe", log);
    CHECK(other.detail.rfind(L"other.exe is using port 47630", 0) == 0);
    StartupTrouble unknown = PortTakenMessage(47630, PortHolder::Unknown, L"", L"");
    CHECK(unknown.detail.find(L"port 47630") != std::wstring::npos);
    CHECK(unknown.detail.find(L"SolStream's log:") == std::wstring::npos);
    CHECK(other.detail.find(L"SolStream's log: " + log) != std::wstring::npos);
    CHECK(unknown.detail.rfind(L" is using", 0) != 0);
}

void TestTrayMenu() {
    auto find = [](const std::vector<TrayItem>& items, unsigned id) -> const TrayItem* {
        for (const TrayItem& item : items) {
            if (item.id == id) return &item;
        }
        return nullptr;
    };
    TrayMenuState state;
    auto items = TrayMenuItems(state);
    // Show log is there and on, above Quit.
    const TrayItem* log = find(items, kTrayShowLog);
    CHECK(log && !log->greyed && log->caption == L"Show log");
    CHECK(items.back().id == kTrayQuit && items[items.size() - 2].id == kTrayShowLog);
    // And still while a Mac streams and a job runs, when most else is greyed.
    state.connected = state.streaming = state.busy = state.job_running = true;
    state.update_version = L"1.0.9";
    items = TrayMenuItems(state);
    CHECK(!find(items, kTrayShowLog)->greyed);
    CHECK(find(items, kTrayCopyToken)->greyed);
    CHECK(find(items, kTrayInstallUpdate)->greyed);
    CHECK(find(items, kTrayQuit)->greyed);
    CHECK(find(items, kTrayInstallUpdate)->caption == L"Install update 1.0.9\u2026");
    // Install is offered only with an update, Set up only where it applies.
    state = TrayMenuState{};
    items = TrayMenuItems(state);
    CHECK(!find(items, kTrayInstallUpdate) && !find(items, kTraySetUpDisplay));
    state.no_token = true;
    state.offer_display = true;
    items = TrayMenuItems(state);
    CHECK(find(items, kTrayCopyToken)->greyed && find(items, kTraySetUpDisplay));
    CHECK(!find(items, kTraySetUpDisplay)->greyed);
    // Set up is there but greyed while a Mac streams: it can change the
    // display layout under the capture.
    state.streaming = true;
    items = TrayMenuItems(state);
    CHECK(find(items, kTraySetUpDisplay) && find(items, kTraySetUpDisplay)->greyed);
}

void TestStaysDownloaded() {
    update::Release before;
    before.version = "1.0.9";
    before.sha256 = "aa";
    before.installer.size = 10;
    update::CheckResult now;
    now.outcome = update::Outcome::Found;
    now.release = before;
    // A check that downloaded says so whatever came before.
    now.downloaded = true;
    CHECK(update::StaysDownloaded(false, false, before, now));
    now.downloaded = false;
    // An asked check finding the same installer keeps it ready.
    CHECK(update::StaysDownloaded(true, true, before, now));
    // A scheduled one that did not download tried and failed: not ready.
    CHECK(!update::StaysDownloaded(false, true, before, now));
    // Nor when it was not ready before, or the installer is another.
    CHECK(!update::StaysDownloaded(true, false, before, now));
    now.release.sha256 = "bb";
    CHECK(!update::StaysDownloaded(true, true, before, now));
    now.release = before;
    now.release.version = "1.0.10";
    CHECK(!update::StaysDownloaded(true, true, before, now));
}

void TestTrayTip() {
    HostStatus status;
    status.agent_listening = true;
    status.address = L"192.168.1.5";
    status.streaming_ready = true;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 ready for your Mac");
    CHECK(TrayTip(status, L"1.0.9") == L"SolStream \u2014 update 1.0.9 available");
    // Downloaded and checked: ready to install, as the notification says.
    CHECK(TrayTip(status, L"1.0.9", true) == L"SolStream \u2014 update 1.0.9 ready to install");
    CHECK(HostWindowTitle(status, L"1.0.9", true) == TrayTip(status, L"1.0.9", true));
    // The notification says "ready" only once the installer is downloaded;
    // until then it says "available", as the tip above and the banner do.
    CHECK(UpdateNoticeTitle(L"1.0.9", false) == L"SolStream 1.0.9 is available");
    CHECK(UpdateNoticeTitle(L"1.0.9", true) == L"SolStream 1.0.9 is ready to install");
    CHECK(UpdateNoticeText(false).find(L"download and install") != std::wstring::npos);
    CHECK(UpdateNoticeText(true).find(L"downloaded and checked") != std::wstring::npos);
    // A notification's title is cut at 63 characters, its text at 255.
    CHECK(UpdateNoticeTitle(L"10.20.300", true).size() < 64);
    CHECK(UpdateNoticeText(true).size() < 256 && UpdateNoticeText(false).size() < 256);
    // A restart still owed for the virtual display is said, after an update
    // as the window has them, and not while streaming.
    status.driver_restart_pending = true;
    CHECK(TrayTip(status, L"") ==
          L"SolStream \u2014 restart this PC to finish the virtual display");
    CHECK(TrayTip(status, L"1.0.9") == L"SolStream \u2014 update 1.0.9 available");
    status.virtual_display = true;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 ready for your Mac");
    status.virtual_display = false;
    status.connected_clients = 1;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 streaming to your Mac");
    // The hard failures outrank it, as in the window.
    status.connected_clients = 0;
    status.streaming_ready = false;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 streaming didn't start");
    status.streaming_ready = true;
    status.address.clear();
    CHECK(TrayTip(status, L"") ==
          L"SolStream \u2014 not reachable: this PC has no network address");
    status.address = L"192.168.1.5";
    status.agent_listening = false;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 not reachable yet");
    status.agent_listening = true;
    status.connected_clients = 1;
    status.driver_restart_pending = false;
    // The window's title says the same as the tooltip.
    CHECK(HostWindowTitle(status, L"") == TrayTip(status, L""));
    status.connected_clients = 1;
    CHECK(TrayTip(status, L"1.0.9") == L"SolStream \u2014 streaming to your Mac");
    // The window's hard failures, not "ready" over them.
    status.connected_clients = 0;
    status.streaming_ready = false;
    CHECK(TrayTip(status, L"1.0.9") == L"SolStream \u2014 streaming didn't start");
    status.address.clear();
    CHECK(TrayTip(status, L"") ==
          L"SolStream \u2014 not reachable: this PC has no network address");
    status.agent_listening = false;
    CHECK(TrayTip(status, L"") == L"SolStream \u2014 not reachable yet");
    // Every one fits the notification area's 128-character tip.
    status.agent_listening = true;
    status.address = L"x";
    status.streaming_ready = true;
    CHECK(TrayTip(status, L"999999999.999999999.999999999").size() < 128);
}

void TestAdvicePlace() {
    HostStatus status;
    status.agent_listening = true;
    status.address = L"192.168.1.5";
    status.streaming_ready = true;
    status.virtual_display = true;
    // A PC with nothing to fix names no place.
    CHECK(AdvicePlaceFor(status) == AdvicePlace::None);
    CHECK(std::wstring(AdviceCaption(AdvicePlace::None)).empty());
    // A driver that is here and switched off, or failing: Device Manager.
    status.virtual_display = false;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::None);  // SolStream's own Set up
    status.driver_off = true;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::DeviceManager);
    status.driver_off = false;
    status.driver_failing = true;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::DeviceManager);
    // SolStream's own, stopped: Set up starts it, so no Device Manager.
    status.driver_ours = true;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::None);
    status.driver_ours = false;
    // A restart owed is the thing to do; no place.
    status.driver_restart_pending = true;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::None);
    status.driver_restart_pending = false;
    // Streaming that cannot start: Windows Update only for a Windows too old.
    status.streaming_ready = false;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::None);
    status.windows_too_old = true;
    CHECK(AdvicePlaceFor(status) == AdvicePlace::WindowsUpdate);
    // No address outranks the rest, as in the window.
    status.address.clear();
    CHECK(AdvicePlaceFor(status) == AdvicePlace::NetworkSettings);
    CHECK(std::wstring(AdviceTarget(AdvicePlace::NetworkSettings)) == L"ms-settings:network-status");
    CHECK(std::wstring(AdviceTarget(AdvicePlace::WindowsUpdate)) == L"ms-settings:windowsupdate");
    CHECK(std::wstring(AdviceTarget(AdvicePlace::DeviceManager)) == L"devmgmt.msc");
    CHECK(std::wstring(AdviceCaption(AdvicePlace::DeviceManager)) == L"Device Manager");
}

void TestWindowKeys() {
    using M = WindowMode;
    using P = Phase;
    // Setup: Enter installs, Escape cancels; once finished Enter opens it and
    // Escape closes; nothing while working.
    CHECK(KeyTarget(M::Setup, P::Choosing, Key::Enter) == KeyPress::Install);
    CHECK(KeyTarget(M::Setup, P::Choosing, Key::Escape) == KeyPress::Cancel);
    CHECK(KeyTarget(M::Setup, P::Working, Key::Enter) == KeyPress::None);
    CHECK(KeyTarget(M::Setup, P::Working, Key::Escape) == KeyPress::None);
    CHECK(KeyTarget(M::Setup, P::Done, Key::Enter) == KeyPress::OpenApp);
    CHECK(KeyTarget(M::Setup, P::Done, Key::Escape) == KeyPress::Close);
    CHECK(KeyTarget(M::Setup, P::Failed, Key::Enter) == KeyPress::Retry);
    CHECK(KeyTarget(M::Setup, P::Failed, Key::Escape) == KeyPress::Close);
    // Uninstall: Remove, and trying it again, are never a key's; Escape
    // cancels, and Enter closes once it has finished.
    CHECK(KeyTarget(M::Uninstall, P::Choosing, Key::Enter) == KeyPress::None);
    CHECK(KeyTarget(M::Uninstall, P::Choosing, Key::Escape) == KeyPress::Cancel);
    CHECK(KeyTarget(M::Uninstall, P::Done, Key::Enter) == KeyPress::Close);
    CHECK(KeyTarget(M::Uninstall, P::Failed, Key::Enter) == KeyPress::None);
    CHECK(KeyTarget(M::Uninstall, P::Failed, Key::Escape) == KeyPress::Close);
    // The host: Ctrl+C copies the token; its Escape is its own.
    CHECK(KeyTarget(M::Host, P::Choosing, Key::CtrlC) == KeyPress::CopyToken);
    CHECK(KeyTarget(M::Host, P::Choosing, Key::Escape) == KeyPress::None);
    CHECK(KeyTarget(M::Host, P::Choosing, Key::Enter) == KeyPress::None);
    CHECK(KeyTarget(M::Setup, P::Choosing, Key::CtrlC) == KeyPress::None);
}

void TestWindowAccess() {
    const auto piece = [](AccessRole role, const wchar_t* name, bool checked = false) {
        AccessChild child;
        child.role = role;
        child.name = name;
        child.checked = checked;
        return child;
    };
    const auto text = [&](const wchar_t* name) { return piece(AccessRole::Text, name); };
    const auto button = [&](const wchar_t* name) { return piece(AccessRole::Button, name); };
    const auto box = [&](bool on) { return piece(AccessRole::CheckBox, L"Shortcut", on); };
    using E = AccessEvent;
    using Changes = std::vector<AccessChange>;

    // Setup as it opens. Every child there can be is in the list, in reading
    // order whatever order they were drawn in, each at its own number.
    const AccessScreen choosing = MakeAccessScreen(
        {{kAccessInstall, button(L"Install")},
         {kAccessCancel, button(L"Cancel")},
         {kAccessCheckDesktop, box(true)},
         {kAccessHeadline, text(L"Install SolStream on this PC.")},
         {kAccessWindow, text(L"no such child")},
         {kAccessEnd, text(L"nor this")}},
        kAccessWindow);
    CHECK((long) choosing.children.size() == kAccessCount);
    CHECK(choosing.focus == kAccessWindow);
    CHECK(choosing.Find(kAccessWindow) == nullptr && choosing.Find(kAccessEnd) == nullptr);
    CHECK(choosing.Find(-1) == nullptr);
    CHECK(choosing.Find(kAccessCancel)->name == L"Cancel");
    CHECK(choosing.Find(kAccessRetry) != nullptr && !choosing.Find(kAccessRetry)->shown());
    std::vector<long> order;
    for (long id = AccessStep(choosing, 0, true); id != 0; id = AccessStep(choosing, id, true)) {
        order.push_back(id);
    }
    CHECK((order == std::vector<long>{kAccessHeadline, kAccessCheckDesktop, kAccessInstall,
                                      kAccessCancel}));
    CHECK(AccessStep(choosing, 0, false) == kAccessCancel);
    CHECK(AccessStep(choosing, kAccessCancel, false) == kAccessInstall);
    CHECK(AccessStep(choosing, kAccessHeadline, false) == 0);

    // Nothing changed, nothing said; opened, the headline is.
    CHECK(AccessChanges(choosing, choosing).empty());
    CHECK((AccessChanges(MakeAccessScreen({}, 0), choosing)
           == Changes{{E::Children, 0}, {E::Announce, kAccessHeadline}}));

    // The focus lands on a box, and the box is unticked.
    AccessScreen focused = choosing;
    focused.focus = kAccessCheckDesktop;
    CHECK((AccessChanges(choosing, focused) == Changes{{E::Focus, kAccessCheckDesktop}}));
    AccessScreen unticked = focused;
    unticked.children[kAccessCheckDesktop - 1].checked = false;
    CHECK((AccessChanges(focused, unticked) == Changes{{E::State, kAccessCheckDesktop}}));

    // Working, then failed. Install went from under the focus, which is the
    // window's again; what is left keeps its number, and what is said comes
    // after the focus.
    AccessScreen pressed = choosing;
    pressed.focus = kAccessInstall;
    const AccessScreen working = MakeAccessScreen(
        {{kAccessHeadline, text(L"Installing SolStream\u2026")},
         {kAccessDetail, text(L"Copying SolStream into Program Files\u2026")},
         {kAccessProgress, piece(AccessRole::Progress, L"Working")}},
        kAccessInstall);
    CHECK(working.focus == kAccessWindow);
    CHECK((AccessChanges(pressed, working)
           == Changes{{E::Children, 0}, {E::Focus, 0}, {E::Name, kAccessHeadline},
                      {E::Announce, kAccessHeadline}, {E::Announce, kAccessDetail}}));
    const AccessScreen failed = MakeAccessScreen(
        {{kAccessHeadline, text(L"Setup didn't finish.")},
         {kAccessDetail, text(L"The permission prompt was closed.")},
         {kAccessRetry, button(L"Try again")},
         {kAccessClose, button(L"Close")}},
        kAccessWindow);
    CHECK((AccessChanges(working, failed)
           == Changes{{E::Children, 0}, {E::Name, kAccessHeadline}, {E::Name, kAccessDetail},
                      {E::Announce, kAccessHeadline}, {E::Announce, kAccessDetail}}));

    // A row or a button that says something else is told as a new name, and
    // spoken over nobody; a banner that goes is not announced.
    const AccessScreen host = MakeAccessScreen(
        {{kAccessBanner, text(L"Update available: 9.9.9")},
         {kAccessRow, text(L"Address: 10.0.0.1")},
         {kAccessCopyToken, button(L"Copy")}},
        kAccessCopyToken);
    CHECK(host.focus == kAccessCopyToken);
    AccessScreen copied = host;
    copied.children[kAccessCopyToken - 1].name = L"Copied";
    copied.children[kAccessRow - 1].name = L"Address: 10.0.0.2";
    copied.children[kAccessBanner - 1] = {};
    CHECK((AccessChanges(host, copied)
           == Changes{{E::Children, 0}, {E::Name, kAccessRow}, {E::Name, kAccessCopyToken}}));

    // The focus is never on text.
    CHECK(MakeAccessScreen({{kAccessHeadline, text(L"Ready")}}, kAccessHeadline).focus
          == kAccessWindow);
}

constexpr UINT kAccessTestAsk = WM_APP;
constexpr UINT kAccessTestPublish = WM_APP + 1;
constexpr UINT kAccessTestObject = WM_APP + 2;
constexpr UINT kAccessTestRetire = WM_APP + 3;
std::atomic<long> g_access_asked{0};
std::atomic<IAccessible*> g_access_object{nullptr};

/// One of two screens: a headline and its button, both of them saying `even`.
AccessScreen AccessTestScreen(bool even) {
    AccessChild headline, button;
    headline.role = AccessRole::Text;
    headline.name = even ? L"even" : L"odd";
    button.role = AccessRole::Button;
    button.name = headline.name;
    button.right = 10;
    button.bottom = 10;
    return MakeAccessScreen({{kAccessHeadline, headline}, {kAccessCancel, button}}, 0);
}

LRESULT CALLBACK AccessTestProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    switch (message) {
        case WM_GETOBJECT:
            if ((LONG) (DWORD) lparam == OBJID_CLIENT) {
                if (const LRESULT reply = AccessObject(wparam)) {
                    return reply;
                }
            }
            break;
        case kAccessTestAsk:
            g_access_asked = (long) wparam * 1000 + (long) lparam;
            return 0;
        case kAccessTestPublish:
            AccessPublish(AccessTestScreen(wparam != 0), false);
            return 0;
        case kAccessTestObject: {
            // The object itself, as code injected into this process gets it:
            // unmarshalled on the thread it was marshalled on.
            IAccessible* object = nullptr;
            const LRESULT reply = SendMessageW(window, WM_GETOBJECT, 0, OBJID_CLIENT);
            if (reply != 0
                && SUCCEEDED(ObjectFromLresult(reply, __uuidof(IAccessible), 0,
                                               (void**) &object))) {
                g_access_object = object;
            }
            return 0;
        }
        case kAccessTestRetire:
            AccessRetire();
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            break;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

/// The object a screen reader holds, asked from many threads while the window
/// goes from one screen to the next and then goes itself, in a process that
/// lives on: what the host is while its stream winds down.
void TestAccessibleObject() {
    std::atomic<HWND> made{nullptr};
    std::thread owner([&] {
        CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        WNDCLASSW wc{};
        wc.lpfnWndProc = AccessTestProc;
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = L"SolStreamAccessTest";
        RegisterClassW(&wc);
        const HWND window = CreateWindowExW(0, wc.lpszClassName, L"Access", WS_POPUP, 0, 0, 100,
                                            100, nullptr, nullptr, wc.hInstance, nullptr);
        AccessAttach(window, nullptr, kAccessTestAsk);
        AccessPublish(AccessTestScreen(true), false);
        SendMessageW(window, kAccessTestObject, 0, 0);
        made = window;
        MSG message{};
        while (GetMessageW(&message, nullptr, 0, 0) > 0) {
            DispatchMessageW(&message);
        }
        CoUninitialize();
    });
    while (made == nullptr) {
        Sleep(1);
    }
    const HWND window = made;
    IAccessible* const object = g_access_object;
    CHECK(object != nullptr);

    const auto numbered = [](long id) {
        VARIANT which{};
        which.vt = VT_I4;
        which.lVal = id;
        return which;
    };
    if (object != nullptr) {
        BSTR text = nullptr;
        VARIANT value{};
        long count = 0;
        CHECK(object->get_accChildCount(&count) == S_OK && count == kAccessCount);
        CHECK(object->get_accName(numbered(kAccessCancel), &text) == S_OK
              && std::wstring(text) == L"even");
        SysFreeString(text);
        CHECK(object->get_accRole(numbered(kAccessCancel), &value) == S_OK
              && value.lVal == ROLE_SYSTEM_PUSHBUTTON);
        CHECK(object->get_accState(numbered(kAccessInstall), &value) == S_OK
              && value.lVal == STATE_SYSTEM_INVISIBLE);
        CHECK(object->accNavigate(NAVDIR_NEXT, numbered(kAccessHeadline), &value) == S_OK
              && value.lVal == kAccessCancel);
        // A number that is not one, nothing to put an answer in, and a press
        // of text or of a button that is not on the screen.
        CHECK(object->get_accName(numbered(kAccessEnd), &text) == E_INVALIDARG
              && text == nullptr);
        CHECK(object->get_accName(VARIANT{}, &text) == E_INVALIDARG);
        CHECK(object->get_accName(numbered(kAccessCancel), nullptr) == E_POINTER);
        CHECK(object->accDoDefaultAction(numbered(kAccessHeadline)) == DISP_E_MEMBERNOTFOUND);
        CHECK(object->accDoDefaultAction(numbered(kAccessInstall)) == DISP_E_MEMBERNOTFOUND);
        // A press is posted, so whoever asks never waits for what it does.
        CHECK(object->accDoDefaultAction(numbered(kAccessCancel)) == S_OK);
        SendMessageW(window, WM_NULL, 0, 0);
        for (int waited = 0; waited < 2000 && g_access_asked == 0; ++waited) {
            Sleep(1);
        }
        CHECK(g_access_asked == (long) AccessAsk::Press * 1000 + kAccessCancel);
    }

    // Half of them have the object itself, half reach it through COM.
    std::atomic<bool> stop{false};
    std::atomic<int> answered{0}, wrong{0}, refused_after{0}, holding{0};
    std::atomic<bool> retiring{false}, retired{false};
    std::vector<std::thread> askers;
    for (int each = 0; each < 8; ++each) {
        askers.emplace_back([&, each] {
            CoInitializeEx(nullptr, COINIT_MULTITHREADED);
            IAccessible* mine = object;
            if (each % 2 != 0
                && FAILED(AccessibleObjectFromWindow(window, (DWORD) OBJID_CLIENT,
                                                     __uuidof(IAccessible), (void**) &mine))) {
                mine = nullptr;
            }
            ++holding;
            while (mine != nullptr && !stop) {
                const bool gone = retired;
                BSTR name = nullptr;
                VARIANT state{};
                const HRESULT hr = mine->get_accName(numbered(kAccessCancel), &name);
                mine->get_accState(numbered(kAccessCancel), &state);
                if (hr == S_OK) {
                    const std::wstring said = name != nullptr ? name : L"";
                    if (gone || (said != L"even" && said != L"odd")) {
                        ++wrong;
                    }
                    ++answered;
                } else if (gone) {
                    ++refused_after;
                } else if (!retiring) {
                    ++wrong;
                }
                SysFreeString(name);
            }
            BSTR last = nullptr;
            if (mine != nullptr && FAILED(mine->get_accName(numbered(kAccessCancel), &last))) {
                ++refused_after;
            } else {
                ++wrong;
            }
            if (mine != nullptr) {
                mine->Release();
            }
            CoUninitialize();
        });
    }
    while (holding < 8) {
        Sleep(1);
    }
    for (int turn = 0; turn < 500; ++turn) {
        SendMessageW(window, kAccessTestPublish, turn % 2, 0);
    }
    retiring = true;
    SendMessageW(window, kAccessTestRetire, 0, 0);
    retired = true;
    Sleep(50);
    stop = true;
    for (std::thread& asker : askers) {
        asker.join();
    }
    CHECK(answered > 0);
    CHECK(refused_after >= 8);
    CHECK(wrong == 0);
    if (wrong != 0) {
        std::printf("  accessible object: %d answered, %d wrong\n", answered.load(), wrong.load());
    }
    PostMessageW(window, WM_CLOSE, 0, 0);
    owner.join();
    // The window and its thread have gone, and what is held still says no.
    CHECK(object == nullptr
          || object->accDoDefaultAction(numbered(kAccessCancel)) == CO_E_OBJNOTCONNECTED);
}

void TestCharKeys() {
    using namespace media;
    INPUT out[32];
    WORD pressed = 0;
    auto isKey = [](const INPUT& in, WORD vk, bool up) {
        return in.type == INPUT_KEYBOARD && in.ki.wVk == vk
            && ((in.ki.dwFlags & KEYEVENTF_KEYUP) != 0) == up
            && (in.ki.dwFlags & KEYEVENTF_UNICODE) == 0;
    };
    // '=' on a US PC is VK_OEM_PLUS alone; the Spanish Mac typed it with
    // Shift, which is lifted for it and put back.
    const WCHAR eq[1] = {L'='};
    int n = BuildCharKeyPress(eq, 1, (SHORT) VK_OEM_PLUS, 0x0D, kHeldLShift, false, false,
                              out, &pressed);
    CHECK(n == 3 && pressed == VK_OEM_PLUS);
    CHECK(isKey(out[0], VK_LSHIFT, true) && isKey(out[1], VK_OEM_PLUS, false)
          && out[1].ki.wScan == 0x0D && isKey(out[2], VK_LSHIFT, false));
    // '@' from ⌥2: Alt is lifted behind the mask key, Shift added for the US
    // PC's Shift+2, then everything put back and Alt masked again.
    const WCHAR at[1] = {L'@'};
    n = BuildCharKeyPress(at, 1, (SHORT) (0x100 | '2'), 0x03, kHeldLAlt, false, false,
                          out, &pressed);
    CHECK(pressed == '2' && n == 9);
    CHECK(isKey(out[0], kVkMaskKey, false) && isKey(out[1], kVkMaskKey, true)
          && isKey(out[2], VK_LMENU, true) && isKey(out[3], VK_LSHIFT, false)
          && isKey(out[4], '2', false) && isKey(out[5], VK_LSHIFT, true)
          && isKey(out[6], VK_LMENU, false) && isKey(out[7], kVkMaskKey, false)
          && isKey(out[8], kVkMaskKey, true));
    // Nothing held and nothing needed: just the key.
    const WCHAR a[1] = {L'a'};
    n = BuildCharKeyPress(a, 1, (SHORT) 'A', 0x1E, 0, false, true, out, &pressed);
    CHECK(n == 1 && isKey(out[0], 'A', false) && pressed == 'A');
    // Caps Lock on: 'a' is the A key with Shift, 'A' without.
    n = BuildCharKeyPress(a, 1, (SHORT) 'A', 0x1E, 0, true, true, out, &pressed);
    CHECK(n == 3 && isKey(out[0], VK_LSHIFT, false) && isKey(out[1], 'A', false));
    // An AltGr character: Control and Alt added for it.
    const WCHAR euro[1] = {0x20AC};
    n = BuildCharKeyPress(euro, 1, (SHORT) (0x600 | 'E'), 0x12, 0, false, false, out, &pressed);
    CHECK(n == 5 && isKey(out[0], VK_LCONTROL, false) && isKey(out[1], VK_LMENU, false)
          && isKey(out[2], 'E', false) && isKey(out[3], VK_LMENU, true)
          && isKey(out[4], VK_LCONTROL, true));
    // No key for it here -- Ñ on a US PC: typed whole, Shift left as it is,
    // and nothing left down.
    const WCHAR enye[1] = {0x00D1};
    n = BuildCharKeyPress(enye, 1, (SHORT) -1, 0, kHeldRShift, false, true, out, &pressed);
    CHECK(n == 2 && pressed == 0);
    CHECK((out[0].ki.dwFlags & KEYEVENTF_UNICODE) && out[0].ki.wScan == 0x00D1
          && (out[1].ki.dwFlags & KEYEVENTF_KEYUP));
    // A right Alt held under one is lifted by its own side and put back.
    n = BuildCharKeyPress(enye, 1, (SHORT) -1, 0, kHeldRAlt, false, true, out, &pressed);
    CHECK(n == 8 && isKey(out[0], kVkMaskKey, false) && isKey(out[2], VK_RMENU, true)
          && (out[2].ki.dwFlags & KEYEVENTF_EXTENDEDKEY) && isKey(out[5], VK_RMENU, false)
          && isKey(out[6], kVkMaskKey, false));
    // Shift held and Alt held, for a character that needs Shift alone: Alt
    // never moves while Shift is the other way from the Mac's.
    n = BuildCharKeyPress(at, 1, (SHORT) (0x100 | '2'), 0x03, kHeldLAlt | kHeldLShift, false,
                          false, out, &pressed);
    CHECK(n == 7 && isKey(out[2], VK_LMENU, true) && isKey(out[3], '2', false)
          && isKey(out[4], VK_LMENU, false));
    // A pair is typed whole, both halves.
    const WCHAR smile[2] = {0xD83D, 0xDE00};
    n = BuildCharKeyPress(smile, 2, (SHORT) -1, 0, 0, false, false, out, &pressed);
    CHECK(n == 4 && pressed == 0 && out[0].ki.wScan == 0xD83D && out[2].ki.wScan == 0xDE00);
    // A key that needs a shift state beyond these is typed whole.
    n = BuildCharKeyPress(a, 1, (SHORT) (0x800 | 'A'), 0x1E, 0, false, true, out, &pressed);
    CHECK(n == 2 && pressed == 0);
}

/// A shortcut the Mac sent with its letter goes down as the key that is that
/// letter on the layout in front, touching no modifier, and by position where
/// there is none. What VkKeyScanEx and MapVirtualKeyEx say of each layout is
/// written out here, so the test is the same on every PC.
void TestShortcutLetters() {
    using namespace media;
    INPUT in{};
    // Pressed as `vk`, with `scan` beside it, and nothing asked of a modifier:
    // the one INPUT is all there is. Let go of the same way.
    auto goesAs = [&in](uint32_t key, WORD vk, WORD scan) {
        if (!IsLetterKey(key) || !BuildLetterKeyInput(key, true, &in)) { return false; }
        if (in.type != INPUT_KEYBOARD || in.ki.wVk != vk || in.ki.wScan != scan
            || in.ki.dwFlags != 0) { return false; }
        return BuildLetterKeyInput(key, false, &in) && in.ki.wVk == vk && in.ki.wScan == scan
            && in.ki.dwFlags == KEYEVENTF_KEYUP;
    };

    // AZERTY Mac, US PC. A is at US Q's place, 0x10, and Z at W's, 0x11;
    // by position they were Ctrl+Q and Ctrl+W.
    LetterPress press = DecideLetterPress(0x10, L'a', 'A', 0x1E, 0);
    CHECK(press.letGo == 0 && goesAs(press.press, 'A', 0x1E));
    press = DecideLetterPress(0x11, L'z', 'Z', 0x2C, 0);
    CHECK(press.letGo == 0 && goesAs(press.press, 'Z', 0x2C));
    // US Mac, AZERTY PC: the other way about.
    press = DecideLetterPress(0x1E, L'a', 'A', 0x10, 0);
    CHECK(goesAs(press.press, 'A', 0x10));

    // QWERTZ Mac, US PC: undo and redo were each other.
    press = DecideLetterPress(0x15, L'z', 'Z', 0x2C, 0);
    CHECK(goesAs(press.press, 'Z', 0x2C));
    press = DecideLetterPress(0x2C, L'y', 'Y', 0x15, 0);
    CHECK(goesAs(press.press, 'Y', 0x15));

    // Dvorak Mac, US PC: C is at US I's place, V at US '.'s.
    press = DecideLetterPress(0x17, L'c', 'C', 0x2E, 0);
    CHECK(goesAs(press.press, 'C', 0x2E));
    press = DecideLetterPress(0x34, L'v', 'V', 0x2F, 0);
    CHECK(goesAs(press.press, 'V', 0x2F));

    // The same layout on both: the key at the very place it was pressed.
    press = DecideLetterPress(0x1E, L'a', 'A', 0x1E, 0);
    CHECK(goesAs(press.press, 'A', 0x1E));

    // A Cyrillic PC has no Latin letter: by position, as ever.
    press = DecideLetterPress(0x2E, L'c', -1, 0, 0);
    CHECK(press.letGo == 0 && press.press == (kHeldByScan | 0x2E));
    CHECK(!IsLetterKey(press.press) && !BuildLetterKeyInput(press.press, true, &in));
    // Nor is a letter wanted that takes Shift, or AltGr, to type there.
    CHECK(DecideLetterPress(0x2E, L'c', (SHORT) (0x100 | 'C'), 0x2E, 0).press
          == (kHeldByScan | 0x2E));
    CHECK(DecideLetterPress(0x2E, L'c', (SHORT) (0x600 | 'C'), 0x2E, 0).press
          == (kHeldByScan | 0x2E));
    // A Turkish PC types 'i' with VK_OEM_7, which is not Ctrl+I's key: a US
    // Mac's Command-I stays at its place, 0x17, which is.
    CHECK(DecideLetterPress(0x17, L'i', (SHORT) VK_OEM_7, 0x28, 0).press == (kHeldByScan | 0x17));
    // A key with no scan code to go with it, too.
    CHECK(DecideLetterPress(0x10, L'a', 'A', 0, 0).press == (kHeldByScan | 0x10));

    // Only a-z name a key, whatever the layout says of the rest.
    CHECK(DecideLetterPress(0x02, L'1', '1', 0x02, 0).press == (kHeldByScan | 0x02));
    CHECK(DecideLetterPress(0x35, L'/', (SHORT) VK_OEM_2, 0x35, 0).press == (kHeldByScan | 0x35));
    CHECK(DecideLetterPress(0x10, L'A', (SHORT) (0x100 | 'A'), 0x1E, 0).press
          == (kHeldByScan | 0x10));
    CHECK(DecideLetterPress(0x27, 0xF1, -1, 0, 0).press == (kHeldByScan | 0x27));

    // A repeat of a key already down is that key again, with nothing let go.
    const uint32_t us = DecideLetterPress(0x10, L'a', 'A', 0x1E, 0).press;
    press = DecideLetterPress(0x10, L'a', 'A', 0x1E, us);
    CHECK(press.letGo == 0 && press.press == us);
    // The layout in front changes while it is down. Its release is of the key
    // that went down, by virtual key and scan code both, whatever the layout
    // now has there: nothing about the layout is asked.
    CHECK(BuildLetterKeyInput(us, false, &in));
    CHECK(in.ki.wVk == 'A' && in.ki.wScan == 0x1E && in.ki.dwFlags == KEYEVENTF_KEYUP);
    // And a repeat after the change lets go of it before pressing another:
    // the letter's key on the new layout, or its place on a Cyrillic one.
    press = DecideLetterPress(0x10, L'a', 'A', 0x10, us);
    CHECK(press.letGo == us && goesAs(press.press, 'A', 0x10));
    press = DecideLetterPress(0x10, L'a', -1, 0, us);
    CHECK(press.letGo == us && press.press == (kHeldByScan | 0x10));
    // Back from there, the key held by position goes first.
    press = DecideLetterPress(0x10, L'a', 'A', 0x1E, kHeldByScan | 0x10);
    CHECK(press.letGo == (kHeldByScan | 0x10) && press.press == us);

    // A key held by a bare virtual key, from an older Mac, is not one of these.
    CHECK(!IsLetterKey('A') && !BuildLetterKeyInput('A', false, &in));
    // The bit is clear of every other in the modifiers byte.
    static_assert((kModifierNamesKey & (kModifierCapsLock | 0x0F)) == 0);
}

/// A key the Mac sends by position goes in as that scan code, so this PC's own
/// layout decides what it types -- except the few where the Mac's meaning has
/// no PC key to carry it.
void TestScanKeys() {
    using media::BuildScanKeyInput;
    INPUT in{};

    // An ordinary key: the scan code alone, no virtual key, so the layout
    // here decides. The key marked Z on a German keyboard is 0x15 -- what a
    // US keyboard calls Y -- and must arrive as 0x15, not as VK_Y.
    CHECK(BuildScanKeyInput(0x0015, true, &in));
    CHECK(in.type == INPUT_KEYBOARD);
    CHECK(in.ki.wVk == 0);
    CHECK(in.ki.wScan == 0x15);
    CHECK(in.ki.dwFlags == KEYEVENTF_SCANCODE);

    CHECK(BuildScanKeyInput(0x0015, false, &in));
    CHECK(in.ki.dwFlags == (KEYEVENTF_SCANCODE | KEYEVENTF_KEYUP));

    // The ISO keyboard's extra key and the one left of 1.
    CHECK(BuildScanKeyInput(0x0056, true, &in) && in.ki.wScan == 0x56 && in.ki.wVk == 0);
    CHECK(BuildScanKeyInput(0x0029, true, &in) && in.ki.wScan == 0x29 && in.ki.wVk == 0);

    // 0xE0 in the high byte is an extended key: the arrows, the right-hand
    // Control and Alt, the keypad's Enter and slash, Insert and Menu.
    CHECK(BuildScanKeyInput(0xE04B, true, &in));
    CHECK(in.ki.wScan == 0x4B && in.ki.wVk == 0);
    CHECK(in.ki.dwFlags == (KEYEVENTF_SCANCODE | KEYEVENTF_EXTENDEDKEY));
    // Right Alt by virtual key, as Control is: Korean's Type 1 has
    // Hangul/English at its place. Left Alt stays a scan code.
    CHECK(BuildScanKeyInput(0xE038, false, &in));
    CHECK(in.ki.wVk == VK_RMENU && in.ki.wScan == 0x38
          && in.ki.dwFlags == (KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP));
    CHECK(BuildScanKeyInput(0x0038, true, &in) && in.ki.wVk == 0
          && in.ki.dwFlags == KEYEVENTF_SCANCODE);
    CHECK(BuildScanKeyInput(0xE01C, true, &in) && in.ki.wScan == 0x1C
          && (in.ki.dwFlags & KEYEVENTF_EXTENDEDKEY));

    // Control goes in by virtual key, so it is Control on every layout: on
    // Korean's 101-key Type 1 the right one's place is Hanja. The scan code
    // is still given, and the right one is still extended.
    CHECK(BuildScanKeyInput(0x001D, true, &in));
    CHECK(in.ki.wVk == VK_LCONTROL && in.ki.wScan == 0x1D && in.ki.dwFlags == 0);
    CHECK(BuildScanKeyInput(0xE01D, true, &in));
    CHECK(in.ki.wVk == VK_RCONTROL && in.ki.wScan == 0x1D
          && in.ki.dwFlags == KEYEVENTF_EXTENDEDKEY);
    CHECK(BuildScanKeyInput(0xE01D, false, &in));
    CHECK(in.ki.wVk == VK_RCONTROL
          && in.ki.dwFlags == (KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP));
    CHECK(BuildScanKeyInput(0x001D, false, &in) && in.ki.wVk == VK_LCONTROL
          && in.ki.dwFlags == KEYEVENTF_KEYUP);

    // The keypad's digits and point go in by virtual key, so this PC's Num
    // Lock cannot turn them into Home, End and the arrows. The scan code is
    // still given, as the PC's own keyboard would report it.
    const struct { uint16_t scan; WORD vk; } keypad[] = {
        {0x52, VK_NUMPAD0}, {0x4F, VK_NUMPAD1}, {0x50, VK_NUMPAD2}, {0x51, VK_NUMPAD3},
        {0x4B, VK_NUMPAD4}, {0x4C, VK_NUMPAD5}, {0x4D, VK_NUMPAD6}, {0x47, VK_NUMPAD7},
        {0x48, VK_NUMPAD8}, {0x49, VK_NUMPAD9}, {0x53, VK_DECIMAL},
    };
    for (const auto& key : keypad) {
        CHECK(BuildScanKeyInput(key.scan, true, &in));
        CHECK(in.ki.wVk == key.vk && in.ki.wScan == key.scan && in.ki.dwFlags == 0);
        CHECK(BuildScanKeyInput(key.scan, false, &in) && in.ki.dwFlags == KEYEVENTF_KEYUP);
    }
    // Only without the prefix: E0 47 is Home, which stays a scan code.
    CHECK(BuildScanKeyInput(0xE047, true, &in) && in.ki.wVk == 0
          && in.ki.dwFlags == (KEYEVENTF_SCANCODE | KEYEVENTF_EXTENDEDKEY));
    // The keypad's operators mean the same with Num Lock on or off.
    CHECK(BuildScanKeyInput(0x004E, true, &in) && in.ki.wVk == 0
          && in.ki.dwFlags == KEYEVENTF_SCANCODE);

    // The keypad's '=' has no PC key, so it goes in as the character.
    CHECK(BuildScanKeyInput(0x0059, true, &in));
    CHECK(in.ki.wVk == 0 && in.ki.wScan == L'=' && in.ki.dwFlags == KEYEVENTF_UNICODE);
    CHECK(BuildScanKeyInput(0x0059, false, &in)
          && in.ki.dwFlags == (KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
    // And so does the JIS keypad's comma, except on a layout that gives its
    // place a character (Brazil's), where it is that key. Which, depends on
    // the layout of the machine running this; either way the release goes
    // as the press went.
    CHECK(BuildScanKeyInput(0x007E, true, &in));
    const bool asComma = in.ki.dwFlags == KEYEVENTF_UNICODE && in.ki.wScan == L',';
    const bool asKey = in.ki.dwFlags == KEYEVENTF_SCANCODE && in.ki.wScan == 0x7E;
    CHECK(in.ki.wVk == 0 && (asComma || asKey));
    CHECK(BuildScanKeyInput(0x007E, false, &in)
          && in.ki.dwFlags == ((asComma ? KEYEVENTF_UNICODE : KEYEVENTF_SCANCODE) | KEYEVENTF_KEYUP));

    // Kana and Eisu switch the IME on and off.
    CHECK(BuildScanKeyInput(0x00F2, true, &in) && in.ki.wVk == 0x16 && in.ki.dwFlags == 0);
    CHECK(BuildScanKeyInput(0x00F1, false, &in) && in.ki.wVk == 0x1A
          && in.ki.dwFlags == KEYEVENTF_KEYUP);

    // Nothing that names no key.
    CHECK(!BuildScanKeyInput(0x0000, true, &in));
    CHECK(!BuildScanKeyInput(0xE000, true, &in));
    CHECK(!BuildScanKeyInput(0xE11D, true, &in));   // E1 is Pause's, which no Mac has
    CHECK(!BuildScanKeyInput(0x1234, true, &in));
    CHECK(!BuildScanKeyInput(0x0095, true, &in));   // a break code
    CHECK(!BuildScanKeyInput(0xE0F2, true, &in));
}

/// Text the Mac could not send as a key -- an emoji from its Character Viewer,
/// dictation, keystrokes another program typed -- goes in as unicode
/// keystrokes, a character at a time, with both halves of an emoji together.
void TestTextInput() {
    using media::BuildTextCharInput;
    INPUT keys[4];
    int count = -1;

    // "Hé": one press and release per character, by code unit, no virtual key.
    const unsigned char he[] = {0x00, 'H', 0x00, 0xE9};
    CHECK(BuildTextCharInput(he, sizeof(he), 0, keys, &count) == 2);
    CHECK(count == 2);
    CHECK(keys[0].type == INPUT_KEYBOARD && keys[0].ki.wVk == 0 && keys[0].ki.wScan == L'H');
    CHECK(keys[0].ki.dwFlags == KEYEVENTF_UNICODE);
    CHECK(keys[1].ki.wScan == L'H' && keys[1].ki.dwFlags == (KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
    CHECK(BuildTextCharInput(he, sizeof(he), 2, keys, &count) == 2);
    CHECK(count == 2 && keys[0].ki.wScan == 0xE9);
    // The end of the body.
    CHECK(BuildTextCharInput(he, sizeof(he), 4, keys, &count) == 0 && count == 0);

    // U+1F600 is the surrogate pair D83D DE00: four keystrokes from one call,
    // so they go to Windows in one SendInput, each half pressed and let go.
    const unsigned char grin[] = {0xD8, 0x3D, 0xDE, 0x00, 0x00, '!'};
    CHECK(BuildTextCharInput(grin, sizeof(grin), 0, keys, &count) == 4);
    CHECK(count == 4);
    CHECK(keys[0].ki.wScan == 0xD83D && keys[0].ki.dwFlags == KEYEVENTF_UNICODE);
    CHECK(keys[1].ki.wScan == 0xD83D
          && keys[1].ki.dwFlags == (KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
    CHECK(keys[2].ki.wScan == 0xDE00 && keys[2].ki.dwFlags == KEYEVENTF_UNICODE);
    CHECK(keys[3].ki.wScan == 0xDE00
          && keys[3].ki.dwFlags == (KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
    CHECK(BuildTextCharInput(grin, sizeof(grin), 4, keys, &count) == 2);
    CHECK(count == 2 && keys[0].ki.wScan == L'!');

    // Half a pair, either half, types nothing and is stepped over.
    const unsigned char loneHigh[] = {0xD8, 0x3D, 0x00, 'a'};
    CHECK(BuildTextCharInput(loneHigh, sizeof(loneHigh), 0, keys, &count) == 2 && count == 0);
    CHECK(BuildTextCharInput(loneHigh, sizeof(loneHigh), 2, keys, &count) == 2
          && count == 2 && keys[0].ki.wScan == L'a');
    const unsigned char loneLow[] = {0xDE, 0x00};
    CHECK(BuildTextCharInput(loneLow, sizeof(loneLow), 0, keys, &count) == 2 && count == 0);
    const unsigned char cutPair[] = {0xD8, 0x3D, 0xDE};
    CHECK(BuildTextCharInput(cutPair, sizeof(cutPair), 0, keys, &count) == 2 && count == 0);
    // A stray odd byte at the end is taken, and types nothing.
    CHECK(BuildTextCharInput(cutPair, sizeof(cutPair), 2, keys, &count) == 1 && count == 0);
}

/// The Mac's Caps Lock state, carried on every key, is matched by pressing
/// Caps Lock here only when the PC's differs -- and what the PC's is comes from
/// Windows, except just after a press from here, which Windows may not have
/// caught up with.
void TestCapsLock() {
    using namespace media;
    CapsLockBelief belief;
    // Nothing known: Windows is asked.
    CHECK(CapsLockNeedsReading(belief, 5000));

    CapsLockNoted(belief, false, 5000);
    CHECK(belief.known && !belief.on);
    // Trusted for a second, so a press made from here is not read back as
    // the old state and pressed a second time.
    CHECK(!CapsLockNeedsReading(belief, 5000));
    CHECK(!CapsLockNeedsReading(belief, 5000 + kCapsLockTrustMs - 1));
    // Then asked again, so Caps Lock changed at the PC itself is noticed.
    CHECK(CapsLockNeedsReading(belief, 5000 + kCapsLockTrustMs));
    CHECK(CapsLockNeedsReading(belief, 5000 + 60000));
    // A clock that went backwards proves nothing.
    CHECK(CapsLockNeedsReading(belief, 4999));

    // A press from here is what the PC now is.
    CapsLockNoted(belief, true, 9000);
    CHECK(belief.on && !CapsLockNeedsReading(belief, 9500));

    // A fresh session knows nothing.
    belief = CapsLockBelief{};
    CHECK(!belief.known && CapsLockNeedsReading(belief, 0));

    // Whether to press. Windows is asked when the belief needs it, and what
    // it says decides.
    int asked = 0;
    const auto says = [&asked](std::optional<bool> answer) {
        return [&asked, answer]() { ++asked; return answer; };
    };
    CHECK(CapsLockPressNeeded(belief, says(false), true, 20000));
    CHECK(asked == 1 && belief.known && !belief.on);
    belief = CapsLockBelief{};
    CHECK(!CapsLockPressNeeded(belief, says(true), true, 20000));
    CHECK(belief.known && belief.on);

    // Windows cannot be asked and nothing is known: nothing pressed, and
    // still nothing known, so the next key asks again.
    belief = CapsLockBelief{};
    asked = 0;
    CHECK(!CapsLockPressNeeded(belief, says(std::nullopt), true, 20000));
    CHECK(!CapsLockPressNeeded(belief, says(std::nullopt), false, 20000));
    CHECK(asked == 2 && !belief.known);

    // A belief past its second is not acted on when Windows cannot be asked:
    // nothing pressed, and it is forgotten rather than trusted.
    CapsLockNoted(belief, false, 30000);
    CHECK(!CapsLockPressNeeded(belief, says(std::nullopt), true, 30000 + kCapsLockTrustMs));
    CHECK(!belief.known);

    // Within its second, the belief decides and Windows is not asked: just
    // after a press from here, it may not have caught up.
    CapsLockNoted(belief, true, 40000);
    asked = 0;
    CHECK(!CapsLockPressNeeded(belief, says(false), true, 40500));
    CHECK(CapsLockPressNeeded(belief, says(std::nullopt), false, 40500));
    CHECK(asked == 0 && belief.known && belief.on);

    // The press itself: Caps Lock down and up by virtual key, so a Japanese
    // layout's 英数 at that place is not what it presses.
    INPUT toggle[2];
    BuildCapsLockToggle(toggle);
    CHECK(toggle[0].type == INPUT_KEYBOARD && toggle[1].type == INPUT_KEYBOARD);
    CHECK(toggle[0].ki.wVk == VK_CAPITAL && toggle[1].ki.wVk == VK_CAPITAL);
    CHECK(toggle[0].ki.dwFlags == 0);
    CHECK(toggle[1].ki.dwFlags == KEYEVENTF_KEYUP);
    CHECK(!(toggle[0].ki.dwFlags & KEYEVENTF_SCANCODE));

    // Caps Lock's scan code is what the Mac reports its changes with, and the
    // state is the modifiers byte's 0x10, clear of shift, control, alt and
    // the Windows key. Constants, so checked as this compiles: a CHECK of
    // one is a warning under MSVC's /W4.
    static_assert(kScanCapsLock == 0x3A);
    static_assert((kModifierCapsLock & 0x0F) == 0);
}

/// A key's events are applied in the order they were made, whatever order
/// their datagrams arrive in: an old release that turns up after a newer press
/// of the same key is passed over, or it lets go of a key the hand is on.
void TestHoldOrder() {
    using namespace media;
    const unsigned char wDown[] = {0x00, 0x11, 1, 0};
    const unsigned char wUp[] = {0x00, 0x11, 0, 0};
    const unsigned char leftUp[] = {1, 0};
    const unsigned char move[] = {0, 3, 0, 1};

    // A key by scan code, the same by virtual key, and a button are three.
    const uint32_t w = HoldTarget(8, wDown, sizeof(wDown));
    CHECK(w != 0 && w == HoldTarget(8, wUp, sizeof(wUp)));
    CHECK(HoldTarget(6, wDown, sizeof(wDown)) != w);
    CHECK(HoldTarget(3, leftUp, sizeof(leftUp)) != 0);
    CHECK(HoldTarget(3, leftUp, sizeof(leftUp)) != HoldTarget(3, wDown, 2));
    // Nothing held by a move, a scroll or text, nor by an event too short.
    CHECK(HoldTarget(2, move, sizeof(move)) == 0);
    CHECK(HoldTarget(4, move, 2) == 0);
    CHECK(HoldTarget(7, wDown, sizeof(wDown)) == 0);
    CHECK(HoldTarget(8, wDown, 2) == 0);
    CHECK(HoldTarget(3, leftUp, 1) == 0);

    // The case it is for: W-up (2), carried ahead of the newest, then W
    // pressed again (22) and applied first; the older datagram lands last.
    HoldOrder order;
    CHECK(HoldEventIsNewest(order, w, 22));
    CHECK(!HoldEventIsNewest(order, w, 2));
    // And the key's own next event still goes.
    CHECK(HoldEventIsNewest(order, w, 30));
    // Other keys and buttons are not held back by it.
    const uint32_t left = HoldTarget(3, leftUp, sizeof(leftUp));
    CHECK(HoldEventIsNewest(order, left, 5));
    // Nor is anything that holds nothing.
    CHECK(HoldEventIsNewest(order, 0, 1));
    CHECK(order.count == 2);

    // Bounded: full, the key not seen for longest makes way. The fillers
    // are of no kind, so none of them is W.
    order = HoldOrder{};
    for (int i = 0; i < kHoldOrderSlots; ++i) {
        HoldEventIsNewest(order, 0x1000000u + (uint32_t) i, 100u + (uint32_t) i);
    }
    CHECK(order.count == kHoldOrderSlots);
    CHECK(HoldEventIsNewest(order, w, 5000));
    CHECK(order.count == kHoldOrderSlots);
    CHECK(!HoldEventIsNewest(order, w, 4999));
    CHECK(!HoldEventIsNewest(order, 0x1000001u, 100));  // still kept
    // The one that made way is a stranger again.
    CHECK(HoldEventIsNewest(order, 0x1000000u, 1));
}

// ── One datagram's input events ──────────────────────────────────────────────

/// What the walk handed over to be applied.
struct AppliedInput {
    unsigned char kind;
    std::vector<unsigned char> body;
};

/// The host's walk with a stand-in for SendInput: everything applies but the
/// kind `refused`.
struct InputWalkRun {
    media::InputWalk walk;
    std::vector<AppliedInput> applied;
    unsigned char refused = 0;

    uint32_t Feed(const std::vector<unsigned char>& datagram) {
        // Copied to exactly its size, so a read past the end is one past an
        // allocation, which a sanitizer sees.
        const std::vector<unsigned char> exact(datagram.begin(), datagram.end());
        return walk.Apply(exact.data(), exact.size(),
                          [this](unsigned char kind, const unsigned char* body, size_t length) {
                              if (kind == refused) { return false; }
                              applied.push_back({kind, {body, body + length}});
                              return true;
                          });
    }
};

std::vector<unsigned char> InputEvent(uint32_t seq, unsigned char kind,
                                      const std::vector<unsigned char>& body) {
    std::vector<unsigned char> event(6);
    smt::PutBE(event.data(), seq, 4);
    event[4] = kind;
    event[5] = (unsigned char) body.size();
    event.insert(event.end(), body.begin(), body.end());
    return event;
}

std::vector<unsigned char> InputDatagram(int count, unsigned char flags,
                                         const std::vector<std::vector<unsigned char>>& events) {
    std::vector<unsigned char> datagram = {smt::kTypeInput, (unsigned char) count, flags, 0};
    for (const auto& event : events) {
        datagram.insert(datagram.end(), event.begin(), event.end());
    }
    return datagram;
}

/// What decides whether an event is applied, and what the Mac is told: a
/// key-up wrongly acknowledged is a key held down on the PC for good.
void TestInputWalk() {
    const std::vector<unsigned char> move = {0, 1, 0, 2};
    const std::vector<unsigned char> keyDown = {0x00, 0x11, 1, 0};
    const std::vector<unsigned char> keyUp = {0x00, 0x11, 0, 0};
    // A key with its character: longer than a plain one, by its length byte.
    const std::vector<unsigned char> keyWithCharacter = {0x00, 0x1E, 1, 0, 0x00, 0xE9};

    // Not input, or with no room for the header: nothing.
    InputWalkRun none;
    CHECK(none.Feed({}) == 0);
    CHECK(none.Feed({smt::kTypeInput, 1, 0}) == 0);
    CHECK(none.Feed({smt::kTypePing, 1, 0, 0, 0, 0, 0, 1, 1, 0}) == 0);
    CHECK(none.Feed({smt::kTypeInput, 5, 1, 0}) == 0);
    CHECK(none.applied.empty());

    // A count larger than what is there: what is there, and no further.
    InputWalkRun overCounted;
    CHECK(overCounted.Feed(InputDatagram(255, 0, {InputEvent(1, 8, keyWithCharacter),
                                                  InputEvent(2, 1, move)})) == 2);
    CHECK(overCounted.applied.size() == 2);
    CHECK(overCounted.applied[0].kind == 8 && overCounted.applied[0].body == keyWithCharacter);
    CHECK(overCounted.applied[1].kind == 1 && overCounted.applied[1].body == move);
    // And a smaller one is kept to.
    InputWalkRun underCounted;
    CHECK(underCounted.Feed(InputDatagram(1, 0, {InputEvent(1, 1, move),
                                                 InputEvent(2, 1, move)})) == 1);
    CHECK(underCounted.applied.size() == 1);

    // A body that runs past the datagram ends the walk, neither applied nor
    // acknowledged, so the whole copy that comes next is.
    InputWalkRun cutShort;
    std::vector<unsigned char> cut =
        InputDatagram(2, 0, {InputEvent(1, 1, move), InputEvent(2, 8, keyDown)});
    cut.pop_back();
    CHECK(cutShort.Feed(cut) == 1);
    CHECK(cutShort.applied.size() == 1);
    CHECK(cutShort.Feed(InputDatagram(1, 0, {InputEvent(2, 8, keyDown)})) == 2);
    CHECK(cutShort.applied.size() == 2);

    // A repeat is not applied again, and is counted.
    InputWalkRun repeated;
    const auto pair = InputDatagram(2, 0, {InputEvent(1, 8, keyDown), InputEvent(2, 8, keyUp)});
    CHECK(repeated.Feed(pair) == 2);
    CHECK(repeated.Feed(pair) == 2);
    CHECK(repeated.applied.size() == 2);
    CHECK(repeated.walk.Applied() == 2 && repeated.walk.Duplicates() == 2);

    // A gap holds the acknowledgement, though what follows it is applied; the
    // missing one is applied when it comes, and the line moves past them all.
    InputWalkRun gap;
    CHECK(gap.Feed(InputDatagram(1, 0, {InputEvent(1, 1, move)})) == 1);
    CHECK(gap.Feed(InputDatagram(2, 0, {InputEvent(3, 1, move), InputEvent(4, 1, move)})) == 1);
    CHECK(gap.applied.size() == 3);
    CHECK(gap.Feed(InputDatagram(1, 0, {InputEvent(2, 1, move)})) == 4);
    CHECK(gap.applied.size() == 4);
    // The first datagram of a session to survive says nothing of those before.
    InputWalkRun lateStart;
    CHECK(lateStart.Feed(InputDatagram(1, 0, {InputEvent(3, 1, move)})) == 0);

    // With the floor flag, what lies below the first event is done with: the
    // acknowledgement steps over the gap, and one that turns up late from
    // below it is passed over.
    InputWalkRun floor;
    CHECK(floor.Feed(InputDatagram(1, 0, {InputEvent(1, 1, move)})) == 1);
    CHECK(floor.Feed(InputDatagram(1, 0x01, {InputEvent(5, 1, move)})) == 5);
    CHECK(floor.applied.size() == 2);
    CHECK(floor.Feed(InputDatagram(1, 0, {InputEvent(3, 8, keyDown)})) == 5);
    CHECK(floor.applied.size() == 2 && floor.walk.Duplicates() == 1);
    // A lower floor, from a datagram overtaken on the way, does not bring it down.
    CHECK(floor.Feed(InputDatagram(1, 0x01, {InputEvent(4, 1, move)})) == 5);
    CHECK(floor.applied.size() == 2);
    // The bits beside it mean nothing yet.
    InputWalkRun otherFlags;
    CHECK(otherFlags.Feed(InputDatagram(1, 0xFE, {InputEvent(5, 1, move)})) == 0);

    // One that failed to apply is acknowledged and not tried again: it would
    // fail in every copy, and hold the line for the rest of the session.
    InputWalkRun failing;
    failing.refused = 8;
    const auto refused = InputDatagram(2, 0, {InputEvent(1, 8, keyDown), InputEvent(2, 1, move)});
    CHECK(failing.Feed(refused) == 2);
    CHECK(failing.walk.Failed() == 1 && failing.walk.Applied() == 1);
    failing.refused = 0;
    CHECK(failing.Feed(refused) == 2);
    CHECK(failing.applied.size() == 1 && failing.walk.Duplicates() == 2);

    // A key's older event, overtaken by its newer one, is passed over and
    // acknowledged all the same. See HoldOrder.
    InputWalkRun overtaken;
    CHECK(overtaken.Feed(InputDatagram(1, 0, {InputEvent(2, 8, keyDown)})) == 0);
    CHECK(overtaken.Feed(InputDatagram(1, 0, {InputEvent(1, 8, keyUp)})) == 2);
    CHECK(overtaken.applied.size() == 1 && overtaken.walk.Duplicates() == 1);

    // A new session starts from 1 again, with nothing carried over.
    floor.walk.Reset();
    CHECK(floor.walk.Acknowledged() == 0 && floor.walk.Applied() == 0);
    CHECK(floor.Feed(InputDatagram(1, 0, {InputEvent(1, 8, keyDown)})) == 1);
    CHECK(floor.applied.size() == 3);
}

/// The digits of a vector file: "#" starts a comment, to the end of its line.
std::string HexDigits(const std::string& text) {
    std::string hex;
    bool comment = false;
    for (char c : text) {
        if (c == '#') { comment = true; }
        if (c == '\n') { comment = false; }
        if (!comment && std::isxdigit((unsigned char) c)) { hex += c; }
    }
    return hex;
}

/// The datagram InputBatchTests.swift holds the Mac to, through the host's
/// walk: the two programs agree on every byte of it.
void TestInputVector(const std::wstring& dir) {
    const std::vector<unsigned char> datagram =
        FromHex(HexDigits(ReadVector(dir, L"..\\input-vector\\batch.hex")));

    InputWalkRun run;
    CHECK(run.Feed(datagram) == 0x108);
    const std::vector<AppliedInput> expected = {
        {1, {0x7F, 0xFF, 0x7F, 0xFF}},
        {3, {1, 1}},
        {8, {0x00, 0x1E, 1, 0x10, 0x00, 0xE9}},
        {7, {0xD8, 0x3D, 0xDE, 0x00}},
        {4, {0xFF, 0x88}},
        {8, {0x00, 0x1E, 0, 0x10}},
        {3, {1, 0}},
    };
    CHECK(run.applied.size() == expected.size());
    for (size_t i = 0; i < expected.size() && i < run.applied.size(); ++i) {
        CHECK(run.applied[i].kind == expected[i].kind && run.applied[i].body == expected[i].body);
    }
    CHECK(run.Feed(datagram) == 0x108);
    CHECK(run.walk.Applied() == 7 && run.walk.Duplicates() == 7 && run.walk.Failed() == 0);
}

// ── Lost video, sent again ───────────────────────────────────────────────────

/// A kept picture whose every datagram has gone out.
media::SentVideo SentPicture(uint32_t frameId, size_t size, size_t sent) {
    media::SentVideo video;
    video.bytes.assign(size, (unsigned char) frameId);
    video.frameId = frameId;
    video.sent = sent;
    return video;
}

/// Everything owed now, as "frame:offset+length" separated by spaces.
std::string SentAgain(media::VideoResender& resender, size_t payload, double nowMs) {
    std::string out;
    media::VideoResender::Piece piece;
    while (resender.Next(payload, nowMs, piece)) {
        out += (out.empty() ? "" : " ") + std::to_string(piece.video->frameId) + ":"
             + std::to_string(piece.offset) + "+" + std::to_string(piece.length);
    }
    return out;
}

void TestResendRequest() {
    using namespace media;
    ResendRange ranges[kMaxResendRanges];
    std::vector<unsigned char> request = {0x42, 1, 0, 0, 0, 0, 0, 9, 0, 0, 5, 0, 1, 0};
    CHECK(ParseResendRequest(request.data(), request.size(), ranges) == 1);
    CHECK(ranges[0].frameId == 9 && ranges[0].start == 5 && ranges[0].end == 256);
    // Cut short, at every length: nothing of it is taken.
    for (size_t length = 0; length < request.size(); ++length) {
        CHECK(ParseResendRequest(request.data(), length, ranges) == 0);
    }
    // No ranges, more than there may be, and one that ends where it starts.
    request[1] = 0;
    CHECK(ParseResendRequest(request.data(), request.size(), ranges) == 0);
    request.resize(kResendHeader + 40 * kResendRangeBytes, 1);
    request[1] = 33;
    CHECK(ParseResendRequest(request.data(), request.size(), ranges) == 0);
    const unsigned char empty[] = {0x42, 1, 0, 0, 0, 0, 0, 9, 0, 0, 5, 0, 0, 5};
    CHECK(ParseResendRequest(empty, sizeof(empty), ranges) == 0);
}

void TestResend() {
    using namespace media;
    constexpr unsigned kBitrate = 12000000;
    VideoResender resender;

    // A Mac that did not say it would ask is sent nothing again.
    resender.Reset(false, kBitrate);
    resender.Keep(SentPicture(1, 5000, 5000), 0);
    resender.Ask({1, 0, 1212});
    CHECK(SentAgain(resender, 1212, 1).empty());

    // The bytes asked for and no others, cut to the datagram.
    resender.Reset(true, kBitrate);
    resender.Keep(SentPicture(1, 5000, 5000), 0);
    resender.Keep(SentPicture(2, 700, 700), 5);
    resender.Ask({1, 1212, 2424});
    CHECK(SentAgain(resender, 1212, 10) == "1:1212+1212");
    resender.Ask({1, 1212, 3000});
    CHECK(SentAgain(resender, 1212, 10) == "1:1212+1212 1:2424+576");
    // "To the end" is the end there is, and a picture lost whole is all of it.
    resender.Ask({1, 4848, kResendToEnd});
    resender.Ask({2, 0, kResendToEnd});
    CHECK(SentAgain(resender, 1212, 10) == "1:4848+152 2:0+700");
    CHECK(resender.Refused() == 0);
    // Past the end, or a picture never sent.
    resender.Ask({2, 700, kResendToEnd});
    CHECK(SentAgain(resender, 1212, 10).empty() && resender.Refused() == 0);
    resender.Ask({3, 0, kResendToEnd});
    CHECK(SentAgain(resender, 1212, 10).empty() && resender.Refused() == 1);

    // Asked for twice before it went, it goes once.
    resender.Reset(true, kBitrate);
    resender.Keep(SentPicture(1, 5000, 5000), 0);
    resender.Ask({1, 1212, 3636});
    resender.Ask({1, 1212, 3636});
    resender.Ask({1, 2424, 3636});
    CHECK(SentAgain(resender, 1212, 1) == "1:1212+1212 1:2424+1212");

    // A keyframe still going out: only what has already gone is late.
    resender.Reset(true, kBitrate);
    SentVideo& leaving = resender.Keep(SentPicture(7, 100000, 0), 0);
    resender.Ask({7, 0, kResendToEnd});
    CHECK(SentAgain(resender, 1212, 1).empty());
    leaving.sent = 2424;
    resender.Ask({7, 1212, kResendToEnd});
    CHECK(SentAgain(resender, 1212, 1) == "7:1212+1212");
    CHECK(resender.Refused() == 0);
}

/// What no Mac, and no path however bad, can make the host send.
void TestResendLimits() {
    using namespace media;
    constexpr unsigned kBitrate = 12000000;
    VideoResender resender;

    // One picture: about once over, however often it is asked for. The clock
    // moves so that the bitrate's share is not what stops it.
    resender.Reset(true, kBitrate);
    resender.Keep(SentPicture(1, 12120, 12120), 0);
    size_t again = 0;
    VideoResender::Piece piece;
    for (int ask = 0; ask < 50; ++ask) {
        resender.Ask({1, 0, kResendToEnd});
        while (resender.Next(1212, ask * 10.0, piece)) { again += piece.length; }
    }
    CHECK(again == 12120);
    CHECK(resender.Refused() >= 49);
    // One datagram's worth may be tried four times: it can be lost again.
    resender.Keep(SentPicture(2, 1212, 1212), 500);
    again = 0;
    for (int ask = 0; ask < 50; ++ask) {
        resender.Ask({2, 0, kResendToEnd});
        while (resender.Next(1212, 500 + ask, piece)) { ++again; }
    }
    CHECK(again == 4);

    // All of it: a quarter of the bitrate over ten seconds, with half a second
    // of that at once, from a Mac that asks for every picture whole.
    resender.Reset(true, kBitrate);
    size_t bytes = 0;
    for (int frame = 1; frame <= 600; ++frame) {
        const double now = frame * 1000.0 / 60.0;
        resender.Keep(SentPicture((uint32_t) frame, 25000, 25000), now);
        resender.Ask({(uint32_t) frame, 0, kResendToEnd});
        while (resender.Next(1212, now, piece)) { bytes += piece.length + kVideoDatagramOverhead; }
    }
    const double share = kBitrate / 8.0 / 4.0;
    CHECK(bytes <= share * 10.5);
    CHECK(bytes >= share * 10.0);

    // Asked for faster than it can be sent: no more than so many wait.
    resender.Reset(true, kBitrate);
    resender.Keep(SentPicture(1, 1000000, 1000000), 0);
    for (uint32_t i = 0; i < 1000; ++i) { resender.Ask({1, i * 100, i * 100 + 1}); }
    CHECK(resender.Refused() == 1000 - VideoResender::kMaxAsked);

    // What is kept: a second of it, and 8 MiB.
    resender.Reset(true, kBitrate);
    for (uint32_t frame = 1; frame <= 1000; ++frame) {
        resender.Keep(SentPicture(frame, 25000, 25000), frame * 10.0);
    }
    CHECK(resender.KeptPictures() == 101);
    resender.Ask({899, 0, 1});
    CHECK(SentAgain(resender, 1212, 10000).empty());
    resender.Ask({900, 0, 1});
    CHECK(SentAgain(resender, 1212, 10000) == "900:0+1");
    // Nothing new sent, and the pictures there are have gone stale.
    resender.Ask({1000, 0, 1});
    CHECK(SentAgain(resender, 1212, 11001).empty());
    for (uint32_t frame = 1001; frame <= 1040; ++frame) {
        resender.Keep(SentPicture(frame, 1000000, 1000000), 10000);
    }
    CHECK(resender.KeptBytes() == 8000000 && resender.KeptPictures() == 8);
    // One larger than all of that is kept alone, while it is the newest.
    resender.Keep(SentPicture(1041, 10000000, 10000000), 10000);
    CHECK(resender.KeptPictures() == 1);
    resender.Keep(SentPicture(1042, 10, 10), 10000);
    CHECK(resender.KeptPictures() == 1 && resender.KeptBytes() == 10);
}

/// The request VideoRepairTests.swift holds the Mac to: the two programs agree
/// on every byte of it.
void TestResendVector(const std::wstring& dir) {
    const std::vector<unsigned char> request =
        FromHex(HexDigits(ReadVector(dir, L"..\\resend-vector\\request.hex")));
    media::ResendRange ranges[media::kMaxResendRanges];
    CHECK(!request.empty() && request[0] == smt::kTypeResend);
    CHECK(media::ParseResendRequest(request.data(), request.size(), ranges) == 3);
    CHECK(ranges[0].frameId == 0x102 && ranges[0].start == 1212 && ranges[0].end == 2424);
    CHECK(ranges[1].frameId == 0x102 && ranges[1].start == 4848
          && ranges[1].end == media::kResendToEnd);
    CHECK(ranges[2].frameId == 0x104 && ranges[2].start == 0
          && ranges[2].end == media::kResendToEnd);
}

void TestStrandedWindows() {
    const HWND app = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x1000));
    const HWND other_app = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x2000));
    const HWND dialog = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x3000));
    const HWND broker_frame = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x4000));
    StreamedWindow slot;
    slot.window = app;
    slot.pid = 100;
    slot.desired = RECT{0, 0, 1280, 800};
    slot.held = true;
    const std::vector<StreamedWindow> streamed{slot};
    const RECT inside{400, 300, 800, 500};
    const RECT elsewhere{2000, 1000, 2400, 1200};
    const std::vector<OwnerLink> none;

    // Nothing streamed: nothing belongs.
    CHECK(!PartOfTheStream(dialog, 300, none, inside, false, {}));
    // The streamed window itself, and its own process's dialogs, wherever they are.
    CHECK(PartOfTheStream(app, 100, none, elsewhere, false, streamed));
    CHECK(PartOfTheStream(dialog, 100, none, elsewhere, false, streamed));
    // A credential prompt from another process, owned by the streamed window.
    CHECK(PartOfTheStream(dialog, 300, {OwnerLink{app, 100}}, elsewhere, false, streamed));
    // Owned through a window of its own process first: the chain still reaches it.
    CHECK(PartOfTheStream(dialog, 300, {OwnerLink{broker_frame, 300}, OwnerLink{app, 100}},
                          elsewhere, false, streamed));
    // Owned by another window of the streamed process.
    CHECK(PartOfTheStream(dialog, 300, {OwnerLink{other_app, 100}}, elsewhere, false, streamed));
    // Owned by something that is not streamed, and out of the picture: carried off.
    CHECK(!PartOfTheStream(dialog, 300, {OwnerLink{other_app, 200}}, elsewhere, false,
                           streamed));

    // Unowned, in front of the streamed window and over it: in the picture.
    CHECK(PartOfTheStream(dialog, 300, none, inside, false, streamed));
    // The same window BEHIND it, which the Mac's pinning puts every ordinary
    // window: hidden from everybody, so carried off.
    std::vector<StreamedWindow> passed{slot};
    NoteMet(app, passed);
    CHECK(passed[0].met);
    CHECK(!PartOfTheStream(dialog, 300, none, inside, false, passed));
    // Unless it is always on top, and so over the streamed window anyway.
    CHECK(PartOfTheStream(dialog, 300, none, inside, true, passed));
    // Meeting some other window says nothing about this one.
    std::vector<StreamedWindow> unmet{slot};
    NoteMet(other_app, unmet);
    CHECK(!unmet[0].met);
    // Judged by its middle: a corner over the streamed window is not enough.
    CHECK(!PartOfTheStream(dialog, 300, none, RECT{1279, 0, 1600, 300}, true, streamed));
    CHECK(!PartOfTheStream(dialog, 300, none, RECT{1000, 0, 1600, 300}, true, streamed));
    CHECK(PartOfTheStream(dialog, 300, none, RECT{1000, 0, 1500, 300}, true, streamed));
    // A slot that is not held has no area to be in.
    StreamedWindow loose = slot;
    loose.held = false;
    CHECK(!PartOfTheStream(dialog, 300, none, inside, true, {loose}));
    // No pid known never matches another unknown pid.
    StreamedWindow nameless;
    nameless.window = app;
    CHECK(!PartOfTheStream(dialog, 0, {OwnerLink{other_app, 0}}, elsewhere, false, {nameless}));

    CHECK(MiddleInside(RECT{0, 0, 10, 10}, RECT{0, 0, 6, 6}));
    CHECK(!MiddleInside(RECT{0, 0, 10, 10}, RECT{0, 0, 5, 5}));
    CHECK(MiddleInside(RECT{0, 0, 10, 10}, RECT{5, 5, 6, 6}));
}

void TestForegroundBound() {
    // The holder's queue is joined only when there is a holder, it is another
    // thread, and Windows does not already call it hung.
    CHECK(JoinsHolderQueue(20, 10, false));
    CHECK(!JoinsHolderQueue(20, 10, true));
    CHECK(!JoinsHolderQueue(0, 10, false));
    CHECK(!JoinsHolderQueue(10, 10, false));

    // A request finishing late puts the newest request's window in front.
    const HWND first = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x1000));
    const HWND second = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x2000));
    ForegroundTurns turns;
    const ForegroundTurns::Turn one = turns.Begin(first);
    CHECK(!turns.Overtaken(one));
    CHECK(turns.Wanted(one, first) == first);
    const ForegroundTurns::Turn two = turns.Begin(second);
    CHECK(turns.Overtaken(one));
    CHECK(turns.Wanted(one, first) == second);
    CHECK(!turns.Overtaken(two));
    CHECK(turns.Wanted(two, second) == second);
    turns.Begin(first);
    CHECK(turns.Wanted(two, second) == first);

    // One thread at a time joins a queue: a fresh worker never joins beside
    // one given up on while it is joined. Free again once that one has left.
    CHECK(turns.BeginJoin());
    CHECK(!turns.BeginJoin());
    turns.EndJoin();
    CHECK(turns.BeginJoin());
    turns.EndJoin();

    // A worker is replaced only once its request has run past the bound, and
    // only so many times; an idle one never.
    CHECK(DecideStuckWorker(0, 0) == StuckWorker::Keep);
    CHECK(DecideStuckWorker(kForegroundStuckMs - 1, 0) == StuckWorker::Keep);
    CHECK(DecideStuckWorker(kForegroundStuckMs, 0) == StuckWorker::Replace);
    CHECK(DecideStuckWorker(kForegroundStuckMs * 10, kForegroundMaxReplacements - 1)
          == StuckWorker::Replace);
    CHECK(DecideStuckWorker(kForegroundStuckMs, kForegroundMaxReplacements)
          == StuckWorker::Exhausted);
    CHECK(DecideStuckWorker(kForegroundStuckMs - 1, kForegroundMaxReplacements)
          == StuckWorker::Keep);
    CHECK(DecideStuckWorker(0, kForegroundMaxReplacements + 5) == StuckWorker::Keep);
    CHECK(DecideStuckWorker(60, 1, 50, 2) == StuckWorker::Replace);
    CHECK(DecideStuckWorker(60, 2, 50, 2) == StuckWorker::Exhausted);
    // Past the command thread's own wait, so the bound it keeps is unchanged,
    // and a few replacements at most over the host's life.
    static_assert(kForegroundStuckMs > kForegroundWaitMs);
    static_assert(kForegroundMaxReplacements >= 2 && kForegroundMaxReplacements <= 3);
    static_assert(kForegroundProbeMs < kForegroundWaitMs);

    // Never destroyed, as in the host: its thread outlives this test.
    LatestJobWorker& worker = *new LatestJobWorker;

    // Quick work is waited for, and has happened by the time it returns.
    std::atomic<int> ran{0};
    uint64_t ticket = worker.Submit([&ran] { ran.fetch_add(1); });
    CHECK(ticket != 0);
    CHECK(worker.WaitFor(ticket, kForegroundWaitMs));
    CHECK(ran.load() == 1);

    // Work that does not finish is not waited for past the bound. Requests
    // made meanwhile do not start threads of their own: each replaces the one
    // waiting, and only the newest runs once the worker is free.
    HANDLE release = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    HANDLE started = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    CHECK(release != nullptr && started != nullptr);
    std::atomic<int> stuck_done{0};
    std::atomic<int> replaced_ran{0};
    std::atomic<int> newest_ran{0};
    const ULONGLONG start = GetTickCount64();
    const uint64_t stuck = worker.Submit([release, started, &stuck_done] {
        SetEvent(started);
        WaitForSingleObject(release, 10000);
        stuck_done.fetch_add(1);
    });
    CHECK(!worker.WaitFor(stuck, 100));
    const ULONGLONG waited = GetTickCount64() - start;
    CHECK(waited >= 50 && waited < 2000);
    CHECK(WaitForSingleObject(started, 5000) == WAIT_OBJECT_0);
    const uint64_t replaced = worker.Submit([&replaced_ran] { replaced_ran.fetch_add(1); });
    const uint64_t newest = worker.Submit([&newest_ran] { newest_ran.fetch_add(1); });
    CHECK(replaced != 0 && newest > replaced && replaced > stuck);
    CHECK(!worker.WaitFor(newest, 50));
    CHECK(stuck_done.load() == 0 && newest_ran.load() == 0);
    SetEvent(release);
    CHECK(worker.WaitFor(newest, 5000));
    CHECK(stuck_done.load() == 1);
    CHECK(newest_ran.load() == 1);
    CHECK(replaced_ran.load() == 0);
    // A request replaced before it ran counts as done once a newer one is.
    CHECK(worker.WaitFor(replaced, 0));
    CHECK(worker.WaitFor(stuck, 0));
    // And the same thread carries on.
    ticket = worker.Submit([&ran] { ran.fetch_add(1); });
    CHECK(worker.WaitFor(ticket, 5000));
    CHECK(ran.load() == 2);
    CloseHandle(release);
    CloseHandle(started);

    // A worker stuck past the bound is given up on, and a fresh one runs what
    // waits behind it; the stuck one finishes later and leaves. Twice here, and
    // then no more.
    LatestJobWorker& stuck_worker = *new LatestJobWorker;
    CHECK(stuck_worker.ReplaceIfStuck(50, 2) == StuckWorker::Keep);   // never started
    HANDLE hold = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    CHECK(hold != nullptr);
    std::atomic<int> held_done{0};
    std::atomic<int> after_ran{0};
    auto held = [hold, &held_done] {
        WaitForSingleObject(hold, 10000);
        held_done.fetch_add(1);
    };
    uint64_t held_ticket = stuck_worker.Submit(held);
    CHECK(held_ticket != 0);
    CHECK(!stuck_worker.WaitFor(held_ticket, 20));
    CHECK(stuck_worker.ReplaceIfStuck(5000, 2) == StuckWorker::Keep);   // not long enough
    Sleep(80);
    // Its replacement takes the next request, and gets stuck in turn.
    held_ticket = stuck_worker.Submit(held);
    CHECK(stuck_worker.ReplaceIfStuck(50, 2) == StuckWorker::Replace);
    CHECK(!stuck_worker.WaitFor(held_ticket, 30));
    Sleep(80);
    CHECK(stuck_worker.ReplaceIfStuck(50, 2) == StuckWorker::Replace);
    // The second replacement is free, and runs what is handed to it.
    uint64_t after = stuck_worker.Submit([&after_ran] { after_ran.fetch_add(1); });
    CHECK(stuck_worker.WaitFor(after, 5000));
    CHECK(after_ran.load() == 1);
    CHECK(held_done.load() == 0);
    // Stuck once more, there are no replacements left.
    held_ticket = stuck_worker.Submit(held);
    CHECK(!stuck_worker.WaitFor(held_ticket, 30));
    Sleep(80);
    CHECK(stuck_worker.ReplaceIfStuck(50, 2) == StuckWorker::Exhausted);
    // Let go, every stuck job finishes, and the last worker carries on.
    SetEvent(hold);
    CHECK(stuck_worker.WaitFor(held_ticket, 5000));
    after = stuck_worker.Submit([&after_ran] { after_ran.fetch_add(1); });
    CHECK(stuck_worker.WaitFor(after, 5000));
    CHECK(after_ran.load() == 2);
    for (int i = 0; i < 100 && held_done.load() < 3; ++i) {
        Sleep(20);
    }
    CHECK(held_done.load() == 3);
    CHECK(stuck_worker.ReplaceIfStuck(50, 2) == StuckWorker::Keep);   // idle
    CloseHandle(hold);
}

void TestAudioSource() {
    using namespace media;
    // Process loopback came with build 20348.
    CHECK(!VersionHasAppSound(10, 19045));   // Windows 10 22H2
    CHECK(!VersionHasAppSound(10, 20347));
    CHECK(VersionHasAppSound(10, 20348));
    CHECK(VersionHasAppSound(10, 22631));    // Windows 11
    CHECK(VersionHasAppSound(11, 0));
    CHECK(!VersionHasAppSound(6, 30000));
    // The reply says what will be sent, not what was asked.
    CHECK(std::strcmp(AudioSourceReply(true, true), "apps") == 0);
    CHECK(std::strcmp(AudioSourceReply(true, false), "system") == 0);
    CHECK(std::strcmp(AudioSourceReply(false, true), "system") == 0);
    CHECK(std::strcmp(AudioSourceReply(false, false), "system") == 0);
}

void TestVideoCodecs() {
    using namespace media;
    using Codecs = std::vector<VideoCodec>;
    // A Mac that predates the field sends nothing, and gets H.264.
    CHECK(ParseVideoCodecs("") == Codecs{VideoCodec::H264});
    CHECK(ParseVideoCodecs("hevc,h264") == (Codecs{VideoCodec::Hevc, VideoCodec::H264}));
    CHECK(ParseVideoCodecs("h264,hevc") == (Codecs{VideoCodec::H264, VideoCodec::Hevc}));
    CHECK(ParseVideoCodecs(" hevc , h264 ") == (Codecs{VideoCodec::Hevc, VideoCodec::H264}));
    // Names this host has never heard of are passed over, and so are repeats.
    CHECK(ParseVideoCodecs("av1,hevc,hevc") == Codecs{VideoCodec::Hevc});
    CHECK(ParseVideoCodecs("av1") == Codecs{VideoCodec::H264});
    CHECK(ParseVideoCodecs(",,") == Codecs{VideoCodec::H264});

    // The Mac's first choice this PC can encode.
    CHECK(ChooseVideoCodec({VideoCodec::Hevc, VideoCodec::H264}, true) == VideoCodec::Hevc);
    CHECK(ChooseVideoCodec({VideoCodec::Hevc, VideoCodec::H264}, false) == VideoCodec::H264);
    CHECK(ChooseVideoCodec({VideoCodec::H264, VideoCodec::Hevc}, true) == VideoCodec::H264);
    CHECK(ChooseVideoCodec({VideoCodec::H264}, true) == VideoCodec::H264);
    // HEVC alone on a PC without it: H.264, which every Mac decodes.
    CHECK(ChooseVideoCodec({VideoCodec::Hevc}, false) == VideoCodec::H264);
    CHECK(std::strcmp(VideoCodecName(VideoCodec::Hevc), "hevc") == 0);
    CHECK(std::strcmp(VideoCodecName(VideoCodec::H264), "h264") == 0);

    // HEVC NAL headers are two bytes, the type in bits 1-6 of the first.
    const unsigned char vps[] = {0x40, 0x01};
    const unsigned char idrWRadl[] = {0x26, 0x01};   // 19
    const unsigned char idrNLp[] = {0x28, 0x01};     // 20
    const unsigned char cra[] = {0x2A, 0x01};        // 21
    const unsigned char trailR[] = {0x02, 0x01};     // 1
    CHECK(NalType(VideoCodec::Hevc, vps) == 32);
    CHECK(NalType(VideoCodec::Hevc, idrWRadl) == 19);
    CHECK(NalType(VideoCodec::Hevc, idrNLp) == 20);
    CHECK(NalType(VideoCodec::Hevc, cra) == 21);
    CHECK(NalType(VideoCodec::Hevc, trailR) == 1);
    // The same byte read as H.264 is a different unit altogether.
    const unsigned char sps264[] = {0x67};
    CHECK(NalType(VideoCodec::H264, sps264) == 7);
    CHECK(NalType(VideoCodec::Hevc, sps264) == 51);

    // A keyframe as the encoder emits it: parameter sets, then the slice.
    const unsigned char hevcIdr[] = {
        0, 0, 0, 1, 0x40, 0x01, 0x0C,    // VPS
        0, 0, 0, 1, 0x42, 0x01, 0x01,    // SPS
        0, 0, 0, 1, 0x44, 0x01, 0xC1,    // PPS
        0, 0, 1, 0x26, 0x01, 0xAF, 0x00  // IDR_W_RADL
    };
    CHECK(StartsWithParameterSets(VideoCodec::Hevc, hevcIdr, sizeof(hevcIdr)));
    CHECK(ContainsKeyframe(VideoCodec::Hevc, hevcIdr, sizeof(hevcIdr)));
    // Without them in front, the host has to prefix its own.
    const unsigned char hevcBareCra[] = {0, 0, 0, 1, 0x2A, 0x01, 0xAF};
    CHECK(!StartsWithParameterSets(VideoCodec::Hevc, hevcBareCra, sizeof(hevcBareCra)));
    CHECK(ContainsKeyframe(VideoCodec::Hevc, hevcBareCra, sizeof(hevcBareCra)));
    // A P-frame behind an access unit delimiter (35) is not a keyframe.
    const unsigned char hevcP[] = {0, 0, 0, 1, 0x46, 0x01, 0x10,
                                   0, 0, 0, 1, 0x02, 0x01, 0xD0};
    CHECK(!ContainsKeyframe(VideoCodec::Hevc, hevcP, sizeof(hevcP)));
    CHECK(!StartsWithParameterSets(VideoCodec::Hevc, hevcP, sizeof(hevcP)));
    // Too short for a two-byte header: nothing to read.
    const unsigned char truncated[] = {0, 0, 1, 0x26};
    CHECK(!ContainsKeyframe(VideoCodec::Hevc, truncated, sizeof(truncated)));

    // H.264 as before: SPS first on an IDR, type 5 the keyframe.
    const unsigned char h264Idr[] = {0, 0, 0, 1, 0x67, 0x64, 0, 0, 0, 1, 0x68, 0xEE,
                                     0, 0, 1, 0x65, 0x88};
    CHECK(StartsWithParameterSets(VideoCodec::H264, h264Idr, sizeof(h264Idr)));
    CHECK(ContainsKeyframe(VideoCodec::H264, h264Idr, sizeof(h264Idr)));
    const unsigned char h264P[] = {0, 0, 0, 1, 0x41, 0x9A};
    CHECK(!ContainsKeyframe(VideoCodec::H264, h264P, sizeof(h264P)));
    // An HEVC VPS is not an H.264 SPS, and the other way round.
    CHECK(!StartsWithParameterSets(VideoCodec::H264, hevcIdr, sizeof(hevcIdr)));
    CHECK(!StartsWithParameterSets(VideoCodec::Hevc, h264Idr, sizeof(h264Idr)));
}

void TestMouseFence() {
    using namespace solstream;
    // The capture display parked right of a 3440-wide primary.
    const RECT fence{3440, 0, 3440 + 2560, 1440};
    const RECT primary{0, 0, 3440, 1440};
    CHECK(InFence(fence, POINT{3440, 0}));
    CHECK(InFence(fence, POINT{3440 + 2559, 1439}));
    CHECK(!InFence(fence, POINT{3439, 10}));
    CHECK(!InFence(fence, POINT{3440 + 2560, 10}));
    CHECK(!InFence(RECT{}, POINT{0, 0}));

    // Stopped at the wall, on the last column of the real screen.
    POINT to = ClampInto(primary, POINT{3500, 33});
    CHECK(to.x == 3439 && to.y == 33);
    to = ClampInto(primary, POINT{4000, 2000});
    CHECK(to.x == 3439 && to.y == 1439);
    to = ClampInto(primary, POINT{-5, -5});
    CHECK(to.x == 0 && to.y == 0);
    to = ClampInto(RECT{}, POINT{3500, 33});
    CHECK(to.x == 3500 && to.y == 33);

    // Only what the host sent for the Mac says the Mac is driving: the fence's
    // own re-sent click is injected too, and so is any macro tool's.
    CHECK(IsMacInjected(LLMHF_INJECTED, kMacInputSignature));
    CHECK(IsMacInjected(LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED, kMacInputSignature));
    CHECK(!IsMacInjected(LLMHF_INJECTED, 0));
    CHECK(!IsMacInjected(LLMHF_INJECTED, 0x12345678));
    CHECK(!IsMacInjected(0, kMacInputSignature));
    {
        // A click on the fence, sent again by the fence itself, and another
        // 400 ms later: the hook's bookkeeping, as FenceHookProc keeps it.
        FenceState replay;
        uint64_t mac_at = 0;
        auto driving = [&mac_at](uint64_t now) { return mac_at != 0 && now - mac_at < 1000; };
        FenceAction first = DecideFence(false, WM_LBUTTONDOWN, 0, true, driving(5000), replay);
        CHECK(first.clamp && first.swallow);
        if (IsMacInjected(LLMHF_INJECTED, 0)) {  // the re-sent click, at 5010
            mac_at = 5010;
        }
        FenceAction again = DecideFence(false, WM_LBUTTONDOWN, 0, true, driving(5400), replay);
        CHECK(again.clamp && again.swallow);
        // The Mac's own click does hold it open, for a second.
        if (IsMacInjected(LLMHF_INJECTED, kMacInputSignature)) {
            mac_at = 6000;
        }
        again = DecideFence(false, WM_MOUSEMOVE, 0, true, driving(6400), replay);
        CHECK(!again.clamp && !again.swallow);
        again = DecideFence(false, WM_MOUSEMOVE, 0, true, driving(7100), replay);
        CHECK(again.clamp);
    }

    // The Mac's input is never touched, nor anything off the fence.
    FenceState state;
    FenceAction action = DecideFence(true, WM_LBUTTONDOWN, 0, true, false, state);
    CHECK(!action.clamp && !action.swallow);
    action = DecideFence(false, WM_LBUTTONDOWN, 0, false, false, state);
    CHECK(!action.clamp && !action.swallow);
    // The hand's movement goes through, for a game's raw input, and is put back.
    action = DecideFence(false, WM_MOUSEMOVE, 0, true, false, state);
    CHECK(action.clamp && !action.swallow);
    // Not while the Mac is driving: the pointer is on the fence because the
    // Mac put it there.
    action = DecideFence(false, WM_MOUSEMOVE, 0, true, true, state);
    CHECK(!action.clamp && !action.swallow);
    action = DecideFence(false, WM_LBUTTONDOWN, 0, true, true, state);
    CHECK(!action.clamp && !action.swallow && state.held == 0);
    // A click on the fence is held back, to be sent again from the wall...
    action = DecideFence(false, WM_LBUTTONDOWN, 0, true, false, state);
    CHECK(action.clamp && action.swallow && state.held == 1);
    // ...and so is its release, even once the pointer is off the fence, or
    // it would arrive before the press.
    action = DecideFence(false, WM_LBUTTONUP, 0, false, false, state);
    CHECK(!action.clamp && action.swallow && state.held == 0);
    // A release whose press went through is left alone.
    action = DecideFence(false, WM_LBUTTONUP, 0, false, false, state);
    CHECK(!action.swallow);
    action = DecideFence(false, WM_XBUTTONDOWN, MAKELONG(0, XBUTTON2), true, false, state);
    CHECK(action.swallow && state.held == 16);
    action = DecideFence(false, WM_XBUTTONUP, MAKELONG(0, XBUTTON2), false, false, state);
    CHECK(action.swallow && state.held == 0);
    action = DecideFence(false, WM_MOUSEWHEEL, 0, true, false, state);
    CHECK(action.clamp && action.swallow && state.held == 0);

    DWORD data = 1;
    CHECK(ResendFlags(WM_LBUTTONDOWN, 0, data) == MOUSEEVENTF_LEFTDOWN && data == 0);
    CHECK(ResendFlags(WM_RBUTTONUP, 0, data) == MOUSEEVENTF_RIGHTUP);
    CHECK(ResendFlags(WM_XBUTTONDOWN, MAKELONG(0, XBUTTON2), data) == MOUSEEVENTF_XDOWN
          && data == XBUTTON2);
    CHECK(ResendFlags(WM_MOUSEWHEEL, MAKELONG(0, static_cast<WORD>(-WHEEL_DELTA)), data)
              == MOUSEEVENTF_WHEEL
          && static_cast<LONG>(data) == -WHEEL_DELTA);
    CHECK(ResendFlags(WM_MOUSEMOVE, 0, data) == 0);
}

/// A square of nothing with a solid rectangle in it.
std::vector<unsigned char> Drawn(int size, const RECT& where, unsigned char blue,
                                 unsigned char green, unsigned char red) {
    std::vector<unsigned char> bgra(static_cast<size_t>(size) * size * 4);
    for (LONG y = where.top; y < where.bottom; ++y) {
        for (LONG x = where.left; x < where.right; ++x) {
            unsigned char* pixel = &bgra[(static_cast<size_t>(y) * size + x) * 4];
            pixel[0] = blue;
            pixel[1] = green;
            pixel[2] = red;
            pixel[3] = 255;
        }
    }
    return bgra;
}

/// Which of the shell's artwork is large enough to be worth sending, and when
/// a program's icon stands in for its window's.
void TestIconArtwork() {
    // A small icon set in a large frame, in its corner or its middle.
    CHECK(!FillsItsFrame(Drawn(256, {0, 0, 48, 48}, 1, 2, 3), 256));
    CHECK(!FillsItsFrame(Drawn(256, {104, 104, 152, 152}, 1, 2, 3), 256));
    CHECK(!FillsItsFrame(Drawn(48, {8, 8, 40, 40}, 1, 2, 3), 48));
    // The same 32 in 48, once drawn at the picker's 64: a pixel of blur wider.
    CHECK(!FillsItsFrame(Drawn(64, {10, 10, 54, 54}, 1, 2, 3), 64));
    CHECK(FillsItsFrame(Drawn(256, {0, 0, 256, 256}, 1, 2, 3), 256));
    CHECK(FillsItsFrame(Drawn(256, {16, 16, 240, 240}, 1, 2, 3), 256));
    CHECK(FillsItsFrame(Drawn(256, {110, 0, 146, 256}, 1, 2, 3), 256));
    CHECK(!FillsItsFrame(std::vector<unsigned char>(64 * 64 * 4), 64));
    // A shadow's faint tail does not make a small icon a large one.
    std::vector<unsigned char> shadowed = Drawn(64, {0, 0, 20, 20}, 1, 2, 3);
    shadowed[(63 * 64 + 63) * 4 + 3] = 8;
    CHECK(!FillsItsFrame(shadowed, 64));
    CHECK(!FillsItsFrame(shadowed, 32));
    CHECK(!FillsItsFrame({}, 0));

    // Every pixel the average of those it replaces, alpha as well.
    const std::vector<unsigned char> down = DrawnDown(Drawn(8, {0, 0, 2, 4}, 200, 100, 40), 8, 4);
    CHECK(down.size() == 2 * 2 * 4);
    CHECK(down[0] == 100 && down[1] == 50 && down[2] == 20 && down[3] == 128);
    CHECK(std::all_of(down.begin() + 4, down.end(), [](unsigned char c) { return c == 0; }));
    CHECK(DrawnDown(Drawn(8, {0, 0, 8, 8}, 255, 255, 255), 8, 4)
          == std::vector<unsigned char>(2 * 2 * 4, 255));
    CHECK(DrawnDown(Drawn(8, {0, 0, 8, 8}, 1, 2, 3), 8, 3).empty());
    CHECK(DrawnDown(Drawn(8, {0, 0, 8, 8}, 1, 2, 3), 16, 4).empty());

    // One icon scaled twice over differs a little everywhere.
    const std::vector<unsigned char> icon = Drawn(32, {2, 2, 30, 30}, 200, 120, 20);
    std::vector<unsigned char> rescaled = icon;
    for (size_t i = 0; i < rescaled.size(); ++i) {
        rescaled[i] = static_cast<unsigned char>(
            std::clamp(rescaled[i] + (i % 3 == 0 ? 18 : -18), 0, 255));
    }
    CHECK(SamePicture(icon, icon));
    CHECK(SamePicture(icon, rescaled));
    // An app installed from a browser wears another picture altogether, and a
    // badge in one corner is another picture too.
    CHECK(!SamePicture(icon, Drawn(32, {2, 2, 30, 30}, 20, 120, 200)));
    std::vector<unsigned char> badged = icon;
    for (int y = 20; y < 30; ++y) {
        for (int x = 20; x < 30; ++x) {
            badged[(static_cast<size_t>(y) * 32 + x) * 4 + 2] = 255;
        }
    }
    CHECK(!SamePicture(icon, badged));
    CHECK(!SamePicture(icon, Drawn(64, {4, 4, 60, 60}, 200, 120, 20)));
    CHECK(!SamePicture({}, {}));
}

/// How much a 64-pixel picture changes inside its own two-by-two squares: none
/// for a 32-pixel one doubled, little for one stretched smoothly.
long long FineDetail(const std::vector<unsigned char>& bgra) {
    constexpr size_t kSide = 64;
    long long sum = 0;
    for (size_t y = 0; y + 1 < kSide; y += 2) {
        for (size_t x = 0; x + 1 < kSide; x += 2) {
            for (size_t channel = 0; channel < 4; ++channel) {
                const auto at = [&](size_t dx, size_t dy) {
                    return static_cast<int>(bgra[((y + dy) * kSide + x + dx) * 4 + channel]);
                };
                sum += std::abs(at(0, 0) - at(1, 0)) + std::abs(at(0, 0) - at(0, 1))
                     + std::abs(at(0, 0) - at(1, 1));
            }
        }
    }
    return sum;
}

/// The 32-pixel icon of a program's file, as its window would show it.
HICON SmallIconOf(const std::wstring& path) {
    HICON icon = nullptr;
    ExtractIconExW(path.c_str(), 0, &icon, nullptr, 1);
    return icon;
}

/// The icons Windows itself really gives, for a program every PC has.
void TestSystemIcons(const std::wstring& scratch) {
    if (UnderWine()) {
        return;  // Its programs come without the large artwork.
    }
    wchar_t windows[MAX_PATH] = {};
    GetWindowsDirectoryW(windows, MAX_PATH);
    const std::wstring regedit = std::wstring(windows) + L"\\regedit.exe";
    const std::wstring explorer = std::wstring(windows) + L"\\explorer.exe";

    std::vector<unsigned char> sharp;
    CHECK(SharpIcon(regedit, sharp));
    CHECK(sharp.size() == static_cast<size_t>(kIconSize) * kIconSize * 4);
    if (sharp.size() != static_cast<size_t>(kIconSize) * kIconSize * 4) {
        return;
    }
    HICON own = SmallIconOf(regedit);
    HICON another = SmallIconOf(explorer);
    std::vector<unsigned char> stretched;
    CHECK(own && another && IconToBgra(own, kIconSize, stretched));
    if (stretched.size() == sharp.size()) {
        // Not the 32 pixels doubled, nor the same made smooth.
        CHECK(FineDetail(sharp) > 0);
        CHECK(FineDetail(sharp) > FineDetail(stretched) * 5 / 4);
    }

    // A shortcut to it is the same picture, without the arrow Explorer adds.
    const std::wstring shortcut = scratch + L"\\Registry.lnk";
    const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    IShellLinkW* link = nullptr;
    IPersistFile* file = nullptr;
    bool saved = false;
    if (SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&link)))) {
        link->SetPath(regedit.c_str());
        if (SUCCEEDED(link->QueryInterface(IID_PPV_ARGS(&file)))) {
            saved = SUCCEEDED(file->Save(shortcut.c_str(), TRUE));
            file->Release();
        }
        link->Release();
    }
    if (SUCCEEDED(com)) {
        CoUninitialize();
    }
    CHECK(saved);
    std::vector<unsigned char> linked;
    CHECK(SharpIcon(shortcut, linked));
    CHECK(linked == sharp);

    // A window wearing its program's icon is sent the program's; one wearing
    // another, or none, keeps what it has.
    std::vector<unsigned char> window;
    CHECK(SharpWindowIcon(own, regedit, window));
    CHECK(window == sharp);
    CHECK(!SharpWindowIcon(another, regedit, window));
    CHECK(!SharpWindowIcon(nullptr, regedit, window));
    CHECK(!SharpWindowIcon(own, L"", window));
    CHECK(!SharpWindowIcon(own, L"\\\\server\\share\\regedit.exe", window));

    // This program has no icon, and neither has a file that is not there: the
    // shell's blank one is not an answer.
    wchar_t self[MAX_PATH] = {};
    GetModuleFileNameW(nullptr, self, MAX_PATH);
    CHECK(!SharpIcon(self, window));
    CHECK(!SharpIcon(scratch + L"\\gone.exe", window));

    // A picker of a few hundred rows, over and over, for as long as the host
    // runs: what each icon opened is closed again.
    const DWORD gdi = GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS);
    const DWORD user = GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS);
    for (int i = 0; i < 100; ++i) {
        SharpIcon(shortcut, window);
        SharpWindowIcon(own, regedit, window);
        SharpWindowIcon(another, regedit, window);
    }
    CHECK(GetGuiResources(GetCurrentProcess(), GR_GDIOBJECTS) < gdi + 20);
    CHECK(GetGuiResources(GetCurrentProcess(), GR_USEROBJECTS) < user + 20);
    if (own) {
        DestroyIcon(own);
    }
    if (another) {
        DestroyIcon(another);
    }
}

void TestButtonMap() {
    media::ButtonMap map;
    // A PC set up for the right hand is given what the Mac said.
    for (unsigned char button = 1; button <= 5; ++button) {
        CHECK(map.Physical(button, true, false) == button);
        CHECK(map.Physical(button, false, false) == button);
    }
    // One set up for the left: the clicking button is its right one. The
    // middle and the thumb buttons are not swapped.
    CHECK(map.Physical(1, true, true) == 3);
    CHECK(map.Physical(3, true, true) == 1);
    CHECK(map.Physical(1, false, true) == 3);
    CHECK(map.Physical(3, false, true) == 1);
    for (unsigned char button : {2, 4, 5}) {
        CHECK(map.Physical(button, true, true) == button);
        CHECK(map.Physical(button, false, true) == button);
    }
    // The setting changed under a held button: what went down comes up.
    CHECK(map.Physical(1, true, false) == 1);
    CHECK(map.Physical(1, false, true) == 1);
    CHECK(map.Physical(1, true, true) == 3);
    CHECK(map.Physical(1, false, false) == 3);
    // And only that once.
    CHECK(map.Physical(1, true, false) == 1);
    CHECK(map.Physical(1, false, false) == 1);
}

void TestPointerMath() {
    using namespace media;
    // Every pixel the Mac aims at (pixel * 65535 / extent, rounded down) comes
    // back as itself, the last one included.
    for (int64_t extent : {1280, 1920, 2560, 3840, 6016, 7680}) {
        bool exact = true;
        for (int64_t pixel = 0; pixel < extent; ++pixel) {
            const uint16_t unit = (uint16_t) (pixel * 65535 / extent);
            exact = exact && PixelFromUnit(unit, extent) == pixel;
        }
        CHECK(exact);
        CHECK(PixelFromUnit(65535, extent) == extent - 1);
    }
    // And SendInput's coordinate gives the pixel back whether Windows rounds
    // it down or to the nearest, on a desktop as wide as three 4K monitors
    // (exact so up to 16384 wide).
    for (int64_t extent : {1366, 1920, 3840, 4480, 11520}) {
        bool down = true, nearest = true;
        for (int64_t pixel = 0; pixel < extent; ++pixel) {
            const int64_t value = AbsoluteFromPixel(pixel, extent);
            down = down && ((value * extent) >> 16) == pixel;
            nearest = nearest && ((value * extent + 32768) >> 16) == pixel;
        }
        CHECK(down);
        CHECK(nearest);
    }
    CHECK(AbsoluteFromPixel(-5, 1920) == 0);
}

void TestReceiveFailures() {
    using namespace media;
    static_assert(kWsaMessageTooBig == WSAEMSGSIZE);
    static_assert(kWsaConnectionReset == WSAECONNRESET);
    static_assert(kWsaTimedOut == WSAETIMEDOUT);
    // The timeout and an empty datagram are nothing.
    CHECK(ClassifyReceiveFailure(0) == ReceiveFailure::None);
    CHECK(ClassifyReceiveFailure(WSAETIMEDOUT) == ReceiveFailure::None);
    // One datagram's trouble is passed over at once.
    CHECK(ClassifyReceiveFailure(WSAEMSGSIZE) == ReceiveFailure::Oversized);
    CHECK(ClassifyReceiveFailure(WSAECONNRESET) == ReceiveFailure::Reset);
    // ICMP "time exceeded", which anyone can send, is one datagram's too.
    static_assert(kWsaNetReset == WSAENETRESET);
    CHECK(ClassifyReceiveFailure(WSAENETRESET) == ReceiveFailure::Reset);
    // The socket's is not.
    CHECK(ClassifyReceiveFailure(WSAENOBUFS) == ReceiveFailure::Persistent);
    CHECK(ClassifyReceiveFailure(WSAENOTSOCK) == ReceiveFailure::Persistent);

    // Said the first time, then once every ten seconds with what went unsaid.
    ComplaintLimiter limiter;
    uint64_t unsaid = 99;
    CHECK(limiter.Allow(1000, unsaid));
    CHECK(unsaid == 0);
    CHECK(!limiter.Allow(1001, unsaid));
    CHECK(!limiter.Allow(1000 + ComplaintLimiter::kQuietMs - 1, unsaid));
    CHECK(limiter.Allow(1000 + ComplaintLimiter::kQuietMs, unsaid));
    CHECK(unsaid == 2);
    CHECK(!limiter.Allow(1000 + ComplaintLimiter::kQuietMs + 1, unsaid));
    CHECK(limiter.Allow(1000 + 5 * ComplaintLimiter::kQuietMs, unsaid));
    CHECK(unsaid == 1);
    // A clock that starts at zero is said at once as well.
    ComplaintLimiter early;
    CHECK(early.Allow(0, unsaid));
    CHECK(!early.Allow(5, unsaid));
}

void TestCaptureDisplayIsStale() {
    const std::wstring one = L"\\\\.\\DISPLAY1";
    const std::wstring three = L"\\\\.\\DISPLAY3";
    const std::wstring four = L"\\\\.\\DISPLAY4";
    const PresentDisplay monitor{one, false};
    const PresentDisplay ours3{three, true};
    const PresentDisplay ours4{four, true};
    const PresentDisplay foreign3{three, false};
    // Nothing has changed: no choosing again, with or without a virtual display.
    CHECK(!CaptureDisplayIsStale(three, {monitor, ours3}, three));
    CHECK(!CaptureDisplayIsStale(one, {monitor}, L""));
    // The virtual display came back under another number.
    CHECK(CaptureDisplayIsStale(three, {monitor, ours4}, four));
    // It attached after the host had settled for the primary.
    CHECK(CaptureDisplayIsStale(one, {monitor, ours3}, three));
    // Another product's virtual display is never switched to.
    CHECK(!CaptureDisplayIsStale(one, {monitor, foreign3}, three));
    // It went away: the primary is chosen instead.
    CHECK(CaptureDisplayIsStale(three, {monitor}, L""));
    // Attached but not yet among the monitors: wait for it, rather than choose
    // something that would not include it.
    CHECK(!CaptureDisplayIsStale(one, {monitor}, three));
    // Nothing was chosen while there were displays to choose from.
    CHECK(CaptureDisplayIsStale(L"", {monitor}, L""));
    CHECK(!CaptureDisplayIsStale(L"", {}, L""));
}

/// HDR is turned off each time it goes on, and not at every look while it
/// stays on.
void TestHdrWatch() {
    HdrWatch watch;
    CHECK(!watch.TurnOff(false));
    CHECK(watch.TurnOff(true));
    CHECK(!watch.TurnOff(true));   // Windows refused
    CHECK(!watch.TurnOff(false));
    CHECK(watch.TurnOff(true));
    HdrWatch attached;             // on before the host first looked
    CHECK(attached.TurnOff(true));
}

/// A host closed by an installer comes back as it was started, in the tray.
void TestRestartArguments() {
    CHECK(RestartArguments({}) == L"--background");
    CHECK(RestartArguments({L"--listen-all", L"--background"}) == L"--listen-all --background");
    CHECK(RestartArguments({L"--bind", L"10.0.0.2"}) == L"--bind 10.0.0.2 --background");
    CHECK(RestartArguments({L"--listen-all", L"--background", L"--after-crash", L"4711",
                            L"--after-crash", L"815"})
          == L"--listen-all --background");
    CHECK(RestartArguments({L"--log", L"C:\\a b"}) == L"--log \"C:\\a b\" --background");
}

/// The Mac is told when the displays have moved, and only then.
void TestLayoutWatch() {
    const DisplayPlace monitor{L"\\\\.\\DISPLAY1", 0, 0, 2560, 1440};
    const DisplayPlace ours{L"\\\\.\\DISPLAY9", 2560, 0, 5584, 1964};
    LayoutWatch watch;
    CHECK(!watch.Changed({monitor, ours}));  // the first look
    CHECK(!watch.Changed({monitor, ours}));
    CHECK(!watch.Changed({ours, monitor}));  // listed the other way round
    // The monitor was switched off: the virtual display moves to the origin.
    const DisplayPlace moved{ours.name, 0, 0, 3024, 1964};
    CHECK(watch.Changed({moved}));
    CHECK(!watch.Changed({moved}));  // said once
    // Nothing listed while Windows lays them out again, then as before.
    CHECK(!watch.Changed({}));
    CHECK(!watch.Changed({moved}));
    CHECK(watch.Changed({monitor, ours}));
    // Another size in the same place.
    CHECK(watch.Changed({monitor, {ours.name, 2560, 0, 4480, 1080}}));
}

/// A window as File Explorer was measured behaving: per-monitor DPI aware, so
/// carried onto a monitor of another scaling it takes the size it is given and
/// THEN scales itself by the ratio of the two. Left of x=3440 is a 125% monitor,
/// right of it the 200% capture display.
struct FakeWindow {
    RECT normal{};
    int dpi = 192;
    int sets = 0;
    LONG min_width = 0;   // an application that will not be narrower
    bool fail_set = false;
    bool fail_get = false;

    bool Set(const WINDOWPLACEMENT& placement) {
        if (fail_set) { return false; }
        ++sets;
        RECT r = placement.rcNormalPosition;
        if (r.right - r.left < min_width) { r.right = r.left + min_width; }
        const int target = r.left >= 3440 ? 192 : 120;
        if (target != dpi) {
            r.right = r.left + MulDiv(r.right - r.left, target, dpi);
            r.bottom = r.top + MulDiv(r.bottom - r.top, target, dpi);
            dpi = target;
        }
        normal = r;
        return true;
    }
    bool Get(WINDOWPLACEMENT& placement) const {
        if (fail_get) { return false; }
        placement.rcNormalPosition = normal;
        return true;
    }
};

WINDOWPLACEMENT PlacementAt(LONG x, LONG y, LONG w, LONG h) {
    WINDOWPLACEMENT placement{};
    placement.length = sizeof(placement);
    placement.showCmd = SW_SHOWNORMAL;
    placement.rcNormalPosition = RECT{x, y, x + w, y + h};
    return placement;
}

int Restore(FakeWindow& window, const WINDOWPLACEMENT& saved, bool* matched) {
    return RestorePlacement(
        saved,
        [&window](const WINDOWPLACEMENT& p) { return window.Set(p); },
        [&window](WINDOWPLACEMENT& p) { return window.Get(p); },
        matched);
}

void TestRestorePlacement() {
    const WINDOWPLACEMENT saved = PlacementAt(1000, 300, 1406, 792);
    const RECT& want = saved.rcNormalPosition;

    // The bug: one SetWindowPlacement off the 200% display left the window at
    // 0.625 of its size (the measured 879x495). The second lands exactly.
    {
        FakeWindow window;
        window.normal = RECT{3440, 0, 3440 + 2250, 1268};
        WINDOWPLACEMENT once = saved;
        window.Set(once);
        CHECK(window.normal.right - window.normal.left == 879);
        CHECK(window.normal.bottom - window.normal.top == 495);

        FakeWindow fresh;
        fresh.normal = RECT{3440, 0, 3440 + 2250, 1268};
        bool matched = false;
        CHECK(Restore(fresh, saved, &matched) == 2);
        CHECK(matched);
        CHECK(PlacementDistance(want, fresh.normal) == 0);
        CHECK(fresh.dpi == 120);
    }
    // Four sessions in a row keep the size, rather than dividing it by 1.6
    // each time.
    {
        FakeWindow window;
        window.normal = want;
        window.dpi = 120;
        for (int session = 0; session < 4; ++session) {
            window.Set(PlacementAt(3440, 0, 2250, 1268));
            window.Set(PlacementAt(3440, 0, 2250, 1268));
            bool matched = false;
            Restore(window, saved, &matched);
            CHECK(matched);
        }
        CHECK(PlacementDistance(want, window.normal) == 0);
    }
    // Already on the monitor it belongs to: one call, and done.
    {
        FakeWindow window;
        window.normal = RECT{10, 10, 500, 400};
        window.dpi = 120;
        bool matched = false;
        CHECK(Restore(window, saved, &matched) == 1);
        CHECK(matched);
    }
    // An application holding a size of its own is asked once more and left:
    // the second try comes no closer.
    {
        FakeWindow window;
        window.normal = RECT{10, 10, 2000, 1500};
        window.dpi = 120;
        window.min_width = 1500;
        bool matched = true;
        CHECK(Restore(window, saved, &matched) == 2);
        CHECK(!matched);
        CHECK(window.normal.right - window.normal.left == 1500);
    }
    // Never more than the limit, even for a window that keeps getting closer.
    {
        int calls = 0;
        bool matched = true;
        RECT got = RECT{0, 0, 100, 100};
        const int tries = RestorePlacement(
            saved,
            [&calls](const WINDOWPLACEMENT&) { ++calls; return true; },
            [&got, &want, &calls](WINDOWPLACEMENT& p) {
                got = want;
                got.right += 10 - calls;   // 9, 8, 7 pixels out
                p.rcNormalPosition = got;
                return true;
            },
            &matched);
        CHECK(tries == kRestorePlacementAttempts);
        CHECK(calls == kRestorePlacementAttempts);
        CHECK(!matched);
    }
    // Refused the first time, the restore failed; once one call has put the
    // window back, a later failure ends the tries without undoing it.
    {
        FakeWindow window;
        window.fail_set = true;
        bool matched = true;
        CHECK(Restore(window, saved, &matched) == kRestorePlacementFailed);
        CHECK(!matched);
        FakeWindow unread;
        unread.fail_get = true;
        unread.dpi = 120;   // already on that monitor, so it lands exactly
        matched = true;
        // Put back, but not read back: given its place, and not tried again.
        CHECK(Restore(unread, saved, &matched) == 1);
        CHECK(!matched);
        CHECK(unread.sets == 1);
        CHECK(PlacementDistance(want, unread.normal) == 0);
        // A second try refused after a first that worked: the first stands.
        int calls = 0;
        const int tries = RestorePlacement(
            saved,
            [&calls](const WINDOWPLACEMENT&) { return ++calls == 1; },
            [](WINDOWPLACEMENT& p) { p.rcNormalPosition = RECT{0, 0, 10, 10}; return true; },
            &matched);
        CHECK(tries == 1);
        CHECK(calls == 2);
        CHECK(!matched);
    }
    CHECK(PlacementDistance(RECT{0, 0, 10, 10}, RECT{1, -1, 12, 7}) == 1 + 1 + 2 + 3);
}

void TestRescaled() {
    const RECT given{100, 100, 1300, 900};
    CHECK(Rescaled(given, RECT{100, 100, 850, 600}));    // 200% to 125%
    CHECK(Rescaled(given, RECT{100, 100, 2020, 1380}));  // 125% to 200%
    CHECK(!Rescaled(given, given));
    CHECK(!Rescaled(given, RECT{500, 0, 1700, 800}));    // moved
    CHECK(!Rescaled(given, RECT{100, 100, 900, 900}));   // one edge dragged
    CHECK(!Rescaled(given, RECT{100, 100, 1302, 901}));
    CHECK(!Rescaled(RECT{}, given));
}

void TestPlacementForRestore() {
    WINDOWPLACEMENT saved = PlacementAt(1000, 300, 1406, 792);
    saved.flags = WPF_SETMINPOSITION;
    saved.ptMinPosition = POINT{-32000, -32000};
    for (const UINT show : {(UINT) SW_SHOWNORMAL, (UINT) SW_SHOWMAXIMIZED,
                            (UINT) SW_SHOWMINIMIZED}) {
        saved.showCmd = show;
        // Shown: exactly as it was saved.
        const WINDOWPLACEMENT shown = PlacementForRestore(saved, true);
        CHECK(shown.showCmd == show);
        // Hidden since -- gone to the tray -- it stays hidden whatever it was,
        // and still gets its place back.
        const WINDOWPLACEMENT hidden = PlacementForRestore(saved, false);
        CHECK(hidden.showCmd == SW_HIDE);
        CHECK(PlacementDistance(hidden.rcNormalPosition, saved.rcNormalPosition) == 0);
        CHECK(hidden.length == saved.length && hidden.flags == saved.flags);
        CHECK(hidden.ptMinPosition.x == -32000);
        // Minimised since: left so, and maximised again when it comes up.
        const WINDOWPLACEMENT down = PlacementForRestore(saved, true, true);
        CHECK(down.showCmd == SW_SHOWMINNOACTIVE);
        CHECK(((down.flags & WPF_RESTORETOMAXIMIZED) != 0) == (show == SW_SHOWMAXIMIZED));
        CHECK(PlacementDistance(down.rcNormalPosition, saved.rcNormalPosition) == 0);
        CHECK(PlacementForRestore(saved, false, true).showCmd == SW_HIDE);
    }
}

void TestWaitForRestore() {
    // A fake clock that moves only when slept on.
    uint64_t clock = 1000;
    int sleeps = 0;
    auto now = [&clock] { return clock; };
    auto sleep = [&clock, &sleeps](uint32_t ms) { clock += ms; ++sleeps; };

    // Nothing in progress: no wait at all.
    CHECK(WaitWhileBusy([] { return false; }, now, sleep, kRestoreWaitMs, kRestoreWaitStepMs));
    CHECK(sleeps == 0 && clock == 1000);

    // A restore that finishes within the bound is waited for, and no longer.
    const uint64_t done_at = 1000 + 110;
    CHECK(WaitWhileBusy([&clock, done_at] { return clock < done_at; }, now, sleep,
                        kRestoreWaitMs, kRestoreWaitStepMs));
    CHECK(clock >= done_at && clock < done_at + kRestoreWaitStepMs);

    // One that does not is given up on at the bound exactly, not a step past.
    clock = 5000;
    sleeps = 0;
    CHECK(!WaitWhileBusy([] { return true; }, now, sleep, 1010, 25));
    CHECK(clock == 5000 + 1010);
    CHECK(sleeps == 41);   // forty whole steps and the ten left over

    // The real bound is short enough for a command thread to wait out.
    static_assert(kRestoreWaitMs <= 2000 && kRestoreWaitStepMs > 0
                  && kRestoreWaitStepMs < kRestoreWaitMs);
}

void TestOwedWindows(const std::wstring& scratch) {
    OwedWindow first;
    first.window = 0xFFFFFFFFull;
    first.pid = 8940;
    first.process_created = 134056224000000000ull;
    first.removed_style = WS_THICKFRAME | WS_MAXIMIZEBOX;
    first.topmost = false;
    first.placement = PlacementAt(-1720, -40, 1406, 792);
    first.placement.flags = WPF_SETMINPOSITION;
    first.placement.ptMinPosition = POINT{-32000, -32000};
    first.placement.ptMaxPosition = POINT{-1, -1};
    OwedWindow second;
    second.window = 1970158;
    second.pid = 4;
    second.process_created = 1;
    second.topmost = true;
    second.placement = PlacementAt(3440, 0, 3600, 2338);
    second.placement.showCmd = SW_SHOWMAXIMIZED;
    OwedRecord record;
    record.boot = 13404567890ull;
    record.written = 7200000;
    record.windows = {first, second};

    auto same = [](const OwedWindow& a, const OwedWindow& b) {
        const WINDOWPLACEMENT& p = a.placement;
        const WINDOWPLACEMENT& q = b.placement;
        return a.window == b.window && a.pid == b.pid
            && a.process_created == b.process_created
            && a.removed_style == b.removed_style && a.topmost == b.topmost
            && p.length == sizeof(WINDOWPLACEMENT) && p.flags == q.flags
            && p.showCmd == q.showCmd
            && p.ptMinPosition.x == q.ptMinPosition.x && p.ptMinPosition.y == q.ptMinPosition.y
            && p.ptMaxPosition.x == q.ptMaxPosition.x && p.ptMaxPosition.y == q.ptMaxPosition.y
            && PlacementDistance(p.rcNormalPosition, q.rcNormalPosition) == 0;
    };

    const std::string text = FormatOwedWindows(record);
    OwedRecord back = ParseOwedWindows(text);
    CHECK(back.boot == record.boot && back.written == record.written);
    CHECK(back.windows.size() == 2);
    CHECK(back.windows.size() == 2 && same(back.windows[0], first)
          && same(back.windows[1], second));

    // Line endings a text editor might have given it.
    std::string crlf;
    for (char c : text) {
        if (c == '\n') { crlf += '\r'; }
        crlf += c;
    }
    CHECK(ParseOwedWindows(crlf).windows.size() == 2);

    // Nothing without the header, nor without the line saying when; nothing
    // from an empty file, nor from the first format, which named no process.
    const std::string header = "SolStream owed windows 2\n";
    const std::string when = "13404567890 7200000\n";
    const std::string good = "100 7 55 0 0 0 1 0 0 0 0 10 20 110 220\n";
    CHECK(ParseOwedWindows(header + when + good).windows.size() == 1);
    // A handle listed twice is one window, the first entry's.
    {
        const OwedRecord twice = ParseOwedWindows(
            header + when + good + "100 7 55 0 0 0 1 0 0 0 0 30 40 130 240\n");
        CHECK(twice.windows.size() == 1);
        CHECK(twice.windows.size() == 1 && twice.windows[0].placement.rcNormalPosition.left == 10);
    }
    CHECK(ParseOwedWindows(when + good).windows.empty());
    CHECK(ParseOwedWindows(header + good).windows.empty());
    CHECK(ParseOwedWindows(header + "0 7200000\n" + good).windows.empty());
    CHECK(ParseOwedWindows(header + "13404567890\n" + good).windows.empty());
    CHECK(ParseOwedWindows(header + "13404567890 -1\n" + good).windows.empty());
    CHECK(ParseOwedWindows("").windows.empty());
    CHECK(ParseOwedWindows("SolStream owed windows 1\n100 7 0 0 0 1 0 0 0 0 10 20 110 220\n")
              .windows.empty());
    CHECK(FormatOwedWindows(OwedRecord{}) == header + "0 0\n");

    // Each damaged line is skipped on its own; the whole one beside it stays.
    for (const char* bad : {
             "100 7 55 0 0 0 1 0 0 0 0 10 20 110\n",            // too few
             "100 7 55 0 0 0 1 0 0 0 0 10 20 110 220 5\n",      // too many
             "100 7 55 0 0 0 1 0 0 0 0 10 20 110 2x0\n",        // not a number
             "0 7 55 0 0 0 1 0 0 0 0 10 20 110 220\n",          // no window
             "100 0 55 0 0 0 1 0 0 0 0 10 20 110 220\n",        // no owner
             "100 7 0 0 0 0 1 0 0 0 0 10 20 110 220\n",         // no start time
             "100 7 -5 0 0 0 1 0 0 0 0 10 20 110 220\n",        // nor a negative one
             "4294967296 7 55 0 0 0 1 0 0 0 0 10 20 110 220\n", // past 32 bits
             "100 7 55 0 2 0 1 0 0 0 0 10 20 110 220\n",        // topmost is 0 or 1
             "100 7 55 0 0 0 12 0 0 0 0 10 20 110 220\n",       // no such showCmd
             "100 7 55 -1 0 0 1 0 0 0 0 10 20 110 220\n",       // negative style
             "100 7 55 0 0 0 1 0 0 0 0 110 20 10 220\n",        // empty rectangle
             "100 7 55 0 0 0 1 0 0 0 0 10 20 110 99999999999\n", // past a LONG
         }) {
        const OwedRecord parsed = ParseOwedWindows(header + when + bad + good);
        CHECK(parsed.windows.size() == 1);
        CHECK(parsed.windows.size() == 1 && parsed.windows[0].window == 100
              && parsed.windows[0].process_created == 55);
    }

    // When the PC started: the clock less the time it has been running.
    CHECK(BootSecond(134056224000000000ull, 3600000) == 13405622400ull - 3600);
    CHECK(BootSecond(134056224000000000ull, 3600999) == 13405622400ull - 3600);
    CHECK(BootSecond(10000000ull, 5000) == 0);   // a clock that cannot be right

    // From this run of Windows: the same start, give or take the slack, and
    // written no later into the run than it has lasted.
    OwedRecord dated;
    dated.boot = 13405618800ull;
    dated.written = 7200000;
    CHECK(RecordIsFromThisBoot(dated, 13405618800ull, 7200000));
    CHECK(RecordIsFromThisBoot(dated, 13405618800ull, 90000000));
    CHECK(RecordIsFromThisBoot(dated, 13405618800ull + kBootSlackSeconds, 90000000));
    CHECK(RecordIsFromThisBoot(dated, 13405618800ull - kBootSlackSeconds, 90000000));
    // Restarted since: started later by at least as long as the last run.
    CHECK(!RecordIsFromThisBoot(dated, 13405618800ull + 7200 + 40, 600000));
    CHECK(!RecordIsFromThisBoot(dated, 13405618800ull + kBootSlackSeconds + 1, 90000000));
    // Within the slack, yet written later into its run than this run has
    // lasted: another run.
    CHECK(!RecordIsFromThisBoot(dated, 13405618800ull + 30, 7199999));
    // A record or a clock that cannot say.
    CHECK(!RecordIsFromThisBoot(OwedRecord{}, 13405618800ull, 7200000));
    CHECK(!RecordIsFromThisBoot(dated, 0, 7200000));

    // On disk: written whole, read back, and gone once nothing is owed.
    const std::wstring path = scratch + L"\\owed-windows.txt";
    CHECK(LoadOwedWindows(path).windows.empty());
    CHECK(SaveOwedWindows(path, record));
    back = LoadOwedWindows(path);
    CHECK(back.boot == record.boot && back.written == record.written);
    CHECK(back.windows.size() == 2 && same(back.windows[0], first)
          && same(back.windows[1], second));
    CHECK(GetFileAttributesW((path + L".new").c_str()) == INVALID_FILE_ATTRIBUTES);
    OwedRecord one = record;
    one.windows = {second};
    CHECK(SaveOwedWindows(path, one));
    back = LoadOwedWindows(path);
    CHECK(back.windows.size() == 1 && same(back.windows[0], second));
    CHECK(SaveOwedWindows(path, OwedRecord{}));
    CHECK(GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES);
    CHECK(SaveOwedWindows(path, OwedRecord{}));   // nothing there is fine too
    CHECK(!SaveOwedWindows(L"", record));
    CHECK(!SaveOwedWindows(scratch + L"\\no such folder\\owed.txt", record));
}

void TestLeftBehind() {
    auto owed = [](uint64_t window, uint32_t pid, uint64_t created, LONG x) {
        OwedWindow entry;
        entry.window = window;
        entry.pid = pid;
        entry.process_created = created;
        entry.placement = PlacementAt(x, 0, 100, 100);
        return entry;
    };
    // What is written: the slots, then whatever was left behind that no slot
    // has taken -- a window skipped as not answering stays written down.
    const std::vector<OwedWindow> held = {owed(1, 10, 100, 0), owed(2, 20, 200, 0)};
    const std::vector<OwedWindow> left = {owed(2, 20, 200, -500), owed(3, 30, 300, -900)};
    std::vector<OwedWindow> out = OwedToWrite(held, left);
    CHECK(out.size() == 3);
    CHECK(out.size() == 3 && out[0].window == 1 && out[1].window == 2 && out[2].window == 3);
    // The slot's entry, not the one left behind, for a window in both.
    CHECK(out.size() == 3 && out[1].placement.rcNormalPosition.left == 0);
    CHECK(OwedToWrite({}, left).size() == 2);
    CHECK(OwedToWrite(held, {}).size() == 2);
    CHECK(OwedToWrite({}, {}).empty());

    // A session that streams a window still owed takes what it is owed.
    std::vector<OwedWindow> list = left;
    OwedWindow taken;
    CHECK(TakeOwed(list, 3, 30, 300, &taken));
    CHECK(taken.window == 3 && taken.placement.rcNormalPosition.left == -900);
    CHECK(list.size() == 1 && list[0].window == 2);
    // Only once.
    CHECK(!TakeOwed(list, 3, 30, 300, &taken));
    // Not by another process that has the handle now; that entry is out of
    // date, and goes.
    taken = OwedWindow{};
    CHECK(!TakeOwed(list, 2, 20, 201, &taken));
    CHECK(taken.window == 0);
    CHECK(list.empty());
    list = left;
    CHECK(!TakeOwed(list, 2, 21, 200, &taken));
    CHECK(list.size() == 1 && list[0].window == 3);
    // An unidentified process can be the same in-memory entry. Such entries
    // never come back from disk, where identity has to be certain.
    list = {owed(4, 40, 0, 0)};
    taken = OwedWindow{};
    CHECK(TakeOwed(list, 4, 40, 0, &taken));
    CHECK(taken.window == 4);
    CHECK(list.empty());
    // A window nothing is owed for leaves the list alone.
    list = left;
    CHECK(!TakeOwed(list, 9, 90, 900, nullptr));
    CHECK(list.size() == 2);

    // Releasing a slot replaces its old debt rather than duplicating the handle.
    RememberOwed(list, owed(2, 20, 200, -1000));
    CHECK(list.size() == 2);
    CHECK(list.size() == 2 && list[0].placement.rcNormalPosition.left == -1000);

    // A claim cannot slip between the ownership check and the restore. A failed
    // restore releases the claim but keeps the debt for another attempt.
    std::vector<uint64_t> restoring;
    CHECK(BeginRestore(list, restoring, 2, 0));
    CHECK(RestoreInProgress(restoring, 2));
    CHECK(!BeginRestore(list, restoring, 2, 0));
    CHECK(restoring.size() == 1);
    CHECK(!BeginRestore(list, restoring, 9, 0));
    CHECK(!BeginRestore(list, restoring, 0, 0));
    FinishRestore(list, restoring, 2, 0, RestoreOutcome::Retry);
    CHECK(!RestoreInProgress(restoring, 2));
    CHECK(list.size() == 2);

    // Completion and a window known to be gone both clear the debt.
    CHECK(BeginRestore(list, restoring, 2, 0));
    FinishRestore(list, restoring, 2, 0, RestoreOutcome::Restored);
    CHECK(!RestoreInProgress(restoring, 2));
    CHECK(list.size() == 1 && list[0].window == 3);
    CHECK(BeginRestore(list, restoring, 3, 0));
    FinishRestore(list, restoring, 3, 0, RestoreOutcome::Gone);
    CHECK(list.empty());
    CHECK(restoring.empty());

    // Startup can reject only the snapshot it checked, never a newer debt for
    // the same recycled handle.
    list = left;
    list[0].revision = 7;
    CHECK(!ForgetOwedRevision(list, 2, 6));
    CHECK(list.size() == 2 && list[0].revision == 7);
    CHECK(ForgetOwedRevision(list, 2, 7));
    CHECK(list.size() == 1 && list[0].window == 3);
    CHECK(!ForgetOwedRevision(list, 9, 0));
    CHECK(list.size() == 1);

    // Starting and finishing a restore both check the snapshot revision too.
    list = left;
    list[0].revision = 7;
    CHECK(!BeginRestore(list, restoring, 2, 6));
    CHECK(restoring.empty());
    CHECK(BeginRestore(list, restoring, 2, 7));
    list[0].revision = 8;
    FinishRestore(list, restoring, 2, 7, RestoreOutcome::Restored);
    CHECK(!RestoreInProgress(restoring, 2));
    CHECK(list.size() == 2 && list[0].revision == 8);

    // Released slots are handed over unmarked and marked one at a time. While
    // the first is being restored -- perhaps stuck on an app that has hung --
    // the second is not in progress, so a new session takes its debt, and the
    // cleanup, reaching it later, finds nothing left to restore.
    list.clear();
    restoring.clear();
    OwedWindow first = owed(2, 20, 200, 0);
    first.revision = 11;
    OwedWindow second = owed(3, 30, 300, 0);
    second.revision = 12;
    RememberOwed(list, first);
    RememberOwed(list, second);
    CHECK(BeginRestore(list, restoring, 2, 11));
    CHECK(!RestoreInProgress(restoring, 3));
    OwedWindow claimed;
    CHECK(TakeOwed(list, 3, 30, 300, &claimed));
    CHECK(claimed.revision == 12);
    CHECK(!BeginRestore(list, restoring, 3, 12));
    CHECK(!RestoreInProgress(restoring, 3));
    FinishRestore(list, restoring, 2, 11, RestoreOutcome::Restored);
    CHECK(list.empty());
    CHECK(restoring.empty());
    // Not claimed meanwhile, it is marked in its turn.
    RememberOwed(list, second);
    CHECK(BeginRestore(list, restoring, 3, 12));
    FinishRestore(list, restoring, 3, 12, RestoreOutcome::Retry);
    CHECK(list.size() == 1 && restoring.empty());

    // The rescue of stranded windows leaves one alone while it is about to be
    // put back, and takes one nobody will try again.
    CHECK(RestoreToCome(list, restoring, 3, true));
    CHECK(!RestoreToCome(list, restoring, 3, false));
    CHECK(!RestoreToCome(list, restoring, 4, true));
    CHECK(BeginRestore(list, restoring, 3, 12));
    CHECK(RestoreToCome(list, restoring, 3, false));
    FinishRestore(list, restoring, 3, 12, RestoreOutcome::Restored);
    CHECK(!RestoreToCome(list, restoring, 3, true));
    // Nor for ever: a window can hang while it is put back, and the pass with it.
    CHECK(PassUnderWay(true, 5000, 5000));
    CHECK(PassUnderWay(true, 5000, 5000 + kRestorePassPatienceMs - 1));
    CHECK(!PassUnderWay(true, 5000, 5000 + kRestorePassPatienceMs));
    CHECK(PassUnderWay(true, 5000, 4999));
    CHECK(!PassUnderWay(false, 5000, 5000));

    // What is still owed is tried again a few times, further apart each time,
    // and then left until the window is streamed again.
    uint64_t waited = 0;
    for (int attempt = 0; attempt < kOwedRetryAttempts; ++attempt) {
        const uint64_t delay = OwedRetryDelayMs(attempt);
        CHECK(delay > 0);
        CHECK(attempt == 0 || delay > OwedRetryDelayMs(attempt - 1));
        waited += delay;
    }
    // The first soon after a window busy for a moment; all of them within a
    // couple of minutes.
    CHECK(OwedRetryDelayMs(0) >= 1000 && OwedRetryDelayMs(0) <= 5000);
    CHECK(waited <= 120000);
    CHECK(OwedRetryDelayMs(kOwedRetryAttempts) == 0);
    CHECK(OwedRetryDelayMs(-1) == 0);
}


/// A P-256 private key from its scalar and public point, for the vector's
/// fixed client key.
BCRYPT_KEY_HANDLE ImportEcdhPrivate(const std::vector<unsigned char>& point,
                                    const std::vector<unsigned char>& d) {
    if (point.size() != 65 || d.size() != 32) {
        return nullptr;
    }
    BCRYPT_ALG_HANDLE algorithm = nullptr;
    if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_ECDH_P256_ALGORITHM,
                                                    nullptr, 0))) {
        return nullptr;
    }
    std::vector<unsigned char> blob(sizeof(BCRYPT_ECCKEY_BLOB) + 96);
    auto* header = reinterpret_cast<BCRYPT_ECCKEY_BLOB*>(blob.data());
    header->dwMagic = BCRYPT_ECDH_PRIVATE_P256_MAGIC;
    header->cbKey = 32;
    std::memcpy(blob.data() + sizeof(BCRYPT_ECCKEY_BLOB), point.data() + 1, 64);
    std::memcpy(blob.data() + sizeof(BCRYPT_ECCKEY_BLOB) + 64, d.data(), 32);
    BCRYPT_KEY_HANDLE key = nullptr;
    if (!BCRYPT_SUCCESS(BCryptImportKeyPair(algorithm, nullptr, BCRYPT_ECCPRIVATE_BLOB, &key,
                                            blob.data(), (ULONG) blob.size(), 0))) {
        key = nullptr;
    }
    BCryptCloseAlgorithmProvider(algorithm, 0);
    return key;
}

/// AES-256-GCM, ciphertext then tag, for the vector's sealed datagram.
std::vector<unsigned char> SealGcm(const std::vector<unsigned char>& key,
                                   const std::vector<unsigned char>& nonce,
                                   const std::vector<unsigned char>& aad,
                                   const std::vector<unsigned char>& plaintext) {
    BCRYPT_ALG_HANDLE algorithm = nullptr;
    if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_AES_ALGORITHM,
                                                    nullptr, 0))) {
        return {};
    }
    std::vector<unsigned char> out;
    BCRYPT_KEY_HANDLE handle = nullptr;
    if (BCRYPT_SUCCESS(BCryptSetProperty(algorithm, BCRYPT_CHAINING_MODE,
                                         (PUCHAR) BCRYPT_CHAIN_MODE_GCM,
                                         sizeof(BCRYPT_CHAIN_MODE_GCM), 0))
        && BCRYPT_SUCCESS(BCryptGenerateSymmetricKey(algorithm, &handle, nullptr, 0,
                                                     (PUCHAR) key.data(),
                                                     (ULONG) key.size(), 0))) {
        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
        BCRYPT_INIT_AUTH_MODE_INFO(info);
        info.pbNonce = (PUCHAR) nonce.data();
        info.cbNonce = (ULONG) nonce.size();
        info.pbAuthData = (PUCHAR) aad.data();
        info.cbAuthData = (ULONG) aad.size();
        unsigned char tag[16] = {};
        info.pbTag = tag;
        info.cbTag = sizeof(tag);
        std::vector<unsigned char> sealed(plaintext.size());
        ULONG done = 0;
        if (BCRYPT_SUCCESS(BCryptEncrypt(handle, (PUCHAR) plaintext.data(),
                                         (ULONG) plaintext.size(), &info, nullptr, 0,
                                         sealed.data(), (ULONG) sealed.size(), &done, 0))) {
            out = sealed;
            out.insert(out.end(), tag, tag + sizeof(tag));
        }
        BCryptDestroyKey(handle);
    }
    BCryptCloseAlgorithmProvider(algorithm, 0);
    return out;
}

// ── What is offered to launch ────────────────────────────────────────────────

void TestAppIds() {
    using solstream::IsAppsFolderPath;
    using solstream::IsLaunchableUrl;
    using solstream::IsPackagedAppId;
    // Store applications, as the Apps folder names them.
    CHECK(IsPackagedAppId(L"Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"));
    CHECK(IsPackagedAppId(L"Microsoft.GamingApp_8wekyb3d8bbwe!Microsoft.Xbox.App"));
    // Desktop applications' own ids and paths are not, and neither is
    // anything ShellExecute could read as more than a name.
    CHECK(!IsPackagedAppId(nullptr));
    CHECK(!IsPackagedAppId(L""));
    CHECK(!IsPackagedAppId(L"Chrome"));
    CHECK(!IsPackagedAppId(L"{6D809377-6AF0-444B-8957-A3773F02200E}\\app.exe"));
    CHECK(!IsPackagedAppId(L"C:\\Games\\game.exe"));
    CHECK(!IsPackagedAppId(L"!App"));
    CHECK(!IsPackagedAppId(L"Package!"));
    CHECK(!IsPackagedAppId(L"A!B!C"));
    CHECK(!IsPackagedAppId(L"Pkg_x!App a"));
    CHECK(!IsPackagedAppId(L"Pkg_x!App\"cmd"));
    CHECK(!IsPackagedAppId(L"http://x!y"));
    CHECK(!IsPackagedAppId(std::wstring(300, L'a').append(L"!b").c_str()));

    CHECK(IsAppsFolderPath(L"shell:AppsFolder\\Pkg_x!App"));
    CHECK(IsAppsFolderPath(L"SHELL:appsfolder\\Pkg_x!App"));
    CHECK(!IsAppsFolderPath(L"shell:AppsFolder\\"));
    CHECK(!IsAppsFolderPath(L"C:\\ProgramData\\Microsoft\\Windows\\Start Menu\\x.lnk"));

    // Games' links open their launcher; a page or a file is not an app.
    CHECK(IsLaunchableUrl(L"steam://rungameid/570"));
    CHECK(IsLaunchableUrl(L"com.epicgames.launcher://apps/Fortnite?action=launch"));
    CHECK(!IsLaunchableUrl(L"https://example.com/support"));
    CHECK(!IsLaunchableUrl(L"HTTP://example.com"));
    CHECK(!IsLaunchableUrl(L"file:///C:/readme.txt"));
    CHECK(!IsLaunchableUrl(L""));
}

/// Whose an open window is, by the program it runs: only where that is sure.
void TestOwnedPrograms() {
    using solstream::IsGameLauncher;
    using solstream::IsSharedProgram;
    using solstream::OwnedPrograms;
    using solstream::ProgramFile;
    CHECK(ProgramFile(L"C:\\Apps\\Spotify\\Spotify.exe") == L"spotify.exe");
    CHECK(ProgramFile(L"Spotify.exe") == L"spotify.exe");
    CHECK(IsSharedProgram(L"C:\\Program Files\\Google\\Chrome\\Application\\CHROME.EXE"));
    CHECK(IsSharedProgram(L"C:\\Windows\\explorer.exe"));
    CHECK(!IsSharedProgram(L"C:\\Apps\\Spotify.exe"));
    CHECK(IsGameLauncher(L"C:\\Program Files (x86)\\Steam\\steam.exe"));
    CHECK(IsGameLauncher(L"D:\\Epic\\EpicGamesLauncher.exe"));
    CHECK(!IsGameLauncher(L"D:\\Steam\\steamapps\\common\\Game\\game.exe"));

    const std::vector<std::wstring> owned = OwnedPrograms({
        {L"C:\\Apps\\Spotify.exe", false},
        {L"SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify", false},
        {L"C:\\Apps\\Update.exe", true},                  // a stub with arguments
        {L"C:\\Chrome\\chrome.exe", false},               // shows web apps as well
        {L"C:\\Office\\tool.exe", false},                 // two entries start it
        {L"c:\\office\\TOOL.exe", true},
        {L"", false},
        {L"C:\\New\\Surf\\surf.exe", false},              // a browser, by its proxy
        {L"C:\\New\\Surf\\surf_proxy.exe", true},
    });
    CHECK(owned.size() == 9);
    CHECK(owned[0] == L"c:\\apps\\spotify.exe");
    CHECK(owned[1] == L"spotifyab.spotifymusic_zpdnekdrzrea0!spotify");
    for (size_t i = 2; i < owned.size(); ++i) {
        CHECK(owned[i].empty());
    }
}

// ── Pictures and files in chunks ─────────────────────────────────────────────

/// Where a clipboard DIB's pixels start, once it is a BMP file.
DWORD BmpPixelOffset(BITMAPINFOHEADER header, size_t pixels) {
    std::vector<unsigned char> dib(sizeof(BITMAPINFOHEADER) + 1024 + pixels);
    header.biSize = sizeof(BITMAPINFOHEADER);
    std::memcpy(dib.data(), &header, sizeof(header));
    const std::vector<unsigned char> bmp = solstream::DibAsBmp(dib.data(), dib.size());
    if (bmp.size() < sizeof(BITMAPFILEHEADER)) {
        return 0;
    }
    BITMAPFILEHEADER file{};
    std::memcpy(&file, bmp.data(), sizeof(file));
    return file.bfOffBits;
}

void TestDibAsBmp() {
    const DWORD base = sizeof(BITMAPFILEHEADER) + sizeof(BITMAPINFOHEADER);
    BITMAPINFOHEADER header{};
    header.biWidth = 4;
    header.biHeight = 4;
    header.biPlanes = 1;

    header.biBitCount = 32;
    header.biCompression = BI_RGB;
    CHECK(BmpPixelOffset(header, 64) == base);
    // Three masks after a plain header.
    header.biCompression = BI_BITFIELDS;
    CHECK(BmpPixelOffset(header, 64) == base + 12);
    // An optional colour table at 24 or 32 bits is skipped too.
    header.biCompression = BI_RGB;
    header.biClrUsed = 16;
    CHECK(BmpPixelOffset(header, 64) == base + 64);
    // 8 bits with no count: a full table.
    header.biBitCount = 8;
    header.biClrUsed = 0;
    CHECK(BmpPixelOffset(header, 16) == base + 1024);
    // JPEG or PNG inside: no table.
    header.biBitCount = 0;
    header.biCompression = BI_PNG;
    CHECK(BmpPixelOffset(header, 64) == base);
    // A count that would put the pixels past the end is no picture.
    header.biBitCount = 32;
    header.biCompression = BI_RGB;
    header.biClrUsed = 0x40000000;
    CHECK(BmpPixelOffset(header, 64) == 0);
}

void TestTransferNames() {
    using solstream::SafeFileName;
    CHECK(SafeFileName(L"report.pdf") == L"report.pdf");
    // A name, never a path, from either kind of slash.
    CHECK(SafeFileName(L"..\\..\\Windows\\win.ini") == L"win.ini");
    CHECK(SafeFileName(L"../../etc/passwd") == L"passwd");
    CHECK(SafeFileName(L"a:b*c?.txt") == L"a_b_c_.txt");
    CHECK(SafeFileName(L"..") == L"file");
    // A long name cut at a space, with no extension to follow it.
    CHECK(SafeFileName(std::wstring(119, L'a') + L" tail") == std::wstring(119, L'a'));
    // An "extension" too long to be one is cut through like the rest.
    CHECK(SafeFileName(std::wstring(118, L'a') + L" ." + std::wstring(25, L'x'))
          == std::wstring(118, L'a'));
    CHECK(SafeFileName(L"notes. ") == L"notes");
    // A leading dot is part of the name on Windows, where it hides nothing.
    CHECK(SafeFileName(L".gitignore") == L".gitignore");
    CHECK(SafeFileName(L"  .env") == L".env");
    CHECK(SafeFileName(L"..foo") == L"..foo");
    CHECK(SafeFileName(L".") == L"file");
    CHECK(SafeFileName(L". .") == L"file");
    CHECK(SafeFileName(L".con") == L".con");
    CHECK(solstream::UniqueFilePath(L"C:\\D", L".env",
                                    [](const std::wstring& path) {
                                        return path == L"C:\\D\\.env";
                                    })
          == L"C:\\D\\.env (2)");
    CHECK(SafeFileName(L"CON.txt") == L"_CON.txt");
    CHECK(SafeFileName(L"com1") == L"_com1");
    {
        // A long name is not cut through the middle of an emoji: half of one
        // does not survive the path's trip to the Mac and back.
        std::wstring name(115, L'a');
        name += L"\U0001F600\U0001F600.txt";
        const std::wstring safe = SafeFileName(name);
        CHECK(safe.size() <= 120);
        bool lone = false;
        for (size_t i = 0; i < safe.size(); ++i) {
            const wchar_t c = safe[i];
            if (c >= 0xD800 && c <= 0xDBFF) {
                lone = lone || i + 1 >= safe.size() || safe[i + 1] < 0xDC00 || safe[i + 1] > 0xDFFF;
            }
        }
        CHECK(!lone);
        CHECK(safe.substr(safe.size() - 4) == L".txt");
    }
    // A Mac's decomposed names, composed as Windows writes them: an accent,
    // Hangul from its letters, a kana with its mark.
    CHECK(SafeFileName(L"cafe\u0301.pdf") == L"caf\u00E9.pdf");
    CHECK(SafeFileName(L"\u1112\u1161\u11AB\u1100\u1173\u11AF.txt") == L"\uD55C\uAE00.txt");
    CHECK(SafeFileName(L"\u304B\u3099.txt") == L"\u304C.txt");
    CHECK(SafeFileName(L"/Users/me/cafe\u0301.pdf") == L"caf\u00E9.pdf");
    // Composed already, and with nothing to compose.
    CHECK(SafeFileName(L"caf\u00E9.pdf") == L"caf\u00E9.pdf");
    // Before the cut to length: these 100 syllables are 300 letters, and the
    // name keeps every one.
    {
        std::wstring apart, whole;
        for (int i = 0; i < 100; ++i) {
            apart += L"\u1112\u1161\u11AB";
            whole += L"\uD55C";
        }
        CHECK(SafeFileName(apart + L".txt") == whole + L".txt");
    }
    // Longer composed than it came, which a few characters are.
    CHECK(SafeFileName(std::wstring(20, L'\u0958') + L".txt").size() == 44);
    // Half a surrogate pair can't be composed, and the name is not lost to it.
    {
        const std::wstring broken = SafeFileName(std::wstring(L"ab") + (wchar_t) 0xD800 + L".txt");
        CHECK(broken.size() == 7 && broken.rfind(L"ab", 0) == 0
              && broken.substr(3) == L".txt");
    }
    CHECK(SafeFileName(L"console.txt") == L"console.txt");
    CHECK(SafeFileName(L"nul .txt") == L"_nul .txt");
    CHECK(SafeFileName(L"COM0.log") == L"_COM0.log");
    CHECK(SafeFileName(L"lpt\u00B9") == L"_lpt\u00B9");
    CHECK(SafeFileName(L"CONOUT$") == L"_CONOUT$");
    CHECK(SafeFileName(L"company.txt") == L"company.txt");
    const std::wstring longName = std::wstring(200, L'x') + L".docx";
    const std::wstring cut = SafeFileName(longName);
    CHECK(cut.size() == 120);
    CHECK(cut.substr(cut.size() - 5) == L".docx");

    std::set<std::wstring> taken = {L"C:\\D\\a.txt", L"C:\\D\\a (2).txt", L"C:\\D\\b"};
    auto exists = [&](const std::wstring& path) { return taken.count(path) > 0; };
    CHECK(solstream::UniqueFilePath(L"C:\\D", L"a.txt", exists) == L"C:\\D\\a (3).txt");
    CHECK(solstream::UniqueFilePath(L"C:\\D", L"b", exists) == L"C:\\D\\b (2)");
    CHECK(solstream::UniqueFilePath(L"C:\\D", L"c.txt", exists) == L"C:\\D\\c.txt");

    // Inside Downloads wherever it is, and one separator when that is the
    // top of a drive.
    using solstream::UploadFolderIn;
    CHECK(UploadFolderIn(L"C:\\Users\\u\\Downloads") == L"C:\\Users\\u\\Downloads\\SolStream");
    CHECK(UploadFolderIn(L"E:\\") == L"E:\\SolStream");
    CHECK(UploadFolderIn(L"\\\\nas\\home\\Downloads\\") == L"\\\\nas\\home\\Downloads\\SolStream");
    CHECK(UploadFolderIn(L"").empty());

    using solstream::IsDirectlyInside;
    const std::wstring folder = L"C:\\Users\\u\\Downloads\\SolStream";
    CHECK(IsDirectlyInside(folder + L"\\a.pdf", folder));
    CHECK(IsDirectlyInside(L"c:\\users\\U\\downloads\\solstream\\a.pdf", folder));
    CHECK(!IsDirectlyInside(folder + L"\\..\\secret.txt", folder));
    CHECK(!IsDirectlyInside(folder + L"\\sub\\a.pdf", folder));
    CHECK(!IsDirectlyInside(folder + L"Other\\a.pdf", folder));
    CHECK(!IsDirectlyInside(folder, folder));
    CHECK(!IsDirectlyInside(L"C:\\Windows\\win.ini", folder));
    CHECK(!IsDirectlyInside(folder + L"\\real.txt" + std::wstring(1, L'\0') + L"C:secret.docx",
                            folder));
}

void TestTransferEncoding() {
    const std::string text = "SolStream \x01\xff";
    const auto* bytes = reinterpret_cast<const unsigned char*>(text.data());
    std::vector<unsigned char> back;
    CHECK(solstream::Base64Decode(solstream::Base64Encode(bytes, text.size()), back));
    CHECK(std::string(back.begin(), back.end()) == text);
    CHECK(solstream::Base64Decode("", back) && back.empty());
    CHECK(!solstream::Base64Decode("not base64!!", back));

    // CF_HDROP: the header, then each wide path and its zero, then one more.
    const std::vector<unsigned char> drop = solstream::DropFilesData({L"C:\\a", L"C:\\bc"});
    DROPFILES header{};
    std::memcpy(&header, drop.data(), sizeof(header));
    CHECK(header.pFiles == sizeof(DROPFILES));
    CHECK(header.fWide == TRUE);
    const auto* list = reinterpret_cast<const wchar_t*>(drop.data() + sizeof(DROPFILES));
    CHECK(std::wstring(list) == L"C:\\a");
    CHECK(std::wstring(list + 5) == L"C:\\bc");
    CHECK(list[11] == 0);
    CHECK(drop.size() == sizeof(DROPFILES) + (5 + 6 + 1) * sizeof(wchar_t));
}

void TestWake() {
    const unsigned char mac[] = {0x0a, 0x1B, 0xc2, 0x00, 0xff, 0x09};
    CHECK(solstream::FormatMac(mac, 6) == "0A:1B:C2:00:FF:09");
    CHECK(solstream::BroadcastAddress({192, 168, 1, 20}, 24) == "192.168.1.255");
    CHECK(solstream::BroadcastAddress({10, 0, 37, 5}, 16) == "10.0.255.255");
    CHECK(solstream::BroadcastAddress({172, 16, 5, 130}, 25) == "172.16.5.255");
    CHECK(solstream::BroadcastAddress({172, 16, 5, 20}, 25) == "172.16.5.127");
    CHECK(solstream::BroadcastAddress({192, 168, 1, 20}, 32).empty());
    CHECK(solstream::BroadcastAddress({192, 168, 1, 20}, 0).empty());
}

void TestAgentCrypto() {
    // SHA-256, FIPS 180-2's "abc".
    const std::string abc = "abc";
    CHECK(ToHex(solstream::Sha256(std::vector<unsigned char>(abc.begin(), abc.end())))
          == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

    // HKDF, RFC 5869 test case 1: the extract is one HMAC, then the expand.
    const std::vector<unsigned char> ikm(22, 0x0b);
    const std::vector<unsigned char> salt = FromHex("000102030405060708090a0b0c");
    const std::vector<unsigned char> prk = HmacSha256(salt, ikm);
    CHECK(ToHex(prk) == "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5");
    CHECK(ToHex(HkdfExpand(prk, FromHex("f0f1f2f3f4f5f6f7f8f9"), 42))
          == "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"
             "34007208d5b887185865");
    CHECK(HkdfExpand(prk, {}, 0).empty());

    // The auth v2 proof, worked out with Python's hmac:
    // HMAC-SHA256(token, "SolStream agent auth v2" || challenge || cnonce).
    const std::string token = "00112233445566778899aabbccddeeff";
    const std::string challenge =
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    const std::string cnonce =
        "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
    const std::string proof =
        "8088d61292cfe919910042d796548189e271424c40025e35719b0e6369c3eacc";
    CHECK(ProofMatches(token, challenge, cnonce, proof));
    std::string wrong = proof;
    wrong[0] = '9';
    CHECK(!ProofMatches(token, challenge, cnonce, wrong));
    CHECK(!ProofMatches(token, cnonce, challenge, proof));     // the order counts
    CHECK(!ProofMatches("00112233445566778899aabbccddeefe", challenge, cnonce, proof));
    CHECK(!ProofMatches("", challenge, cnonce, proof));
    CHECK(!ProofMatches(token, challenge.substr(2), cnonce, proof));
    CHECK(!ProofMatches(token, challenge, cnonce, proof.substr(2)));

    // The SMT/1 key schedule against the frozen cross-language vector in
    // spike/smt-vectors: fixed keys and nonces, from the shared secret through
    // the expand to one sealed datagram. The keys were also worked out with
    // Python's hashlib and hmac.
    const std::vector<unsigned char> cpub = FromHex(
        "040217e617f0b6443928278f96999e69a23a4f2c152bdf6d6cdf66e5b80282d4ed"
        "194a7debcb97712d2dda3ca85aa8765a56f45fc758599652f2897c65306e5794");
    const std::vector<unsigned char> hpub = FromHex(
        "04d65a93977caa3d1b081852ff57a79e465f1660577304baead505dd3a48589cf3"
        "50185e895372df6221ea3a137557e473fddb6755f05bd507c3c533fce9c91285");
    const std::string z_hex =
        "ccfc261f58193c98ca4ad4a53bbac6f0ee29bc4d48438090446908622ca79af6";
    const std::vector<unsigned char> client_nonce(32, 0xAA);
    const std::vector<unsigned char> host_nonce(32, 0xBB);

    // The secret big-endian, which BCrypt does not hand over by itself.
    BCRYPT_KEY_HANDLE client = ImportEcdhPrivate(cpub, std::vector<unsigned char>(32, 0x11));
    CHECK(client != nullptr);
    if (client) {
        CHECK(ToHex(EcdhSecret(client, hpub)) == z_hex);
        CHECK(EcdhSecret(client, std::vector<unsigned char>(hpub.begin(), hpub.end() - 1))
                  .empty());
        BCryptDestroyKey(client);
    }
    std::vector<unsigned char> point;
    BCRYPT_KEY_HANDLE fresh = NewEcdhKeyPair(point);
    CHECK(fresh != nullptr);
    CHECK(point.size() == 65 && point[0] == 0x04);
    if (fresh) {
        BCryptDestroyKey(fresh);
    }

    const std::vector<unsigned char> okm = DeriveMediaKeys(
        cpub, hpub, client_nonce, host_nonce, 42, FromHex(z_hex), 0, token);
    CHECK(ToHex(okm)
          == "8c83fc537b9b19d56753962eacc673097a76510c95b60f41fdb5056a5062aaea"
             "4aa5aaf36c0cb3dacd26251c0c0e84b96c6910d1d87bcd803f0df616e7dd3b87"
             "4a20dd1ecfc0593154045ebd2fb2d362565a89105e66743d3c28b07f94dd9d05"
             "59a66830e9b371ce8fede99c");
    // The epoch is in the expand's info, high byte first.
    CHECK(ToHex(DeriveMediaKeys(cpub, hpub, client_nonce, host_nonce, 42, FromHex(z_hex),
                                0x0102, token))
          == "f3b92482b2c9a6e42c8643bd7ef33cc0c9741e45054ca044d087eea06c7955a3"
             "6e7a8301f2e90afda2bd8d78b3436e527dfd952f3191dd08570981e785662d40"
             "fabfbafd8782386e1232a3b9b77703fc4c6b578fdce9cad289cefbe583a8e98e"
             "e8c0f91393242f96a6d04fc5");
    CHECK(okm.size() == 108);
    if (okm.size() == 108) {
        // kH2C, then the host-to-client nonce's fixed field and the session id.
        const std::vector<unsigned char> key(okm.begin(), okm.begin() + 32);
        std::vector<unsigned char> nonce(okm.begin() + 64, okm.begin() + 70);
        const std::vector<unsigned char> header = {0x10, okm[79], 0, 0, 0, 0, 0, 1};
        nonce.insert(nonce.end(), {0, 0, 0, 0, 0, 1});
        const std::string ping = "\x01SMT/1 ping";
        std::vector<unsigned char> datagram = header;
        const std::vector<unsigned char> sealed =
            SealGcm(key, nonce, header, std::vector<unsigned char>(ping.begin(), ping.end()));
        datagram.insert(datagram.end(), sealed.begin(), sealed.end());
        CHECK(ToHex(datagram)
              == "106200000000000197a994e89c72a402aad58804a5822a0168d97fe393aefa275679b3");
    }
}

}  // namespace

/// The media transport's 1024-packet replay window, and the shift under it.
/// A wrong carry between words would accept a replayed packet, or drop real
/// ones as replays, only once the window had slid past a word boundary.
void TestReplayWindow() {
    using solstream::smt::ReplayWindow;
    using solstream::smt::SlideWindow;

    // The shift itself, across a word, by whole words, and off the end.
    uint64_t bits[16] = {};
    bits[0] = 1ull << 63;
    SlideWindow(bits, 1);
    CHECK(bits[0] == 0 && bits[1] == 1);
    bits[1] = 0; bits[0] = 0b101;
    SlideWindow(bits, 64);
    CHECK(bits[0] == 0 && bits[1] == 0b101);
    SlideWindow(bits, 130);
    CHECK(bits[1] == 0 && bits[3] == 0b10100);
    bits[3] = 0;
    bits[15] = 1ull << 63;
    SlideWindow(bits, 1);
    CHECK(bits[15] == 0 && bits[0] == 0);   // the oldest slot falls off, it does not wrap
    // Whole words and a carry at once: the spill comes from the word the
    // shift reads, not the one beside the word it writes.
    bits[0] = 0b11ull << 62;   // slots 62 and 63
    SlideWindow(bits, 65);      // to 127 and 128, either side of a word
    CHECK(bits[0] == 0 && bits[1] == 1ull << 63 && bits[2] == 1 && bits[3] == 0);
    bits[1] = bits[2] = 0;
    bits[0] = 1ull << 63;   // slot 63
    bits[1] = 1ull << 63;   // slot 127
    SlideWindow(bits, 65);
    CHECK(bits[0] == 0 && bits[1] == 0 && bits[2] == 1 && bits[3] == 1);
    bits[2] = bits[3] = 0;
    SlideWindow(bits, 1024);
    bool empty = true;
    for (uint64_t word : bits) { empty = empty && word == 0; }
    CHECK(empty);
    // Zero changes nothing.
    bits[7] = 0x1234;
    SlideWindow(bits, 0);
    CHECK(bits[7] == 0x1234);

    // Nothing has been seen before the first packet, whatever its counter.
    ReplayWindow window;
    CHECK(!window.SeenOrTooOld(0));
    CHECK(!window.SeenOrTooOld(5000));
    window.Record(5000);
    CHECK(window.SeenOrTooOld(5000));
    CHECK(!window.SeenOrTooOld(5001));
    // Reordered, not replayed: accepted once, then not again.
    CHECK(!window.SeenOrTooOld(4990));
    window.Record(4990);
    CHECK(window.SeenOrTooOld(4990));
    CHECK(!window.SeenOrTooOld(4991));
    // The far edge of the window: 1023 behind is still remembered, 1024 is not.
    CHECK(!window.SeenOrTooOld(5000 - 1023));
    CHECK(window.SeenOrTooOld(5000 - 1024));

    // Forward past a word boundary: what was recorded keeps its distance.
    window.Record(5100);
    CHECK(window.SeenOrTooOld(5100));
    CHECK(window.SeenOrTooOld(5000));   // now 100 behind, in the second word
    CHECK(window.SeenOrTooOld(4990));   // 110 behind
    CHECK(!window.SeenOrTooOld(4995));
    CHECK(!window.SeenOrTooOld(5050));
    // Exactly to the far edge, then over it.
    window.Record(5000 + 1023);
    CHECK(window.SeenOrTooOld(5000));
    window.Record(5000 + 1024);
    CHECK(window.SeenOrTooOld(5000));   // too old now, still refused
    CHECK(window.SeenOrTooOld(5100));   // 1024 - 100 = 924 behind: remembered
    CHECK(!window.SeenOrTooOld(5101));

    // A jump of more than the whole window forgets everything before it.
    window.Record(1000000);
    CHECK(window.SeenOrTooOld(1000000));
    CHECK(!window.SeenOrTooOld(1000000 - 1));
    CHECK(window.SeenOrTooOld(5000 + 1024));   // too old

    // Every packet of a long in-order run is a replay the second time.
    ReplayWindow run;
    for (uint64_t counter = 0; counter < 3000; ++counter) {
        CHECK(!run.SeenOrTooOld(counter));
        run.Record(counter);
    }
    for (uint64_t counter = 3000 - 1024; counter < 3000; ++counter) {
        CHECK(run.SeenOrTooOld(counter));
    }
    // A late packet at the far edge is recorded; one past it changes nothing
    // -- in particular it is not written past the end of the bits.
    ReplayWindow late;
    late.Record(2000);
    late.Record(2000 - 1023);
    CHECK(late.SeenOrTooOld(2000 - 1023));
    CHECK(!late.SeenOrTooOld(2000 - 1022));
    late.Record(2000 - 1024);
    late.Record(2000 - 1500);
    CHECK(late.highest == 2000 && late.SeenOrTooOld(2000) && !late.SeenOrTooOld(1999));
    // Every other packet, then the gaps filled in late: each gap is new once.
    ReplayWindow gaps;
    for (uint64_t counter = 0; counter < 2000; counter += 2) { gaps.Record(counter); }
    for (uint64_t counter = 1999 - 1022; counter < 1999; counter += 2) {
        CHECK(!gaps.SeenOrTooOld(counter));
        gaps.Record(counter);
        CHECK(gaps.SeenOrTooOld(counter));
    }
}

/// Under a contrast theme the host window takes the theme's own colours: its
/// text for every text and line, its highlight for the accent.
void TestContrastPalette() {
    // High Contrast Black: black window, white text, aqua link, blue highlight.
    SystemColors black;
    black.window = 0x000000;
    black.window_text = 0xFFFFFF;
    black.button_face = 0x000000;
    black.gray_text = 0x3FF23F;
    black.highlight = 0xFFFF00;      // COLORREF is BGR: aqua
    black.highlight_text = 0x000000;
    black.hot_light = 0x00FFFF;      // yellow
    const Palette dark = ContrastPalette(black);
    CHECK(dark.dark);
    CHECK(dark.ground.r == 0.0f && dark.ground.g == 0.0f && dark.ground.b == 0.0f);
    CHECK(dark.text.r == 1.0f && dark.textMuted.r == 1.0f && dark.textSecondary.g == 1.0f);
    CHECK(dark.hairline.b == 1.0f && dark.edge.b == 1.0f);
    // BGR read the right way round: 0x00FFFF is red and green, no blue.
    CHECK(dark.live.r == 1.0f && dark.live.g == 1.0f && dark.live.b == 0.0f);
    CHECK(dark.onAccent.r == 0.0f);
    CHECK(dark.contrast && !DarkPalette().contrast && !LightPalette().contrast);

    // High Contrast White: the other way about.
    SystemColors white;
    white.window = 0xFFFFFF;
    white.window_text = 0x000000;
    white.highlight = 0x800000;      // navy
    white.highlight_text = 0xFFFFFF;
    const Palette light = ContrastPalette(white);
    CHECK(!light.dark);
    CHECK(light.text.r == 0.0f && light.ground.g == 1.0f);
    CHECK(light.accent.b > 0.49f && light.accent.b < 0.51f && light.accent.r == 0.0f);
}

/// The PC's speaker channels mixed down to the Mac's two: the centre, which
/// carries dialogue, to both; each surround to its own side; nothing lost.
void TestDownmix() {
    using solstream::media::DownmixWeights;
    // Stereo: as it was.
    auto w = DownmixWeights(2, 0x3);
    CHECK(w.left[0] == 1.0f && w.right[0] == 0.0f && w.left[1] == 0.0f && w.right[1] == 1.0f);
    // Mono: to both.
    w = DownmixWeights(1, 0x4);
    CHECK(w.left[0] == 1.0f && w.right[0] == 1.0f);
    // 5.1 (FL FR FC LFE BL BR): the centre to both, the rears to their sides,
    // the low-frequency channel left out.
    w = DownmixWeights(6, 0x3F);
    CHECK(w.left[2] > 0.7f && w.left[2] < 0.71f && w.right[2] == w.left[2]);
    CHECK(w.left[3] == 0.0f && w.right[3] == 0.0f);
    CHECK(w.left[4] > 0.7f && w.right[4] == 0.0f);
    CHECK(w.right[5] > 0.7f && w.left[5] == 0.0f);
    // 7.1 (FL FR FC LFE BL BR SL SR): the sides to their sides as well.
    w = DownmixWeights(8, 0x63F);
    CHECK(w.left[6] > 0.7f && w.right[6] == 0.0f && w.right[7] > 0.7f && w.left[7] == 0.0f);
    // The dev box's 8 channels with no mask: the first two, nothing guessed.
    w = DownmixWeights(8, 0);
    CHECK(w.left[0] == 1.0f && w.right[1] == 1.0f && w.left[2] == 0.0f && w.right[7] == 0.0f);
    // Fewer channels than the mask names: only as many weights as channels.
    w = DownmixWeights(2, 0x3F);
    CHECK(w.left.size() == 2 && w.left[0] == 1.0f && w.right[1] == 1.0f);
    CHECK(DownmixWeights(0, 0x3).left.empty());
    // 5.1 with side speakers (FL FR FC LFE SL SR), quad, and 2.1.
    w = DownmixWeights(6, 0x60F);
    CHECK(w.left[4] > 0.7f && w.right[4] == 0.0f && w.right[5] > 0.7f);
    w = DownmixWeights(4, 0x33);
    CHECK(w.left[2] > 0.7f && w.right[3] > 0.7f && w.left[0] == 1.0f);
    w = DownmixWeights(3, 0x0B);
    CHECK(w.left[2] == 0.0f && w.right[2] == 0.0f && w.right[1] == 1.0f);
    // Only bits it doesn't know: the first two, never silence.
    w = DownmixWeights(2, 0x80000000u);
    CHECK(w.left[0] == 1.0f && w.right[1] == 1.0f);

    // The limiter: nothing changes below the knee, nothing passes full scale.
    using solstream::media::SoftLimit;
    CHECK(SoftLimit(0.5f) == 0.5f && SoftLimit(-0.75f) == -0.75f && SoftLimit(0.0f) == 0.0f);
    CHECK(SoftLimit(3.12f) <= 1.0f && SoftLimit(3.12f) > 0.99f);
    CHECK(SoftLimit(-3.12f) >= -1.0f && SoftLimit(-3.12f) < -0.99f);
    CHECK(SoftLimit(0.9f) > 0.8f && SoftLimit(0.9f) < 0.9f);
    CHECK(SoftLimit(1.0f) < 1.0f);
}

/// Two streamed apps where one started the other: only the one that started
/// it is captured, since Windows captures an app with everything it started.
void TestAudioTree() {
    using solstream::media::ProcessEntry;
    using solstream::media::WithoutDescendants;
    // steam (100) started game (200), which started a helper (300); notepad
    // (400) is on its own. All started by explorer (10).
    std::map<uint32_t, ProcessEntry> all = {
        {10, {1, 1}}, {100, {10, 5}}, {200, {100, 9}}, {300, {200, 12}}, {400, {10, 7}},
    };
    CHECK((WithoutDescendants({100, 200}, all) == std::vector<uint32_t>{100}));
    CHECK((WithoutDescendants({100, 300}, all) == std::vector<uint32_t>{100}));
    CHECK((WithoutDescendants({200, 400}, all) == std::vector<uint32_t>{200, 400}));
    CHECK((WithoutDescendants({400}, all) == std::vector<uint32_t>{400}));
    // A parent id that came back as another process -- started after the
    // child -- is not its parent.
    std::map<uint32_t, ProcessEntry> reused = {{100, {10, 50}}, {200, {100, 9}}};
    CHECK((WithoutDescendants({100, 200}, reused) == std::vector<uint32_t>{100, 200}));
    // A process missing from the snapshot, and a loop, keep it.
    CHECK((WithoutDescendants({100, 999}, all) == std::vector<uint32_t>{100, 999}));
    std::map<uint32_t, ProcessEntry> loop = {{1, {2, 0}}, {2, {1, 0}}};
    CHECK((WithoutDescendants({1}, loop) == std::vector<uint32_t>{1}));
    // A great-grandchild is covered; a child whose start time could not be
    // read (0) is kept rather than guessed at; a gap in the chain keeps it.
    std::map<uint32_t, ProcessEntry> deep = {
        {100, {10, 5}}, {200, {100, 9}}, {300, {200, 12}}, {400, {300, 15}},
        {500, {100, 0}}, {600, {700, 20}},
    };
    CHECK((WithoutDescendants({100, 400}, deep) == std::vector<uint32_t>{100}));
    CHECK((WithoutDescendants({100, 500}, deep) == std::vector<uint32_t>{100, 500}));
    CHECK((WithoutDescendants({100, 600}, deep) == std::vector<uint32_t>{100, 600}));
}

/// A tone through the resampler: its level kept, and the image a 44.1 kHz
/// device used to fold back into the audible band gone.
void TestResampler() {
    using solstream::media::SincResampler;
    const double kPi = 3.14159265358979323846;
    const auto level = [&](const std::vector<float>& s, double f) {
        double re = 0, im = 0;
        size_t n = 0;
        for (size_t i = 2000; i < s.size() / 2; ++i) {
            const double t = (double) i / 48000.0;
            re += s[i * 2] * std::cos(2 * kPi * f * t);
            im += s[i * 2] * std::sin(2 * kPi * f * t);
            ++n;
        }
        return n ? 2 * std::sqrt(re * re + im * im) / (double) n : 0.0;
    };
    for (const double rate : {44100.0, 96000.0}) {
        std::vector<float> in;
        for (int i = 0; i < (int) rate / 2; ++i) {
            const float v = (float) (0.5 * std::sin(2 * kPi * 10000.0 * i / rate));
            in.push_back(v);
            in.push_back(v);
        }
        SincResampler resampler;
        resampler.Reset(rate / 48000.0);
        std::vector<float> out;
        for (size_t at = 0; at < in.size(); at += 882) {
            std::vector<float> chunk(in.begin() + (long) at,
                                     in.begin() + (long) (std::min)(in.size(), at + 882));
            resampler.Run(chunk, out);
        }
        CHECK(out.size() / 2 > 23900 && out.size() / 2 < 24100);
        const double tone = level(out, 10000.0);
        CHECK(tone > 0.49 && tone < 0.51);
        if (rate == 44100.0) {
            // 48 - (44.1 - 10) = 13.9 kHz: about -10 dB from the boxcar.
            CHECK(level(out, 13900.0) < 0.5 * 0.001);   // below -60 dB
        }
    }
    // 48 kHz is passed through as it came, and a broken rate gives nothing.
    SincResampler same;
    same.Reset(1.0);
    std::vector<float> through;
    same.Run({0.25f, -0.25f}, through);
    CHECK((through == std::vector<float>{0.25f, -0.25f}));
    SincResampler broken;
    broken.Reset(0.0);
    std::vector<float> none;
    broken.Run({0.25f, -0.25f}, none);
    CHECK(none.empty());
    // Nor a driver's nonsense rate, high or low.
    for (const double nonsense : {1e-5, 100000.0}) {
        SincResampler wild;
        wild.Reset(nonsense);
        std::vector<float> nothing;
        wild.Run(std::vector<float>(1920, 0.1f), nothing);
        CHECK(nothing.empty());
    }

    // A sound, a silence that brings no input, and the next sound: the first
    // one's tail comes out before the silence, and nothing of it is joined
    // to the second.
    SincResampler ends;
    ends.Reset(44100.0 / 48000.0);
    std::vector<float> first;
    ends.Run(std::vector<float>(441 * 2, 0.8f), first);
    const size_t before = first.size();
    ends.Finish(first);
    CHECK(first.size() > before);
    std::vector<float> second;
    ends.Run(std::vector<float>(4410 * 2, -0.8f), second);
    bool positive = false;
    for (float v : second) { positive = positive || v > 0.05f; }
    CHECK(!positive);
}

void TestDisplayMode() {
    using namespace solstream;
    const unsigned target = kDisplayRefreshTarget;
    CHECK(target == 60);
    // The lowest rate that keeps up with the stream, not the highest offered.
    CHECK(ChooseRefresh({30, 60, 120, 144}, target) == 60);
    CHECK(ChooseRefresh({144, 120, 60, 30}, target) == 60);
    CHECK(ChooseRefresh({60}, target) == 60);
    // Nothing at 60: the next one up, never one below.
    CHECK(ChooseRefresh({59, 75, 120}, target) == 75);
    CHECK(ChooseRefresh({30, 50, 90}, target) == 90);
    // Nothing that keeps up: the fastest there is.
    CHECK(ChooseRefresh({24, 30, 50}, target) == 50);
    CHECK(ChooseRefresh({30}, target) == 30);
    // Duplicates, one per bit depth or scaling the driver lists.
    CHECK(ChooseRefresh({120, 60, 120, 60}, target) == 60);
    // None, and Windows' "hardware default" placeholders, which say nothing.
    CHECK(ChooseRefresh({}, target) == 0);
    CHECK(ChooseRefresh({0, 1}, target) == 0);
    CHECK(ChooseRefresh({1, 120}, target) == 120);
    // A stream that asked for more than 60.
    CHECK(ChooseRefresh({60, 120, 144}, 120) == 120);
    CHECK(ChooseRefresh({60, 144}, 120) == 144);

    // The size: the smallest that covers what the Mac wants, or the largest.
    const std::vector<DisplaySize> sizes = {{1920, 1080}, {2560, 1600}, {3024, 1964},
                                            {3600, 2338}, {3840, 2160}, {5120, 2880}};
    const auto is = [](DisplaySize size, unsigned width, unsigned height) {
        return size.width == width && size.height == height;
    };
    CHECK(is(ChooseSize(sizes, {3000, 1900}), 3024, 1964));
    CHECK(is(ChooseSize(sizes, {3840, 2160}), 3840, 2160));
    CHECK(is(ChooseSize(sizes, {4096, 2304}), 3600, 2338));
    CHECK(is(ChooseSize({}, {1920, 1080}), 0, 0));
    CHECK(BetterRefresh(60, 120, target));
    CHECK(!BetterRefresh(120, 60, target));
    CHECK(BetterRefresh(60, 30, target));
    CHECK(BetterRefresh(50, 30, target));
    CHECK(!BetterRefresh(60, 60, target));

    // Setup keeps any attached size the encoder takes, the Mac's own included,
    // and not one past 4096 or an empty one.
    CHECK(KeepsAttachedSize(3600, 2338));
    CHECK(KeepsAttachedSize(3024, 1964));
    CHECK(KeepsAttachedSize(1920, 1080));
    CHECK(KeepsAttachedSize(4096, 4096));
    CHECK(!KeepsAttachedSize(4097, 2160));
    CHECK(!KeepsAttachedSize(3840, 4097));
    CHECK(!KeepsAttachedSize(7680, 4320));
    CHECK(!KeepsAttachedSize(0, 0));

    // Windows' scaling range for a display. Steps: 100, 125, 150, 175, 200, ...
    // so 200% is step 4. A 1080p display recommends 125% (step 1, min -1) and
    // goes three steps above it, to 200%; a 3600x2338 one recommends 250%
    // (step 6, min -6) and goes well past 200%.
    CHECK(ReachesScaleStep(4, -1, 3));
    CHECK(!ReachesScaleStep(4, -1, 2));  // stops at 175%: setup re-attaches
    CHECK(ReachesScaleStep(4, -6, 4));
    CHECK(ReachesScaleStep(0, -6, 4));   // down to 100% is always there
    CHECK(ReachesScaleStep(1, -1, 0));   // the recommended step itself
    CHECK(!ReachesScaleStep(2, -1, 0));
    CHECK(!ReachesScaleStep(-1, -6, 4));  // not one of Windows' steps

    // Set up is offered over the scaling only when it is not 200% and the
    // display's size lets it be: a `canvas` can choose 1920x1080, which stops
    // at 175%, and a banner offering what Set up can't do never went away.
    CHECK(OffScale(150, 200, true) == 150);
    CHECK(OffScale(250, 200, true) == 250);
    CHECK(OffScale(175, 200, false) == 0);
    CHECK(OffScale(200, 200, true) == 0);
    CHECK(OffScale(0, 200, true) == 0);    // not read
}

/// What covers a streamed window is said once it has held, and once only; a
/// window that is not on the screen is covered by nothing.
void TestOcclusion() {
    CHECK(CanBeCovered(true, false));
    CHECK(!CanBeCovered(true, true));
    CHECK(!CanBeCovered(false, false));
    CHECK(!CanBeCovered(false, true));

    const HWND dialog = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x100));
    const HWND other = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x200));
    // How many of the next ticks are news, all of them with one answer.
    const auto said = [](OcclusionState& state, HWND found, int ticks) {
        int count = 0;
        for (int i = 0; i < ticks; ++i) {
            count += NextOcclusion(state, found) ? 1 : 0;
        }
        return count;
    };
    OcclusionState state;
    // Clear from the start is nothing to say.
    CHECK(said(state, nullptr, 200) == 0);
    CHECK(said(state, dialog, 4) == 0);
    CHECK(said(state, dialog, 1) == 1 && state.reported == dialog);
    CHECK(said(state, dialog, 200) == 0);
    // Minimised under the dialog: the empty `by`, once.
    CHECK(said(state, nullptr, 200) == 1 && state.reported == nullptr);
    // Back again, with the dialog still there.
    CHECK(said(state, dialog, 200) == 1);
    CHECK(said(state, other, 200) == 1 && state.reported == other);
    // Something passing over is never said, there or back.
    CHECK(said(state, dialog, 3) == 0);
    CHECK(said(state, other, 200) == 0);
    // Minimised while clear: there was nothing to take back.
    OcclusionState fresh;
    CHECK(said(fresh, nullptr, 50) == 0 && said(fresh, nullptr, 50) == 0);
}

/// A window is held where it is, unless that is no place to hold it at; and one
/// that does not answer goes where the Mac asked only if it is held nowhere yet,
/// or its display has moved away from under it.
void TestHeldPlace() {
    CHECK(!HoldsWherePlaced(true, false, false, false));
    CHECK(HoldsWherePlaced(true, true, false, false));
    CHECK(HoldsWherePlaced(true, false, true, false));
    CHECK(HoldsWherePlaced(true, false, false, true));
    // Never placed: there is only where it is.
    CHECK(!HoldsWherePlaced(false, true, true, true));

    using enum UnansweredPlace;
    CHECK(WhenUnanswered(false, false, false, false) == Owed);
    CHECK(WhenUnanswered(false, false, false, true) == Owed);
    CHECK(WhenUnanswered(false, false, true, true) == Stays);
    CHECK(WhenUnanswered(false, false, true, false) == Owed);
    // One that answers is placed, and one of one size is only moved.
    for (const bool held : {false, true}) {
        for (const bool there : {false, true}) {
            CHECK(WhenUnanswered(true, false, held, there) == Nothing);
            CHECK(WhenUnanswered(false, true, held, there) == Nothing);
        }
    }
}

/// What a crash left held is let go of, and nothing else is touched.
void TestLeftDown() {
    CHECK(LetGoOfLeftDown([](int) { return false; }).empty());
    const auto ups = LetGoOfLeftDown([](int vk) {
        return vk == VK_LSHIFT || vk == VK_RCONTROL || vk == VK_LBUTTON || vk == VK_XBUTTON2
            || vk == VK_SHIFT || vk == 'A';
    });
    CHECK(ups.size() == 4);
    if (ups.size() == 4) {
        CHECK(ups[0].type == INPUT_KEYBOARD && ups[0].ki.wVk == VK_LSHIFT
              && ups[0].ki.dwFlags == KEYEVENTF_KEYUP);
        CHECK(ups[1].type == INPUT_KEYBOARD && ups[1].ki.wVk == VK_RCONTROL
              && ups[1].ki.dwFlags == (KEYEVENTF_KEYUP | KEYEVENTF_EXTENDEDKEY));
        CHECK(ups[2].type == INPUT_MOUSE && ups[2].mi.dwFlags == MOUSEEVENTF_LEFTUP);
        CHECK(ups[3].type == INPUT_MOUSE && ups[3].mi.dwFlags == MOUSEEVENTF_XUP
              && ups[3].mi.mouseData == XBUTTON2);
        // The Mac's: not taken for the person at the PC. See follow.h.
        CHECK(ups[0].ki.dwExtraInfo == kMacInputSignature
              && ups[3].mi.dwExtraInfo == kMacInputSignature);
    }
}

/// A key let go of over a window that Windows keeps input from is let go of
/// again once it is found down, and one that is held is not.
void TestClipboardLook() {
    ClipboardLook look;
    CHECK(look.New(0));
    CHECK(!look.Left(10, -1, true, 1, 1000));    // a program copied it
    CHECK(!look.Left(10, 10, true, 1, 1000));
    CHECK(look.Left(11, 10, false, 1, 9000));    // and was closed
    CHECK(look.Left(11, 10, false, 1, 9100));    // asked again, or by another Mac
    CHECK(!look.Left(11, -1, false, 1, 9100));   // by one that has nothing
    CHECK(look.Left(13, 11, false, 1, 9200));    // it moves in steps
    CHECK(look.Left(13, 10, false, 1, 9300));
    CHECK(!look.Left(13, 9, false, 1, 9300));    // something else was there then
    CHECK(!look.Left(15, 13, true, 1, 9400));    // the same words, copied again
    CHECK(!look.Left(17, 15, false, 2, 9500));   // others, by a program that owns nothing
    CHECK(!look.Left(19, 17, false, 2, 9600));   // which copies them again
    look.Left(21, 19, true, 3, 9700);
    CHECK(look.New(22) && !look.New(21));
    look.Forget(22);                             // a password in between
    CHECK(!look.New(22));
    CHECK(!look.Left(24, 21, false, 3, 9800));
    // An owner that was not there yet as it was first looked at.
    ClipboardLook late;
    late.Left(5, -1, false, 1, 1000);
    late.Same(5, true, 1100);
    CHECK(late.Left(6, 5, false, 1, 1200));
    // The same words copied again by a program that owns nothing, long after
    // the first was closed: its number moved with it, or did not.
    CHECK(!late.Left(8, 6, false, 1, 5000));
    ClipboardLook eager;
    eager.Left(5, -1, true, 1, 1000);
    eager.Same(5, false, 2000);
    eager.Same(5, false, 3000);
    CHECK(!eager.Left(7, 5, false, 1, 5000));
    // Not looked at for long, as while no Mac was here: that may be the owner's.
    ClipboardLook away;
    away.Left(5, -1, true, 1, 1000);
    CHECK(away.Left(6, 5, false, 1, 9000000));
    // The numbers start again.
    ClipboardLook round;
    round.Left(0xFFFFFFFF, -1, true, 1, 1000);
    CHECK(round.Left(1, 0xFFFFFFFFLL, false, 1, 1100));
    CHECK(!round.Left(1, 0xFFFFFFFELL, false, 1, 1100));
}

void TestReleaseDoubts() {
    using media::ReleaseDoubts;
    using media::VirtualKeyOf;
    constexpr Reach kNo = Reach::kNo, kYes = Reach::kYes, kUnknown = Reach::kUnknown;

    const auto scan = [](WORD code, bool extended, bool up) {
        INPUT input{};
        input.type = INPUT_KEYBOARD;
        input.ki.wScan = code;
        input.ki.dwFlags = KEYEVENTF_SCANCODE | (extended ? KEYEVENTF_EXTENDEDKEY : 0)
                         | (up ? KEYEVENTF_KEYUP : 0);
        return input;
    };
    const auto mouse = [](DWORD flags, DWORD data) {
        INPUT input{};
        input.type = INPUT_MOUSE;
        input.mi.dwFlags = flags;
        input.mi.mouseData = data;
        return input;
    };
    bool up = false;
    CHECK(VirtualKeyOf(scan(0x1D, false, true), &up) == VK_LCONTROL && up);
    CHECK(VirtualKeyOf(scan(0x1D, true, false), &up) == VK_RCONTROL && !up);
    CHECK(VirtualKeyOf(scan(0x36, false, true), &up) == VK_RSHIFT && up);
    CHECK(VirtualKeyOf(mouse(MOUSEEVENTF_RIGHTUP, 0), &up) == VK_RBUTTON && up);
    CHECK(VirtualKeyOf(mouse(MOUSEEVENTF_XDOWN, XBUTTON2), &up) == VK_XBUTTON2 && !up);
    CHECK(VirtualKeyOf(mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, 0), &up) == 0);
    INPUT typed{};
    typed.type = INPUT_KEYBOARD;
    typed.ki.wScan = 0x1D;
    typed.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
    CHECK(VirtualKeyOf(typed, &up) == 0);

    // What Windows has down, and what it is sent.
    std::set<int> down;
    int sends = 0;
    bool drops = false;
    const auto is_down = [&](int key) { return down.count(key) != 0; };
    const auto send = [&](const INPUT& input) {
        ++sends;
        bool lets_go = false;
        const int key = VirtualKeyOf(input, &lets_go);
        CHECK(lets_go);
        if (!drops) { down.erase(key); }
    };
    const INPUT press = scan(0x1D, false, false), release = scan(0x1D, false, true);
    ReleaseDoubts doubts;
    bool reaches = true;
    const auto look = [&] { return doubts.Look(is_down, send, [&] { return reaches; }); };
    const auto sent = [&](const INPUT& input, Reach before, Reach after) {
        CHECK(doubts.Sending(&input, 1));
        doubts.Sent(&input, 1, 1, before, after);
    };
    const INPUT moved = mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, 0);
    CHECK(!doubts.Sending(&moved, 1));

    // With nothing in the way there is no doubt.
    sent(press, kYes, kYes);
    sent(release, kYes, kYes);
    CHECK(!doubts.Any());

    // Dropped over a window out of reach: let go of again, and then believed.
    sent(press, kYes, kYes);
    sent(release, kNo, kNo);
    CHECK(doubts.Any());
    down = {VK_LCONTROL};
    CHECK(look() == 1 && sends == 1 && down.empty() && !doubts.Any());

    // Such a window came in front again during the look: nothing is known.
    sent(press, kYes, kYes);
    sent(release, kNo, kNo);
    reaches = false;
    CHECK(look() == 0 && doubts.Any());
    CHECK(look() == 0 && doubts.Any());
    reaches = true;
    down = {VK_LCONTROL};
    CHECK(look() == 1 && down.empty() && !doubts.Any());

    // Settled, it is the PC's own: pressed over such a window right after, and
    // then held by a hand there.
    sends = 0;
    sent(press, kNo, kNo);
    sent(release, kNo, kNo);
    down = {VK_LCONTROL};
    CHECK(!doubts.Any() && look() == 0 && sends == 0);

    // The window came in front, or went, just then: it may have arrived.
    for (const Reach before : {kNo, kYes}) {
        const Reach after = before == kNo ? kYes : kNo;
        sent(press, before, after);
        sent(release, before, after);
        CHECK(doubts.Any());
        down.clear();
        CHECK(look() == 0 && !doubts.Any());
    }

    // Pressed over it as well, it never went down: what is down later is a
    // hand's at the PC. The next time counts anew.
    sends = 0;
    sent(press, kNo, kNo);
    sent(release, kNo, kNo);
    CHECK(!doubts.Any());
    sent(press, kYes, kYes);
    sent(release, kNo, kNo);
    CHECK(doubts.Any());

    // Pressed again since: held, and left alone, from before it is sent.
    down = {VK_LCONTROL};
    CHECK(doubts.Sending(&press, 1));
    CHECK(!doubts.Any() && look() == 0 && sends == 0);

    // Held by a hand at the PC by the time of the look: not fought over.
    drops = true;
    for (const bool sure : {true, false}) {
        sent(press, kYes, kYes);
        sent(release, kNo, kNo);
        sends = 0;
        reaches = sure;
        for (int i = 0; i < 20; ++i) { look(); }
        CHECK(sends == (sure ? 1 : ReleaseDoubts::kTries) && !doubts.Any());
    }
    reaches = true;

    // Refused, of a key that never went down: nothing is in doubt.
    CHECK(doubts.Sending(&release, 1));
    doubts.Sent(&release, 1, 0, kNo, kNo);
    CHECK(!doubts.Any());
    // Refused of one that did, as the session ends over a Windows prompt.
    sent(press, kYes, kYes);
    CHECK(doubts.Sending(&release, 1));
    doubts.Sent(&release, 1, 0, kYes, kYes);
    CHECK(doubts.Any());
    down = {VK_LCONTROL};
    drops = false;
    sends = 0;
    CHECK(look() == 1 && sends == 1 && down.empty() && !doubts.Any());
    down = {VK_LCONTROL};
    // A key pressed and let go of over and over is one doubt, and one that
    // ends pressed is none.
    const INPUT chord[] = {press, release, press, release};
    CHECK(doubts.Sending(chord, 4));
    doubts.Sent(chord, 4, 4, kYes, kNo);
    drops = false;
    sends = 0;
    CHECK(look() == 1 && sends == 1);
    doubts.Sent(chord, 3, 3, kYes, kNo);
    CHECK(!doubts.Any());

    // Down, let go of in vain, and then pressed in vain as well: still down.
    const auto stuck = [&] {
        sent(press, kYes, kYes);
        sent(release, kNo, kNo);
        down = {VK_LCONTROL};
        drops = false;
        sends = 0;
    };
    const auto comes_up = [&] {
        CHECK(look() == 1 && sends == 1 && down.empty() && !doubts.Any());
    };
    stuck();
    sent(press, kNo, kNo);
    CHECK(!doubts.Any() && look() == 0);
    sent(release, kNo, kNo);
    comes_up();
    // Let go of once the window has gone: that one arrived.
    stuck();
    sent(press, kNo, kNo);
    sent(release, kYes, kYes);
    CHECK(!doubts.Any());
    // A press that the lock screen refused.
    stuck();
    CHECK(doubts.Sending(&press, 1));
    doubts.Sent(&press, 1, 0, kYes, kYes);
    comes_up();
    // A key held down goes on being pressed.
    sent(press, kYes, kYes);
    for (int i = 0; i < 3; ++i) { sent(press, kNo, kNo); }
    sent(release, kNo, kNo);
    down = {VK_LCONTROL};
    sends = 0;
    comes_up();
    // A program that does not say: the press may have arrived there, and the
    // release may not.
    sent(press, kUnknown, kUnknown);
    sent(release, kNo, kNo);
    CHECK(doubts.Any() && look() == 0);
    sent(press, kYes, kYes);
    sent(release, kUnknown, kUnknown);
    CHECK(doubts.Any() && look() == 0);

    // A character typed whole with the key it needs, in vain: what the Mac
    // holds stays held, and what was in doubt stays so.
    const auto typed_whole = [&](UINT arrives) {
        CHECK(doubts.Sending(chord, 2));
        doubts.Sent(chord, 2, arrives, kNo, kNo);
    };
    sent(press, kYes, kYes);
    typed_whole(2);
    CHECK(!doubts.Any());
    typed_whole(0);
    CHECK(!doubts.Any());
    stuck();
    typed_whole(2);
    comes_up();
    // Taken up to its release and no further: down, with nobody holding it.
    // Not one the Mac holds.
    CHECK(doubts.Sending(chord, 2));
    doubts.Sent(chord, 2, 1, kYes, kYes);
    down = {VK_LCONTROL};
    sends = 0;
    comes_up();
    sent(press, kYes, kYes);
    CHECK(doubts.Sending(chord, 2));
    doubts.Sent(chord, 2, 1, kYes, kYes);
    CHECK(!doubts.Any());

    // Lifted for a character and put back, arriving or not: held as before,
    // and in doubt as before.
    const INPUT lifted[] = {release, press};
    const auto lift = [&](Reach reach) {
        CHECK(doubts.Sending(lifted, 2));
        doubts.Sent(lifted, 2, 2, reach, reach);
    };
    for (const Reach reach : {kNo, kUnknown, kYes}) {
        sent(press, kYes, kYes);
        lift(reach);
        CHECK(!doubts.Any());
        sent(release, kNo, kNo);
        CHECK(doubts.Any());
        lift(reach);
        down = {VK_LCONTROL};
        sends = 0;
        comes_up();
    }

    // Let go of in vain, pressed in vain, and that release refused.
    stuck();
    sent(press, kNo, kNo);
    CHECK(doubts.Sending(&release, 1));
    doubts.Sent(&release, 1, 0, kYes, kYes);
    comes_up();
    // Held after a press in vain, and pressed again where that is refused.
    stuck();
    sent(press, kNo, kNo);
    CHECK(doubts.Sending(&press, 1));
    doubts.Sent(&press, 1, 0, kYes, kYes);
    CHECK(!doubts.Any());
    sent(release, kNo, kNo);
    comes_up();
}

/// Keys pressed and let go of at random, over windows that drop them, over a
/// lock screen that refuses them, with sessions that end anywhere between. What
/// the Mac let go of comes up once input reaches the PC, with no Mac there to
/// send any more; what it holds stays down.
void TestReleaseDoubtsAtRandom() {
    using media::ReleaseDoubts;
    enum Mode { kReaches, kAdmin, kLocked };
    static constexpr WORD kScans[] = {0x1D, 0x2A, 0x1E};  // Ctrl, Shift, A
    unsigned seed = 20261231;
    const auto roll = [&seed](unsigned below) {
        seed = seed * 1103515245u + 12345u;
        return (seed >> 16) % below;
    };
    const auto input_of = [](int key, bool up) {
        INPUT input{};
        input.type = INPUT_KEYBOARD;
        input.ki.wScan = kScans[key];
        input.ki.dwFlags = KEYEVENTF_SCANCODE | (up ? KEYEVENTF_KEYUP : 0);
        return input;
    };
    const auto key_of = [&](int vk) {
        for (int key = 0; key < 3; ++key) {
            bool up = false;
            if (media::VirtualKeyOf(input_of(key, false), &up) == vk) { return key; }
        }
        return -1;
    };
    int stuck = 0;
    int taken = 0;
    for (int run = 0; run < 20000; ++run) {
        ReleaseDoubts doubts;
        Mode mode = kReaches;
        bool down[3] = {};     // what Windows has
        bool held[3] = {};     // InputInjector's keysDown_, and owedKeys_
        bool owed[3] = {};
        bool arrived[3] = {};  // held at the Mac, by a press sure to have arrived
        const auto send = [&](int key, bool up) {
            const INPUT input = input_of(key, up);
            doubts.Sending(&input, 1);
            const Mode before = mode;
            // Now and then the window in front changes just then.
            if (mode != kLocked && roll(10) == 0) { mode = mode == kAdmin ? kReaches : kAdmin; }
            const UINT sent = before == kLocked ? 0 : 1;
            const bool sure = before == mode;
            if (sent && (sure ? mode == kReaches : roll(2) == 0)) { down[key] = !up; }
            // The lock screen has no window in front to ask about.
            const auto reach = [](Mode m) { return m == kAdmin ? Reach::kNo : Reach::kYes; };
            doubts.Sent(&input, 1, sent, reach(before), reach(mode));
            arrived[key] = !up && sent && sure && mode == kReaches;
            return sent == 1;
        };
        const auto retry_owed = [&] {
            for (int key = 0; key < 3; ++key) {
                if (owed[key] && (!held[key] || send(key, true))) { held[key] = owed[key] = false; }
            }
        };
        const auto look = [&] {
            if (mode != kReaches) { return; }
            doubts.Look([&](int vk) { const int key = key_of(vk); return key >= 0 && down[key]; },
                        [&](const INPUT& input) {
                            bool up = false;
                            down[key_of(media::VirtualKeyOf(input, &up))] = false;
                        },
                        [] { return true; });
        };
        const int steps = 4 + (int) roll(20);
        for (int step = 0; step < steps; ++step) {
            const int key = (int) roll(3);
            switch (roll(5)) {
                case 0:
                case 1: {
                    retry_owed();
                    const bool up = roll(2) == 0;
                    if (send(key, up)) {
                        held[key] = !up;
                        owed[key] = false;
                    } else if (up) {
                        owed[key] = true;
                    }
                    break;
                }
                case 2:
                    mode = (Mode) roll(3);
                    break;
                default:
                    look();
                    break;
            }
            for (int i = 0; i < 3; ++i) { taken += arrived[i] && !down[i]; }
        }
        // The Mac goes: ReleaseAll. Then the PC is reachable again.
        for (int key = 0; key < 3; ++key) {
            if (held[key]) { held[key] = !send(key, true); }
        }
        mode = kReaches;
        look();
        look();
        for (const bool left : down) { stuck += left; }
        CHECK(!doubts.Any());
    }
    CHECK(stuck == 0);
    CHECK(taken == 0);
}

/// A window that takes the keyboard is said once it has kept it, taken back at
/// once, and said again to a Mac that has just connected.
void TestKeyboardHolder() {
    const HWND thief = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x100));
    const HWND other = reinterpret_cast<HWND>(static_cast<uintptr_t>(0x200));
    // How many of the next ticks send something, each one that does arriving.
    const auto sent = [](KeyboardHolder& state, LONG session, HWND holder, int ticks) {
        int count = 0;
        for (int i = 0; i < ticks; ++i) {
            if (NextKeyboardHolder(state, session, holder)) {
                state.said = state.candidate;
                ++count;
            }
        }
        return count;
    };
    KeyboardHolder state;
    CHECK(sent(state, 1, nullptr, 50) == 0);
    // Passing through, on the way to an app that is opening.
    CHECK(sent(state, 1, thief, 8) == 0);
    CHECK(sent(state, 1, other, 8) == 0);
    CHECK(sent(state, 1, nullptr, 5) == 0);
    // Kept.
    CHECK(sent(state, 1, thief, 50) == 1 && state.said == thief);
    // From one to the next, and back.
    CHECK(sent(state, 1, other, 50) == 1 && state.said == other);
    CHECK(sent(state, 1, nullptr, 1) == 1 && state.said == nullptr);
    CHECK(sent(state, 1, nullptr, 50) == 0);
    // Another connection has been told nothing.
    CHECK(sent(state, 1, thief, 50) == 1);
    CHECK(sent(state, 2, thief, 50) == 1);
    CHECK(sent(state, 3, nullptr, 50) == 0);
    // Not sent, so still news.
    KeyboardHolder unsent;
    int due = 0;
    for (int i = 0; i < 12; ++i) {
        due += NextKeyboardHolder(unsent, 1, thief) ? 1 : 0;
    }
    CHECK(due == 4);

    // The streamed window and its dialogs; its app's menus, which nobody owns.
    CHECK(WhereKeyboardGoes(true, false, true, true, false) == KeyboardGoes::ToStream);
    CHECK(WhereKeyboardGoes(false, false, true, false, false) == KeyboardGoes::ToStream);
    // A second window of the same browser is not the one on the Mac.
    CHECK(WhereKeyboardGoes(false, false, true, true, false) == KeyboardGoes::ToSameApp);
    CHECK(WhereKeyboardGoes(false, false, false, true, false) == KeyboardGoes::ToAnotherApp);
    // The app's own message box, on top of the streamed window.
    CHECK(WhereKeyboardGoes(false, false, true, true, true) == KeyboardGoes::ToStream);
    CHECK(WhereKeyboardGoes(false, false, false, true, true) == KeyboardGoes::ToAnotherApp);
    // The desktop, with an Explorer window streamed.
    CHECK(WhereKeyboardGoes(false, true, true, false, false) == KeyboardGoes::ToAnotherApp);

    CHECK(ShellPlace("Progman") == "the desktop");
    CHECK(ShellPlace("Shell_TrayWnd") == "the taskbar");
    CHECK(ShellPlace("Shell_SystemDialog") == "a Windows dialog");
    CHECK(ShellPlace("MozillaWindowClass").empty());
}

void TestFullScreen() {
    using namespace solstream;
    const RECT monitor{0, 0, 3024, 1964};
    const RECT tile{100, 100, 1300, 900};
    const RECT whole{0, 0, 3024, 1964};
    const LONG_PTR framed = WS_OVERLAPPEDWINDOW;
    const LONG_PTR popup = WS_POPUP | WS_VISIBLE;

    CHECK(HasCaption(framed));
    CHECK(!HasCaption(popup));
    // A border alone is not a caption.
    CHECK(!HasCaption(WS_POPUP | WS_BORDER));
    CHECK(LooksFullScreen(popup, whole, monitor));
    // Hanging past the edges, as a window with invisible borders does.
    CHECK(LooksFullScreen(popup, RECT{-8, -8, 3032, 1972}, monitor));
    CHECK(!LooksFullScreen(framed, whole, monitor));
    CHECK(!LooksFullScreen(popup, tile, monitor));
    CHECK(!LooksFullScreen(popup, RECT{0, 0, 3024, 1963}, monitor));
    CHECK(!LooksFullScreen(popup, whole, RECT{}));

    FullScreenWatch watch;
    const LONG_PTR maximised = WS_POPUP | WS_VISIBLE | WS_MAXIMIZE;
    // A framed window on its tile: nothing, but it has a caption to drop.
    CHECK(NextFullScreen(watch, framed, tile, monitor, tile) == FullScreenChange::None);
    CHECK(!watch.on && watch.armed);
    // Captionless but still on its tile: not yet.
    CHECK(NextFullScreen(watch, popup, tile, monitor, tile) == FullScreenChange::None);
    // Then it covers the display.
    CHECK(NextFullScreen(watch, popup, whole, monitor, tile) == FullScreenChange::Entered);
    CHECK(watch.on);
    CHECK(NextFullScreen(watch, popup, whole, monitor, tile) == FullScreenChange::None && watch.on);
    // The Mac went full screen and the host holds it to a size of its own:
    // still full screen, as far as the app is concerned.
    CHECK(NextFullScreen(watch, popup, RECT{0, 0, 2800, 1800}, monitor, RECT{0, 0, 2800, 1800})
          == FullScreenChange::None && watch.on);
    // Its caption comes back: out.
    watch.hold_until = 5000;
    CHECK(NextFullScreen(watch, framed, tile, monitor, tile) == FullScreenChange::Left);
    CHECK(!watch.on && watch.hold_until == 0);
    CHECK(NextFullScreen(watch, framed, tile, monitor, tile) == FullScreenChange::None);
    // And in again.
    CHECK(NextFullScreen(watch, popup, whole, monitor, tile) == FullScreenChange::Entered);

    // An app drawn without a caption never had one to drop: maximising it,
    // or the host sizing it to the whole display, is not full screen.
    FullScreenWatch frameless;
    CHECK(NextFullScreen(frameless, popup, whole, monitor, tile) == FullScreenChange::None);
    CHECK(NextFullScreen(frameless, popup, whole, monitor, whole) == FullScreenChange::None);
    CHECK(!frameless.on);
    // Nor is a captioned app maximised without its caption.
    FullScreenWatch zoomed;
    CHECK(NextFullScreen(zoomed, framed, tile, monitor, tile) == FullScreenChange::None);
    CHECK(NextFullScreen(zoomed, maximised, whole, monitor, tile) == FullScreenChange::None);
    // Nor a window the host itself sized to the whole display.
    CHECK(NextFullScreen(zoomed, popup, whole, monitor, whole) == FullScreenChange::None);
    CHECK(!zoomed.on);

    // Waiting for the Mac lasts until its deadline, and not at all without one.
    FullScreenWatch waiting;
    CHECK(!WaitingForMac(waiting, 100));
    waiting.hold_until = 3100;
    CHECK(WaitingForMac(waiting, 100));
    CHECK(!WaitingForMac(waiting, 3100));
}

/// Back to the hardware encoder once it has been away; see HardwareReturn.
void TestHardwareReturn() {
    using media::HardwareReturn;
    {
        // A PC whose hardware never worked is left on software.
        HardwareReturn way;
        CHECK(!way.Look(false, 3000));
        CHECK(!way.Look(true, 3600000));
    }
    HardwareReturn way;
    CHECK(!way.Look(false, 10000));
    // Lost. Tried after ten seconds, a minute and five, and then left.
    CHECK(!way.Look(true, 9999));
    CHECK(way.Look(true, 10000));
    CHECK(!way.Look(true, 10000) && !way.Look(true, 59999));
    CHECK(way.Look(true, 60000));
    CHECK(!way.Look(true, 299999) && way.Look(true, 300000));
    CHECK(!way.Look(true, 86400000));
    // One that comes back and fails again soon does not start it over.
    CHECK(!way.Look(false, 59000));
    CHECK(!way.Look(true, 86400000));
    // One that holds does.
    CHECK(!way.Look(false, 60000));
    CHECK(way.Look(true, 10000));
}

/// What a session does as its passes end; see PassPlan.
void TestPassPlan() {
    using media::EncoderChoice;
    using media::PassPlan;
    using Step = PassPlan::Step;
    const auto lost = [](double encodedMs, bool software) {
        PassPlan::PassEnd end;
        end.lost = encodedMs >= 0;
        end.encodedMs = encodedMs;
        end.software = software;
        return end;
    };
    const auto returning = [&](double encodedMs) {
        PassPlan::PassEnd end = lost(encodedMs, true);
        end.lost = false;
        end.returning = true;
        return end;
    };
    // A driver reset: hardware is waited for twice, then anything will do.
    const auto afterReset = [&](PassPlan& plan) {
        CHECK(plan.Next(lost(30000, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::WaitForHardware);
        CHECK(plan.Next(lost(-1, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::WaitForHardware);
        CHECK(plan.Next(lost(-1, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::Any && plan.Rebuilds() == 3);
    };
    {
        PassPlan plan;
        CHECK(plan.Choice() == EncoderChoice::Any);
        afterReset(plan);
        CHECK(plan.Next(lost(-1, false)) == Step::GiveUp);
    }
    {
        // On software ten seconds later, hardware is tried, opens and fails:
        // back to software, not the end of a stream that was running.
        PassPlan plan;
        afterReset(plan);
        CHECK(plan.Next(returning(10000)) == Step::Again);
        CHECK(plan.Choice() == EncoderChoice::Any);
        CHECK(plan.Next(lost(3000, false)) == Step::BackToSoftware);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
        // Tried again a minute later, it never opens at all; the same.
        CHECK(plan.Next(returning(60000)) == Step::Again);
        CHECK(plan.Choice() == EncoderChoice::Any);
        CHECK(plan.Next(lost(-1, true)) == Step::BackToSoftware);
        // The Mac asks for another window: still not hardware.
        PassPlan::PassEnd end = lost(5000, true);
        end.lost = false;
        end.retarget = true;
        CHECK(plan.Next(end) == Step::Again);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
        // Software lost in its turn is counted, from the start.
        CHECK(plan.Next(lost(5000, true)) == Step::Rebuild);
        CHECK(plan.Rebuilds() == 1 && plan.Choice() == EncoderChoice::SoftwareOnly);
        CHECK(plan.Next(lost(-1, true)) == Step::Rebuild);
        CHECK(plan.Next(lost(-1, true)) == Step::Rebuild);
        CHECK(plan.Next(lost(-1, true)) == Step::GiveUp);
    }
    {
        // Hardware that holds for a minute is ordinary again.
        PassPlan plan;
        CHECK(plan.Next(returning(10000)) == Step::Again);
        CHECK(plan.Next(lost(60000, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::WaitForHardware && plan.Rebuilds() == 1);
        // Failing again and again after that, it is left for software.
        CHECK(plan.Next(lost(3000, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::WaitForHardware);
        CHECK(plan.Next(lost(3000, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
    }
    {
        // On software from the start, and lost to hardware that opens and fails
        // each time: back to software for the last try, and another window
        // asked for then does not bring the hardware back.
        PassPlan plan;
        CHECK(plan.Next(lost(8000, true)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::Any);
        CHECK(plan.Next(lost(3000, false)) == Step::Rebuild);
        CHECK(plan.Next(lost(3000, false)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
        PassPlan::PassEnd end = lost(5000, true);
        end.lost = false;
        end.retarget = true;
        CHECK(plan.Next(end) == Step::Again);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
    }
    {
        // Hardware fails three times, software opens for want of it, and
        // another window brings hardware back to fail once more.
        PassPlan plan;
        for (int i = 0; i < 3; ++i) { CHECK(plan.Next(lost(3000, false)) == Step::Rebuild); }
        CHECK(plan.Choice() == EncoderChoice::Any);
        PassPlan::PassEnd end = lost(5000, true);
        end.lost = false;
        end.retarget = true;
        CHECK(plan.Next(end) == Step::Again && plan.Choice() == EncoderChoice::Any);
        CHECK(plan.Next(lost(3000, false)) == Step::BackToSoftware);
        CHECK(plan.Choice() == EncoderChoice::SoftwareOnly);
        // Once: software lost as well is the end.
        CHECK(plan.Next(lost(3000, true)) == Step::GiveUp);
    }
    {
        // Hardware is not back when it is tried, and the software encoder that
        // opened instead is lost: hardware is not to blame.
        PassPlan plan;
        CHECK(plan.Next(returning(10000)) == Step::Again);
        CHECK(plan.Next(lost(4000, true)) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::Any && plan.Rebuilds() == 1);
    }
    {
        // Another window is asked for while the driver is coming back, and it
        // is still not back: not the end.
        PassPlan plan;
        PassPlan::PassEnd end = lost(-1, false);
        end.retarget = true;
        CHECK(plan.Next(lost(30000, false)) == Step::Rebuild);
        CHECK(plan.Next(end) == Step::Again);
        CHECK(plan.Next(lost(-1, false)) == Step::Rebuild && plan.Rebuilds() == 2);
        // During a try of hardware, the try goes on.
        plan = PassPlan();
        CHECK(plan.Next(returning(10000)) == Step::Again);
        CHECK(plan.Next(end) == Step::Again && plan.Choice() == EncoderChoice::Any);
        CHECK(plan.Next(lost(3000, false)) == Step::BackToSoftware);
    }
    {
        // The display's capture closing says nothing of the encoder.
        PassPlan plan;
        CHECK(plan.Next(returning(10000)) == Step::Again);
        PassPlan::PassEnd end = lost(2000, false);
        end.display = true;
        CHECK(plan.Next(end) == Step::Rebuild);
        CHECK(plan.Choice() == EncoderChoice::WaitForHardware);
        CHECK(plan.Next(lost(2000, false)) == Step::BackToSoftware);
    }
    {
        // The source closing ends it, and so does a first pass that never opens.
        PassPlan plan;
        PassPlan::PassEnd closed = lost(5000, false);
        closed.lost = false;
        CHECK(plan.Next(closed) == Step::End);
        CHECK(PassPlan().Next(lost(-1, false)) == Step::End);
    }
}

/// Which encoder is tried first, and what is left when it will not open.
void TestEncoderOrder() {
    using media::EncoderCandidate;
    using media::EncoderOrder;
    using media::EncoderVendor;
    using Order = std::vector<size_t>;
    const unsigned intel = 0x8086, nvidia = 0x10DE, amd = 0x1002;
    const EncoderCandidate software{false, false, 0};

    // The usual PC: its one hardware encoder, and software behind it.
    CHECK((EncoderOrder({{true, true, nvidia}, software}, nvidia) == Order{0, 1}));
    CHECK((EncoderOrder({{true, false, 0}, software}, 0) == Order{0, 1}));
    // One card with several: Windows' order, so the first is still the first.
    CHECK((EncoderOrder({{true, true, intel}, {true, true, intel}, software}, intel)
           == Order{0, 1, 2}));

    // Two cards, and the first listed is the other one's.
    CHECK((EncoderOrder({{true, false, intel}, {true, true, nvidia}, software}, nvidia)
           == Order{1, 0, 2}));
    // The first listed is on the capture's: unchanged.
    CHECK((EncoderOrder({{true, true, intel}, {true, false, nvidia}, software}, intel)
           == Order{0, 1, 2}));
    // Two of one maker's: what Windows listed for the adapter tells them apart.
    CHECK((EncoderOrder({{true, false, amd}, {true, true, amd}}, amd) == Order{1, 0}));
    // Windows could not list by adapter: by maker.
    CHECK((EncoderOrder({{true, false, intel}, {true, false, nvidia}}, nvidia) == Order{1, 0}));
    // Everything listed for the adapter, another maker's too: that one is not.
    CHECK((EncoderOrder({{true, true, intel}, {true, true, nvidia}}, nvidia) == Order{1, 0}));
    // Nothing to tell them by, or none of them the capture's: Windows' order.
    CHECK((EncoderOrder({{true, false, 0}, {true, false, 0}}, nvidia) == Order{0, 1}));
    CHECK((EncoderOrder({{true, false, intel}, {true, false, nvidia}}, 0) == Order{0, 1}));
    CHECK((EncoderOrder({{true, false, intel}, {true, false, nvidia}}, amd) == Order{0, 1}));

    // A rebuild that waits for the hardware leaves software out -- unless
    // software is all there is.
    CHECK((EncoderOrder({{true, true, nvidia}, software}, nvidia, media::EncoderChoice::WaitForHardware)
           == Order{0}));
    CHECK((EncoderOrder({software, software}, nvidia, media::EncoderChoice::WaitForHardware)
           == Order{0, 1}));
    CHECK((EncoderOrder({{true, true, nvidia}, software}, nvidia,
                        media::EncoderChoice::SoftwareOnly) == Order{1}));
    CHECK(EncoderOrder({}, nvidia).empty());

    CHECK(EncoderVendor(L"VEN_10DE") == nvidia);
    CHECK(EncoderVendor(L"VEN_10de") == nvidia);
    CHECK(EncoderVendor(L"VEN_8086") == intel);
    CHECK(EncoderVendor(L"VEN_QCOM") == 0);
    CHECK(EncoderVendor(L"VEN_8086 ") == 0);
    CHECK(EncoderVendor(L"") == 0);
}

/// A Windows without Media Foundation is told what to add, in words neither
/// this Mac nor an older one takes for something else.
void TestMediaFoundationTrouble() {
    using media::MediaFoundationTrouble;
    CHECK(MediaFoundationTrouble(true, S_OK).empty());
    CHECK(MediaFoundationTrouble(true, S_FALSE).empty());
    const std::string missing = MediaFoundationTrouble(false, S_OK);
    CHECK(missing.find("Media Feature Pack") != std::string::npos);
    CHECK(missing.find("Optional features") != std::string::npos);
    // A stub in its place says the same.
    CHECK(MediaFoundationTrouble(true, E_NOTIMPL) == missing);
    const std::string refused = MediaFoundationTrouble(true, E_FAIL);
    CHECK(!refused.empty() && refused.find("Media Feature Pack") == std::string::npos);
    for (const char* word : {"encoder", "captur", "udp port", "is taken", "hevc"}) {
        CHECK(missing.find(word) == std::string::npos);
    }
}

/// Whose access list lets somebody else write to what an elevated setup
/// writes to.
void TestOthersCanWrite() {
    // The folder SolStream makes for the driver's settings: everybody reads.
    CHECK(!OthersCanWrite(
        L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FRFX;;;AU)(A;OICI;FRFX;;;LS)"));
    // One in Program Files. What its creator gets is on what is made inside.
    CHECK(!OthersCanWrite(
        L"D:AI(A;ID;FA;;;S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464)"
        L"(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;ID;0x1200a9;;;BU)(A;OICIIOID;GA;;;CO)"
        L"(A;ID;0x1200a9;;;AC)"));

    // Made by hand at the top of C:, with what Windows gives it there.
    CHECK(OthersCanWrite(L"D:AI(A;OICIID;FA;;;BA)(A;OICIID;FA;;;SY)(A;OICIID;0x1200a9;;;BU)"
                         L"(A;ID;0x1301bf;;;AU)(A;OICIIOID;SDGXGWGR;;;AU)"));
    // One account by name, and everybody.
    CHECK(OthersCanWrite(L"D:P(A;;FA;;;SY)(A;;FA;;;S-1-5-21-1-2-3-1001)"));
    CHECK(OthersCanWrite(L"D:P(A;;GW;;;WD)"));
    // Any one of the rights is enough: adding a file, adding a folder,
    // attributes, extended ones, deleting what is inside, deleting it,
    // changing its permissions, taking it over, all of them.
    for (const wchar_t* right : {L"0x2", L"0x4", L"0x100", L"0x10", L"0x40", L"SD", L"WD",
                                 L"WO", L"GA"}) {
        CHECK(OthersCanWrite(std::wstring(L"D:P(A;;FA;;;BA)(A;;") + right + L";;;BU)"));
    }
    // An entry that denies it is not relied on.
    CHECK(OthersCanWrite(L"D:P(D;;FA;;;BU)(A;;FA;;;AU)"));
    CHECK(!OthersCanWrite(L"D:P(D;;FA;;;BU)(A;;FA;;;BA)"));

    // An empty list lets nobody in. No list, or none that can be read, is not
    // known to keep anybody out.
    CHECK(!OthersCanWrite(L"D:P"));
    CHECK(OthersCanWrite(L"D:NO_ACCESS_CONTROL"));
    CHECK(OthersCanWrite(L"O:BA"));
    CHECK(OthersCanWrite(L"not a list"));
}

/// Elevated, a folder others can change is written to only with administrator
/// rights put down, and that still gets the settings in and out of one made
/// by hand. Says nothing where the tests run without the rights.
void TestSharedSettingsFolder(const std::wstring& scratch) {
    const auto make = [](const std::wstring& path, const wchar_t* sddl) {
        SECURITY_ATTRIBUTES attributes{};
        attributes.nLength = sizeof(attributes);
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
                sddl, SDDL_REVISION_1, &attributes.lpSecurityDescriptor, nullptr)) {
            return false;
        }
        const bool made = CreateDirectoryW(path.c_str(), &attributes) != FALSE;
        LocalFree(attributes.lpSecurityDescriptor);
        return made;
    };
    const std::wstring missing = scratch + L"\\NoSettings";
    CHECK(CheckElevatedWrite(missing) == ElevatedWrite::Safe);
    if (!IsElevated()) {
        CHECK(CheckElevatedWrite(scratch) == ElevatedWrite::Safe);
        std::printf("  (shared settings folder test skipped: needs administrator rights)\n");
        return;
    }
    const std::wstring shared = scratch + L"\\SharedSettings";
    const std::wstring ours = scratch + L"\\OurSettings";
    CHECK(make(shared, L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;AU)"));
    CHECK(make(ours, L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FRFX;;;AU)"));
    CHECK(CheckElevatedWrite(shared) == ElevatedWrite::AsAccount);
    CHECK(CheckElevatedWrite(ours) == ElevatedWrite::Safe);
    // A file is no safer than the folder it is in.
    const std::wstring settings = shared + L"\\vdd_settings.xml";
    CHECK(CheckElevatedWriteInFolder(settings) == ElevatedWrite::AsAccount);
    CHECK(CheckElevatedWriteInFolder(ours + L"\\vdd_settings.xml") == ElevatedWrite::Safe);

    bool in_shared = false, in_ours = false;
    CHECK(WithoutAdministratorRights([&] {
        in_shared = WriteAll(settings, "x");
        in_ours = WriteAll(ours + L"\\theirs.txt", "x");
    }));
    CHECK(in_shared);
    CHECK(!in_ours);
    // And picked up again after.
    CHECK(WriteAll(ours + L"\\ours.txt", "x"));
    CHECK(RemoveDriverSettingsFile(settings));
    CHECK(!Exists(settings));
    RemoveTree(shared);
    RemoveTree(ours);
}

constexpr wchar_t kCrashOnAThread[] = L"--crash-on-a-thread";

/// An exception that nothing catches, on a thread that is not the main one, is
/// written down as a crash is.
void TestCrashOnAThread() {
    wchar_t self[MAX_PATH] = {0};
    GetModuleFileNameW(nullptr, self, MAX_PATH);
    std::wstring line = L"\"" + std::wstring(self) + L"\" " + kCrashOnAThread;
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(self, line.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr,
                        &startup, &process)) {
        CHECK(!"the test could not start itself");
        return;
    }
    const bool ended = WaitForSingleObject(process.hProcess, 60000) == WAIT_OBJECT_0;
    if (!ended) {
        TerminateProcess(process.hProcess, 1);
    }
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    std::string log;
    CHECK(ended && ReadSmallFile(LocalDataPath(L"solstream.log"), 4096, log));
    CHECK(log.find("[crash] std::terminate") != std::string::npos);
}

int wmain(int argc, wchar_t** argv) {
    if (argc == 2 && wcscmp(argv[1], kCrashOnAThread) == 0) {
        InstallCrashReport(false);
        std::thread([] { throw std::runtime_error("nothing catches this"); }).join();
        return 0;
    }
    if (argc != 2) {
        std::fputs("usage: SolStreamUpdaterTests <path to tests/update-vector>\n", stderr);
        return 2;
    }
    // The [update] lines the code under test writes are not the test's output,
    // so they are dropped rather than mixed into the checks' report.
    media::SetLogger([](const char*) {});
    // Whatever the machine running this has set, these tests decide.
    SetEnvironmentVariableW(L"SOLSTREAM_PRETEND_VERSION", nullptr);

    // A %LOCALAPPDATA% of its own, so the real Updates folder is never touched.
    wchar_t temp[MAX_PATH] = {0};
    GetTempPathW(MAX_PATH, temp);
    const std::wstring scratch = std::wstring(temp) + L"SolStreamUpdaterTests-"
                               + std::to_wstring(GetCurrentProcessId());
    RemoveTree(scratch);
    if (!CreateDirectoryW(scratch.c_str(), nullptr)
        || !CreateDirectoryW((scratch + L"\\LocalAppData").c_str(), nullptr)) {
        std::fputs("could not make a scratch folder\n", stderr);
        return 2;
    }
    SetEnvironmentVariableW(L"LOCALAPPDATA", (scratch + L"\\LocalAppData").c_str());

    std::wstring vector = argv[1];
    std::replace(vector.begin(), vector.end(), L'/', L'\\');

    TestVersions();
    TestCrashOnAThread();
    TestAppIds();
    TestIconArtwork();
    TestSystemIcons(scratch);
    TestPointerMath();
    TestButtonMap();
    TestMouseFence();
    TestDibAsBmp();
    TestBase64();
    TestSignature(vector);
    TestVouch(vector);
    TestSums(vector);
    TestRelease();
    TestResolve();
    TestCommandLine(vector, scratch);
    TestEnvironment();
    TestInstallOptions();
    TestOwnedPrograms();
    TestHostLogSink();
    TestDriverDownloadFailure();
    TestSetUpFailureText();
    TestDisplayEnd();
    TestFittedDpi();
    TestMeasuredFurniture();
    TestRefusesHeldSize();
    TestFrameLostAgain();
    TestInsideWatch();
    TestPlaceFitted();
    TestSoundEnd();
    TestSendRefusalSaidOnce();
    TestLogonTask();
    TestLogonTaskAccounts();
    TestLogonTaskAccountOrder();
    TestFirewallRule();
    TestFirewallSweep();
    TestRegisterUnderAccounts();
    TestHostTaskStart();
    TestQualifyCommand();
    TestJsonEscape();
    TestJsonUnicode();
    TestWireStrings();
    TestWireNumbers();
    TestSmallFiles(scratch);
    TestNoDowngrade();
    TestDownload();
    TestInstallNote();
    TestJunction(scratch);
    TestDriverSettingsFolder(scratch);
    TestRemoveTree(scratch);
    TestDriverSettingsFile(scratch);
    TestDriverSettingsJunction(scratch);
    TestDriverSettingsRecords(scratch);
    TestOthersCanWrite();
    TestSharedSettingsFolder(scratch);
    TestRemovalClassification();
    TestRecordedDevice();
    TestDriverRecords(scratch);
    TestWaitsForRestart();
    TestAppOrder();
    TestFileOffers();
    TestPushFeatures();
    TestOwnSize();
    TestFollowDecision();
    TestUploadRefusal();
    TestTokenStore();
    TestAgentRules();
    TestWindowsToClose();
    TestForceQuitRefusal();
    TestForwardableLinks();
    TestSolStreamDisplays();
    TestSwitchedOff();
    TestTailscaleAdapter();
    TestPickTailscaleAddress();
    TestPickLanAddress();
    TestClipboardLineEndings();
    TestClipboardHtml();
    TestRichTextTravels();
    TestClipboardMarkers();
    TestSoundReadTrouble();
    TestSoundReopener();
    TestSoundDefaultDevice();
    TestSoundDeviceAbsence();
    TestSoundDeviceTaken();
    TestConversionFailures();
    TestHostStat();
    TestSilentClient();
    TestLostModifiers();
    TestHardwareReturn();
    TestPassPlan();
    TestEncoderOrder();
    TestMediaFoundationTrouble();
    TestFeedLedger();
    TestFeedLedgerAcrossPasses();
    TestOverflowGate();
    TestVideoPayload();
    TestResendRequest();
    TestResend();
    TestResendLimits();
    TestTakeoverProof();
    TestTakeoverSessionProof();
    TestClientId();
    TestDecideTakeover();
    TestSameConnection();
    TestPlaceWait();
    TestHolderHearing();
    TestScanKeys();
    TestCharKeys();
    TestShortcutLetters();
    TestTrayTip();
    TestStaysDownloaded();
    TestTrayMenu();
    TestPortTaken();
    TestAdvicePlace();
    TestWindowKeys();
    TestWindowAccess();
    TestAccessibleObject();
    TestTextInput();
    TestCapsLock();
    TestHoldOrder();
    TestInputWalk();
    TestInputVector(vector);
    TestResendVector(vector);
    TestStrandedWindows();
    TestForegroundBound();
    TestAudioSource();
    TestVideoCodecs();
    TestReceiveFailures();
    TestCaptureDisplayIsStale();
    TestHdrWatch();
    TestRestartArguments();
    TestLayoutWatch();
    TestRestorePlacement();
    TestWaitForRestore();
    TestRescaled();
    TestPlacementForRestore();
    TestOwedWindows(scratch);
    TestLeftBehind();
    TestAgentCrypto();
    TestTransferNames();
    TestTransferEncoding();
    TestWake();
    TestDisplayMode();
    TestFullScreen();
    TestOcclusion();
    TestKeyboardHolder();
    TestHeldPlace();
    TestLeftDown();
    TestClipboardLook();
    TestReleaseDoubts();
    TestReleaseDoubtsAtRandom();
    TestResampler();
    TestAudioTree();
    TestDownmix();
    TestContrastPalette();
    TestReplayWindow();

    RemoveTree(scratch);
    std::printf("%d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
