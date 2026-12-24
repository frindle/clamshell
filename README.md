# Clamshell

Make a multi-monitor Mac act like a laptop when you remote into it.

When a remote session connects (a Clamshell viewer, a VNC client, or Jump Desktop),
Clamshell snapshots your window layout, creates a virtual display shaped for
your remote device, and mirrors every physical monitor onto it — so the remote
client sees one clean, correctly-sized screen with all your windows on it.
When you disconnect (or sit back down at the desk), it restores the physical
displays and puts every window back where it was.

Think of it as closing the lid on your desk setup from anywhere.

## Status

Early development. Built and smoke-tested; not yet exercised end-to-end
against a real multi-monitor remote setup.

## How it works

- **Virtual display** — created via the private `CGVirtualDisplay`
  CoreGraphics API (the same mechanism BetterDisplay and friends use).
  HiDPI, shaped to your remote device (default: iPad Air 13", 1366×1024 @2x).
- **Collapse** — physical displays are *mirrored* onto the virtual display
  using public `CGConfigureDisplayMirrorOfDisplay` APIs; macOS consolidates
  all windows onto the one logical display.
- **Window restore** — positions are snapshotted via the Accessibility API
  before collapsing and restored after the displays come back.
- **Trigger** — Clamshell's own sessions start and end the collapse, and a
  poller watches for active Jump Desktop Connect sessions. 10-second
  grace period on disconnect so a flaky connection doesn't thrash displays.

## Install

Download `Clamshell-<version>.dmg` from [Releases](https://github.com/frindle/clamshell/releases)
and, in the installer window that opens, drag **Clamshell.app** onto the
**Applications** shortcut. DMGs are built and code-signed by CI on every `v*`
tag, using a stable self-signed identity ("Clamshell Dev") so that TCC grants
(Accessibility) survive updates. It's *not* notarized (no Apple Developer ID),
so on first launch **right-click → Open**, or clear quarantine:
`xattr -dr com.apple.quarantine /Applications/Clamshell.app`.

Or build from source (no Xcode project needed):

```
swift build -c release
.build/release/Clamshell            # menu bar app
.build/release/Clamshell test-virtual-display   # 10s smoke test
.build/release/Clamshell test-detect            # print detection state
./package.sh 0.8.0                  # build signed .app + .dmg into dist/
```

**Stable signing for local builds (recommended).** Raw `swift build` produces an
ad-hoc/unsigned binary whose code signature changes every build, so macOS TCC
treats each rebuild as a new app and drops your Accessibility grant — you get
re-prompted on every launch. Create a stable identity once (Keychain Access →
Certificate Assistant → Create a Certificate → name **"Clamshell Dev"**, type
**Code Signing**), then build with `./dev-build.sh` instead of `swift build`: it
runs the debug build and re-signs `.build/debug/Clamshell` with that identity,
so the grant persists across rebuilds. `package.sh` (and CI) use the same
identity, so a DMG built locally can self-update a CI DMG and vice versa. No
identity present → both fall back to ad-hoc, exactly as before.

Menu bar: collapse/restore manually, toggle auto mode, pick the remote
screen size preset. Grant **Accessibility** permission when prompted —
without it the collapse still works but window positions can't be restored.

**Accessibility after updates:** releases from v0.6.0 onward are signed
with a stable identity, so grants survive updates. If you're coming from an
older (ad-hoc) build: remove Clamshell from the Accessibility list
(− button), relaunch, re-grant — once.

### Windows host (experimental)

Download `Clamshell-Setup-<version>.exe` from
[Releases](https://github.com/frindle/clamshell/releases) and run it. It's a
self-contained installer (no separate .NET install required) built by CI on
every `v*` tag from `WindowsServer/` via `dotnet publish` + Inno Setup — see
`WindowsServer/installer.iss`. It installs `ClamshellServer.exe` and adds
Start Menu shortcuts; "start at sign-in" is an opt-in checkbox during
install. As noted above, this host is CI-built and self-tested only — it
hasn't been run on a real Windows machine yet, so treat it as unverified
until that happens.

Both `ClamshellServer.exe` and the installer are Authenticode-signed with a
self-signed "Clamshell Dev" identity (same tradeoff as the macOS build's
ad-hoc signing — no paid cert). A self-signed cert has no reputation with
Microsoft, so **Windows SmartScreen will warn on any freshly downloaded copy
no matter what**: the warning is a cloud reputation check keyed off the
file's Mark-of-the-Web, not a local signature-trust check. The one-time
dismissal is **More info → Run anyway**.

To silence it permanently for a specific download (you've verified it's the
build you expect and don't want to see the prompt again), strip that file's
Mark-of-the-Web instead of trying to trust the certificate:

```powershell
Unblock-File "Clamshell-Setup-<version>.exe"
```

or right-click the file → Properties → check **Unblock** → OK. This has to
be repeated per downloaded file (each new download gets a fresh
Mark-of-the-Web); it does not affect other users downloading the same
release.

Separately, trusting the signing certificate itself avoids the "Unknown
Publisher" flag in signature details and any UAC elevation prompts about an
unrecognized publisher — but, as above, it does **not** suppress the
SmartScreen download warning:

```powershell
$sig = Get-AuthenticodeSignature "Clamshell-Setup-<version>.exe"
$store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "CurrentUser")
$store.Open("ReadWrite"); $store.Add($sig.SignerCertificate); $store.Close()
```

**Networking:** `ClamshellServer.exe` listens on `http://+:5903/` and up
(one WebSocket port per display) so LAN/Tailscale clients can reach it — a
wildcard bind that normally needs either an elevated process or a one-time
URL ACL reservation. The installer reserves ports 5903–5910 for you while
it's already elevated (`WindowsServer/installer.iss`, `[Run]`/
`[UninstallRun]`), so the installed exe never needs to run as admin,
including at sign-in — Windows doesn't auto-elevate "start at sign-in"
entries even for admin accounts, so requiring admin would have broken that.

**No console window:** it runs from the system tray (mirroring the Mac
app's menu-bar-only presence) instead of opening a visible log window,
using the same artwork as the Mac app's menu bar icon (`AppIcon.icns`
repackaged as `WindowsServer/AppIcon.ico`) for the exe itself, the
installer, and the tray icon. Right-click the tray icon for **Stop/Start
Serving**, **Settings…** (toggle
start-at-sign-in, change the base port, see detected displays and their
assigned ports, or check for updates on demand), and **Exit**. Logs go to
`%LOCALAPPDATA%\Clamshell\clamshell.log` (also **Open Log File** in the tray
menu) since there's no console to print to. It checks GitHub for a newer
release every 6 hours and on startup; a balloon tip and a tray menu item
appear when one's found — clicking it opens the release page, it doesn't
install anything automatically (Windows can't overwrite a running exe, so
that's a manual download-and-run same as today).

To build locally instead: `dotnet publish WindowsServer/ClamshellServer.csproj
-c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -o publish`,
then `iscc WindowsServer\installer.iss` (Inno Setup must be installed). Running
the published exe directly (skipping the installer) skips the port reservation
too — either run it elevated once, or reserve the ports yourself:
`netsh http add urlacl url=http://+:<port>/ user=Everyone`.

## Browser access

Enable **Web Access** in the menu and open `http://<mac-hostname>:5901`
from any browser on your network — a full remote desktop session, no client
app needed. The page is Clamshell's own web client; it talks to the same
encrypted stream the apps use, so a device is approved the same way and the
lock screen and login window come through the same way. Browser sessions
trigger the collapse just like native clients. The Screen Sharing switch in
System Settings controls it (see "Replacing Screen Sharing").

**Full screen:** open the menu (the dot in the top-right corner) and choose
**Full screen**, or turn on **Start in full screen** so the first click or tap
does it. On iPhone, browsers can't show a page full screen: tap Share, then
**Add to Home Screen**, and open Clamshell from that icon. It opens without
browser bars and keeps the address it was added from (for example
`/client?display=b`).

**LAN TLS (optional):** to serve `/client` over `https://` / `wss://` on the
LAN (for example with a `*.example.com` wildcard pointed at the Mac), give
Clamshell a PEM certificate and private key (unencrypted, RSA or EC; the cert
file may hold the whole chain). Either:

- `defaults write com.frindle.clamshell lanTLSCertPath /path/fullchain.pem` and
  `defaults write com.frindle.clamshell lanTLSKeyPath /path/privkey.pem`, or
- a file `~/Library/Application Support/Clamshell/lan-tls.json`:
  `{"cert": "/path/fullchain.pem", "key": "/path/privkey.pem"}`

Then toggle Web Access. The web page (5901) and the stream bridges
(5906-5908) switch to TLS together, and the log says "LAN TLS: serving...". If
the files can't be read or don't match, the log says why and the ports stay
plain. The keys stay where you put them; Clamshell makes a private keychain
file next to the config for the loaded identity. The native viewer's ports
(5903-5905) stay plain. The certificate
is re-read every 6 hours: when the files change (a renewal) the web listeners
restart and the log says so; toggling Web Access reloads it at once.

**Remote access:** don't port-forward these ports raw (unencrypted
WebSocket). Two good options:

- **WireGuard/Tailscale VPN** — works as-is, nothing to configure.
- **Cloudflare Tunnel** — route the web port through one hostname; Clamshell
  detects the proxy (`X-Forwarded-Proto`) and switches the client to
  same-origin `wss://`. Example `config.yml` ingress:

  ```yaml
  ingress:
    - hostname: mac.example.com
      service: http://localhost:5901
    - service: http_status:404
  ```

  Put Cloudflare Access in front of the hostname as a second lock; the
  device approval is the first.

## Surviving an unattended reboot

If the Mac reboots while you're away — a power outage came back, or a macOS
update restarted it — you want it to power back up and become remotely
reachable **with nobody at the machine**. That's a chain of OS-level settings,
most of them privileged or physical decisions Clamshell can't make for you.
Run the pre-flight check before you travel:

```
.build/release/Clamshell reboot-readiness   # or menu: "Check Reboot Readiness…"
```

It reports go/no-go for the two real scenarios. Here's the honest picture.

### The hard constraints (what's actually true)

- **Clamshell itself cannot run before someone logs in.** "Start at Login" is
  a per-user launchd agent (`SMAppService`) — it fires *after* a GUI login, in
  that user's session. There is no way to run the menu-bar app, the virtual
  display, ScreenCaptureKit capture, or the native stream at the login window:
  those need a logged-in WindowServer session and per-user Screen Recording /
  Accessibility grants. A LaunchDaemon (true boot, session 0) has no
  WindowServer at all, so it can't help here. *This is by macOS design —
  confirmed by the platform architecture, not something to work around.*
- **The login window is served by a small helper instead.** Install the
  login-window helper once (`sudo clamshell loginwindow install`, see
  "Replacing Screen Sharing"): a launchd agent that runs in the login-window
  session, serves the same encrypted stream from a root-owned copy of the
  app, takes the same device approvals, and exits the moment someone logs in.
  Connect with a Clamshell viewer, log in remotely, and *then* the app's
  launch agent starts and you get the full collapse/stream experience.

So the achievable flow after an unattended reboot is: **Mac powers on → reaches
the login window → you connect and log in remotely → Clamshell starts.** Three
things gate whether that chain completes:

### 1. Does the Mac even power back on? (`pmset autorestart`)

After a **power outage**, a Mac stays *off* until this is set:

```
sudo pmset -a autorestart 1     # "Start up automatically after a power failure"
```

Needs admin, so it's a one-time manual step (Clamshell runs unprivileged and
can't set it for you — the readiness check copies the command for you). Not
needed for update reboots (macOS powers itself back on for those). Desktop Macs
like the Mac mini support it; the readiness check confirms it's on.

### 2. FileVault: the power-outage wall

If **FileVault** disk encryption is on, a cold boot stops at the **pre-boot
unlock screen** — an EFI environment *before* macOS, before the network stack,
before any login-window service. Nothing can reach it remotely; the FileVault password
has to be typed at the physical machine. This means:

- **macOS-update reboot → recovers unattended even with FileVault on.** The
  updater stores a one-shot *authenticated-restart* key so the Mac boots
  straight through FileVault to the login window. (`fdesetup supportsauthrestart`
  is true on modern hardware; the readiness check confirms it.)
- **Power outage → does NOT recover unattended while FileVault is on.** A real
  outage gives macOS no chance to stash that key, and a full power loss wipes
  it anyway. The Mac comes back up and sits at the pre-boot unlock screen until
  someone's physically there.

There is no software fix for this — it's the whole point of FileVault. If
unattended **power-outage** recovery matters more to you than at-rest disk
encryption, **turn FileVault off** (System Settings → Privacy & Security →
FileVault). That's a real security tradeoff (anyone who steals the Mac gets the
disk); only you can make it.

### 3. Getting in once it reaches the login window

- **Install the login-window helper** (`sudo clamshell loginwindow install`) and
  keep the Screen Sharing switch on (System Settings → General → Sharing →
  Screen Sharing): the switch is the on/off control for Clamshell's remote
  access, the login window included.
- **Auto-login vs. remote-login:** you have two ways to end up on the desktop:
  - *Remote-login* (recommended, and the only option with FileVault on): sit at
    the login window through Clamshell and type your password. Then the
    Clamshell launch agent starts.
  - *Auto-login* (System Settings → Users & Groups → Automatically log in as):
    the Mac boots straight to the desktop and Clamshell starts with no remote
    step. Smoothest, but **macOS disables auto-login whenever FileVault is on**,
    and it means anyone with physical access lands on your desktop. Only worth
    it if FileVault is already off and physical security isn't a concern.

### Bottom line

| Scenario | FileVault ON | FileVault OFF |
|---|---|---|
| **macOS update reboot** | ✅ recovers to login window (authenticated restart) | ✅ recovers (auto-login optional) |
| **Power outage** | ❌ stuck at pre-boot unlock — needs a person | ✅ if `pmset autorestart 1` is set |

**Unlock disk after a power cut (FileVault on).** With Remote Login on, macOS 26 and later
unlocks the disk over SSH before it boots. The iPad and Windows apps do that directly: "Unlock
disk" SSHes to the Mac (port 22, over the LAN or a tunnel/WARP), signs in with the FileVault
user and password (saved on the device if you choose; Face ID or Windows Credential Manager),
pins the host key the first time (you confirm the fingerprint once; a different key later is
refused), then waits for the Mac and reconnects. "Restart" uses `fdesetup authrestart` so a
planned restart skips the unlock. There is no relay. The web unlock is a link: set
`defaults write com.frindle.clamshell unlockTerminalURL <https-url>` to a Cloudflare browser SSH
terminal on your tunnel hostname (Cloudflare browser rendering, which still has to be enabled)
and an already-open web page shows "Unlock disk" with that link while the Mac is down.

The web client (`/client`) keeps a copy of its own page in the browser (a service worker, only
over https or localhost), so reloading or opening it while the Mac restarts still shows the
reconnect state and the "Unlock disk" link. The copy is replaced by each app version; turn it
off with `defaults write com.frindle.clamshell webClientOfflineShell -bool NO`, or open
`/client?nosw=1` once in one browser. At the login window the menu has "Log in...", and the
Restart and Log in forms are ordinary username/password forms, so a password manager such as
Vaultwarden can fill them. The page never stores or logs the password and removes the form
after sending.

Make sure "Start at Login" is on so Clamshell comes back the moment you're
logged in either way. Everything above (autorestart, FileVault, the Screen
Sharing switch, auto-login) is a setting only you can decide — the readiness
check just tells you where you stand. `clamshell remote-ready` (also in
Diagnostics) checks the Clamshell side.

## Dual Display Mode (UNTESTED on real hardware)

> **⚠ Untested** — built ahead of the target Mac mini being set up. The
> display positioning, mirroring, and crop geometry have only been verified
> by code review, not against real hardware. Expect to iterate.

For setups with two remote surfaces — e.g. an iPad (whose own screen is one
surface) with one external monitor attached (iPadOS caps at exactly one, but
Stage Manager extends to it as a real second screen). Toggle **Dual Display
Mode** in the menu: collapsing now creates *two* virtual displays side by
side — Display A (the "Remote Screen Size" preset) at the desktop origin and
Display B (**External Monitor Size**, default 1080p) immediately to its
right, as a genuinely empty extended display (like plugging in a fresh
monitor; nothing auto-populates it).

The web client opens one view per display, using `?display=a` and
`?display=b` on `http://<mac>:5901/client`. Open one in a Safari window on
the iPad's screen and the other in a Safari window on the external monitor:
two real, independent Mac monitors.

Dual mode can be a manual menu toggle, but native-stream sessions drive it
automatically: an iPad viewer with an external monitor attached reports the
second surface in its stream handshake, and the Mac collapses in dual mode
for that session (single when unplugged) — the "Auto-Detect Dual Display
(native stream)" menu toggle (default on) controls this. A browser can't
report an attached monitor, so there dual mode stays manual, and Sunshine's
`Clamshell collapse` still sizes Display A only.

## Native streaming (experimental)

Clamshell's own remote-desktop stream: ScreenCaptureKit
capture → VideoToolbox HEVC/H.264 encode on the Mac → binary
WebSocket (`ws://` on LAN, `wss://` through a Cloudflare Tunnel) → hardware
decode on an iPad. Wire format is documented in [PROTOCOL.md](PROTOCOL.md).

Turn it on from the menu bar with **Native Streaming** (persists across
relaunches/reboots, same as Web Access and Start at Login), or run it from a
terminal for debugging:

```
.build/debug/Clamshell stream            # serve every active display from :5903
.build/debug/Clamshell stream-selftest   # encode → TCP loopback → decode check
```

While native streaming is on, the Mac announces itself on the local network
(`_clamshell._tcp`) so the apps can list it without an address being typed.
Being found gives a device nothing: it still has to be approved. Turn the
announcement off with **Announce on Local Network** in the same menu, or
`defaults write com.frindle.clamshell announceOnLAN -bool false`. macOS may
ask once whether Clamshell may find devices on the local network; saying no
only stops the announcement.

**Curtain mode.** Turn on **Blank This Mac's Screens During Remote Sessions**
in the menu bar and the Mac's own physical screens show black (with a short
"This Mac is being used remotely." notice) while at least one device is
connected; it comes down when the last one leaves, however the session ends.
Off by default. The curtain is left out of the stream, so the remote user
still sees the real desktop. It is a privacy screen, not a lock: the local
keyboard and mouse are not blocked. Clamshell's virtual displays are not
covered.

`stream` needs **Screen Recording** permission. The iOS client is the
`ClamshellViewer/` Xcode project (SwiftUI, `AVSampleBufferDisplayLayer`,
touch → mouse forwarding) — one universal app, single target/scheme
(`ClamshellViewer`), that picks its UI from `UIDevice.current.userInterfaceIdiom`
at launch. Open it in Xcode and run on a device on the same LAN/Tailscale
network. Every active display is served independently (one port per display,
main display first at the base port); hardware encode is strongly preferred,
but the host falls back to a **software** encoder rather than refusing to
start — the viewer shows a warning banner when it does.

**On iPad** you get the full viewer: Display A on the iPad's own screen,
Display B on an attached external screen, and the RDP client.

**On iPhone** the same app launches the Control UI instead: the phone shows no
video of its own — an external monitor plugged into the phone over USB-C (or
AR glasses, which enumerate as ordinary external screens) is the only video
output, showing whichever Mac display you pick, while the phone's screen is a
laptop-style trackpad (pan = pointer, tap = click, two-finger tap = right
click, two-finger pan = scroll) with a software keyboard toggle. Hardware
Bluetooth keyboards/mice work like on the iPad. RDP and Display B are iPad-only.

### Known limitation: the lock screen (idle auto-lock / screensaver)

This is **separate from the FileVault/no-login-session wall above** — here a real
user *is* logged in, but the screen has locked from inactivity (or a manual
Ctrl+Cmd+Q). The native streaming path very likely **does not survive a locked
screen**, for two independent reasons:

- **Capture stops.** Clamshell captures with ScreenCaptureKit from the ordinary
  logged-in user session (it runs unprivileged). When macOS locks, the secure
  `loginwindow` takes over the display in its own session and the user session's
  content stops compositing — screen-capture consumers see the frame stream
  freeze / go to an empty desktop, and `SCStream` may even end with
  `didStopWithError`. So the iPad would show a frozen or blank image.
- **Injected input can't unlock it.** Clamshell injects clicks/keys with
  `CGEventPost` from that same user session. The lock screen's password field is
  protected by secure event input in a *different* session, so synthetic events
  posted from a user process are ignored there — you can't type the password
  remotely to get back in. (Apple's own Screen Sharing *can* unlock a Mac only
  because its daemon is a privileged system service wired into the console, not
  a user-session app posting synthetic events.)

Confidence: **high on input, moderate-high on capture.** The input side is a
long-standing, well-documented macOS security boundary (secure event input at
`loginwindow`). The capture side is inferred from consistent third-party reports
that screen-capture frame updates stop at the lock screen plus the known
session/`loginwindow` architecture, rather than from a single definitive Apple
doc line — it has not been verified against a real locked Mac for this project.

Clamshell does not try to defeat that boundary from the user session. The lock
screen and the login window are served by the login-window helper instead (see
"Replacing Screen Sharing"), which runs in the login-window session:

- The host watches the system `com.apple.screenIsLocked` /
  `com.apple.screenIsUnlocked` notifications and pushes the state to every
  connected native client (protocol message `HOST_LOCK_STATE`, see PROTOCOL.md).
- With `nativeLockScreen` on (the default), the clients keep streaming and show
  a banner while the Mac is locked; the helper carries the lock screen, so you
  can type your password there.
- On unlock, the banner clears itself and the video resumes on its own through
  the client's existing auto-reconnect — no extra step.
- Auto-reconnect gives up after 2 minutes and at least 6 failed attempts, shows why, and offers
  "Try Again"; it also tries once more when the network changes or you return to the app or tab.
  If HEVC shows no picture within 8 seconds (or the decoder keeps failing), the iOS viewer
  reconnects with H.264 for that Mac until the app is relaunched.

Whether capture and typing at the lock screen work on a given Mac is decided by
the probe (`clamshell loginwindow-probe`, below), not assumed.

The display-sleep power assertion Clamshell holds during a session
(`kIOPMAssertionTypePreventUserIdleDisplaySleep`, see `SessionComfort`) keeps the
*display* awake but, like `caffeinate -d`, does **not** stop the screensaver or
idle lock. So if you'd rather never hit the lock at all, disabling the
screensaver / auto-lock (System Settings → Lock Screen → "Start Screen Saver when
inactive: Never" and "Require password after screen saver begins…: Never")
remains a **settings tradeoff you choose** — Clamshell won't change those for you.

## Window Handoff (experimental, Mac host side only)

Stream a single macOS **window** — not a whole display — so it can show up as
its own native-feeling window on another machine ("drag a Mac app window onto
your Windows PC"). Full design and status in
[PROTOCOL.md](PROTOCOL.md#window-handoff-v1-implemented-mac-host-side--explicit-selection).

```
.build/debug/Clamshell window-list                    # find a windowId
.build/debug/Clamshell stream-window <windowId> [port] # serve it, default :5920
```

Or from the menu bar: **Streaming > Stream a Window…** lists the same
capturable windows and starts/stops the same server — no terminal needed. The
submenu shows a checkmark next to whatever's currently streaming and a "Stop
Streaming" item; the port persists across relaunches via `UserDefaults`
(`windowStreamPort`), same as the other Streaming toggles.

It reuses the exact same wire protocol as `stream` above (HELLO/HELLO_ACK,
VIDEO_FRAME, INPUT_*) — just with a single window as the capture source and
its own fixed port instead of `basePort + index`. Needs Screen Recording
permission, same as `stream`.

A Windows viewer now exists (`WindowsViewer/`, `ClamshellWindowViewer.exe`):
```
dotnet run --project WindowsViewer/ClamshellWindowViewer.csproj -- <mac-hostname-or-ip> 5920
```
connects, decodes AVCC H.264/HEVC via a Media Foundation decoder MFT, and
renders in a native window sized to the source, forwarding mouse/keyboard
back over INPUT_*. Full detail (what's proven in CI vs. not) in
[PROTOCOL.md](PROTOCOL.md#window-handoff-v1-implemented-mac-host-side--explicit-selection).

**What's real right now:** the Mac host side, proven with a raw WebSocket
test client (real HELLO → HELLO_ACK → keyframe/delta VIDEO_FRAME flow,
hardware HEVC, matching the source window's actual size); and, on the
Windows viewer, three separate real CI proofs on a real `windows-latest`
VM — a real WebSocket connect + HELLO_ACK against the real Windows host, a
real H.264 clip (from an independent encoder, ffmpeg) decoded through the
viewer's actual wire-payload decode path, and a real WPF window
constructed and staying up. **What's not proven:** a real VIDEO_FRAME
actually arriving over the wire and being decoded — the Windows host's
software encoder currently fails to initialize on that CI runner (a
pre-existing WindowsServer issue this work discovered, out of scope to fix
here — see PROTOCOL.md for the exact error and why); rendering a
network-decoded frame into the window; input forwarding beyond a
by-inspection check against the host's `Dispatch` wire offsets; the Mac
host and Windows viewer running against each other on real hardware (no
physical Windows machine available in this environment); and Windows
acting as a window-handoff *source* at all — `WindowEnum.cs` only
enumerates windows, it doesn't capture/stream them (that's the still-
`PROPOSED` v2 design). Full detail in PROTOCOL.md. Also not yet built: the
AX-based auto-hide / drag-to-hand-off UX described in PROTOCOL.md's v2
section — blocked on a real system-wide Accessibility reporting failure on
the dev Mac (System Settings > Accessibility, or a reboot, needs to resolve
that independently of this codebase).

## Remote client notes

- **Plain VNC (Screen Sharing.app, Screens, `vnc://` links)**: reaches
  Clamshell once the cutover in "Replacing Screen Sharing" is applied (this
  build carries the RFB server); no audio over VNC, and resolution comes from
  the preset (VNC can't negotiate it).
- **Jump Desktop (Fluid)**: pairs well — Jump provides fluid streaming,
  audio, and dynamic resolution; Clamshell provides the collapse + restore.
  Disable Jump's own virtual-display option so Clamshell owns the screen.

## RDP support (in progress, UNTESTED against a live host)

ClamshellViewer can also connect directly to a Windows machine's *built-in*
Remote Desktop server — no Clamshell agent needed on that machine, unlike
every other connection mode above. This wraps
[FreeRDP](https://www.freerdp.com/) (Apache-2.0), cross-compiled to an
XCFramework vendored at `ClamshellViewer/FreeRDPKit/CFreeRDP.xcframework`
(rebuild with `scripts/build-freerdp-ios.sh` — see that script's header for
why the binary is checked in rather than built by SwiftPM itself).

What's verified: the cross-compile itself (libfreerdp/libwinpr/OpenSSL for
iOS device + Simulator arm64), the Objective-C bridge (`RDPBridge`) compiling
and linking clean against those real libs, and the whole app (`xcodebuild
build`, both targets, device + Simulator) building clean with the RDP UI
wired in. What's **not** verified: an actual RDP handshake/session against a
live Windows host — there was no Windows machine reachable from the
environment this was built in. Treat it as needing a real-network smoke test
(connect to any RDP-enabled Windows box, confirm the framebuffer renders and
mouse/keyboard round-trip) before relying on it.

Pick "RDP" instead of "Clamshell" on the connect screen, then either import a
`.rdp` file or enter host/port/username/password/domain manually. Passwords
are stored in the Keychain, never in `UserDefaults`. Self-signed/untrusted
certificates prompt a trust dialog rather than failing silently or accepting
blindly.

## Login-window and lock-screen probe

A read-only check of whether screen capture and input work with nobody logged
in (login window) and on the lock screen. It writes numbers only (no pixels) to
`/var/tmp/clamshell-probe/probe.log` and changes nothing else. Run it once at
each place, then read the log. The five steps, from an SSH session:

1. Install the build to test in `/Applications` (a packaged `Clamshell.app`), then
   install the two launchd agents and the log folder:
   ```
   sudo mkdir -p /var/tmp/clamshell-probe && sudo chmod 777 /var/tmp/clamshell-probe
   sudo cp /Applications/Clamshell.app/Contents/Resources/loginwindow-probe/com.frindle.clamshell.probe-aqua.plist /Library/LaunchAgents/
   sudo cp /Applications/Clamshell.app/Contents/Resources/loginwindow-probe/com.frindle.clamshell.probe-loginwindow.plist /Library/LaunchAgents/
   sudo chown root:wheel /Library/LaunchAgents/com.frindle.clamshell.probe-*.plist
   sudo chmod 644 /Library/LaunchAgents/com.frindle.clamshell.probe-*.plist
   ```
2. Log out and leave the Mac at the login window for 2 minutes.
3. Log back in.
4. Lock the screen (Control-Command-Q) and wait 2 minutes, then unlock.
5. Read the log: `cat /var/tmp/clamshell-probe/probe.log`

Each run writes one line, for example
`ts loginwindow 0 loginwindow locked=false capture_ok=true luma_stddev=31.26 frame_changed=4 pointer_moved=true key_seen=true sr=true ax=true post=true key_posted=true listen=true tcc=unreadable`.
Read it like this:

- `capture_ok=true` with `luma_stddev` well above 0 and `frame_changed` above 0:
  capture works and the picture is live. `luma_stddev` near 0 is a flat
  wallpaper or a black screen, even when `capture_ok=true`.
- `pointer_moved=true` and `key_seen=true`: synthetic mouse and keyboard input
  reach the session. The keystroke is Shift only.
- `sr`, `ax`, `post`, `listen`: the permissions the process holds. `tcc` lists
  the system permission database rows for the app (`Service=2` is allowed,
  `0` is denied) or `unreadable` when the probe is not allowed to read it.

Look at the lines labelled `loginwindow` (the first two minutes) and `aqua`
with `locked=true` (the lock screen). To remove it:
`sudo rm /Library/LaunchAgents/com.frindle.clamshell.probe-*.plist`, then log out and in.

The binary carries an empty `__CGPreLoginApp,__cgpreloginapp` section (added at
link time in `Package.swift`), which WindowServer requires before it accepts
input from a program while nobody is logged in. CI checks for it with `otool -l`.

## Replacing Screen Sharing

Clamshell is meant to be what answers when you remote into this Mac, with
Apple's Screen Sharing out of the path. The Screen Sharing switch in System
Settings > General > Sharing stays the control: on, Clamshell serves; off,
Clamshell refuses new sessions and drops open ones.

1. Install the app in /Applications and open it once. Approve the Keychain
   prompt, Screen Recording and Accessibility.
2. Install the login-window helper (it serves the login window and lock
   screen): `sudo /Applications/Clamshell.app/Contents/MacOS/Clamshell loginwindow install`.
3. Check readiness: `/Applications/Clamshell.app/Contents/MacOS/Clamshell remote-ready`.
   Every line must be ok.
4. Look at what the cutover would do, changing nothing:
   `scripts/cutover-screen-sharing.sh --check`.
5. Apply it: `sudo scripts/cutover-screen-sharing.sh --apply`. It refuses unless
   the readiness check and the RFB server's self-test both pass. After that,
   Screen Sharing.app and `vnc://` links to this Mac reach Clamshell. A macOS
   update can reset the packet filter; a root daemon puts the redirect back
   within seconds and logs that it did.

SSH is never touched by any of this. Keep it on: it is how you unlock the disk
after a power cut.

**FileVault limit.** With FileVault on, a cold boot stops at the pre-boot
unlock screen, before any of this runs. Only the SSH disk unlock reaches it.

**Escape hatch.** If anything misbehaves, from SSH or at the Mac run
`sudo scripts/cutover-screen-sharing.sh --revert`. It removes the redirect and
turns Apple's service back on (`sudo launchctl enable system/com.apple.screensharing &&
sudo launchctl kickstart -k system/com.apple.screensharing`).

## Caveats

Uses one private API (`CGVirtualDisplay`) — behavior should be re-verified
after macOS updates. Not sandboxable / not App Store eligible in its current
form.

## Changelog

### Unreleased

- **Curtain mode.** An opt-in menu switch, "Blank This Mac's Screens During
  Remote Sessions", blacks out the Mac's physical screens while a device is
  connected. Not a lock; local input still works.
- **Approve new devices from a phone.** With "Approve New Devices from a
  Phone (Pushover)" on in the Devices menu, each newly waiting device sends one
  Pushover notification with a one-time link (10 minutes, one device). The
  page shows the fingerprint to compare and decides only when Approve or Deny
  is pressed. Set it up on the Mac with Devices > "Set Up Phone Approval…"
  (the Pushover application token, the user key and the https web address),
  or from the browser client once signed in on a trusted device ("Phone
  approval…" in its menu; it also offers a card while a key is missing). The
  keys go to the Keychain only and are never shown again. The command line
  still works instead (PROTOCOL.md, "Approval from a phone"):
  `security add-generic-password -s clamshell-phone-approval -a pushover-app-token -w`
  and the same with `-a pushover-user-key`.
- **Clamshell replaces Apple Screen Sharing for remote access.** The Screen
  Sharing switch in System Settings (General > Sharing) is the one control: on,
  Clamshell serves; off, it refuses new sessions (clients are told remote
  access is off) and drops open ones. The menu shows its state read-only.
  Clamshell no longer depends on Apple's service or port 5900: the noVNC bridge,
  the "Screen Sharing is on" check and the browser VNC fallback are gone, and
  the lock screen and login window are covered by the login-window helper. New
  `clamshell remote-ready` (also in Diagnostics) checks the Clamshell side of
  being reachable with no screen, and exits non-zero when anything fails. See
  "Replacing Screen Sharing".
- **Remote sessions find the display awake.** A trusted device connecting wakes
  the display, a no-display-sleep hold lasts while anyone is connected, and
  capture wakes the display and retries when it finds none.
- **Clamshell comes back by itself.** The launch agent is installed by default
  (turn "Start at Login" off to opt out, and that sticks), and a second copy
  waits for the first to finish instead of fighting over the ports.
- **A Keychain prompt no longer stalls a connection.** When the integrity key
  needs approval, clients are told the host needs approval (busy reason 1)
  straight away instead of timing out. The key is stored per build; an update
  hands it to the new build through a 0600 file bound to that build and
  deleted on first use or after 10 minutes, so updates stop asking.
- **The login-window helper stays current.** After an update, the root sync
  daemon replaces its root-owned app copy, only when the new app is signed by
  the same identity as the copy; `clamshell loginwindow status` reports an
  outdated copy. The helper also follows the Screen Sharing switch.
- **Redirect and cutover tools.** `clamshell redirect` and
  `scripts/cutover-screen-sharing.sh` (--check, --apply, --revert) keep a
  packet-filter redirect from port 5900 to Clamshell's own RFB server. They
  refuse to apply in builds without that server.
- **Clamshell's own RFB server.** An RFB 3.8 server listens on 127.0.0.1:5950
  only (the redirect is what makes it answer on 5900), inside the Clamshell app
  and, at the login window, inside the login-window agent; no extra process.
  It offers only Apple Remote Desktop authentication (security type 30): the
  user name and password are checked against the Mac's own accounts and the
  Screen Sharing access list ("Allow access for: Only these users"), there is
  no VNC password and no "none", at most 3 failed logins per address per
  minute (20 across all addresses), at most 3 logins in progress per address,
  20 seconds to finish one, and passwords are never logged. It follows
  the Screen Sharing switch: off refuses new clients and drops open ones. A
  client that logs in with a valid account is allowed what that account could
  do at the keyboard: it does not need a trusted device (the account password
  is the credential), but nothing else is reachable through it. Raw and ZRLE
  encodings, DesktopSize; `clamshell rfb-selftest` exercises it on a scratch
  port. Clipboard sharing and CopyRect are not implemented.
- **A keychain question can no longer freeze Clamshell at launch.** The web
  page on port 5901 and the streams now start even when the Mac's keychain is
  waiting for someone to click "Allow". Devices that need the protection key
  are still refused until it can be read; Clamshell asks for it in the
  background, only while the screen is unlocked, and again when you unlock.
- **A rollback now really restarts.** Any copy of Clamshell that is stuck is
  ended (forcefully after 5 seconds) before the previous version starts.
- **A version that was rolled back is not installed again by itself.** You can
  still install it by hand from the menu.
- Host setting `nativeLockScreen` (default on; an unset value means on): a locked Mac keeps streaming and accepting input, and the clients show a banner. HOST_LOCK_STATE carries an optional second byte (native). Turn it off with `defaults write <bundle id> nativeLockScreen -bool false`.
- **The login-window probe can now settle the question.** It posts a Shift
  keystroke and reads it back, records brightness spread and whether the frame
  changes (a flat wallpaper no longer looks like success), records the
  permissions it holds, and prints one summary line per run. The binary also
  carries the `__CGPreLoginApp` section WindowServer needs before login.
- **Clamshell at the login window can now be installed.** `sudo clamshell
  loginwindow install` (run from `/Applications/Clamshell.app/Contents/MacOS/Clamshell`)
  copies the app to a root-owned folder under `/Library/Application Support/Clamshell/LoginWindow`,
  gives the login-window agent a root-only copy of your host key and trusted
  devices (kept current by a small launchd daemon, so approving or revoking a
  device in the app carries over), and installs two launchd plists from the
  app bundle. `clamshell loginwindow status` shows the state;
  `sudo clamshell loginwindow uninstall` removes everything. The agent is
  headless, always asks for device approval, and exits when someone logs in.
  The loose install and uninstall scripts are gone. Screen Sharing is not
  touched. Whether input works at the login window is still decided by the
  probe results.
- **Saved login for the login window (host side).** The agent accepts a new
  message, LOGIN_CREDENTIALS, from a trusted device on its encrypted session
  and types the name, Tab, password and Return into the login window. Not in
  the clients yet: they need the saved-credential store from the unlock-relay
  work.
- **Updates can no longer strand the Mac, and everything is fixable over SSH.**
  `clamshell status` shows the version, process, which ports answer and the
  last update's result; `clamshell update [--version X]` runs the same verified
  update without the menu; `clamshell rollback` swaps the kept previous version
  back. An update now keeps the old app in
  `~/Library/Application Support/Clamshell/previous/`, and a watcher started
  from it rolls back automatically if the new build is not serving (web port
  5901 answering and a stream port bound) within 90 seconds.
- **Start at Login is a launch agent that restarts the app after a crash**
  (not after a quit). Anyone who had it on is moved over once.
- **A click in the browser no longer captures the mouse.** The pointer used to
  stay trapped in the picture until Escape. It now only does that when you turn
  on the menu's "Capture mouse (Esc releases)" (off by default, remembered per
  browser, for games).
- **Moving the browser to a monitor with another scale now counts as a
  resize,** so the Mac's display follows it.

### 0.9.27 — 2026-11-20
- **The browser client can run full screen with no app to install.**
- The menu's Full screen item now also works in older iPad Safari. A new
  item, "Start in full screen", remembered per browser, goes full screen on
  your first click or tap on the screen; that click is not sent to the Mac.
- Where a browser can't show a page full screen (Safari and the other
  browsers on iPhone), Full screen explains how to add the page to the Home
  Screen. Opened from that icon, it runs without browser bars. The icon
  keeps the address it was added from, so `/client?display=b` stays Display B.
- The menu dot and banners stay clear of the iPhone status bar and corners.

### 0.9.26 — 2026-11-20
- **Resizing from the browser works again, and an old error no longer sticks.**
- The browser client sets the Mac's screen to your window size once. Before,
  it went to the default size first and then to yours, mirroring could fail
  in between, and the whole ultrawide was streamed. If mirroring fails now,
  it tries again every second for up to 20 seconds.
- "The saved Macs could not be read" now says why, and it goes away once the
  Mac you just checked has been saved, instead of staying through every
  reconnect.
- The Mac's log no longer gets a line for every packet.

### 0.9.25 — 2026-11-13
- **Quieter on the Mac: fewer background processes, fewer keyframes, cheaper logging.**
- Session detection no longer starts `curl` and `ps` every 2 seconds; it asks
  Sunshine over a local socket and reads the process list directly. Only the
  `netstat` check still runs each poll.
- The stream sends a full keyframe at most every 6 seconds instead of 2. A
  client that loses a frame still asks for one at once, so recovery is as fast.
- The log no longer builds a date formatter for every line, and the web server's
  rebind counter starts fresh after every successful bind.

### 0.9.24 — 2026-11-13
- **The browser client can be served over TLS on the LAN, if you give it a certificate.**
- Nothing changes until you do: with no certificate configured, every port is
  plain http/ws exactly as before. See "LAN TLS" under Browser access.

### 0.9.23 — 2026-11-13
- **Windows and Linux keyboards work like a Mac's, and idle connections stay up.**
- New menu toggle "Ctrl acts as ⌘" (on by default on Windows and Linux,
  remembered per browser): Ctrl-C, Ctrl-V and Ctrl-T become Cmd-C, Cmd-V and
  Cmd-T on the Mac, and the Windows key sends Control so Ctrl-C in Terminal still works. Full screen already hands system shortcuts to the Mac in Chrome and Edge.
- The first paste in Chrome no longer types a stray "v" while the clipboard
  permission prompt is up; the keys go out after you answer it.
- The browser sends a small ping after 20 quiet seconds and the Mac answers,
  so a still screen no longer lets a tunnel quietly drop the connection.

### 0.9.22 — 2026-11-13
- **The browser client can pick the Mac's monitor size, and resizing no longer reconnects.**
- Menu (the dot): Display size (Fit window, 1920x1080, 2560x1440, 3440x1440,
  5120x1440 or your own WxH) and Retina 2x/1x (1x for slow links). Your choice
  is remembered in this browser.
- Changing the size, or resizing the window, now resizes the stream in place
  instead of dropping and reconnecting. If that ever fails it reconnects as before.
- Browsers that can decode HEVC get HEVC; if it fails mid-stream the client
  reconnects with H.264 and sticks with it until the tab is closed.

### 0.9.21 — 2026-11-13
- **The browser client is nicer to use: sound, touch, full screen, and no more stuck keys.**
- Sound: turn it on from the menu (the dot, top right). Off by default.
- Touch: tap to click, drag to drag, long press to right-click, two fingers to
  scroll.
- Keys and mouse buttons are released when you switch away, so Cmd-Tab no
  longer leaves Cmd held down on the Mac. A drag that leaves the window no
  longer loses its button-up.
- Cmd-V in Chrome and Edge pastes what is on this computer's clipboard now,
  not what was there when the tab was last hidden.
- The menu opens from the dot only. It used to be an invisible box that
  swallowed clicks on the right end of the Mac's menu bar. It now has Full
  screen and shows resolution, frames per second and bitrate.
- Reconnecting shows a countdown over the last picture, retries at once when
  the network returns or you come back to the tab, and gives up on a hung
  connect after 10 seconds.
- A tab that fell behind skips to a fresh picture instead of replaying the
  backlog, a hidden tab decodes nothing, and a decoder error no longer
  freezes the picture until reload.

### 0.9.20 — 2026-11-13
- **A port that is busy at startup is retried instead of staying dead.** If
  another copy still holds a port (during an update relaunch, or the
  login-window agent handing over), web access and the stream servers now try
  again for about 16 seconds. Before, web access said it was on while the port
  never opened.
- Adds manual install and uninstall scripts for the login-window agent in
  `scripts/loginwindow-agent/`. Still off unless you run them.

### 0.9.19 — 2026-11-13
- **Groundwork for Clamshell at the login window, switched off.** Adds a
  `loginwindow-agent` subcommand that serves the stream only while nobody is
  logged in and exits the moment someone logs in, so the normal app can take
  the same ports. Nothing installs or starts it: the launchd plist lives in
  `scripts/loginwindow-agent/` and is not shipped in the app.
- It waits on the `loginwindow-probe` results before it is worth trying.

### 0.9.18 — 2026-11-13
- **Updates are checked harder and can no longer leave the app half-installed.**
  The updater now requires the new build to be signed with this app's own
  certificate (not just one with the same name), copies it next to the
  installed app and checks that copy before swapping, and cleans up the old
  copy at the next launch.
- An automatic update now waits while a stream viewer is connected, and a
  failed download or GitHub rate limit is reported as such.

### 0.9.17 — 2026-11-13
- **A slow connection no longer corrupts the picture or piles up memory.**
  When the network falls behind, the host now drops every frame until the next
  full one instead of sending frames the viewer can't decode, and it caps how
  much video can wait to be sent. A connection that sends nothing for 15
  seconds is dropped so the viewer reconnects.
- Mouse and keyboard now follow the display that is actually being captured
  when the original one has gone away, and a repeated HELLO no longer starts a
  second capture.

### 0.9.16 — 2026-11-13
- **Unit tests now run on every change.** A `swift test` target covers the
  stream wire format, the message parser (split, joined, unknown and oversized
  messages), the frame assembler's bad-input handling and the relaunch guard.
  CI runs it before the self-tests. Nothing changes in the app itself.

### 0.9.15 — 2026-11-13
- **A read-only probe for the login window and lock screen.** Adds a
  `loginwindow-probe` subcommand and two launchd plists (in
  `Clamshell.app/Contents/Resources/loginwindow-probe/`) for testing whether
  screen capture and input work at the login window and on the lock screen.
  It writes counts and brightness only (no images) to `/var/tmp/clamshell-probe`
  and changes nothing for normal use.
- CI now runs the self-tests, two crash-on-missing-value spots in the stream
  server are guarded, and an untrusted-input (Accessibility) warning is logged.

### 0.9.14 — 2026-11-12
- **The stream fits the browser window.** The web client now sends its real
  display size in HELLO, so the host sizes the stream to the browser instead
  of the saved preset, and it re-reports the size when the window is resized.
  A new selftest (`hello-collapse-selftest`) covers the 11-byte HELLO, the
  legacy 2-byte HELLO and CLIENT_DISPLAYS.

### 0.9.13 — 2026-08-30
- **No more login loop on a headless Mac.** Collapsing onto a lone virtual
  display while the screen was locked made macOS re-lock ~1s after the user
  authenticated (endless loop). The collapse is now deferred while the screen
  is locked: the unlock lands on the real/screensharingd framebuffer first
  (which stays unlocked), and Clamshell collapses for streaming only after
  the screen is unlocked. The deferred collapse is cancelled if the session
  disconnects before unlock.

### 0.9.12 — 2026-08-30
- **Connecting no longer loops.** Collapsing to a virtual display fired a
  `CGDisplayReconfiguration` callback that rebuilt the stream fleet ~2s after
  connect, tearing down the just-established stream connection (the browser
  reconnected, and the churn repeated). The fleet now tracks the virtual
  displays it creates during a collapse and skips the rebuild when the only
  change is those self-created displays, so a fresh connection survives the
  collapse. Legitimate rebuilds for external display changes (a real monitor
  plugged/unplugged) are unaffected.

### 0.9.11 — 2026-08-30
- **Unlock no longer bounces straight back to the login screen.** During
  screensharingd's login-window→user-session handoff, macOS briefly flaps the
  `screenIsLocked`/`screenIsUnlocked` notifications (an unlock immediately
  followed by a spurious lock). The lock observer applied each one directly, so
  the transient lock re-forwarded the client to the noVNC login the instant
  after the user unlocked. The observer now debounces: it coalesces a burst,
  waits ~600ms, then reads the authoritative session lock state and propagates
  only that settled value — so a flap collapses to its real end state.

### 0.9.10 — 2026-08-30
- **Lock-screen fallback now actually loads noVNC.** 0.9.9 shipped the trigger
  (fall back after repeated native-stream connect failures) but the fallback URL
  still pointed at `/`, which 302-redirects to `/client` (the looping native
  client) — so the fallback showed a black "Reconnecting…" screen. It now points
  at `/vnc.html`, so a locked/headless Mac shows the browser VNC login as intended.

### 0.9.9 — 2026-08-30
- **Remote-recovery reliability**: the web client now falls back to noVNC after
  repeated native-stream connect failures (not only on an explicit host-lock
  message), so connecting to an already-locked or headless Mac no longer loops
  forever on "reconnecting"; and native streaming survives the monitor sleeping
  by re-resolving the capture target. Headline fix over 0.9.8.
- **YubiKey-backed remote confirmation (branch `yubikey-confirmation`)**:
  `ConfirmationBridge` now accepts DER-encoded ECDSA signatures (what a
  YubiKey PIV slot emits) alongside the original raw encoding, and a thin
  adapter (`Auth/YubiKeyConfirmation.swift`, consuming the new standalone
  [immurok-yk](https://github.com/frindle/immurok-yk) package) enrolls the
  card's slot-9c public key (attestation-cert preferred) and signs
  confirmation nonces on the key — touch policy on the slot makes every
  confirmation proof of physical presence. `confirmation-bridge-selftest`
  gains DER, cross-action, wrong-key, and malformed-signature negatives
  (all pass); new `confirmation-yubikey-selftest` runs the loop on real
  hardware and fails fast/honestly without it (no YubiKey was available
  when this was built — the hardware leg is still unverified on metal; see
  PROTOCOL.md "Remote confirmation" for setup). Still not wired into the
  streaming protocol.
- **Confirmation UI in the menu bar (branch `yubikey-confirmation`)**: a
  pending confirmation now shows a floating panel (action name, live
  countdown against the bridge's own 30 s deadline, state through
  waiting-for-touch → verifying → approved/rejected/expired, auto-dismiss on
  a result) and flips the status-item icon to `key.fill` so it's visible
  with the panel behind another window. `ConfirmationCoordinator` holds that
  state and owns the expiry timer; the panel is raised from its state change
  rather than from the menu action, so wiring a real remote trigger later
  needs no UI change — the WS handler calls the same
  `begin(action:clientId:)` / `submit(signature:)` pair. Until that exists,
  **System → Test YubiKey Confirmation…** drives the loop end-to-end against
  a real card (no mock signer on that path). `dev-build.sh` and `package.sh`
  now sign with `scripts/smartcard.entitlements` — without it CryptoTokenKit
  hides every card and the feature cannot work at all. New
  `confirmation-coordinator-selftest` covers the transitions and the real
  30 s expiry (15/15 pass); the hardware leg is still unverified on metal.

### 0.9.8
- **Fall back to noVNC on connect failure, not only when told the host is
  locked.** The lock-screen fallback only triggered on a `HOST_LOCK_STATE`
  message, which rides on an already-open native stream — so it worked when
  the Mac locked mid-session, but not when connecting to a Mac that was
  *already* locked or logged out: the native stream never established, no
  `HOST_LOCK_STATE` ever arrived, and the client retried forever with no
  fallback. Now also falls back after 3 consecutive failed connection
  attempts (reusing the existing `reconnectAttempt` counter), tracked
  separately from the host-locked case (`fallbackDueToFailure` vs.
  `lockedByHost`) so a genuinely locked host keeps noVNC up once the socket
  opens, while a failure-based fallback clears itself on reconnect. The
  banner says the desktop is unreachable rather than claiming it's locked,
  since that isn't known in this case.
- **Keep streaming when the monitor sleeps.** `StreamServer` bound a fixed
  `CGDirectDisplayID` at construction; a sleeping display disappears from
  `SCShareableContent`, so capture couldn't start and every client was
  dropped immediately — seen client-side as an endless "reconnecting". The
  capture target is now re-resolved at each capture start (original display
  if present, otherwise a virtual display identified by its stamped
  vendor/product IDs, otherwise the main display), so a collapsed session
  keeps streaming with the physical monitor off.
- **Self-relaunch as a last resort for orphaned virtual displays.**
  `WindowServer` sometimes doesn't deregister a virtual display on
  `destroy()`, so a later collapse attempt fails all 8 retries forever
  (confirmed live: 200+ failures over 93+ minutes, cleared only by quitting
  and relaunching). Adds a self-heal path that positively confirms the
  phantom display is still registered, then relaunches the app bundle to
  clear it — gated by a 10-minute crash-loop guard, scoped to slot A only
  (slot B already degrades gracefully to single-display mode).
- **Viewer: handshake timeout.** `StreamClient` could get stuck showing the
  "reconnecting" spinner forever with no retry and no error: once a WebSocket
  finished connecting, nothing ever bounded the wait for the host's first
  message (HELLO_ACK). `URLSessionWebSocketTask.receive()` has no built-in
  idle timeout, so if the host accepted the connection but then hung before
  responding (e.g. `StreamServer.startSession()` stuck inside
  `SCShareableContent.excludingDesktopWindows`, a known ScreenCaptureKit
  flakiness), `reconnectAttempt` never incremented and no backoff was ever
  scheduled — the app just sat there. `StreamClient` now arms a 10s
  handshake-timeout timer (matching the existing 10s reconnect-backoff
  ceiling and `CollapseCoordinator.restoreDelay`) when a socket opens,
  cancelled the moment any message arrives; if it fires, the attempt is
  treated as dropped and reconnect proceeds through the normal backoff.
  Doesn't change "retry forever until user disconnects" — only bounds how
  long any single attempt can hang silently.

### 0.9.7
- **Collapse failure notifications**: `CollapseCoordinator` gains an
  `onCollapseFailed` callback, fired only when a full collapse attempt fails
  (not during the cooldown window), and `StatusBarApp` surfaces it as a user
  notification. When virtual-display creation fails the message names the
  likely cause instead of failing silently.
- **`ScreenSharingChecker`**: determines whether Screen Sharing is enabled so
  the failure message can say so specifically. Uses
  `launchctl print-disabled system`, **not** `launchctl print
  system/com.apple.screensharing` — screensharingd is an on-demand
  (`type = Submitted`) job, so with Screen Sharing switched on and nobody
  connected it correctly reports `state = not running`. A `state = running`
  test therefore returns false in the service's normal resting state and would
  tell the user to enable something already enabled. Falls back to checking for
  a listener on port 5900, and returns "enabled" on any ambiguity so an
  uncertain check never produces a confidently wrong instruction.
- **Window Handoff, menu-bar window picker**: `StatusBarApp.swift`'s
  Streaming submenu gets a "Stream a Window…" entry listing every capturable
  window (`WindowList.listCapturable()`, refreshed on each menu open) —
  picking one starts a `StreamServer(source: .window(id))` on the same port
  `clamshell stream-window` defaults to, no separate logic from the CLI path.
  Shows a checkmark on the active window and a "Stop Streaming" item while
  one is running; the port persists across relaunches via `UserDefaults`
  (`windowStreamPort`) — the window ID itself isn't persisted since SCWindow
  IDs aren't stable across sessions, so nothing auto-resumes on relaunch (by
  design, matching v1's explicit-selection scope). Still no AX auto-hide or
  drag-trigger — out of scope, see PROTOCOL.md. Verified: `swift build`
  clean; `window-list` and `stream-window` still work live against a real
  window (Calendar.app) after the change; the built app launches and stays up
  with the new menu code in the launch path.
- **Window Handoff, Windows viewer client (`WindowsViewer/`,
  `ClamshellWindowViewer.exe`, WPF)**: connects to a host's window-stream (or
  display-stream) WebSocket endpoint, does the HELLO/HELLO_ACK handshake,
  decodes AVCC H.264/HEVC via a Media Foundation decoder MFT
  (`VideoDecoder.cs` — the client-side mirror of the host's `VideoEncoder.cs`:
  same sync-MFT architecture, literal GUIDs, no FFmpeg dependency), and
  renders into a `WriteableBitmap` in a native window sized to the source
  (HELLO_ACK's widthPx/heightPx, clamped to the local screen). Forwards
  INPUT_MOUSE_MOVE/INPUT_MOUSE_BUTTON/INPUT_KEY/INPUT_SCROLL back over the
  exact existing wire messages, translating Windows VK codes to macOS virtual
  key codes via a new `MacKeyMap.cs` (the inverse of the host's map of the
  same name). Verified in CI (`.github/workflows/windows-ci.yml`, a real
  `windows-latest` VM), three separate real proofs: (1) a real WebSocket
  connect + HELLO/HELLO_ACK against the real Windows host; (2) a real H.264
  clip from an independent encoder (ffmpeg) decoded through the viewer's
  actual wire-payload path (`Feed` → `Avcc.ToAnnexB` → the Media Foundation
  decoder MFT), asserting non-degenerate pixel output; (3) the real WPF
  `Application`/`Window` constructed and staying up on a real virtual
  display. **Not verified**: a real VIDEO_FRAME actually arriving over the
  wire — `WindowsServer`'s software H.264 encoder currently fails to
  initialize on this CI runner once a client connects (`E_FAIL`, a
  pre-existing bug this work discovered while writing the test, out of
  scope for this change — see PROTOCOL.md), so proof (1) only reaches
  HELLO_ACK, not a decoded frame off the wire; rendering a network-decoded
  frame into the window; input forwarding beyond matching the host's wire
  offsets by inspection; and the Mac host and this viewer running against
  each other on real hardware (no physical Windows machine in this
  environment). Also, WindowsServer has no window-capture implementation
  yet, so none of this exercises an actual *window*-cropped stream (see
  PROTOCOL.md for exactly what is and isn't covered).
- **Window Handoff, Mac host side (experimental)**:
  stream a single macOS window instead of a whole display —
  `clamshell stream-window <windowId>` — reusing v1's exact wire protocol
  (HELLO/HELLO_ACK/VIDEO_FRAME/INPUT_*) with `SCContentFilter(
  desktopIndependentWindow:)` as the capture source on its own fixed port
  (5920) instead of `basePort + index`. `StreamServer` now takes a
  `StreamSource` (`.display` or `.window`); `InputInjector` maps into either a
  display's fixed bounds or a window's live (re-queried per event) bounds.
  Explicit selection only — no AX auto-hide, no drag-trigger — v1 works
  around a real Accessibility API failure on the dev Mac (see
  `WindowHideSelfTest.swift`) by skipping AX entirely. See PROTOCOL.md
  "Window Handoff v1". Verified: live HELLO → HELLO_ACK → keyframe/delta
  VIDEO_FRAME flow over a real WebSocket against a real window (hardware
  HEVC, correct window dimensions). A menu-bar window picker and a Windows
  viewer now exist too, see above/below.
- **One universal iOS app instead of two targets**: `ClamshellViewer` and
  `ClamshellControl` are merged into a single target/scheme/app bundle
  (`ClamshellViewer`, `com.frindle.clamshell.viewer`) that branches on
  `UIDevice.current.userInterfaceIdiom` at runtime — iPad gets the full viewer
  (Display A/B, RDP, mid-session settings), iPhone gets the trackpad-only
  Control UI, both unchanged from what their separate apps did. The
  external-display scene delegate branches the same way, handing the external
  screen Display B on iPad and the single Control client on iPhone. CI now
  builds one scheme. **Distribution change**: this replaces two installable
  apps with one; the old `com.frindle.clamshell.control` bundle ID is retired
  and its saved machines/`UserDefaults` do not migrate (no release ever
  shipped the two-app layout to real users). Verified: builds and *runs* on
  both iPad and iPhone Simulator, each showing its own connect screen.
- **Manual pan+zoom & cursor-follow auto-pan (External Display Only mode, ⚠
  code-reviewed only, NOT verified rendering live — see below)**: built for
  an ultrawide (or otherwise larger/differently-shaped) Mac display viewed on
  a smaller portable monitor plugged into the iPad. The external screen can
  now render a controllable zoomed-in crop instead of shrinking the whole
  ultrawide frame to fit — two-finger drag pans, pinch zooms, both live on
  the iPad's own free screen (same status view as External Display Only
  mode) rather than the video itself, matching ClamshellControl's existing
  control-surface-on-device / video-on-external-screen split. A new "Auto-
  Follow Cursor" toggle keeps the remote mouse cursor in view automatically as
  it moves, driven by a new low-frequency **CURSOR_POS** protocol message
  (host → client, 20 Hz, throttled to skip unchanged positions) — implemented
  on both the Mac (`CGEvent` polling) and Windows (`GetCursorPos` polling)
  hosts, since cursor position isn't otherwise available to the client (it's
  baked into the captured pixels like any screen capture). A manual pan or
  pinch immediately suspends auto-follow rather than fighting it or fading
  back in after an idle timeout — see PROTOCOL.md "Cursor-follow auto-pan" for
  the full design rationale. Off the manual-pan/pinch path this is
  additive/opt-in: plain External Display Only sessions with no gestures
  behave exactly as before. **What was actually verified**: `swift build`
  and both Xcode targets build clean; a local `CGVirtualDisplay` at
  3440×1440 served correctly over the stream protocol; a raw WebSocket probe
  got its HELLO accepted by that virtual display. What was NOT verified:
  actual on-screen pan/zoom/cursor-follow rendering — blocked in this
  sandboxed environment by a TCC Screen Recording permission prompt
  (`SCStream` error -3801) that can't be granted headlessly, and no
  UI-automation tool was available to tap through the Simulator. Needs a
  human to grant Screen Recording to a local build and actually drive the
  UI (Simulator or real device) before trusting this feature.
- **RDP connection mode (ClamshellViewer, in progress)**: connect straight to
  a Windows machine's built-in RDP server, no Clamshell agent required on that
  machine. Wraps FreeRDP via a vendored XCFramework + Objective-C bridge
  (`ClamshellViewer/FreeRDPKit`); connect by importing a `.rdp` file or
  entering host/user/pass manually, saved targets with Keychain-stored
  passwords. Cross-compile and full app build verified; live-host handshake
  is not yet — see "RDP support" above.
- **External Display Only mode (iPad viewer, ⚠ code-reviewed only — see below)**:
  new toggle ("External display only (frees this screen)" — connect form,
  and in the mid-session settings sheet) makes an attached external monitor
  show the single Mac stream that would otherwise be on the iPad's own
  screen; the iPad's screen drops to a small status card ("Streaming to
  external display" + Settings/Disconnect) instead of full-screen video, so
  it's free for Home Screen / other apps / Split View while the session
  keeps running elsewhere. Off by default — existing Dual Display Mode
  behavior (Display A on the iPad + Display B external) is unchanged unless
  you opt in. If the monitor is unplugged mid-session, video falls back to
  the iPad's own screen automatically (no pause/reconnect step). Detection
  is the same `UIScreen.didConnectNotification`/`didDisconnectNotification`
  → `UIWindowScene` machinery Dual Display Mode already used; this mode just
  points the external scene at `primary` instead of a second Display B
  client and skips the Display B negotiation entirely. Verified: both Xcode
  targets (`ClamshellViewer`, `ClamshellControl`) build clean for iOS
  Simulator. Not yet exercised against a real external monitor — do that via
  Simulator's I/O → External Displays menu or a real device before relying
  on it for a live session.
- **Lock-screen fallback to browser VNC (automatic)**: the host now detects when
  the Mac's screen locks (`com.apple.screenIsLocked` / `...Unlocked`) and pushes
  it to native clients via a new `HOST_LOCK_STATE` protocol message. The iPad and
  iPhone apps show a banner over the paused video with a one-tap link to the
  browser VNC bridge (`http://<mac>:5901`), which fronts Apple's privileged
  `screensharingd` and *can* unlock a locked Mac. The banner and native video
  clear/resume automatically on unlock. See "Known limitation: the lock screen".

### 0.9.0
- **Native streaming protocol** (replaces browser VNC as the primary path):
  ScreenCaptureKit capture → VideoToolbox hardware HEVC/H.264 encode → binary
  WebSocket transport (rides a Cloudflare Tunnel as `wss://` unmodified) →
  hardware decode on the iPad/iPhone client, with mouse/trackpad, physical +
  software keyboard, system audio, and plaintext clipboard sync. Cloudflare
  Access Service Token support was added and later removed in favor of
  WARP-enrolled-device auth (see below) — see PROTOCOL.md for the wire
  format. Every display is served independently over its own connection
  (verified two simultaneous hardware encoder sessions with no fallback).
- **Windows host** (`WindowsServer/`, experimental, ⚠ compiled and
  self-tested in CI only — not run on any real Windows machine/VM yet): a
  C#/.NET console host implementing the identical wire protocol, so the
  existing iPad/iPhone apps connect to a Windows machine with zero client
  changes. DXGI Desktop Duplication capture (agnostic to virtual vs.
  physical displays — no VM-specific code), Media Foundation hardware
  encode with a software fallback for passthrough-less VMs, WASAPI loopback
  audio, `SendInput` injection. Verified via a `windows-latest` GitHub
  Actions CI job (build + a hardware-free self-test), which already caught
  one real bug (a mis-sized HELLO_ACK payload) before it ever reached a
  real machine.
- **Cloudflare Access fields removed**: the CF-Access-Client-Id/-Secret
  Service Token fields are gone from both connect screens and saved machine
  profiles — WARP-enrolled-device auth doesn't need them, and Service
  Tokens don't fit a non-browser client's login flow anyway. Cloudflare
  Access, if used at all, is now assumed to be enforced at the edge via an
  enrolled device or a policy that doesn't require app-level headers.
- **Mid-session settings (iPad + iPhone)**: a gear button beside the disconnect
  X on the streaming view opens a lightweight sheet — flip Nerd Mode live (also
  tap the quality dot to toggle it) with no reconnect, and switch to another
  saved machine without hunting through the connect form first. The connect
  screen now pre-selects and pre-fills the most-recently-used saved machine on
  launch (one Connect press reuses it; it does not auto-connect).
- **Known-limitation note — the lock screen**: documented that the native
  streaming path very likely does not survive an idle/auto-locked screen
  (capture freezes; `CGEventPost` can't type the unlock password past secure
  event input), a settings tradeoff like the FileVault one. See "Known
  limitation: the lock screen" under Native streaming.
- **Native streaming from the menu bar**: a new "Native Streaming" toggle runs
  the stream servers in-process (same `StreamFleet` the CLI `stream` command
  uses), persisted and auto-restored on launch like Web Access / Start at
  Login — no terminal needed. CLI `stream` / `stream-selftest` still work.
- **Diagnostics… window**: Screen Recording / Accessibility permission status,
  hardware-encoder availability, per-display native-stream client counts, and
  Disconnect All Clients / Restart Streaming actions.
- **QR pairing + saved machines** (⚠ untested on real hardware): "Show Pairing
  QR Code…" renders the Mac's connection info (host + optional Cloudflare
  Access token) as a `clamshell://pair` QR via Core Image; the iPad/iPhone
  connect screens gain a "Scan QR to Pair" button (AVFoundation, no third-party
  library) and a "Saved Machines" list (select / add / delete). Format is
  documented in PROTOCOL.md.
- **Connection-quality indicator + Nerd Mode**: the host reports its live
  adaptive bitrate (new STREAM_STATUS message); the clients show an
  unobtrusive colored dot (green/yellow/orange) beside the software-encoding
  banner, expandable via an opt-in "Nerd Mode" toggle into a codec /
  resolution / HW-SW / Mbps readout.
- **Human-readable connection errors**: dropped/rejected connections now
  surface a specific on-screen reason (unreachable host vs. Cloudflare Access
  rejection vs. wrong URL vs. timeout) while auto-reconnect keeps retrying,
  instead of spinning silently on "connecting".
- **Display B sized to the real external monitor**: the iPad viewer now reports
  its attached monitor's pixel size on the primary stream connection, so the
  Mac sizes Display B to it instead of the fixed preset.
- **Auto-sized virtual display for native streaming** (⚠ untested on real
  hardware): the iPad/iPhone client reports its actual pixel resolution in
  the stream HELLO handshake (and mid-session via a new CLIENT_DISPLAYS
  message), and the Mac auto-collapses to a virtual display of exactly that
  size — no manual "Remote Screen Size" pick needed for native-stream
  sessions. The menu preset remains the fallback/override for the VNC/browser
  path (which can't report resolution) and for Sunshine (which keeps its
  prep-command env-var sizing). The collapse restores 15s after the last
  client disconnects; `Clamshell stream` now re-enumerates displays on
  topology changes so the collapse-created virtual display(s) take over the
  stream ports.
- **Auto-detect dual display** (⚠ untested on real hardware): an iPad viewer
  with an external monitor attached reports the second surface, and the Mac
  automatically collapses in dual display mode (single when it's unplugged) —
  new "Auto-Detect Dual Display (native stream)" menu toggle, default on;
  turning it off restores the purely manual Dual Display Mode behavior. The
  browser/VNC dual path stays manual (a browser can't report this).
- **Multi-select "Listen On"**: the Web Access interface picker is now a real
  multi-select — check any set of interfaces (e.g. Ethernet + Tailscale but
  not Wi-Fi), one listener per selected address; "All Interfaces" clears the
  selection. The old single-choice setting migrates automatically.
- **CI-built signed releases restored**: pushing a `v*` tag again builds and
  code-signs the DMG in GitHub Actions, using the stable "Clamshell Dev"
  identity from repo secrets (imported into a temp keychain — no
  trust-settings step, which blocks headlessly on macOS 15 runners), verifies
  `Authority=Clamshell Dev` before publishing, and attaches the DMG to the
  release. Same identity as local builds, so self-update across CI/local DMGs
  keeps TCC grants.
- **Drag-to-Applications DMG**: the DMG now opens to a laid-out Finder window
  with Clamshell.app next to an Applications shortcut. The app is re-signed
  inside the DMG after layout (Finder metadata otherwise breaks
  `codesign --verify --strict`, which the self-updater runs).
- **Stable local dev signing**: `./dev-build.sh` runs the debug build and
  signs `.build/debug/Clamshell` with "Clamshell Dev" when present, so TCC
  (Accessibility) grants survive rebuilds instead of re-prompting every launch.
- **Self-updater fix**: signing-identity check now reads `codesign -dvv`
  (the `Authority=` line isn't emitted at `-dv`), so self-signed builds match
  correctly instead of always reading as ad-hoc.
- **Adaptive bitrate** (⚠ untested on real networks): the stream host now
  reacts to send-queue congestion by halving the encoder bitrate (floor
  2 Mbps) and stepping back up 25% after 5 s healthy (ceiling 20 Mbps), so a
  constrained link (tunnel, hotel wifi, cellular) degrades quality instead of
  stuttering. Scheme documented in PROTOCOL.md.
- **Software-encode fallback, loudly surfaced**: with no hardware HEVC/H.264
  encoder the host now falls back to software encoding instead of refusing to
  start. The state is logged, carried in HELLO_ACK (new trailing flags byte),
  and both iOS clients show a persistent warning banner while streaming from
  a software-encoding host.
- **Unattended-reboot readiness**: new "Check Reboot Readiness…" menu item
  (and `Clamshell reboot-readiness` CLI, usable over SSH) reports whether the
  Mac will power back on and be remotely reachable after a power outage or
  update reboot — checks `pmset autorestart`, FileVault, Screen Sharing, and
  the login item, with a go/no-go verdict per scenario. New README section
  "Surviving an unattended reboot" documents the FileVault power-outage wall
  and the settings only the user can change. No new automation — these are all
  privileged/physical decisions Clamshell surfaces rather than makes.
- **ClamshellControl** (⚠ untested on real hardware): new iPhone target —
  external monitor is the only video output (user-picked Mac display),
  phone screen is a relative-movement trackpad + software-keyboard toggle.
  Shares the entire protocol client with the iPad viewer.

### 0.8.0
- **Virtual display robustness**: HiDPI mode is now verified and enforced
  after creation (re-asserted every second for 6s in case macOS reverts to
  1x or restores a stale saved mode); creation retries up to 8 times when
  WindowServer still holds a stale display registration (quick relaunch
  after a crash); a termination handler logs system-side display death and
  keeps internal state accurate.
- **Clipboard bridge** (⚠ untested on real hardware): `GET`/`POST
  /clipboard` on the web server sync the Mac clipboard with the browser —
  pulled on page focus, pushed when the page is hidden. Requires a secure
  context (HTTPS tunnel or localhost); over plain LAN HTTP the browser
  clipboard API is unavailable and the script no-ops. Every request must
  carry a token, as `?token=<secret>` or an `Authorization: Bearer
  <secret>` header, and it has to be the whole token. The pages the server
  hands out carry it, so browser sync needs no setup. Clamshell makes the
  token the first time it runs and keeps it
  (`defaults read com.frindle.clamshell clipboardToken`). Set your own with
  `defaults write com.frindle.clamshell clipboardToken <secret>`, or delete
  the key to get a new one, then relaunch Clamshell. The token keeps out
  what never loaded a Clamshell page, such as another website open in the
  same browser. It does not keep out anyone who can load a page from the
  web server, so the web server still needs the network controls it needed
  before.
- **Sunshine disconnect fix** (⚠ untested on real hardware): Sunshine's
  `serverinfo` BUSY state only means the streaming app is running, not
  that a client is attached, so it kept Clamshell collapsed forever after
  a normal Moonlight disconnect. It's now arm-only: a rising edge still
  triggers collapse, but sustained BUSY no longer holds the session open.
  Prep-command collapses now suppress the poll-driven restore until the
  matching restore command, so event-driven Sunshine setups keep their
  full-stream collapse.

### 0.7.0
- **Dual Display Mode** (⚠ untested — built ahead of the target Mac mini
  being set up): a second virtual display positioned side-by-side with the
  first, plus per-display browser views at `/display-a` and `/display-b`
  (noVNC core with a cropped viewport; `/` becomes a picker while dual mode
  is on). New menu items: "Dual Display Mode (two virtual screens)" toggle
  and "External Monitor Size (Display B)" preset picker. Manual toggle only
  for now — not auto-triggered by remote sessions.

### 0.6.1
- `Clamshell collapse` accepts client pixel dimensions — wire Sunshine's
  env vars into the prep command for automatic per-device resolution:
  `sh -c '/Applications/Clamshell.app/Contents/MacOS/Clamshell collapse "$SUNSHINE_CLIENT_WIDTH" "$SUNSHINE_CLIENT_HEIGHT"'`
  (undo stays `... restore`). Falls back to the menu preset when absent.

### 0.6.0
- **Automatic updates**: releases are signed with a stable identity
  (local `Clamshell Dev` certificate; built/released from a trusted Mac —
  macOS 15 CI runners can't trust self-signed certs), and the app
  self-updates — downloads the latest
  DMG, verifies the signing identity matches (so TCC grants survive),
  swaps the bundle, and relaunches. Auto-installs only when idle (never
  mid-session); otherwise the menu shows "Install Update".


### 0.5.1
- `Clamshell collapse` / `Clamshell restore` CLI commands signal the running
  app — wire them into Sunshine's per-app prep commands (do/undo) for
  instant, event-driven collapse instead of the 2s detection poll:
  `do: /Applications/Clamshell.app/Contents/MacOS/Clamshell collapse`,
  `undo: ... restore`.


### 0.5.0
- Sunshine (Moonlight) session detection via the unauthenticated
  `serverinfo` endpoint — streaming sessions trigger collapse/restore like
  VNC/Jump/browser sessions.
- `package.sh` signs with a local `Clamshell Dev` certificate when present,
  keeping TCC grants (Accessibility) stable across updates; falls back to
  ad-hoc.


### 0.4.1
- Cloudflare Tunnel support: behind an HTTPS proxy the client uses
  same-origin `wss://` (path `/websockify`) instead of the raw :5902 port.
  README documents the ingress config.


### 0.4.0
- Web Access URLs show the Mac's LAN IP instead of its hostname.
- "Listen On" picker when the Mac has multiple LAN IPs — bind the web
  server to a specific interface or all of them.


### 0.3.0
- App icon (laptop).
- Update-available check against GitHub releases (menu item when newer).
- iPad mini screen-size preset.
- Menu re-checks Accessibility permission on every open, with a hint that
  macOS requires quitting/reopening after granting.


### 0.2.0
- Browser-based remote desktop: vendored noVNC served at `http://<mac>:5901`
  with a WebSocket→VNC bridge; browser sessions trigger collapse/restore.
- Menu toggle for Web Access (persisted).

### 0.1.0
- Initial release: virtual display creation, mirror-based collapse,
  AX window snapshot/restore, VNC + Jump Desktop detection, menu bar app
  with auto mode and resolution presets.
- Display-sleep prevention while a remote session is active.
- Optional "mute speakers while remote" toggle.
- Start at Login toggle (when running as .app).
- File log at `~/Library/Logs/Clamshell.log` (menu: Open Log File).
- `package.sh` + tag-triggered release workflow building the .app/.dmg.
