# Changelog

All notable changes to remoteapps. Versions follow [Semantic Versioning](https://semver.org);
the version lives in the `VERSION` file and `scripts/release.sh` publishes it.

## [Unreleased]

## [0.5.0] - 2026-12-10

The first release of the fork, renamed from kkguai to remoteapps.

### Added
- New app icon and the name remoteapps; settings, saved passwords and launchers from kkguai
  move over on first launch.
- Connection window with a list of saved PCs, "Remember password" and "Connect when remoteapps
  opens".
- Settings window (⌘,): live or outline window resizing, smooth video, Retina or standard
  resolution, and a performance log for troubleshooting.
- Smooth video: H.264 streaming, decoded by the Mac's video hardware (VideoToolbox), with
  OpenH264 as a fallback. `remote/smooth-video.reg` lets Windows send up to 60 frames a second.
- Windows resize live while you drag, falling back to an outline on slow connections.
- Drag a window to the top of a screen (the menu bar strip) to maximize it; drag a maximized
  window to restore it.
- UAC prompts and the lock screen are shown, so they can be answered.
- Program icons are kept in their Dock apps, so the Dock no longer flickers when a program opens
  or closes.

### Changed
- English interface first, with Japanese, Korean and Simplified Chinese translations.
- Remote windows are drawn on the GPU (IOSurface), with real transparency for menus and shadows.
- Trackpad scrolling moves at Mac speed.

### Fixed
- Black frames around Chrome menus, popups and rounded Windows 11 windows, and their flicker
  when they open.
- Cursor size and click point on Retina displays.
- Windows jumping or resizing on their own, and resizing from any edge, maximized windows too.
- Menu bar menu items piling up, and a menu that sometimes did not open.
- Saved passwords asking for the Keychain again after every update.
- Menus, dropdowns and tooltips redrawing only a few times a second.
- Fast scroll flicks being cut short.

[Unreleased]: https://github.com/Antoinenz/remoteapps-mac/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/Antoinenz/remoteapps-mac/releases/tag/v0.5.0
