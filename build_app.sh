#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET_ARCH="${1:-universal}"
case "$TARGET_ARCH" in
  arm64|x86_64|universal) ;;
  *)
    echo "Usage: EDITION=ark|public|test $0 [arm64|x86_64|universal]" >&2
    exit 2
    ;;
esac
# Which newsroom setup to bundle. Ark keeps com.kevin.hearye, so installed
# copies keep their watch list and LaunchAgent; Public is the free download.
EDITION="${EDITION:-ark}"
case "$EDITION" in
  ark)    EDITION_DIR="$SCRIPT_DIR/Editions/Ark";    BUNDLE_ID="com.kevin.hearye" ;;
  public) EDITION_DIR="$SCRIPT_DIR/Editions/Public"; BUNDLE_ID="com.kevinhessel.hearye" ;;
  # A copy for trying a branch beside the installed app: the Ark edition's
  # behavior with its own name, bundle ID, settings and watch list, and no
  # update checks.
  test)   EDITION_DIR="$SCRIPT_DIR/Editions/Test";   BUNDLE_ID="com.kevin.hearye.test" ;;
  *) echo "EDITION must be ark, public or test" >&2; exit 2 ;;
esac
# Built outside the cloud-synced source tree: Dropbox rewrites files inside a
# bundle and breaks its code seal, and a launchable copy left here is what
# people end up double-clicking.
APP_DIR="${HEARYE_BUILD_DIR:-/private/tmp/hearye-build}/HearYe.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE_DIR="${TMPDIR:-/private/tmp}/public-meeting-audio-downloader-swift-modules"
BUILD_DIR="${HEARYE_BUILD_DIR:-/private/tmp/hearye-build}"
ARM_MODULE_CACHE_DIR="$BUILD_DIR/arm-modules"
X86_MODULE_CACHE_DIR="$BUILD_DIR/x86-modules"

mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
mkdir -p "$BUILD_DIR" "$ARM_MODULE_CACHE_DIR" "$X86_MODULE_CACHE_DIR"
build_target() {
  local arch="$1"
  local module_cache="$2"
  swiftc \
    -parse-as-library \
    -target "$arch-apple-macosx13.0" \
    -module-cache-path "$module_cache" \
    -O \
    -framework SwiftUI \
    -framework AppKit \
    -o "$BUILD_DIR/HearYe-$arch" \
    "$SCRIPT_DIR/MeetingAudioDownloader.swift" \
    "$SCRIPT_DIR/NewsroomKit.swift" \
    "$SCRIPT_DIR/EngineUpdater.swift" \
    "$SCRIPT_DIR/MacWhisper.swift" \
    "$SCRIPT_DIR/Recordings.swift"
}

case "$TARGET_ARCH" in
  arm64)
    build_target arm64 "$ARM_MODULE_CACHE_DIR"
    cp "$BUILD_DIR/HearYe-arm64" "$MACOS_DIR/HearYe"
    ;;
  x86_64)
    build_target x86_64 "$X86_MODULE_CACHE_DIR"
    cp "$BUILD_DIR/HearYe-x86_64" "$MACOS_DIR/HearYe"
    ;;
  universal)
    build_target arm64 "$ARM_MODULE_CACHE_DIR"
    build_target x86_64 "$X86_MODULE_CACHE_DIR"
    lipo -create "$BUILD_DIR/HearYe-arm64" "$BUILD_DIR/HearYe-x86_64" -output "$MACOS_DIR/HearYe"
    ;;
esac

cp "$SCRIPT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$CONTENTS_DIR/Info.plist"
if [[ "$EDITION" == test ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleName HearYe Test" -c "Set :CFBundleDisplayName HearYe Test" "$CONTENTS_DIR/Info.plist"
fi
for key in NewsroomEdition NewsroomProjectURL NewsroomRepoURL NewsroomUpdateFeed NewsroomSupportEmail NewsroomUpdateToken; do
  val="$(/usr/libexec/PlistBuddy -c "Print :$key" "$EDITION_DIR/Edition.plist" 2>/dev/null || true)"
  /usr/libexec/PlistBuddy -c "Delete :$key" "$CONTENTS_DIR/Info.plist" 2>/dev/null || true
  # A private release repo's read-only token lives in the Keychain, never in the source tree.
  if [[ "$key" == NewsroomUpdateToken && -n "$val" ]]; then
    val="$(security find-generic-password -s "$val" -w 2>/dev/null || true)"
    [[ -z "$val" ]] && echo "warning: no Keychain token for updates; this build can't update itself" >&2
  fi
  /usr/libexec/PlistBuddy -c "Add :$key string $val" "$CONTENTS_DIR/Info.plist"
done
cp "$EDITION_DIR/Sources.json" "$RESOURCES_DIR/Sources.json"
for f in Help.html WhatsNew.txt; do
  [[ -f "$SCRIPT_DIR/Resources/$f" ]] && cp "$SCRIPT_DIR/Resources/$f" "$RESOURCES_DIR/$f"
done
cp "$SCRIPT_DIR/THIRD_PARTY_NOTICES.md" "$RESOURCES_DIR/THIRD_PARTY_NOTICES.txt"
cp "$SCRIPT_DIR/HearYe.icns" "$RESOURCES_DIR/HearYe.icns"
chmod +x "$MACOS_DIR/HearYe"
echo "Built: $APP_DIR ($EDITION edition, $BUNDLE_ID)"
