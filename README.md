<div align="center">

<img src="assets/logo.png" width="112" height="112" alt="remoteapps icon" />

# remoteapps

**Windows programs as real Mac windows, over Remote Desktop. Swift + FreeRDP.**

remoteapps connects to a Windows PC you already have and shows each program in its own Mac
window, with its own Dock icon and ⌘Tab entry. No virtual machine, no full-screen remote desktop.

</div>

## What it does

- One Mac window per Windows program, sharp on Retina screens
- A Dock icon per program, and launchers in Launchpad and Spotlight (`~/Applications/remoteapps`)
- A Start menu of the PC's programs, and ⌥Space to search programs and commands
- Windows cursors, clipboard text both ways, Mac input methods (Chinese, Japanese, Korean)
- Multiple displays: the Mac's layout is sent to the PC, windows can move between screens
- Smooth video: H.264 streaming decoded by the Mac's video hardware, up to 60 frames a second
- Live window resizing, or an outline on slow connections
- Saved PCs, passwords kept in the Mac Keychain, PCs found on the network and on Tailscale
- Reconnects on its own; the menu bar icon shows the connection
- Desktop mode, for the whole Windows desktop in one window

## Set up the Windows PC

You need Windows 10 or 11 **Pro** or Enterprise (Home can't accept remote desktop connections).

1. Turn on Remote Desktop (Settings → System → Remote Desktop), or in an administrator PowerShell:

   ```powershell
   Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
   Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752'
   ```

2. Import [`remote/enable-remoteapp.reg`](remote/enable-remoteapp.reg) as an administrator, then
   restart Windows. It lets any program open as a RemoteApp window; without it, programs may not start.
3. Optional: [`remote/single-session.reg`](remote/single-session.reg) keeps one session per account.
4. Optional: [`remote/smooth-video.reg`](remote/smooth-video.reg) allows 60 frames a second (Windows
   sends 30 by default) and uses the graphics card to encode video. Restart Windows after it.

The Mac and the PC must be on the same network, or reachable through a VPN such as Tailscale.
Don't open port 3389 to the internet.

## Install on the Mac

macOS 14 or later, Apple Silicon. Download the DMG from
[Releases](https://github.com/Antoinenz/remoteapps-mac/releases/latest) and drag remoteapps to
Applications. It isn't notarized by Apple, so the first time, right-click it and choose Open.
After that it updates itself (remoteapps → Check for Updates…).

Or build it yourself:

```bash
git clone https://github.com/Antoinenz/remoteapps-mac.git
cd remoteapps-mac
scripts/build-app.sh                # builds and installs /Applications/remoteapps.app
scripts/build-app.sh --no-install   # builds build/remoteapps.app only
```

You need the Xcode command line tools. The first build also compiles FreeRDP and OpenSSL into
`build/deps/` (a few minutes). Builds are signed with your Apple Development certificate if you
have one (sign in to Xcode with any Apple ID), so the Keychain keeps trusting the app after each rebuild.

Then open remoteapps, enter the PC's address, user name and password, and pick programs from the Start menu.

## Troubleshooting

See [docs/troubleshooting.md](docs/troubleshooting.md). Logs are in `~/Library/Logs/remoteapps/`,
and **Save Diagnostics…** in the app menu packs them up (no passwords). Report problems with
**Report an Issue…**, or on [GitHub](https://github.com/Antoinenz/remoteapps-mac/issues).

## Releases

Changes are listed in [CHANGELOG.md](CHANGELOG.md). To publish one, move the notes under a new
version heading there and run `scripts/release.sh 1.2.3`: it builds, checks, tags and uploads the
DMG the in-app updater installs. The version lives in `VERSION`; the build number is the commit
count.

## Credits

remoteapps is a fork of [kkguai](https://github.com/kkguai666/kkguai), which grew out of
[Pstsc](https://github.com/D-opamin-e/pstsc). Both are MIT licensed; thanks to their authors.
The RDP work is done by [FreeRDP](https://github.com/FreeRDP/FreeRDP) (Apache 2.0) and
[OpenSSL](https://www.openssl.org) (Apache 2.0), and video is decoded with
Apple's VideoToolbox, falling back to [OpenH264](https://github.com/cisco/openh264) (BSD).

## License

[MIT](LICENSE)
