#!/usr/bin/env bash
# Publishes a release on GitHub: checks, builds, packages, tags and uploads the DMG the in-app
# updater installs.
#
# usage: scripts/release.sh [new-version]
#   With a version (e.g. 0.6.0): writes it to VERSION and commits that first.
#   Without: releases the version already in VERSION.
#
# Before running it, move the notes under "## [Unreleased]" in CHANGELOG.md to a
# "## [x.y.z] - date" section; those notes become the release description.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail() { echo "release: $*" >&2; exit 1; }

[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
[ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || fail "release from main"
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "main is not in sync with origin/main"
command -v gh >/dev/null || fail "needs the GitHub CLI (gh)"

if [ -n "${1:-}" ]; then
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must look like 1.2.3"
    if [ "$(tr -d '[:space:]' < VERSION)" != "$1" ]; then
        echo "$1" > VERSION
        git add VERSION
        git commit -qm "chore(release): $1"
    fi
fi
version="$(tr -d '[:space:]' < VERSION)"
tag="v$version"

git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "$tag already exists"
grep -q "^## \[$version\]" CHANGELOG.md || fail "CHANGELOG.md has no \"## [$version]\" section"

# Release notes: that version's changelog section.
notes="$(mktemp)"
trap 'rm -f "$notes"' EXIT
awk -v v="$version" '
    $0 ~ "^## \\[" v "\\]" { on = 1; next }
    on && /^## \[/ { exit }
    on && /^\[[^]]+\]: / { exit }
    on { print }
' CHANGELOG.md > "$notes"
cat >> "$notes" <<'EOF'

### Install
Open the DMG and drag remoteapps to Applications. The app is not notarized by Apple, so the first
time, right-click it and choose Open (or run `xattr -dr com.apple.quarantine /Applications/remoteapps.app`).
Then follow the setup in the README. Earlier installs update themselves from the app menu.
EOF

# Public builds are signed ad-hoc: a personal certificate would put its owner's name and email
# in every download. Set REMOTEAPPS_SIGN_ID to sign with a certificate meant for distribution.
REMOTEAPPS_SIGN_ID="${REMOTEAPPS_SIGN_ID:--}" scripts/build-app.sh --no-install
build/remoteapps.app/Contents/MacOS/PstscAgent --self-test
built="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' build/remoteapps.app/Contents/Info.plist)"
[ "$built" = "$version" ] || fail "built app says $built, expected $version"
codesign --verify --deep --strict build/remoteapps.app

scripts/package-release.sh "$version"
dmg="build/remoteapps-$version-macos-arm64.dmg"
zip="build/remoteapps-$version-macos-arm64.zip"

git tag -a "$tag" -m "remoteapps $version"
git push -q origin main "$tag"
gh release create "$tag" "$dmg" "$zip" --title "remoteapps $version" --notes-file "$notes" --verify-tag
echo "Released $tag"
