#!/bin/bash
# Builds kkguai.app (release) with its Dock icon and bundled FreeRDP/OpenSSL, and installs it to
# /Applications. Pin this app in the Dock instead of the bare PstscAgent binary: a bare binary
# shows the generic "exec" icon whenever kkguai is not running.
# Usage: scripts/build-app.sh [--no-install]
set -euo pipefail

cd "$(dirname "$0")/.."
# Every interface string must have its translations before anything is built.
python3 scripts/check-localization.py
deps="build/deps/freerdp"
[ -f "$deps/lib/libfreerdp3.3.dylib" ] || scripts/build-freerdp.sh
swift build -c release
bin="$(swift build -c release --show-bin-path)"

app="build/kkguai.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/PstscAgent" "$bin/PstscDockProxy" "$app/Contents/MacOS/"

# Bundle FreeRDP and OpenSSL; every reference between them goes through @rpath.
frameworks="$app/Contents/Frameworks"
mkdir -p "$frameworks"
# Each name is the install name the binaries link against; cp -L follows the versioned symlink.
for dst in libfreerdp3.3.dylib libfreerdp-client3.3.dylib libwinpr3.3.dylib libssl.3.dylib libcrypto.3.dylib; do
    cp -L "$deps/lib/$dst" "$frameworks/$dst"
    chmod u+w "$frameworks/$dst"
    install_name_tool -id "@rpath/$dst" "$frameworks/$dst" 2>/dev/null
done
# The development rpath points into this checkout; the app only uses Contents/Frameworks.
install_name_tool -delete_rpath "$PWD/$deps/lib" "$app/Contents/MacOS/PstscAgent"
cp "$deps/../FreeRDP-"*/LICENSE "$app/Contents/Resources/LICENSE-FreeRDP.txt"
cp "$deps/../openssl-"*/LICENSE.txt "$app/Contents/Resources/LICENSE-OpenSSL.txt"
# The first-run guide reveals this in Finder so it can be copied to the Windows PC.
cp remote/enable-remoteapp.reg "$app/Contents/Resources/"
# Interface translations: one <language>.lproj/Localizable.strings per language.
xcrun xcstringstool compile Resources/Localizable.xcstrings --output-directory "$app/Contents/Resources" >/dev/null

iconset="build/AppIcon.iconset"
rm -rf "$iconset"
"$bin/PstscAgent" --write-iconset "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$iconset"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>kkguai</string>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>kkguai</string>
	<key>CFBundleIdentifier</key><string>com.pstsc.agent</string>
	<key>CFBundleExecutable</key><string>PstscAgent</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.4.0</string>
	<key>CFBundleVersion</key><string>18</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# A stable identity matters: an ad-hoc signature changes with every build, so macOS treats each
# rebuild as a new app and asks for the login password before handing over the saved RDP password.
# With a fixed certificate the Keychain "Always Allow" answer keeps working across builds.
# Picks, in order: KKGUAI_SIGN_ID, a "kkguai Self-Signed" certificate, the first Apple Development
# certificate (a free Apple ID in Xcode gives one), and ad-hoc as a last resort.
identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if [ -n "${KKGUAI_SIGN_ID:-}" ]; then
    SIGN_ID="$KKGUAI_SIGN_ID"
elif grep -qF "kkguai Self-Signed" <<<"$identities"; then
    SIGN_ID="kkguai Self-Signed"
elif dev_id="$(grep -o '"Apple Development: [^"]*"' <<<"$identities" | head -1 | tr -d '"')" && [ -n "$dev_id" ]; then
    SIGN_ID="$dev_id"
else
    SIGN_ID="-"
    echo "warning: no signing certificate found; signing ad-hoc, so macOS will ask again for the" >&2
    echo "         saved password after every rebuild. Sign in to Xcode with an Apple ID to fix this." >&2
fi
echo "Signing with: $SIGN_ID"

codesign --force --sign "$SIGN_ID" "$frameworks"/*.dylib >/dev/null
codesign --force --sign "$SIGN_ID" "$app" >/dev/null

[ "${1:-}" = "--no-install" ] && { echo "Built: $app"; exit 0; }
rm -rf "/Applications/kkguai.app"
cp -R "$app" "/Applications/kkguai.app"
echo "Installed: /Applications/kkguai.app"
