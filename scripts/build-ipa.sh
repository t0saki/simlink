#!/usr/bin/env bash
# Builds an UNSIGNED Simlink.ipa (Release) for attaching to a GitHub Release.
#
#   scripts/build-ipa.sh [--version X.Y.Z] [--build N] [--output DIR]
#
# Produces in DIR (default ios/build/release, git-ignored):
#   Simlink-<version>-unsigned.ipa         Payload/Simlink.app, no signature
#   Simlink-<version>-unsigned.ipa.sha256
#   Simlink.entitlements                   what a re-signer gives the app
#   SimlinkNotificationService.entitlements  ... and the embedded extension
# and keeps the derived data, archive and xcodebuild log in DIR/work.
#
# The build never uses a personal signing setup: ios/Config/Local.xcconfig is
# overridden on the command line (no team, the committed bundle id), and the
# result is checked for a provisioning profile, a code signature directory and
# the team id from Local.xcconfig. See docs/release.md for re-signing.
set -euo pipefail

usage() {
  sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

die() {
  echo "build-ipa: $*" >&2
  exit 1
}

# Value of KEY in an xcconfig file (last assignment wins, comments ignored).
xcconfig_value() {
  local key=$1 file=$2
  sed -nE "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*([^/[:space:]]*)[[:space:]]*(\/\/.*)?$/\1/p" "$file" | tail -n 1
}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IOS="$ROOT/ios"
BASE_XCCONFIG="$IOS/Config/Base.xcconfig"
LOCAL_XCCONFIG="$IOS/Config/Local.xcconfig"

VERSION=""
BUILD=""
OUTPUT="$IOS/build/release"

while [[ $# -gt 0 ]]; do
  case $1 in
    --version) [[ $# -ge 2 ]] || die "--version needs a value"; VERSION=$2; shift 2 ;;
    --build) [[ $# -ge 2 ]] || die "--build needs a value"; BUILD=$2; shift 2 ;;
    --output) [[ $# -ge 2 ]] || die "--output needs a value"; OUTPUT=$2; shift 2 ;;
    -h | --help) usage 0 ;;
    *) echo "build-ipa: unknown argument: $1" >&2; usage 2 ;;
  esac
done

command -v xcodegen >/dev/null || die "xcodegen not found (brew install xcodegen)"
command -v xcodebuild >/dev/null || die "xcodebuild not found"

# Defaults come from the committed Base.xcconfig, never from Local.xcconfig.
BUNDLE_ID=$(xcconfig_value SIMLINK_BUNDLE_ID "$BASE_XCCONFIG")
[[ -n $BUNDLE_ID ]] || die "SIMLINK_BUNDLE_ID not found in $BASE_XCCONFIG"
[[ -n $VERSION ]] || VERSION=$(xcconfig_value MARKETING_VERSION "$BASE_XCCONFIG")
[[ -n $BUILD ]] || BUILD=$(xcconfig_value CURRENT_PROJECT_VERSION "$BASE_XCCONFIG")

# VERSION may carry a suffix ("1.2.0-rc1", "0.1.0-dev") for the file name;
# CFBundleShortVersionString only gets the numeric part.
[[ $VERSION =~ ^[0-9]+(\.[0-9]+){0,2}(-[0-9A-Za-z.]+)?$ ]] ||
  die "version must look like 1.2.3 or 1.2.3-suffix, got '$VERSION'"
[[ $BUILD =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "build must look like 42 or 42.1, got '$BUILD'"
MARKETING_VERSION=${VERSION%%-*}

mkdir -p "$OUTPUT"
OUTPUT=$(cd "$OUTPUT" && pwd)
WORK="$OUTPUT/work"
DERIVED="$WORK/DerivedData"
ARCHIVE="$WORK/Simlink.xcarchive"
LOG="$WORK/xcodebuild-archive.log"
STAGE="$WORK/ipa"
IPA_NAME="Simlink-$VERSION-unsigned.ipa"
IPA="$OUTPUT/$IPA_NAME"

rm -rf "$ARCHIVE" "$STAGE" "$IPA" "$IPA.sha256"
mkdir -p "$WORK"

echo "build-ipa: version $VERSION (CFBundleShortVersionString $MARKETING_VERSION), build $BUILD, bundle id $BUNDLE_ID"
echo "build-ipa: $(xcodebuild -version | tr '\n' ' ')"

(cd "$IOS" && xcodegen generate --quiet)

# The generated project has no Package.resolved of its own; start from the
# package's pins so CI builds the same dependency versions as the tests.
WS_RESOLVED="$IOS/Simlink.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
PKG_RESOLVED="$IOS/Packages/SimlinkKit/Package.resolved"
if [[ ! -f $WS_RESOLVED && -f $PKG_RESOLVED ]]; then
  mkdir -p "$(dirname "$WS_RESOLVED")"
  cp "$PKG_RESOLVED" "$WS_RESOLVED"
fi

echo "build-ipa: archiving (log: $LOG)"
# Signing off for every target. DEVELOPMENT_TEAM and SIMLINK_BUNDLE_ID are set
# here so a developer's Local.xcconfig (#include? in Base.xcconfig) cannot
# leak into the build: command-line settings win over every xcconfig.
if ! xcodebuild archive \
  -project "$IOS/Simlink.xcodeproj" \
  -scheme Simlink \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED" \
  -archivePath "$ARCHIVE" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  SIMLINK_BUNDLE_ID="$BUNDLE_ID" \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD" \
  >"$LOG" 2>&1; then
  echo "build-ipa: xcodebuild archive failed; last lines of $LOG:" >&2
  tail -n 60 "$LOG" >&2
  exit 1
fi

APP="$ARCHIVE/Products/Applications/Simlink.app"
[[ -d $APP ]] || die "archive has no Products/Applications/Simlink.app"
[[ -d $APP/PlugIns/SimlinkNotificationService.appex ]] || die "notification service extension is not embedded"

# Signing must really have been off: no profile, no signature directory.
signed=$(find "$APP" \( -name embedded.mobileprovision -o -name _CodeSignature \) -print)
if [[ -n $signed ]]; then
  echo "build-ipa: the archive is signed, expected an unsigned build:" >&2
  echo "$signed" >&2
  exit 1
fi

mkdir -p "$STAGE/Payload"
ditto "$APP" "$STAGE/Payload/Simlink.app"

# SimlinkSharedKeychainGroup (app and extension Info.plist) is
# $(AppIdentifierPrefix)<bundle id>.shared, and the prefix only exists when
# Xcode signs; unsigned it expands to nothing, which no signer's entitlements
# would match. Write the placeholder literally instead: the app treats a value
# containing "$(" as "no shared group" (KeychainPushKeyStore), and the
# re-signer replaces it together with the one in the entitlements files.
SHARED_GROUP="\$(AppIdentifierPrefix)$BUNDLE_ID.shared"
for plist in "$STAGE/Payload/Simlink.app/Info.plist" \
  "$STAGE/Payload/Simlink.app/PlugIns/SimlinkNotificationService.appex/Info.plist"; do
  plutil -replace SimlinkSharedKeychainGroup -string "$SHARED_GROUP" "$plist"
  [[ $(plutil -extract SimlinkSharedKeychainGroup raw -o - "$plist") == "$SHARED_GROUP" ]] ||
    die "could not set SimlinkSharedKeychainGroup in $plist"
done

# No trace of a personal team id. The value is read but never printed.
if [[ -f $LOCAL_XCCONFIG ]]; then
  TEAM=$(xcconfig_value DEVELOPMENT_TEAM "$LOCAL_XCCONFIG")
  if [[ -n $TEAM ]]; then
    # grep: 0 = found, 1 = not found, 2 = could not read (not a pass).
    hits=$(grep -rlaF -- "$TEAM" "$STAGE/Payload") && rc=0 || rc=$?
    [[ $rc -le 1 ]] || die "team id scan of $STAGE/Payload failed (grep status $rc)"
    if [[ $rc -eq 0 ]]; then
      echo "build-ipa: the team id from Local.xcconfig appears in the app:" >&2
      echo "${hits//$STAGE\//}" >&2
      exit 1
    fi
    echo "build-ipa: Local.xcconfig present; its team id does not appear in the app"
  fi
fi

# --norsrc/--noextattr: no __MACOSX entries or AppleDouble files; ditto
# keeps symlinks as symlinks.
(cd "$STAGE" && ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent Payload "$IPA")
if grep -qE '(^|/)(__MACOSX|\._)' < <(unzip -Z1 "$IPA"); then
  die "$IPA contains __MACOSX or AppleDouble entries"
fi
(cd "$OUTPUT" && shasum -a 256 "$IPA_NAME" >"$IPA_NAME.sha256")

# The unsigned app carries no entitlements; hand the re-signer the project's
# files with the bundle id filled in. $(AppIdentifierPrefix) stays as is: it
# is "<TEAMID>." of whoever signs.
for name in Simlink SimlinkNotificationService; do
  src="$IOS/Config/$name.entitlements"
  dst="$OUTPUT/$name.entitlements"
  sed "s/\$(SIMLINK_BUNDLE_ID)/$BUNDLE_ID/g" "$src" >"$dst"
  plutil -lint -s "$dst" || die "$dst is not a valid plist"
  # shellcheck disable=SC2016 # a literal build-setting reference
  if grep -qF '$(SIMLINK_BUNDLE_ID)' "$dst"; then die "$dst still has \$(SIMLINK_BUNDLE_ID)"; fi
  if [[ -n ${TEAM:-} ]] && grep -qF -- "$TEAM" "$dst"; then die "$dst contains the team id from Local.xcconfig"; fi
done

echo "build-ipa: $(du -h "$IPA" | cut -f1) $(cat "$IPA.sha256")"
echo "$IPA"
