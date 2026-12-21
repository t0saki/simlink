#!/usr/bin/env bash
# Re-signs the unsigned Simlink IPA from a release with your own Apple
# developer identity, so it can be installed on a device.
#
#   scripts/resign-ipa.sh --ipa Simlink-X.Y.Z-unsigned.ipa \
#       --identity "Apple Development: Name (XXXXXXXXXX)" \
#       --app-profile app.mobileprovision --ext-profile ext.mobileprovision \
#       [--output Simlink-X.Y.Z.ipa] [--install DEVICE]
#
#   --ipa           the unsigned IPA (scripts/build-ipa.sh or a release asset)
#   --identity      a code signing identity in the keychain, by name or
#                   SHA-1 (security find-identity -v -p codesigning)
#   --app-profile   provisioning profile for the app
#   --ext-profile   provisioning profile for the notification service
#                   extension
#   --output        where to write the signed IPA (default: next to the
#                   input, "-unsigned" dropped)
#   --install       also install on this device with devicectl (a device
#                   name or identifier from "xcrun devicectl list devices")
#
# The team and both bundle ids come from the two profiles: an app profile for
# another bundle id re-brands the app, and the extension then has to be
# <app bundle id>.<suffix>. A wildcard profile ("*", or a prefix such as
# "com.example.*") keeps the bundle id the IPA has (the extension's follows
# the app's) if the prefix matches it; a wildcard App ID cannot have push.
# Entitlements are built from the profiles as
# well: the keychain groups the app expects, plus aps-environment when the
# app profile has push (a profile from a free account has none: the app
# installs, but receives no pushes). docs/release.md has the background.
set -euo pipefail

die() {
  echo "resign-ipa: $*" >&2
  exit 1
}

usage() {
  sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

IPA="" IDENTITY="" APP_PROFILE="" EXT_PROFILE="" OUTPUT="" INSTALL=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --ipa | --identity | --app-profile | --ext-profile | --output | --install)
      [[ $# -ge 2 ]] || die "$1 needs a value"
      case $1 in
        --ipa) IPA=$2 ;;
        --identity) IDENTITY=$2 ;;
        --app-profile) APP_PROFILE=$2 ;;
        --ext-profile) EXT_PROFILE=$2 ;;
        --output) OUTPUT=$2 ;;
        --install) INSTALL=$2 ;;
      esac
      shift 2
      ;;
    -h | --help) usage 0 ;;
    *) echo "resign-ipa: unknown argument: $1" >&2; usage 2 ;;
  esac
done
[[ -n $IPA && -n $IDENTITY && -n $APP_PROFILE && -n $EXT_PROFILE ]] || usage 2
for f in "$IPA" "$APP_PROFILE" "$EXT_PROFILE"; do
  [[ -f $f ]] || die "no such file: $f"
done
[[ -n $OUTPUT ]] || OUTPUT="${IPA%-unsigned.ipa}"
[[ $OUTPUT == *.ipa ]] || OUTPUT="$OUTPUT.ipa"
[[ $OUTPUT != "$IPA" ]] || OUTPUT="${IPA%.ipa}-signed.ipa"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/simlink-resign.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# The plist inside a provisioning profile (a CMS envelope).
profile_plist() {
  security cms -D -i "$1" 2>/dev/null >"$2" || die "cannot read profile: $1"
}
plist_get() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null
}

profile_plist "$APP_PROFILE" "$WORK/app-profile.plist"
profile_plist "$EXT_PROFILE" "$WORK/ext-profile.plist"

TEAM=$(plist_get "TeamIdentifier:0" "$WORK/app-profile.plist") || die "no team in the app profile"
EXT_TEAM=$(plist_get "TeamIdentifier:0" "$WORK/ext-profile.plist") || die "no team in the extension profile"
[[ $TEAM == "$EXT_TEAM" ]] || die "the two profiles belong to different teams"

# application-identifier is "<prefix>.<bundle id>"; a wildcard profile
# ("<prefix>.*") leaves the bundle id as it is in the IPA.
app_ident=$(plist_get "Entitlements:application-identifier" "$WORK/app-profile.plist") || die "no application-identifier in the app profile"
ext_ident=$(plist_get "Entitlements:application-identifier" "$WORK/ext-profile.plist") || die "no application-identifier in the extension profile"
PREFIX=${app_ident%%.*}
[[ ${ext_ident%%.*} == "$PREFIX" ]] || die "the two profiles have different application identifier prefixes"

unzip -q "$IPA" -d "$WORK/ipa"
APP=$(find "$WORK/ipa/Payload" -maxdepth 1 -name '*.app' -type d | head -n 1)
[[ -n $APP ]] || die "no Payload/*.app in $IPA"
EXT=$(find "$APP/PlugIns" -maxdepth 1 -name '*.appex' -type d 2>/dev/null | head -n 1)
[[ -n $EXT ]] || die "no notification service extension in the app"

# The bundle id to sign with, from a profile's application identifier
# without its prefix: an explicit id as it is, "*" or a matching prefix
# wildcard ("com.example.*") the one the IPA has.
pick_bundle() { # <app|extension> <profile's bundle id> <bundle id in the IPA>
  local what=$1 profile=$2 ipa=$3
  case $profile in
    "*") echo "$ipa" ;;
    *.\*)
      [[ $ipa == "${profile%\*}"?* ]] ||
        die "the $what profile is for $profile, which does not match the bundle id $ipa: use a profile for $ipa or a wildcard that covers it"
      echo "$ipa"
      ;;
    *) echo "$profile" ;;
  esac
}

OLD_BUNDLE=$(plist_get CFBundleIdentifier "$APP/Info.plist")
OLD_EXT_BUNDLE=$(plist_get CFBundleIdentifier "$EXT/Info.plist")
BUNDLE=$(pick_bundle app "${app_ident#*.}" "$OLD_BUNDLE")
EXT_BUNDLE=$(pick_bundle extension "${ext_ident#*.}" "$BUNDLE${OLD_EXT_BUNDLE#"$OLD_BUNDLE"}")
[[ $EXT_BUNDLE == "$BUNDLE".* ]] || die "the extension's bundle id ($EXT_BUNDLE) must start with the app's ($BUNDLE.)"

echo "resign-ipa: app $BUNDLE, extension $EXT_BUNDLE"

SHARED_GROUP="$PREFIX.$BUNDLE.shared"
for item in "$APP|$BUNDLE" "$EXT|$EXT_BUNDLE"; do
  plist="${item%%|*}/Info.plist"
  plutil -replace CFBundleIdentifier -string "${item##*|}" "$plist"
  # The keychain group the app and the extension share (the push key).
  plutil -replace SimlinkSharedKeychainGroup -string "$SHARED_GROUP" "$plist"
done

# Entitlements. A development profile also needs get-task-allow to match.
make_entitlements() { # <profile plist> <output> <application id> <group>...
  local profile=$1 out=$2 ident=$3
  shift 3
  cat >"$out" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict/></plist>
PLIST
  plutil -insert application-identifier -string "$ident" "$out"
  plutil -insert com\\.apple\\.developer\\.team-identifier -string "$TEAM" "$out"
  plutil -insert keychain-access-groups -json "$(printf '"%s",' "$@" | sed 's/,$//; s/^/[/; s/$/]/')" "$out"
  if [[ $(plist_get "Entitlements:get-task-allow" "$profile") == true ]]; then
    plutil -insert get-task-allow -bool true "$out"
  fi
}

make_entitlements "$WORK/app-profile.plist" "$WORK/app.entitlements" "$PREFIX.$BUNDLE" "$PREFIX.$BUNDLE" "$SHARED_GROUP"
make_entitlements "$WORK/ext-profile.plist" "$WORK/ext.entitlements" "$PREFIX.$EXT_BUNDLE" "$SHARED_GROUP"
if APS=$(plist_get "Entitlements:aps-environment" "$WORK/app-profile.plist"); then
  plutil -insert aps-environment -string "$APS" "$WORK/app.entitlements"
  echo "resign-ipa: push environment $APS"
else
  echo "resign-ipa: the app profile has no push entitlement: the app will not receive pushes (no ringing or notifications in the background)" >&2
fi

cp "$EXT_PROFILE" "$EXT/embedded.mobileprovision"
cp "$APP_PROFILE" "$APP/embedded.mobileprovision"

# Inside out: frameworks (if any), the extension, then the app, whose
# signature seals the rest.
if [[ -d $APP/Frameworks ]]; then
  find "$APP/Frameworks" -maxdepth 1 \( -name '*.framework' -o -name '*.dylib' \) -print0 |
    xargs -0 -n 1 codesign --force --sign "$IDENTITY" --timestamp=none
fi
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$WORK/ext.entitlements" "$EXT"
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$WORK/app.entitlements" "$APP"
codesign --verify --deep --strict "$APP" || die "the signature does not verify"

mkdir -p "$(dirname "$OUTPUT")"
OUT_DIR=$(cd "$(dirname "$OUTPUT")" && pwd)
OUT_PATH="$OUT_DIR/$(basename "$OUTPUT")"
rm -f "$OUT_PATH"
(cd "$WORK/ipa" && zip -qry "$OUT_PATH" Payload)
echo "resign-ipa: wrote $OUT_PATH"

if [[ -n $INSTALL ]]; then
  xcrun devicectl device install app --device "$INSTALL" "$APP"
fi
