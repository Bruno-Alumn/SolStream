#include "driver_install.h"

#include <windows.h>
#include <setupapi.h>
#include <newdev.h>
#include <cfgmgr32.h>
// As vdd.cpp does, and for the same reason: mingw's import libraries do not
// carry the class GUIDs. Selectany, so the two definitions are one.
#define INITGUID
#include <initguid.h>
#include <devguid.h>
// The device property keys too, defined here for the same reason.
#include <devpkey.h>
// mingw's setupapi.h has the device property getter and not its setter,
// though its import library and every Windows since Vista have both. The
// SDK's header declares it already.
#if defined(__MINGW32__) && !defined(SetupDiSetDeviceProperty)
extern "C" WINSETUPAPI WINBOOL WINAPI SetupDiSetDevicePropertyW(
    HDEVINFO DeviceInfoSet, PSP_DEVINFO_DATA DeviceInfoData, const DEVPROPKEY* PropertyKey,
    DEVPROPTYPE PropertyType, const PBYTE PropertyBuffer, DWORD PropertyBufferSize,
    DWORD Flags);
#endif
#include <sddl.h>
#include <shlobj.h>

#include <vector>

#include "display_setup.h"
#include "installer.h"
#include "media/log.h"
#include "updater.h"
#include "util.h"
#include "vdd.h"

namespace solstream {
namespace {

/// What failed, in full, for whoever reads a log: the host's, and setup's,
/// which its Failed screen points to. The screen says what to do instead.
constexpr const char* kDeviceTrouble =
    "Windows couldn't add the virtual display. Restart this PC.";

void LogDetail(const std::string& line) {
    // Once, where the host's log is the install log (installer.h, HostLogSink).
    if (!HostLogGoesToInstallLog()) {
        media::Log("[driver] %s", line.c_str());
    }
    WriteInstallLog("display driver: " + line);
}

/// The driver-only zip of kDriverVersion, as GitHub serves it. The hash is the
/// one GitHub reports for the asset, checked against a download by hand when
/// it was pinned: four files, MttVDD.inf / .dll / .cat and vdd_settings.xml,
/// the catalog signed by SignPath Foundation. The "x86" in the name is the
/// project's, and it is the 64-bit (amd64) build. Built from kDriverVersion,
/// so the release fetched and the version the screens name cannot drift apart.
const std::string kPackageUrl =
    std::string("https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/download/")
    + kDriverVersion + "/VirtualDisplayDriver-x86.Driver.Only.zip";
constexpr char kPackageSha256[] =
    "e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a";
/// The zip is 132 KB. Anything near a megabyte is not it.
constexpr unsigned long long kPackageCap = 1024 * 1024;

/// What the INF declares, and so what the device has to be created as.
constexpr wchar_t kHardwareId[] = L"Root\\MttVDD";

/// Where SolStream remembers what it installed, so an uninstall takes back
/// that and no more.
constexpr wchar_t kStateKey[] = L"SOFTWARE\\SolStream";
/// Each recorded only when THIS install made it: the driver store package
/// (oemNN.inf), the device instance (ROOT\DISPLAY\000N), and the settings
/// folder. Something that was already there is somebody else's.
constexpr wchar_t kInfValue[] = L"DisplayDriverInf";
constexpr wchar_t kDeviceValue[] = L"DisplayDriverDevice";
/// The mark SolStream gave that device (kDeviceMarkKey). The instance ID alone
/// does not name one device for good: once it is gone, Windows hands the same
/// ID to the next device made -- often one of this same driver's, installed by
/// hand -- and uninstall took that one for SolStream's. A device record that
/// is there but empty says SolStream's device is gone and its ID let go.
constexpr wchar_t kDeviceMarkValue[] = L"DisplayDriverDeviceMark";
constexpr wchar_t kSettingsValue[] = L"DisplayDriverSettingsFolder";
/// When the settings folder was already there, it is somebody else's, but the
/// settings file this install wrote into it is not, nor the copy
/// display_setup.cpp keeps of that file if this install is what made it.
constexpr wchar_t kSettingsFileValue[] = L"DisplayDriverSettingsFile";
constexpr wchar_t kSettingsBackupValue[] = L"DisplayDriverSettingsBackup";

/// Where the driver project says to get it by hand, said whenever SolStream
/// cannot do it itself -- so a retry that can only fail the same way is never
/// the whole answer.
const std::string kManualInstall =
    " You can install the Virtual Display Driver yourself from "
    "github.com/VirtualDrivers/Virtual-Display-Driver, then open SolStream again.";

/// A record from kStateKey in HKLM. What the tests reach reads `root`\`key`
/// with ReadRegString instead, so theirs can be a key of their own.
std::wstring ReadState(const wchar_t* name) {
    return ReadRegString(HKEY_LOCAL_MACHINE, kStateKey, name);
}

/// Whether `root`\`key` has the record at all, empty or not.
bool HasStateIn(HKEY root, const wchar_t* key, const wchar_t* name) {
    return RegGetValueW(root, key, name, RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY, nullptr,
                        nullptr, nullptr)
        == ERROR_SUCCESS;
}

void WriteStateIn(HKEY root, const wchar_t* key, const wchar_t* name,
                  const std::wstring& value) {
    HKEY opened = nullptr;
    if (RegCreateKeyExW(root, key, 0, nullptr, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, nullptr,
                        &opened, nullptr)
        != ERROR_SUCCESS) {
        return;
    }
    RegSetValueExW(opened, name, 0, REG_SZ, (const BYTE*) value.c_str(),
                   (DWORD) ((value.size() + 1) * sizeof(wchar_t)));
    RegCloseKey(opened);
}

void WriteState(const wchar_t* name, const std::wstring& value) {
    WriteStateIn(HKEY_LOCAL_MACHINE, kStateKey, name, value);
}

void DeleteStateIn(HKEY root, const wchar_t* key, const wchar_t* name) {
    HKEY opened = nullptr;
    if (RegOpenKeyExW(root, key, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &opened)
        == ERROR_SUCCESS) {
        RegDeleteValueW(opened, name);
        RegCloseKey(opened);
    }
}

/// A directory only SYSTEM and administrators can write to, for the download
/// and what comes out of it.
///
/// Not %TEMP%: the elevated half runs as the person who approved the prompt,
/// whose own unelevated programs can write there -- and could swap a file in
/// between the hash being checked and pnputil reading it. A fresh, randomly
/// named folder with nobody else on its access list has no such gap.
std::wstring PrivateDirectory(std::string& error) {
    wchar_t program_data[MAX_PATH] = {0};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr, SHGFP_TYPE_CURRENT,
                                program_data))) {
        error = "could not find ProgramData";
        return {};
    }
    const std::wstring base = program_data;

    const std::string name = RandomHex(8);
    if (name.empty()) {
        error = "could not pick a private folder name";
        return {};
    }
    const std::wstring path = base + L"\\SolStream-display-driver-" + ToWide(name);

    SECURITY_ATTRIBUTES attributes{};
    attributes.nLength = sizeof(attributes);
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)", SDDL_REVISION_1, &descriptor,
            nullptr)) {
        error = "could not describe a private folder";
        return {};
    }
    attributes.lpSecurityDescriptor = descriptor;
    // Fails if the name is already taken, rather than using a folder somebody
    // else made with their own access list.
    const BOOL made = CreateDirectoryW(path.c_str(), &attributes);
    LocalFree(descriptor);
    if (!made) {
        error = "could not make a private folder (error "
              + std::to_string(GetLastError()) + ")";
        return {};
    }
    return path;
}

bool WriteBytes(const std::wstring& path, const std::vector<char>& bytes) {
    HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return false;
    }
    DWORD written = 0;
    const BOOL ok = WriteFile(file, bytes.data(), (DWORD) bytes.size(), &written, nullptr);
    CloseHandle(file);
    return ok && written == bytes.size();
}

bool Exists(const std::wstring& path) {
    return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
}

/// Does this device's hardware ID list name the driver's?
bool HasDriverHardwareId(HDEVINFO set, SP_DEVINFO_DATA& device) {
    wchar_t ids[1024] = {0};
    if (!SetupDiGetDeviceRegistryPropertyW(set, &device, SPDRP_HARDWAREID, nullptr,
                                           (PBYTE) ids, sizeof(ids) - 2 * sizeof(wchar_t),
                                           nullptr)) {
        return false;
    }
    const std::wstring wanted = FoldCase(kHardwareId);
    for (const wchar_t* id = ids; *id; id += wcslen(id) + 1) {
        if (FoldCase(id) == wanted) {
            return true;
        }
    }
    return false;
}

/// Every PRESENT display-class device with the driver's hardware ID: working,
/// disabled or failing. A non-present one is a leftover from a device that
/// was removed, which nothing can switch on again.
template <typename Visit>
void ForEachDriverDevice(Visit visit) {
    HDEVINFO set = SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr,
                                        DIGCF_PRESENT);
    if (set == INVALID_HANDLE_VALUE) {
        return;
    }
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    for (DWORD index = 0; SetupDiEnumDeviceInfo(set, index, &device); ++index) {
        if (HasDriverHardwareId(set, device)) {
            visit(set, device);
        }
    }
    SetupDiDestroyDeviceInfoList(set);
}

/// Create the root-enumerated device the driver binds to.
///
/// This is the step pnputil does not do. `pnputil /add-driver /install` puts
/// the package in the driver store and installs it on matching devices -- and
/// a software device has no bus to announce it, so there are none. The same
/// sequence devcon's `install` uses: make a device node with the hardware ID,
/// register it, and let UpdateDriverForPlugAndPlayDevices bind the driver.
bool CreateDevice(SP_DEVINFO_DATA& created, HDEVINFO& set, std::wstring& instance,
                  std::string& error) {
    set = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (set == INVALID_HANDLE_VALUE) {
        LogDetail("could not start a device list: error " + std::to_string(GetLastError()));
        error = kDeviceTrouble;
        return false;
    }
    created = SP_DEVINFO_DATA{};
    created.cbSize = sizeof(created);
    if (!SetupDiCreateDeviceInfoW(set, L"Display", &GUID_DEVCLASS_DISPLAY, nullptr, nullptr,
                                  DICD_GENERATE_ID, &created)) {
        LogDetail("could not create the display device: error "
                  + std::to_string(GetLastError()));
        error = kDeviceTrouble;
        SetupDiDestroyDeviceInfoList(set);
        set = INVALID_HANDLE_VALUE;
        return false;
    }
    // A REG_MULTI_SZ: the ID, its terminator, and the list's.
    std::wstring ids = kHardwareId;
    ids.push_back(L'\0');
    ids.push_back(L'\0');
    if (!SetupDiSetDeviceRegistryPropertyW(set, &created, SPDRP_HARDWAREID,
                                           (const BYTE*) ids.data(),
                                           (DWORD) (ids.size() * sizeof(wchar_t)))
        || !SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, &created)) {
        LogDetail("could not register the display device: error "
                  + std::to_string(GetLastError()));
        error = kDeviceTrouble;
        SetupDiDestroyDeviceInfoList(set);
        set = INVALID_HANDLE_VALUE;
        return false;
    }
    // Which device this is, so an uninstall removes it and only it.
    wchar_t id[MAX_DEVICE_ID_LEN] = {0};
    if (SetupDiGetDeviceInstanceIdW(set, &created, id, MAX_DEVICE_ID_LEN, nullptr)) {
        instance = id;
    }
    return true;
}

/// The property SolStream marks the device it creates with: a key of its own,
/// holding a random token that is also recorded (kDeviceMarkValue). It lives
/// and goes with the device; a device made later at the same instance ID does
/// not have it.
constexpr DEVPROPKEY kDeviceMarkKey = {
    {0x600109e1, 0xa35f, 0x4210, {0xbe, 0xa4, 0x29, 0x6a, 0x1b, 0x94, 0xf7, 0x38}}, 2};

/// A new mark, or empty when there is no randomness to make one from.
std::wstring NewDeviceMark() {
    return ToWide(RandomHex(16));
}

bool MarkDevice(HDEVINFO set, SP_DEVINFO_DATA& device, const std::wstring& mark) {
    return SetupDiSetDevicePropertyW(set, &device, &kDeviceMarkKey, DEVPROP_TYPE_STRING,
                                     (PBYTE) mark.c_str(),
                                     (DWORD) ((mark.size() + 1) * sizeof(wchar_t)), 0)
        != FALSE;
}

/// The device's mark in `mark`, empty when it has none. False when Windows
/// wouldn't say: only "not found" means no mark, and a failed read taken for
/// one would make SolStream's own device somebody else's, its records let go.
bool DeviceMark(HDEVINFO set, SP_DEVINFO_DATA& device, std::wstring& mark) {
    mark.clear();
    DEVPROPTYPE type = 0;
    wchar_t text[64] = {0};
    if (!SetupDiGetDevicePropertyW(set, &device, &kDeviceMarkKey, &type, (PBYTE) text,
                                   sizeof(text) - sizeof(wchar_t), nullptr, 0)) {
        return GetLastError() == ERROR_NOT_FOUND;
    }
    if (type != DEVPROP_TYPE_STRING) {
        return false;
    }
    mark = text;
    return true;
}

/// What Windows says of the device at a recorded instance ID before anything
/// is asked of it, with `device` opened in `set` when it is there.
RemovalAnswers AskAboutDevice(HDEVINFO set, SP_DEVINFO_DATA& device,
                              const std::wstring& instance, const std::wstring& mark) {
    RemovalAnswers answers;
    answers.recorded_mark = mark;
    answers.opened = SetupDiOpenDeviceInfoW(set, instance.c_str(), nullptr, 0, &device)
                     != FALSE;
    if (!answers.opened) {
        answers.open_error = GetLastError();
    } else {
        answers.drivers = HasDriverHardwareId(set, device);
        answers.device_mark_unknown = !DeviceMark(set, device, answers.device_mark);
    }
    return answers;
}

/// Whose the device at a recorded instance ID is now, asking nothing of it.
RecordedDevice FindRecordedDevice(const std::wstring& instance, const std::wstring& mark) {
    HDEVINFO set = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (set == INVALID_HANDLE_VALUE) {
        return RecordedDevice::Unknown;
    }
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    const RecordedDevice found = JudgeRecordedDevice(AskAboutDevice(set, device, instance, mark));
    SetupDiDestroyDeviceInfoList(set);
    return found;
}

/// Hand `visit` the device SolStream made, if it is on this PC and still that
/// one.
template <typename Visit>
void WithOwnDevice(Visit visit) {
    const std::wstring instance = ReadState(kDeviceValue);
    if (instance.empty()) {
        return;
    }
    HDEVINFO set = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (set == INVALID_HANDLE_VALUE) {
        return;
    }
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    if (JudgeRecordedDevice(AskAboutDevice(set, device, instance, ReadState(kDeviceMarkValue)))
        == RecordedDevice::Ours) {
        visit(set, device);
    }
    SetupDiDestroyDeviceInfoList(set);
}

/// Turn SolStream's own device on, or restart it, as Device Manager does. Not
/// through pnputil, which learned both only in Windows 10 2004.
void StartOwnDevice(DriverState state) {
    WithOwnDevice([state](HDEVINFO set, SP_DEVINFO_DATA& device) {
        const auto change = [&](DWORD what, DWORD scope) {
            SP_PROPCHANGE_PARAMS params{};
            params.ClassInstallHeader.cbSize = sizeof(params.ClassInstallHeader);
            params.ClassInstallHeader.InstallFunction = DIF_PROPERTYCHANGE;
            params.StateChange = what;
            params.Scope = scope;
            const bool changed =
                SetupDiSetClassInstallParamsW(set, &device, &params.ClassInstallHeader,
                                              sizeof(params))
                && SetupDiCallClassInstaller(DIF_PROPERTYCHANGE, set, &device);
            LogDetail(std::string("SolStream's virtual display ")
                      + (what == DICS_ENABLE ? "turned on" : "restarted") + ": "
                      + (changed ? "ok" : "error " + std::to_string(GetLastError())));
        };
        if (state == DriverState::Off) {
            // It can be off in either place, and is on only when in neither.
            change(DICS_ENABLE, DICS_FLAG_GLOBAL);
            change(DICS_ENABLE, DICS_FLAG_CONFIGSPECIFIC);
        } else {
            change(DICS_PROPCHANGE, DICS_FLAG_CONFIGSPECIFIC);
        }
    });
}

/// Remove one device by its instance ID, and only while it carries the mark
/// recorded beside it. Nothing else with the same hardware ID is touched.
/// `code` is Windows' reason when it fails.
DeviceRemoval RemoveDevice(const std::wstring& instance, const std::wstring& mark,
                           DWORD& code) {
    code = 0;
    HDEVINFO set = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (set == INVALID_HANDLE_VALUE) {
        code = GetLastError();
        return DeviceRemoval::Failed;
    }
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    RemovalAnswers answers = AskAboutDevice(set, device, instance, mark);
    if (!answers.opened) {
        code = answers.open_error;
    }
    if (JudgeRecordedDevice(answers) == RecordedDevice::Ours) {
        answers.removed = SetupDiCallClassInstaller(DIF_REMOVE, set, &device) != FALSE;
        if (!answers.removed) {
            code = GetLastError();
        } else {
            // Read as devcon reads them after the same call: the one place
            // Windows says it has put the removal off to the restart.
            SP_DEVINSTALL_PARAMS_W params{};
            params.cbSize = sizeof(params);
            if (SetupDiGetDeviceInstallParamsW(set, &device, &params)) {
                answers.install_flags = params.Flags;
            }
        }
    }
    SetupDiDestroyDeviceInfoList(set);
    return ClassifyRemoval(answers);
}

/// Only a name of the driver store's own form, oemNN.inf: what is passed here
/// came out of the registry, and must never name some other package's INF.
bool IsOemInfName(const std::wstring& name) {
    const std::wstring folded = FoldCase(name);
    return folded.rfind(L"oem", 0) == 0 && folded.size() > 7
        && folded.compare(folded.size() - 4, 4, L".inf") == 0
        && folded.find_first_of(L"\\/:") == std::wstring::npos;
}

/// The present devices of the driver's that Windows installed from this store
/// package, by instance ID.
std::vector<std::wstring> DevicesUsingPackage(const std::wstring& oem_name) {
    std::vector<std::wstring> found;
    const std::wstring wanted = FoldCase(oem_name);
    ForEachDriverDevice([&](HDEVINFO set, SP_DEVINFO_DATA& device) {
        DEVPROPTYPE type = 0;
        wchar_t inf[MAX_PATH] = {0};
        wchar_t id[MAX_DEVICE_ID_LEN] = {0};
        if (SetupDiGetDevicePropertyW(set, &device, &DEVPKEY_Device_DriverInfPath, &type,
                                      (PBYTE) inf, sizeof(inf) - sizeof(wchar_t), nullptr, 0)
            && type == DEVPROP_TYPE_STRING && FoldCase(inf) == wanted
            && SetupDiGetDeviceInstanceIdW(set, &device, id, MAX_DEVICE_ID_LEN, nullptr)) {
            found.push_back(id);
        }
    });
    return found;
}

/// Is a device of the driver's present other than `except` (any, when it is
/// empty)? One whose ID can't be read counts: it may read the settings too.
bool OtherDriverDevicePresent(const std::wstring& except) {
    bool found = false;
    const std::wstring skipped = FoldCase(except);
    ForEachDriverDevice([&](HDEVINFO set, SP_DEVINFO_DATA& device) {
        wchar_t id[MAX_DEVICE_ID_LEN] = {0};
        if (except.empty()
            || !SetupDiGetDeviceInstanceIdW(set, &device, id, MAX_DEVICE_ID_LEN, nullptr)
            || FoldCase(id) != skipped) {
            found = true;
        }
    });
    return found;
}

/// The recorded device, at setup: one that is gone, or whose instance ID
/// another device has now, is SolStream's no longer, and its ID is let go
/// before anything could take that other device for it. The emptied record
/// keeps saying there was one, so nothing goes looking for SolStream's device
/// by the package it used either.
void ForgetGoneDevice() {
    const std::wstring instance = ReadState(kDeviceValue);
    if (instance.empty()) {
        return;
    }
    const RecordedDevice found = FindRecordedDevice(instance, ReadState(kDeviceMarkValue));
    if (found == RecordedDevice::Gone || found == RecordedDevice::Somebodys) {
        WriteState(kDeviceValue, L"");
        DeleteStateIn(HKEY_LOCAL_MACHINE, kStateKey, kDeviceMarkValue);
    }
}

/// The settings folder, made the way an elevated writer's folder at the root of C:
/// has to be: administrators and SYSTEM write, everybody else reads --
/// including LOCAL SERVICE, which the driver's user-mode host runs as.
/// Inheriting C:\'s own access list instead gives every signed-in user
/// Modify, and these files are written and deleted with administrator rights.
bool MakeSettingsFolder(const std::wstring& path) {
    SECURITY_ATTRIBUTES attributes{};
    attributes.nLength = sizeof(attributes);
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FRFX;;;AU)(A;OICI;FRFX;;;LS)",
            SDDL_REVISION_1, &descriptor, nullptr)) {
        return false;
    }
    attributes.lpSecurityDescriptor = descriptor;
    const BOOL made = CreateDirectoryW(path.c_str(), &attributes);
    LocalFree(descriptor);
    return made != FALSE;
}

std::string InstallProblem(const char* what, DWORD code) {
    switch (code) {
        case ERROR_CANCELLED:
        case ERROR_AUTHENTICODE_TRUST_NOT_ESTABLISHED:
        case ERROR_AUTHENTICODE_PUBLISHER_NOT_TRUSTED:
            return "The driver wasn't installed, because Windows' driver prompt was "
                   "declined. Click Install when Windows asks.";
        case ERROR_INVALID_IMAGE_HASH:
        case (DWORD) TRUST_E_NOSIGNATURE:
            return "Windows would not accept the driver's signature, so nothing was "
                   "installed.";
        default:
            LogDetail(std::string("Windows could not ") + what + ": error "
                      + std::to_string(code));
            return std::string("Windows couldn't ") + what + ". Restart this PC.";
    }
}

}  // namespace

void RemoveTree(const std::wstring& path) {
    WIN32_FIND_DATAW found{};
    HANDLE search = FindFirstFileW((path + L"\\*").c_str(), &found);
    if (search != INVALID_HANDLE_VALUE) {
        do {
            const std::wstring name = found.cFileName;
            if (name == L"." || name == L"..") {
                continue;
            }
            const std::wstring child = path + L"\\" + name;
            const bool link = (found.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
            if ((found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                if (link) {
                    RemoveDirectoryW(child.c_str());
                } else {
                    RemoveTree(child);
                }
            } else {
                // A link's attributes would be its target's.
                if (!link) {
                    SetFileAttributesW(child.c_str(), FILE_ATTRIBUTE_NORMAL);
                }
                DeleteFileW(child.c_str());
            }
        } while (FindNextFileW(search, &found));
        FindClose(search);
    }
    RemoveDirectoryW(path.c_str());
}

DriverState CurrentDriverState() {
    bool found = false;
    // A device Windows starts at the next restart is not off: it is an install
    // that is not finished yet. Called off, it was sent to Device Manager for
    // an Enable that isn't there.
    bool restart = false;
    // Nor is one that is switched on and failed to start: told to turn it on,
    // somebody looked in Device Manager for an Enable that isn't there, when
    // what is there is why it didn't start. Off only when one is switched off
    // -- then turning it on is the one click that brings a display.
    bool off = false;
    for (const VirtualDisplay& display : FindVirtualDisplays()) {
        if (IsSolStreamDisplayDriver(display.friendly_name)) {
            if (display.running) {
                return DriverState::Ready;
            }
            found = true;
            restart = restart || display.restart_pending;
            off = off || display.switched_off;
        }
    }
    ForEachDriverDevice([&found, &restart, &off](HDEVINFO, SP_DEVINFO_DATA& device) {
        found = true;
        ULONG status = 0, problem = 0;
        if (CM_Get_DevNode_Status(&status, &problem, device.DevInst, 0) == CR_SUCCESS) {
            restart = restart || WaitsForRestart(status, problem);
            off = off || IsSwitchedOff(problem);
        }
    });
    if (!found) {
        return DriverState::Missing;
    }
    if (restart) {
        return DriverState::RestartPending;
    }
    return off ? DriverState::Off : DriverState::Failing;
}

DriverState OwnDriverState() {
    DriverState state = DriverState::Missing;
    WithOwnDevice([&state](HDEVINFO, SP_DEVINFO_DATA& device) {
        ULONG status = 0, problem = 0;
        if (CM_Get_DevNode_Status(&status, &problem, device.DevInst, 0) != CR_SUCCESS) {
            return;  // not present
        }
        state = WaitsForRestart(status, problem) ? DriverState::RestartPending
              : IsSwitchedOff(problem)           ? DriverState::Off
              : (status & DN_STARTED) != 0       ? DriverState::Ready
                                                 : DriverState::Failing;
    });
    return state;
}

bool CanInstallDisplayDriver() {
    // The package is the amd64 build. On an ARM PC SolStream itself runs
    // under emulation, but a driver cannot, and the project's ARM64 build
    // needs test signing on current Windows -- not something to switch on
    // behind somebody's back.
    USHORT process_machine = 0, native_machine = 0;
    return !(IsWow64Process2(GetCurrentProcess(), &process_machine, &native_machine)
             && native_machine == IMAGE_FILE_MACHINE_ARM64);
}

std::string ManualInstallAdvice() {
    return kManualInstall.substr(1);
}

std::string DriverDownloadFailure(update::PinnedFailure why) {
    switch (why) {
        case update::PinnedFailure::Refused:
            return "Couldn't download the virtual display driver: GitHub didn't have the "
                   "file SolStream asks for." + kManualInstall;
        case update::PinnedFailure::WrongBytes:
            // A network's sign-in page answers for GitHub like this too.
            return "Couldn't download the virtual display driver: what arrived isn't the "
                   "file SolStream expects. If this network has a sign-in page, sign in "
                   "first." + kManualInstall;
        case update::PinnedFailure::Unreachable:
            break;
    }
    return "Couldn't download the virtual display driver. Check that this PC is online.";
}

std::string DisplayDriverResult(bool ok, bool already, bool restart, const std::string& note,
                                const std::string& error) {
    if (!ok) {
        return "failed " + error;
    }
    return std::string(restart ? "ready-restart " : "ready ")
         + (already ? "This PC already had the Virtual Display Driver, so SolStream set "
                      "it up for streaming.\n"
                    : "")
         + note;
}

std::string InstallDisplayDriverResult(const std::function<void(DriverStep)>& progress,
                                       HWND owner) {
    bool already = false, restart = false;
    std::string note, error;
    const bool ok = InstallDisplayDriver(progress, owner, already, restart, note, error);
    return DisplayDriverResult(ok, already, restart, note, error);
}

bool InstalledDriverHere() {
    return !ReadState(kInfValue).empty() || !ReadState(kDeviceValue).empty();
}

bool InstallDisplayDriver(const std::function<void(DriverStep)>& progress, HWND owner,
                          bool& already, bool& restart, std::string& note,
                          std::string& error) {
    restart = false;
    // One install at a time, across this PC: setup's tick box and the host
    // window's Set up could both find no driver and both make a device, the
    // second record over the first -- two virtual displays, one of them
    // remembered by nothing.
    HANDLE one_at_a_time = CreateMutexW(nullptr, FALSE, L"Global\\SolStream.DisplayDriverInstall");
    if (!one_at_a_time) {
        one_at_a_time = CreateMutexW(nullptr, FALSE, L"Local\\SolStream.DisplayDriverInstall");
    }
    if (one_at_a_time) {
        const DWORD waited = WaitForSingleObject(one_at_a_time, 0);
        if (waited != WAIT_OBJECT_0 && waited != WAIT_ABANDONED) {
            CloseHandle(one_at_a_time);
            error = "The virtual display is already being set up. Wait for that to finish.";
            return false;
        }
    }
    struct Release {
        HANDLE handle;
        ~Release() {
            if (handle) {
                ReleaseMutex(handle);
                CloseHandle(handle);
            }
        }
    } release{one_at_a_time};
    ForgetGoneDevice();
    DriverState state = CurrentDriverState();
    const DriverState own = state == DriverState::Off || state == DriverState::Failing
                                ? OwnDriverState() : DriverState::Missing;
    if (own == DriverState::Off || own == DriverState::Failing) {
        // SolStream's own, so there is nobody else's choice to respect, and
        // whoever pressed Set up wants it running. This used to call it "this
        // PC's own" driver and leave it, with no way back but Device Manager.
        progress(DriverStep::Configuring);
        StartOwnDevice(own);
        for (int attempt = 0; attempt < 20 && !HasVirtualDisplay(); ++attempt) {
            Sleep(500);
        }
        state = CurrentDriverState();
        if (state == DriverState::Off || state == DriverState::Failing) {
            error = "SolStream's virtual display still doesn't start. Restart this PC, then "
                    "choose Set up again. If that doesn't help, uninstall SolStream and "
                    "install it again.";
            return false;
        }
        // Without it, what is below says what is wrong.
        WaitForVirtualDisplay(kDefaultCanvasWidth, kDefaultCanvasHeight, 15);
    }
    already = state == DriverState::Ready;
    // The settings file's backup, when this run wrote the file into a folder
    // that was already there and no backup of it was there yet.
    std::wstring new_backup;
    if (state == DriverState::Off) {
        // Somebody's own driver, switched off. Theirs: installing over it
        // would bind a different version to their device, and an uninstall
        // would later take it. Saying where the switch is costs them one
        // click and takes nothing. Not "then choose Set up again": once it is
        // on there is a virtual display, and no Set up is offered.
        error = "This PC already has the Virtual Display Driver, but it's turned off, so "
                "SolStream left it alone. Turn it on in Device Manager (Display adapters, "
                "Virtual Display Driver, Enable device) to stream to it.";
        return false;
    }
    if (state == DriverState::Failing) {
        // Switched on, and it didn't start: not installed over either, and
        // with no switch to point at. Device Manager says why it didn't
        // start, and a restart is often what it needs.
        error = "This PC already has the Virtual Display Driver, but it isn't running, so "
                "SolStream left it alone. Restarting this PC may start it; if not, Device "
                "Manager (Display adapters) says why.";
        return false;
    }
    if (state == DriverState::RestartPending) {
        // Installed already, by an earlier Set up or by hand, and Windows
        // starts it at the restart. Nothing here can hurry that. Windows
        // attaches a new display when it starts it; if it does not, the window
        // offers Set up again after the restart.
        restart = true;
        note += "Windows hasn't finished installing the Virtual Display Driver yet. Restart "
                "this PC to finish setting up the virtual display.";
        return true;
    }
    if (state == DriverState::Missing) {
        if (!CanInstallDisplayDriver()) {
            error = "SolStream can't install the virtual display on an ARM PC." + kManualInstall;
            return false;
        }

        progress(DriverStep::Downloading);
        std::vector<char> package;
        std::string fetch_error;
        update::PinnedFailure why = update::PinnedFailure::Unreachable;
        if (!update::FetchPinned(kPackageUrl, kPackageSha256, kPackageCap, package,
                                 fetch_error, &why)) {
            // Its own words go to the logs. What to do next is said by
            // whoever shows this: setup and the window add where to set it
            // up again.
            LogDetail("download failed: " + fetch_error);
            error = DriverDownloadFailure(why);
            return false;
        }

        std::string folder_error;
        const std::wstring work = PrivateDirectory(folder_error);
        if (work.empty()) {
            LogDetail("no folder to unpack into: " + folder_error);
            error = "Couldn't unpack the virtual display driver. Restart this PC.";
            return false;
        }
        struct Cleanup {
            std::wstring path;
            ~Cleanup() { RemoveTree(path); }
        } cleanup{work};

        const std::wstring zip = work + L"\\driver.zip";
        if (!WriteBytes(zip, package)) {
            LogDetail("could not save the download");
            error = "Couldn't save the virtual display driver it downloaded. Check that this "
                    "PC's drive has free space.";
            return false;
        }
        // tar has been in System32 since Windows 10 1803 and reads zip. The
        // archive's hash was checked above, so what it unpacks is what was
        // reviewed; RunHidden runs System32's tar by full path.
        const DWORD unpacked =
            RunHidden(L"tar.exe -xf \"" + zip + L"\" -C \"" + work + L"\"", 60000);
        const std::wstring package_dir = work + L"\\VirtualDisplayDriver";
        const std::wstring inf = package_dir + L"\\MttVDD.inf";
        if (unpacked != 0 || !Exists(inf) || !Exists(package_dir + L"\\MttVDD.dll")
            || !Exists(package_dir + L"\\mttvdd.cat")) {
            LogDetail("unpacking failed: tar " + RunOutcome(unpacked));
            error = "Couldn't unpack the virtual display driver. Restart this PC.";
            return false;
        }

        // Everything this run makes, so a failure further down takes it back.
        // The settings file on its own as well as the folder: a folder that
        // was already there is somebody else's, but a file this run wrote into
        // it is not, and left behind it would be nobody's.
        bool made_folder = false;
        bool wrote_settings = false;
        std::wstring staged;
        bool staged_here = false;
        const std::wstring settings_folder = VddSettingsFolder();
        const std::wstring settings = settings_folder + L"\\vdd_settings.xml";
        // What was recorded before this run, put back if it is undone: each
        // record is written the moment its step succeeds, so a process killed
        // part way -- by a restart, a sign-out, a crash -- leaves behind only
        // what it recorded, and an uninstall finds it. Written at the end, a
        // package and a device added before the kill were remembered by
        // nothing, and never removed.
        // Whether each was there, as well as what it said: an empty device
        // record is one ForgetGoneDevice left on purpose, and means "ours
        // has gone, do not go looking by package". Deleted by an undo, the
        // package's other devices would be taken for ours.
        struct Earlier {
            const wchar_t* name;
            bool present;
            std::wstring value;
        };
        Earlier earlier[] = {
            {kInfValue, HasStateIn(HKEY_LOCAL_MACHINE, kStateKey, kInfValue), ReadState(kInfValue)},
            {kDeviceValue, HasStateIn(HKEY_LOCAL_MACHINE, kStateKey, kDeviceValue),
             ReadState(kDeviceValue)},
            {kDeviceMarkValue, HasStateIn(HKEY_LOCAL_MACHINE, kStateKey, kDeviceMarkValue),
             ReadState(kDeviceMarkValue)},
            {kSettingsValue, HasStateIn(HKEY_LOCAL_MACHINE, kStateKey, kSettingsValue),
             ReadState(kSettingsValue)},
            {kSettingsFileValue, HasStateIn(HKEY_LOCAL_MACHINE, kStateKey, kSettingsFileValue),
             ReadState(kSettingsFileValue)},
        };
        // `keep_device`: the device this run made could not be removed, and
        // stays recorded so an uninstall finds it.
        auto undo = [&](bool keep_device = false) {
            // Cleaned up first, the records put back after: killed in between,
            // what is left is still what the records say.
            if (staged_here && IsOemInfName(staged)) {
                SetupUninstallOEMInfW(staged.c_str(), 0, nullptr);
            }
            if (made_folder) {
                RemoveDriverSettingsFolder(settings_folder);
            } else if (wrote_settings) {
                RemoveDriverSettingsFile(settings);
            }
            for (const Earlier& was : earlier) {
                if (keep_device && (was.name == kDeviceValue || was.name == kDeviceMarkValue)) {
                    continue;
                }
                if (was.present) {
                    WriteState(was.name, was.value);
                } else {
                    DeleteStateIn(HKEY_LOCAL_MACHINE, kStateKey, was.name);
                }
            }
        };

        // The driver reads its mode list from its settings folder when the
        // device starts, so the file is put there first. Somebody else's file
        // is kept: ConfigureVirtualDisplay below only adds to it. Never through
        // a junction or link: this runs elevated, and C:\ lets anybody make a
        // folder of that name first.
        const ElevatedWrite how = CheckElevatedWriteInFolder(settings);
        if (how == ElevatedWrite::Never) {
            note += "The display driver's settings folder is a link, or was made by "
                    "another account, so SolStream did not write to it.\n";
        } else if (how == ElevatedWrite::AsAccount && !Exists(settings)) {
            // Somebody's folder that others can change too, which one made by
            // hand at the top of C: is: written as the account would, from
            // what the account can't read where it was unpacked.
            std::string text;
            if (ReadFileText(package_dir + L"\\vdd_settings.xml", text)) {
                const std::vector<char> bytes(text.begin(), text.end());
                WithoutAdministratorRights([&] { wrote_settings = WriteBytes(settings, bytes); });
            }
            if (!wrote_settings) {
                // Nothing has been installed yet, and without that folder
                // SolStream makes its own.
                error = "Other accounts on this PC can change " + ToUtf8(settings_folder)
                      + ", so SolStream puts the display driver's settings there without "
                        "administrator rights, and Windows didn't allow it. Rename or delete "
                        "that folder.";
                return false;
            }
            WriteState(kSettingsFileValue, settings);
        } else if (!Exists(settings)) {
            made_folder = !Exists(settings_folder) && MakeSettingsFolder(settings_folder);
            if (made_folder) {
                WriteState(kSettingsValue, settings_folder);
            }
            // Looked at again unless it was just made: one that wasn't there
            // a moment ago can be somebody else's by now.
            wrote_settings =
                (made_folder || CheckElevatedWriteInFolder(settings) == ElevatedWrite::Safe)
                && CopyFileW((package_dir + L"\\vdd_settings.xml").c_str(), settings.c_str(),
                             TRUE) != FALSE;
            if (wrote_settings && !made_folder) {
                WriteState(kSettingsFileValue, settings);
            }
            if (!wrote_settings) {
                note += "Couldn't write the display driver's settings to "
                      + ToUtf8(settings_folder) + ", so it starts with its own sizes.\n";
            }
        }

        progress(DriverStep::Installing);
        // Into the driver store first, which is where Windows checks the
        // signature and -- for a publisher this PC has not trusted before --
        // asks the person whether to. NOOVERWRITE, so a package that is
        // already in the store answers ERROR_FILE_EXISTS rather than quietly
        // handing back its name: that one is somebody else's, and an uninstall
        // must never delete it.
        wchar_t oem_path[MAX_PATH] = {0};
        PWSTR oem_name = nullptr;
        if (SetupCopyOEMInfW(inf.c_str(), nullptr, SPOST_PATH, SP_COPY_NOOVERWRITE, oem_path,
                             MAX_PATH, nullptr, &oem_name)) {
            staged_here = true;
        } else if (GetLastError() != ERROR_FILE_EXISTS) {
            const DWORD code = GetLastError();
            undo();
            error = InstallProblem("add the driver", code);
            return false;
        }
        staged = oem_name ? oem_name : L"";
        if (staged_here && !staged.empty()) {
            WriteState(kInfValue, staged);
        }
        // Past the one call that can ask. What follows -- making the device,
        // binding the driver, waiting for the display -- never does, and a
        // slow one must not send somebody looking for a prompt that isn't there.
        progress(DriverStep::Starting);

        // No device of the driver's is present (CurrentDriverState said so),
        // so this one is new and SolStream's.
        HDEVINFO created_set = INVALID_HANDLE_VALUE;
        SP_DEVINFO_DATA created{};
        std::wstring instance;
        if (!CreateDevice(created, created_set, instance, error)) {
            undo();
            return false;
        }
        if (!instance.empty()) {
            // Without its mark yet, so it is taken at its word if this run
            // ends before the mark is set.
            DeleteStateIn(HKEY_LOCAL_MACHINE, kStateKey, kDeviceMarkValue);
            WriteState(kDeviceValue, instance);
        }
        // The owner is the window waiting on this, so whatever Windows asks
        // about the driver comes up over it rather than behind it.
        BOOL reboot = FALSE;
        if (!UpdateDriverForPlugAndPlayDevicesW(owner, kHardwareId, inf.c_str(), 0, &reboot)) {
            const DWORD code = GetLastError();
            // A device with no driver is a yellow triangle in Device Manager
            // and nothing else; take back the one this just made.
            const bool removed = SetupDiCallClassInstaller(DIF_REMOVE, created_set, &created) != FALSE;
            SetupDiDestroyDeviceInfoList(created_set);
            undo(!removed);
            error = InstallProblem("install the driver", code);
            return false;
        }
        // Marked as well as recorded: see kDeviceMarkValue. Without a mark
        // the record is taken at its word, as one from before marks is.
        const std::wstring mark = NewDeviceMark();
        const bool marked = !mark.empty() && MarkDevice(created_set, created, mark);
        SetupDiDestroyDeviceInfoList(created_set);
        if (!instance.empty()) {
            WriteState(kDeviceValue, instance);
            if (marked) {
                WriteState(kDeviceMarkValue, mark);
            } else {
                DeleteStateIn(HKEY_LOCAL_MACHINE, kStateKey, kDeviceMarkValue);
            }
        }
        if (staged_here && !staged.empty()) {
            WriteState(kInfValue, staged);
        }
        if (made_folder) {
            WriteState(kSettingsValue, settings_folder);
        } else if (wrote_settings) {
            WriteState(kSettingsFileValue, settings);
            // ConfigureVirtualDisplay keeps a copy of the file before it first
            // changes it. One made below is a copy of this run's file; one that
            // is already there came from something earlier, and stays.
            const std::wstring backup = settings + kVddSettingsBackupSuffix;
            if (!Exists(backup)) {
                new_backup = backup;
            }
        }
        note += "Installed the Virtual Display Driver " + std::string(kDriverVersion) + ".\n";
        if (reboot) {
            restart = true;
            note += "Windows wants a restart to finish installing it.\n";
        }

        // The device comes up a moment after the driver is bound.
        for (int attempt = 0; attempt < 20 && !HasVirtualDisplay(); ++attempt) {
            Sleep(500);
        }
    }

    progress(DriverStep::Configuring);
    std::string configured;
    std::string configure_error;
    const bool configured_ok = ConfigureVirtualDisplay(
        kDefaultCanvasWidth, kDefaultCanvasHeight, kDefaultScalePercent, configured,
        configure_error);
    if (!new_backup.empty() && Exists(new_backup)) {
        WriteState(kSettingsBackupValue, new_backup);
    }
    if (!configured_ok) {
        if (restart) {
            // Windows finishes the install at the restart, and until then the
            // device may not start at all, so there is no display yet to set
            // up. That is not a failure: the modes went into the settings file
            // just now, which needs no display, and Windows attaches the display
            // when it starts it after the restart -- or, if not, the window
            // offers Set up again, which finishes. Reported as one, the install was
            // called failed, and a Set up offered that would only find the
            // device not started and call it somebody's switched-off driver.
            note += configured;
            if (!configured.empty()) {
                note += "\n";
            }
            note += "After the restart, choose Set up in SolStream if it still streams your "
                    "main display.";
            return true;
        }
        error = configure_error;
        return false;
    }
    note += configured;
    return true;
}

bool RemoveInstalledDriver(std::string& note) {
    DriverRemovalSteps steps;
    steps.remove = RemoveDevice;
    // No force: if some other device is using the package, it stays.
    steps.uninstall = [](const std::wstring& package) {
        return SetupUninstallOEMInfW(package.c_str(), 0, nullptr) != FALSE;
    };
    steps.devices_using = DevicesUsingPackage;
    steps.other_device_present = OtherDriverDevicePresent;
    return RemoveRecordedDriver(HKEY_LOCAL_MACHINE, kStateKey, steps, note);
}

RecordedDevice JudgeRecordedDevice(const RemovalAnswers& answers) {
    if (!answers.opened) {
        // Only a definite "no such device" is gone. Anything else -- access
        // denied, say -- leaves the device's fate unknown.
        if (answers.open_error == ERROR_NO_SUCH_DEVINST
            || answers.open_error == ERROR_INVALID_DEVINST_NAME) {
            return RecordedDevice::Gone;
        }
        return answers.open_error == ERROR_CLASS_MISMATCH ? RecordedDevice::Somebodys
                                                          : RecordedDevice::Unknown;
    }
    if (!answers.drivers) {
        return RecordedDevice::Somebodys;
    }
    // The same driver at the same ID is not yet the same device: the mark
    // says so. A record from before marks has none and is taken at its word,
    // as it always was -- uninstall let such a record go with its device, and
    // the one case that now keeps one past it, a removal at the restart,
    // keeps no unmarked ID.
    if (answers.recorded_mark.empty()) {
        return RecordedDevice::Ours;
    }
    if (answers.device_mark_unknown) {
        return RecordedDevice::Unknown;
    }
    return answers.device_mark == answers.recorded_mark ? RecordedDevice::Ours
                                                        : RecordedDevice::Somebodys;
}

DeviceRemoval ClassifyRemoval(const RemovalAnswers& answers) {
    switch (JudgeRecordedDevice(answers)) {
        case RecordedDevice::Gone:
            return DeviceRemoval::Gone;
        case RecordedDevice::Somebodys:
            return DeviceRemoval::NotDrivers;
        case RecordedDevice::Unknown:
            // Its fate unknown, and so a failure.
            return DeviceRemoval::Failed;
        case RecordedDevice::Ours:
            break;
    }
    if (!answers.removed) {
        return DeviceRemoval::Failed;
    }
    // A device Windows can't stop now -- something is holding it -- is not
    // refused: DIF_REMOVE says yes, and these flags say it goes at the
    // restart. Taken for removed, its package and settings were let go from
    // under it while it was still there.
    if ((answers.install_flags & (DI_NEEDREBOOT | DI_NEEDRESTART)) != 0) {
        return DeviceRemoval::RemovedAtRestart;
    }
    return DeviceRemoval::Removed;
}

bool RemoveRecordedDriver(HKEY root, const wchar_t* key, const DriverRemovalSteps& steps,
                          std::string& note) {
    std::wstring instance = ReadRegString(root, key, kDeviceValue);
    const std::wstring mark = ReadRegString(root, key, kDeviceMarkValue);
    const std::wstring staged = ReadRegString(root, key, kInfValue);

    // A PC set up by an earlier build has the package recorded and no device
    // record at all: that build took every device of the driver's away
    // instead. Its device is the one Windows installed from that package --
    // when exactly one is. With two or more, which is SolStream's would be a
    // guess, so the devices, the package they use, their settings and the
    // record all stay. An emptied device record is not that: SolStream's
    // device is gone, and one using the package now is somebody's own, made
    // from the same driver.
    if (!HasStateIn(root, key, kDeviceValue) && IsOemInfName(staged)) {
        const std::vector<std::wstring> using_package = steps.devices_using(staged);
        if (using_package.size() > 1) {
            note += std::to_string(using_package.size())
                  + " virtual displays use the driver package an earlier SolStream "
                    "installed (" + ToUtf8(staged) + "), and it didn't record which one "
                    "it added, so SolStream left them, the package and their settings as "
                    "they are.\n";
            return false;
        }
        if (using_package.size() == 1) {
            instance = using_package.front();
        }
    }

    // The device first, and only the one SolStream created: a device of the
    // same driver somebody added themselves stays, even at the same ID.
    DeviceRemoval outcome = DeviceRemoval::Gone;
    if (!instance.empty()) {
        DWORD code = 0;
        outcome = steps.remove(instance, mark, code);
        switch (outcome) {
            case DeviceRemoval::Removed:
                note += "Removed the virtual display SolStream added.\n";
                break;
            case DeviceRemoval::Gone:
            case DeviceRemoval::NotDrivers:
                note += "The virtual display SolStream added was already gone.\n";
                break;
            case DeviceRemoval::RemovedAtRestart:
                // Still here until the restart, so its package and settings
                // are kept as a refusal keeps them, below. The package would
                // not have gone anyway while the device uses it, and with its
                // record let go nothing would say again that it was
                // SolStream's: a later install finds it in the store, takes it
                // for somebody else's, and no uninstall ever takes it. Its
                // own record stays too, with its mark: removed again before
                // the restart, it is still SolStream's, and the next device
                // at its ID has no mark. An unmarked record's ID is let go,
                // though, as nothing could tell that next device from it.
                if (mark.empty()) {
                    WriteStateIn(root, key, kDeviceValue, L"");
                }
                note += "Windows finishes removing the virtual display SolStream added when "
                        "this PC restarts. Until then the display still uses its driver and "
                        "its settings, so SolStream left them in place, still recorded as "
                        "SolStream's.";
                if (IsOemInfName(staged)) {
                    note += " After the restart, \"pnputil /delete-driver " + ToUtf8(staged)
                          + "\" in an administrator prompt removes the driver too.";
                }
                note += "\n";
                return false;
            case DeviceRemoval::Failed:
                // Still here, and still SolStream's. Its records stay, so a
                // later uninstall knows it; so do the package it runs on and
                // the settings it reads, which deleted from under it would
                // leave a device nothing claims, with its driver half gone.
                note += "Windows wouldn't remove the virtual display SolStream added (error "
                      + std::to_string(code) + "), so SolStream left it, its driver and its "
                        "settings in place, still recorded as SolStream's.\n";
                return false;
        }
    }
    DeleteStateIn(root, key, kDeviceValue);
    DeleteStateIn(root, key, kDeviceMarkValue);

    // Then the package, and only one this install put in the store.
    bool all_gone = true;
    if (!staged.empty()) {
        if (IsOemInfName(staged) && steps.uninstall(staged)) {
            note += "Removed the virtual display driver SolStream installed.\n";
        } else {
            note += "Windows kept the virtual display driver package (" + ToUtf8(staged)
                  + "), which something else may be using.\n";
            all_gone = false;
        }
        DeleteStateIn(root, key, kInfValue);
    }

    // The settings last, and only when no other device of the driver's is
    // here: every one of them reads the same folder, so deleting it took
    // somebody's own display's settings from under it. Theirs now, so the
    // records go and the files stay.
    if (steps.other_device_present(outcome == DeviceRemoval::Removed ? instance
                                                                     : std::wstring())) {
        for (const wchar_t* value : {kSettingsValue, kSettingsFileValue, kSettingsBackupValue}) {
            const std::wstring path = ReadRegString(root, key, value);
            if (!path.empty()) {
                note += "Left the display driver's settings, " + ToUtf8(path)
                      + ", because another virtual display on this PC uses them.\n";
                all_gone = false;
            }
            DeleteStateIn(root, key, value);
        }
        return all_gone;
    }
    return RemoveRecordedDriverSettings(root, key, note) && all_gone;
}

bool RemoveRecordedDriverSettings(HKEY root, const wchar_t* key, std::string& note) {
    bool all_gone = true;
    // The settings folder only when SolStream made it, only what it holds of
    // the driver's and SolStream's, and never through a link. Its record goes
    // only with the folder: let go while the folder stays, nothing would say
    // again that the folder was SolStream's.
    const std::wstring folder = ReadRegString(root, key, kSettingsValue);
    if (!folder.empty()) {
        if (RemoveDriverSettingsFolder(folder)) {
            DeleteStateIn(root, key, kSettingsValue);
        } else {
            note += "Left the display driver's settings folder, " + ToUtf8(folder)
                  + ", because it is a link or holds files SolStream didn't put there.\n";
            all_gone = false;
        }
    }
    // The settings file written into somebody else's folder, and the copy of
    // it, on the same terms.
    for (const wchar_t* value : {kSettingsFileValue, kSettingsBackupValue}) {
        const std::wstring path = ReadRegString(root, key, value);
        if (path.empty()) {
            continue;
        }
        if (RemoveDriverSettingsFile(path)) {
            DeleteStateIn(root, key, value);
        } else {
            note += "Left " + ToUtf8(path) + ": it is a link, isn't the display driver's "
                    "settings, or couldn't be deleted.\n";
            all_gone = false;
        }
    }
    return all_gone;
}

bool RemoveDriverSettingsFolder(const std::wstring& folder) {
    if (!Exists(folder)) {
        return true;
    }
    if (IsReparsePoint(folder)) {
        return false;
    }
    // The backup is display_setup.cpp's copy of the file from before it first
    // changed it. In a folder SolStream made, that file was SolStream's too.
    const std::wstring settings = L"vdd_settings.xml";
    for (const std::wstring& file : {settings, settings + kVddSettingsBackupSuffix,
                                     settings + kVddSettingsWriteSuffix,
                                     std::wstring(L"option.txt"), std::wstring(L"adapter.txt")}) {
        const std::wstring path = folder + L"\\" + file;
        if (!IsReparsePoint(path)) {
            DeleteFileW(path.c_str());
        }
    }
    RemoveDirectoryW(folder.c_str());
    return !Exists(folder);
}

bool RemoveDriverSettingsFile(const std::wstring& path) {
    // Only the settings file or its backup, by name: the path came out of the
    // registry, as IsOemInfName's does, and must never name anything else.
    const size_t slash = path.find_last_of(L'\\');
    const std::wstring name = FoldCase(slash == std::wstring::npos ? path
                                                                    : path.substr(slash + 1));
    if (name != L"vdd_settings.xml"
        && name != L"vdd_settings.xml" + FoldCase(kVddSettingsBackupSuffix)) {
        return false;
    }
    if (slash == std::wstring::npos) {
        return false;
    }
    switch (CheckElevatedWriteInFolder(path)) {
        case ElevatedWrite::Never:
            return false;
        case ElevatedWrite::AsAccount:
            WithoutAdministratorRights([&path] { DeleteFileW(path.c_str()); });
            break;
        case ElevatedWrite::Safe:
            DeleteFileW(path.c_str());
            break;
    }
    return !Exists(path);
}

}  // namespace solstream
