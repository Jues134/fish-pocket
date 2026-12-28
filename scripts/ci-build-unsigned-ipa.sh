#!/usr/bin/env bash
# retry 2: trigger a fresh run for macOS runner allocation
# CI helper: build an unencrypted (unsigned) arm64 Fish Pocket IPA for self-use,
# e.g. installing on iDroid. Run on a macOS runner with Xcode 27 and Node 24.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

echo "::group::Fetch dependencies"
[ -d "$root/vendor/nodejs-mobile/rooted" ] || bash scripts/fetch-nodejs-mobile.sh
[ -d "$root/vendor/python/rooted" ] || bash scripts/fetch-python.sh
[ -d "$root/vendor/python-packages/iphoneos" ] || bash scripts/fetch-python-packages.sh
[ -d "$root/vendor/libgit2/Libgit2.xcframework" ] || bash scripts/build-libgit2.sh
[ -d "$root/vendor/ffmpeg/FFmpeg.xcframework" ] || bash scripts/fetch-ffmpeg.sh
echo "::endgroup::"

echo "::group::Assemble engine"
bash scripts/check-root-imports.sh
bash scripts/build-engine.sh
echo "::endgroup::"

echo "::group::Generate Xcode project"
command -v xcodegen >/dev/null || brew install xcodegen
(cd app && xcodegen generate --quiet)
echo "::endgroup::"

echo "::group::Build unsigned device app"
APP="$root/app/build/DerivedData/Build/Products/Release-iphoneos/DshIOS.app"
rm -rf "$root/app/build/DerivedData"
(
  cd "$root/app"
  xcodebuild -project DshIOS.xcodeproj -scheme DshIOS \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build/DerivedData \
    -skipPackagePluginValidation \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    FISH_POCKET_CONTENT_PRODUCER="selfbuild" \
    build -quiet
)
test -d "$APP"
echo "::endgroup::"

echo "::group::Package unsigned IPA"
rm -rf "$root/build/ipa" && mkdir -p "$root/build/ipa/Payload"
cp -R "$APP" "$root/build/ipa/Payload/DshIOS.app"
(cd "$root/build/ipa" && zip -qry "$root/build/FishPocket-unsigned.ipa" Payload)
ls -lh "$root/build/FishPocket-unsigned.ipa"
if otool -l "$root/build/ipa/Payload/DshIOS.app/DshIOS" | grep -A4 LC_ENCRYPTION_INFO | grep -q 'cryptid 1'; then
  echo "error: built binary is encrypted" >&2
  exit 1
fi
echo "unencrypted check: ok"
shasum -a 256 "$root/build/FishPocket-unsigned.ipa"
echo "::endgroup::"
