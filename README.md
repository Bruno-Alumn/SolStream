<div align="center">

<img src="docs/media/logo.png" width="128" height="128" alt="SolStream app icon">

# SolStream

**Windows apps, at home on your Mac.**

Each app from your PC opens in its own native Mac window.

<a href="https://github.com/Bruno-Alumn/SolStream/releases/latest"><img src="https://img.shields.io/badge/Download_for_Mac_%26_PC-2A64F5?style=for-the-badge&logo=apple&logoColor=white" alt="Download SolStream for Mac and PC" height="36"></a>

<a href="https://github.com/Bruno-Alumn/SolStream/releases/latest"><img src="https://img.shields.io/github/v/release/Bruno-Alumn/SolStream?style=flat-square&color=2A64F5&label=release" alt="Latest release"></a>
<img src="https://img.shields.io/badge/macOS-14%2B-1f2937?style=flat-square&logo=apple&logoColor=white" alt="macOS 14 or later">
<img src="https://img.shields.io/badge/Windows-10_%7C_11-1f2937?style=flat-square&logo=windows&logoColor=white" alt="Windows 10 or 11">
<img src="https://img.shields.io/badge/license-All_rights_reserved-6b7280?style=flat-square" alt="All rights reserved">

[Features](#features) · [Install](#install) · [Using SolStream](#using-solstream) · [Troubleshooting](#troubleshooting) · [Privacy](#privacy) · [Contribute](#contribute)

</div>

---

SolStream brings individual apps from your Windows PC to your Mac. Each one
appears as a regular Mac window you can move, resize, put in full screen and
switch to with <kbd>⌘</kbd><kbd>Tab</kbd>, while the app keeps running on the
PC. Not a remote desktop or a second screen to squint at: only the app, right
where you’re working.

<p align="center">
  <img src="docs/media/open-app.gif" width="520" alt="SolStream's app picker on a Mac: typing “fire” finds Firefox on the PC, Launch starts it there, and a few seconds later Firefox opens in its own Mac window.">
</p>

## Features

<table>
  <tr>
    <td width="55%"><img src="docs/media/resize.gif" width="100%" alt="Firefox from the PC in a Mac window. Dragging the window's corner makes it larger, and the page re-lays itself out to fill it."></td>
    <td>
      <h3>Feels like a Mac app</h3>
      <ul>
        <li>Stream any Windows app in its own window; switch to another with <b>PC › Switch App…</b> (<kbd>⌃</kbd><kbd>⌘</kbd><kbd>O</kbd>).</li>
        <li>Resize a window and the app re-lays itself out on the PC instead of being scaled.</li>
        <li>Add a Windows app to the Dock and Spotlight.</li>
        <li>Apps run on a virtual display, leaving the PC’s own monitor untouched.</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td>
      <h3>Works with your Mac</h3>
      <ul>
        <li>Copy and paste text and pictures both ways.</li>
        <li>Drop files on a window to save them on the PC and paste them there.</li>
        <li>Your keyboard layout, Caps Lock and input methods work as usual.</li>
      </ul>
    </td>
    <td width="55%"><img src="docs/media/clipboard.gif" width="100%" alt="A heading is selected and copied in Firefox on the PC, then pasted into TextEdit on the Mac."></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/media/controls.gif" width="300" alt="The stream's controls: frame rate, latency and bandwidth, the host display, volume, sound quality, Desktop or Gaming mouse, the title bar, and video quality. Title bar is switched to Hide and back to Show."></td>
    <td>
      <h3>Fast and dependable</h3>
      <ul>
        <li>Hardware H.264 or HEVC encoding; 49 fps at 3600×2338 in testing.</li>
        <li>Sound from only the streamed apps on Windows 11, in Opus or lossless.</li>
        <li>A gaming mode with raw mouse input.</li>
        <li>Reconnects by itself after Wi-Fi drops, network changes and restarts, also when the PC comes back at another address.</li>
      </ul>
      <h3>Private by design</h3>
      <ul>
        <li>Pairing-token authentication and AES-256-GCM on every packet.</li>
        <li>Signed updates that ask before installing.</li>
      </ul>
    </td>
  </tr>
</table>

## Install

You need a Mac with macOS 14 or later and a PC with Windows 10 (version 1903 or
later) or 11 (ideally
with a GPU video encoder; the N and KN editions also need Windows’ Media
Feature Pack), on the same network or both on
[Tailscale](https://tailscale.com/download).

1. Download both installers from the
   [latest release](https://github.com/Bruno-Alumn/SolStream/releases/latest).
2. **On the Mac,** open `SolStream-X.Y.Z-macOS.dmg` and drag **SolStream** into
   **Applications**.
3. **On the PC,** run `SolStreamSetup-X.Y.Z.exe` and keep **Set up a virtual
   display** selected. Setup adds its firewall rules and starts the host in
   the system tray at sign-in.

With [Homebrew](https://brew.sh), step 2 is one command instead:

```bash
brew install --cask bruno-alumn/solstream/solstream
```

On the PC, with [Chocolatey](https://chocolatey.org), step 3 is one command
instead:

```powershell
choco install solstream
```

Chocolatey reviews each version before offering it, so its copy can be a few
behind. SolStream then offers the newest itself, soon after it starts.

That leaves out the virtual display, and SolStream streams the PC’s main
display until you choose **Set up** in its window. To set it up during the
install, with somebody at the PC to answer when Windows asks once whether to
trust the driver’s publisher:

```powershell
choco install solstream --params "'/DisplayDriver'"
```

> **A note about signing:** the Mac app is signed with a Developer ID and
> notarized by Apple, so it opens like any other app. The Windows setup isn’t
> signed with a paid certificate yet, so Windows warns the first time: choose
> **More info** › **Run anyway** on the “Windows protected your PC” screen. If
> it’s **Smart App Control** that blocks it, there is no *Run anyway*: Windows
> allows no exception for a single app, so SolStream can’t be installed while
> Smart App Control is on.

## Using SolStream

1. **Open SolStream on the Mac.** It finds the PC on your network. If it
   doesn’t, enter the PC’s name or IP address in the host list.
2. **Pair, once per PC.** Click SolStream in the PC’s system tray and enter
   the pairing token it shows.
3. **Choose an app.** Pick an open window or anything from the Start menu,
   Store apps and Steam and Epic games included.

| Action | What it does |
|:--|:--|
| Click the frame rate in the title bar | Open the stream controls: volume, quality, mouse mode |
| Set **Mouse** to **Gaming** | Give a game raw mouse input |
| <kbd>⌃</kbd><kbd>⌥</kbd> | Release the mouse from a game |
| Pinch on the trackpad | Zoom in the app |
| Drop files on a window | Save them in `Downloads\SolStream` on the PC and put them on its clipboard; paste with <kbd>⌘</kbd><kbd>V</kbd> |
| Right-click an app › **Add to Dock** | Open it from the Dock or Spotlight |
| **Title bar › Hide** | Remove the title bar an app draws itself |
| **PC › Switch App…** (<kbd>⌃</kbd><kbd>⌘</kbd><kbd>O</kbd>) | Stream a different app; **PC › Disconnect** (<kbd>⌃</kbd><kbd>⌘</kbd><kbd>D</kbd>) leaves the PC |
| **PC › Add App…** (<kbd>⌃</kbd><kbd>⌘</kbd><kbd>N</kbd>) | Open another app beside the ones already streaming |
| On the PC, right-click a file › **Send to Mac** (on Windows 11, under **Show more options**) | Save it in `Downloads/SolStream` on the Mac; **PC › Reveal Received Files in Finder** shows it |
| **PC › Stop Sending Files** or **Stop Receiving Files** (<kbd>⌃</kbd><kbd>⌘</kbd><kbd>.</kbd>) | Stop the files on their way |
| On the PC, choose SolStream for web and email links in Settings › Apps › Default apps | Open links clicked on the PC on the Mac. With no Mac connected, a web link opens in Edge |

SolStream reopens the app you were streaming when you quit, puts its window
back where you had it, and keeps the Mac’s display awake while a stream can be
seen. Everything else is in
**SolStream › Settings**.

<p align="center">
  <img src="docs/media/settings.png" width="520" alt="SolStream's Settings window: video quality, frame rate and codec; the PC's sound, from the streamed apps or the whole PC; Desktop or Gaming mouse; clipboard sync and reopening the last app; and updates.">
  <br><sub>Settings are kept on the Mac and apply to every PC you stream from.</sub>
</p>

## Troubleshooting

<details>
<summary><strong>The Mac doesn't find the PC</strong></summary>

Discovery uses a broadcast on UDP 47629, which doesn't cross routers or VPNs.
Enter the PC's name or IP address in the host list instead. To connect from
another network, install Tailscale on both machines and sign in to the same
account; then enter the PC's Tailscale address, which SolStream shows on the PC.

On the Mac, SolStream needs **Local Network** access (System Settings › Privacy
& Security). A firewall such as LuLu or Little Snitch has to allow it too: until
you answer its alert, the connection just waits.

On the PC, setup opens TCP 47630 and UDP 47631 in Windows Firewall, and UDP 47629
to the PC's own network only; third-party firewalls need the same ports open.
</details>

<details>
<summary><strong>Clicks and keystrokes don't reach an app</strong></summary>

The host runs without administrator rights, and Windows blocks it from
controlling apps that run as administrator, including Windows' own UAC
prompts. Respond to those at the PC, or run the app without administrator
rights.

An app set to run as administrator stops at Windows' prompt on the PC when
it's opened from the Mac, and SolStream says so. Answer the prompt at the PC,
then pick its *Open window* row in the list; or turn off *Run as administrator*
for it.
</details>

<details>
<summary><strong>I hear the whole PC instead of the app</strong></summary>

Per-app audio requires Windows 11. On Windows 10, SolStream sends all of the
PC's audio. On Windows 11, check **Settings › Sound › From** is set to
*Streamed apps*.
</details>

<details>
<summary><strong>The PC is asleep</strong></summary>

Once SolStream has connected to a PC, it remembers how to wake it. When that
PC doesn't answer, the connect window offers **Wake PC**. This needs
Wake-on-LAN turned on for the PC's network adapter (in Device Manager, and on
some PCs in the BIOS), and the Mac on the same network: the wake signal
doesn't cross routers or Tailscale. A PC waiting at the Windows sign-in
screen looks the same as one asleep: SolStream runs once you sign in.
</details>

<details>
<summary><strong>The connection drops when I sign out of Windows</strong></summary>

The host runs inside your Windows session, so it stops when you sign out and
starts again when you sign back in. Locking the PC doesn't stop it.
</details>

<details>
<summary><strong>Uninstalling</strong></summary>

- **Mac:** quit SolStream and move it to the Trash. Pairings are stored in
  `~/Library/Application Support/SolStream`; delete that folder to remove them.
  Apps added to the Dock are in `~/Applications/SolStream Apps`; delete that
  folder too. Files sent from the PC stay in `~/Downloads/SolStream`, and
  logs in `~/Library/Logs/SolStream`.
- **PC:** Settings › Apps › SolStream › **Uninstall**. This removes the host,
  its firewall rules, its sign-in task and the virtual display it installed.
  It keeps the pairing token, so a reinstall pairs with the same Macs, and
  files sent from the Mac stay in `Downloads\SolStream`.
</details>

## Privacy

SolStream has no accounts and no analytics. Your apps, keystrokes and files
travel only between your own Mac and PC, encrypted end to end.

A Mac must prove it knows the PC’s pairing token before the host accepts any
command; after that, the control channel and all media are encrypted with
AES-256-GCM. Run the host on a trusted network, or reach it over a VPN such
as Tailscale.

The only other network requests go to GitHub: update checks, from the Mac app
when it opens and the PC host shortly after it starts, then once a day (the
Mac's can be turned off in **Settings › Updates**); and, when the PC sets up its virtual
display, a one-time download of the display driver. Nothing is
installed without your confirmation, never during a stream, and a download
that doesn’t verify against the signing key built into both apps is discarded
([details](docs/updates.md)).

### Permissions

| Permission | Why it’s needed |
|:--|:--|
| **Local Network** (Mac) | Finds and connects to your PC on your network or VPN. |
| **Windows Firewall rules** (PC) | Setup opens TCP 47630 and UDP 47631 so the Mac can reach the host, and UDP 47629 to the PC's own network so the Mac can find it. |

## Contribute

- **Found something broken?** [Open an issue](https://github.com/Bruno-Alumn/SolStream/issues/new)
  with what you did, what happened, and your macOS and Windows versions.
- **Found a security problem?** Report it privately as described in
  [SECURITY.md](SECURITY.md).

SolStream isn’t open source, so pull requests can’t be merged as they are,
but bug reports and ideas are always welcome.

Much of SolStream was built with AI coding agents, then compiled, tested and
exercised on real hardware before merging.

<details>
<summary><strong>Build from source</strong></summary>
<br>

**Mac client** (Xcode command-line tools, macOS 14 or later):

```bash
cd macos/SolStreamClient && swift build && swift test
```

`scripts/package-macos.sh --dev` builds the `.app`, `.zip` and `.dmg`; add
`--universal` to include Intel Macs.

**Windows host** (CMake and Visual Studio's C++ tools):

```
cmake -S . -B build -DBUILD_TESTING=OFF
cmake --build build --target SolStreamAgent --config Release
```

`scripts/package-windows.ps1` builds `dist\SolStreamSetup-X.Y.Z.exe`, the
complete installer. On a Mac, `sh windows/SolStreamAgent/build-cross.sh`
checks that the Windows code compiles; release builds require MSVC.

Releases are published by pushing a version tag; see
[`docs/releasing.md`](docs/releasing.md). The icons are generated from
[`assets/logo`](assets/logo/README.md).

| Path | Contents |
| --- | --- |
| `macos/SolStreamClient/` | The Mac app, a Swift package. |
| `windows/SolStreamAgent/` | The Windows host ([README](windows/SolStreamAgent/README.md)). |
| `windows/SolStreamAgent/media/` | Capture, encoding, audio and the transport. |
| `windows/VirtualDisplay/` | Virtual display setup. |
| `assets/logo/` | The logo and the icon generator. |
| `scripts/` | Packaging and release signing. |
| `docs/` | Design notes and README media. |

</details>

<details>
<summary><strong>Architecture</strong></summary>
<br>

```
   macOS                                  Windows
   ┌───────────────────┐                  ┌────────────────────────┐
   │ SolStream.app     │  control, TCP    │ SolStream.exe          │
   │  picker           │◄────47630───────►│  windows, apps, launch │
   │  window + decode  │   encrypted      │  window placement      │
   │  input capture    │                  │  keys for the session  │
   │                   │                  │                        │
   │                   │  SMT/1, UDP      │  Windows.Graphics      │
   │                   │◄────47631───────►│   .Capture             │
   │                   │  AES-256-GCM     │  hardware H.264/HEVC   │
   └───────────────────┘                  │  per-app sound, Opus   │
                                          └───────────┬────────────┘
                                                      │ captures
                                                      ▼
                                              virtual display
```

The **host** moves the selected app onto the virtual display, captures it with
Windows.Graphics.Capture and encodes it on the GPU. The **Mac client** decodes
the stream with VideoToolbox, crops each app into its own window and sends
keyboard and mouse input back. The two communicate over an encrypted TCP
control channel and SMT/1, SolStream's UDP media transport
([specification](docs/transport-smt1.md)).

</details>

---

The Windows host includes [libopus](https://opus-codec.org) 1.6.1 (BSD
3-clause) for audio ([notes](third_party/opus/SOLSTREAM.md); run
`SolStream.exe --licenses` to print its license). The
[Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
(MIT) is not bundled: setup downloads a pinned, hash-verified release, and
uninstalling removes it ([details](installer/README.md)).

**All rights reserved:** © 2026 Bruno-Alumn. There is no open-source license:
the code may be read here, but not copied, modified or redistributed without
the owner's permission.

<sub>More Mac apps by Bruno-Alumn: [Tuckaway](https://github.com/Bruno-Alumn/Tuckaway) · [ThockBox](https://github.com/Bruno-Alumn/ThockBox)</sub>
