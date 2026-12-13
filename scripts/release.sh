#!/usr/bin/env bash
#
# Build and verify a local Developer ID Application archive and exported .app.
# ./scripts/release.sh --dry-run   Check configuration and available identity.
# ./scripts/release.sh             Build the signed app under build/release.
# NOTARIZE=true MAKE_DMG=true ./scripts/release.sh   Optional distribution build.
set -euo pipefail

# ---- pretty output --------------------------------------------------------
if [[ -t 1 ]]; then C_G=$'\033[0;32m'; C_R=$'\033[0;31m'; C_Y=$'\033[0;33m'; C_B=$'\033[0;34m'; C_0=$'\033[0m'
else C_G=; C_R=; C_Y=; C_B=; C_0=; fi
print_step()    { echo "${C_B}==>${C_0} $*"; }
print_success() { echo "${C_G}✓${C_0} $*"; }
print_warn()    { echo "${C_Y}!${C_0} $*"; }
print_error()   { echo "${C_R}✗${C_0} $*" >&2; }
die()           { print_error "$@"; exit 1; }

# ---- paths ----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="$SCRIPT_DIR/config.yaml"
cd "$REPO_ROOT"

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) grep '^#' "$0" | sed 's/^#//'; exit 0 ;;
    *) die "unknown arg: $arg (try --dry-run)" ;;
  esac
done

# ---- config (YAML leaf-key grep; env override wins) -----------------------
[[ -f "$CONFIG" ]] || die "missing config: $CONFIG"
yget() { grep -E "^[[:space:]]*$1:" "$CONFIG" | head -1 | sed -E "s/^[[:space:]]*$1:[[:space:]]*//; s/[[:space:]]*(#.*)?$//; s/^\"(.*)\"$/\1/"; }

SCHEME="${SCHEME:-$(yget scheme)}"
PROJECT="${PROJECT:-$(yget project)}"
BUNDLE_ID="${BUNDLE_ID:-$(yget bundle_id)}"
CONFIGURATION="${CONFIGURATION:-$(yget configuration)}"
TEAM_ID="${TEAM_ID:-$(yget team_id)}"
SIGN_IDENTITY="${SIGN_IDENTITY:-$(yget identity)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-$(yget keychain_profile)}"
BUILD_DIR="${BUILD_DIR:-$(yget build_dir)}"
MAKE_DMG="${MAKE_DMG:-$(yget make_dmg)}"
NOTARIZE="${NOTARIZE:-$(yget notarize)}"

echo "${C_B}Tatlin release${C_0}  (dry-run=$DRY_RUN)"
echo "  scheme=$SCHEME  config=$CONFIGURATION  bundle=$BUNDLE_ID"
echo "  team=$TEAM_ID  identity='$SIGN_IDENTITY'  notary-profile=$NOTARY_PROFILE"
echo "  out=$BUILD_DIR  dmg=$MAKE_DMG"
echo

# ---- preflight ------------------------------------------------------------
print_step "Preflight"
command -v xcodebuild >/dev/null || die "xcodebuild not found (install Xcode)"
[[ -d "$PROJECT" ]] || die "project not found: $PROJECT"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_IDENTITY"; then
  print_success "codesign identity present: $SIGN_IDENTITY"
else
  print_warn "no '$SIGN_IDENTITY' identity in keychain."
  print_warn "  Create it: Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application"
  [[ $DRY_RUN -eq 1 ]] || die "cannot sign for direct distribution without a Developer ID Application cert"
fi

if [[ "$NOTARIZE" == true ]]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null ||
    die "notary profile unavailable: $NOTARY_PROFILE"
elif [[ "$MAKE_DMG" == true ]]; then
  die "enable notarize when requesting a distribution DMG"
fi
[[ "$DRY_RUN" == 0 ]] || { print_success "Preflight complete"; exit 0; }

# Each run has its own archive and export. Preserve earlier signed artifacts.
mkdir -p "$BUILD_DIR"
RUN_DIR=$(mktemp -d "$BUILD_DIR/$SCHEME.XXXXXXXX")
ARCHIVE="$RUN_DIR/$SCHEME.xcarchive"
EXPORT_DIR="$RUN_DIR/export"
APP="$EXPORT_DIR/$SCHEME.app"
ZIP="$RUN_DIR/$SCHEME-notarize.zip"
DMG="$RUN_DIR/$SCHEME.dmg"
SOURCE_SHA=$(git rev-parse HEAD)
print_step "Archiving $SOURCE_SHA"
package_args=(-onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$BUILD_DIR/DerivedData")
if [[ -n "${SOURCE_PACKAGES_DIR:-}" ]]; then
  package_args+=(-clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR")
fi
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIGURATION" \
  -destination 'platform=macOS,arch=arm64' -archivePath "$ARCHIVE" "${package_args[@]}" \
  DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  ENABLE_HARDENED_RUNTIME=YES archive
python3 - "$RUN_DIR/export-options.plist" "$TEAM_ID" "$SIGN_IDENTITY" <<'PYOPTIONS'
import plistlib, sys
with open(sys.argv[1], 'wb') as file:
    plistlib.dump(dict(method='developer-id', teamID=sys.argv[2], signingCertificate=sys.argv[3],
                       signingStyle='manual'), file)
PYOPTIONS
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$RUN_DIR/export-options.plist"

verify_app() {
  local bundle="$1"
  codesign --verify --deep --strict --verbose=2 "$bundle"
  codesign -dv --verbose=4 "$bundle" 2>"$RUN_DIR/signature.txt"
  grep -Fxq "TeamIdentifier=$TEAM_ID" "$RUN_DIR/signature.txt" || die "unexpected signing team"
  grep -Eq '^Authority=Developer ID Application:' "$RUN_DIR/signature.txt" || die "missing Developer ID Application authority"
  grep -Fxq 'Identifier='"$BUNDLE_ID" "$RUN_DIR/signature.txt" || die "unexpected bundle identifier"
  grep -Eq 'flags=.*runtime' "$RUN_DIR/signature.txt" || die "missing hardened runtime"
  grep -q '^Timestamp=' "$RUN_DIR/signature.txt" || die "missing secure timestamp"
  codesign -d --entitlements - --xml "$bundle" >"$RUN_DIR/entitlements.plist"
  python3 - "$RUN_DIR/entitlements.plist" <<'PYVERIFY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    entitlements = plistlib.load(f)
for suffix in ['app-sandbox', 'device.audio-input', 'network.client', 'network.server', 'personal-information.calendars',
               'files.user-selected.read-write', 'files.bookmarks.app-scope']:
    if entitlements.get('com.apple.security.' + suffix) is not True:
        raise SystemExit('Missing production entitlement: ' + suffix)
if entitlements.get('com.apple.security.get-task-allow'):
    raise SystemExit('Debugger entitlement present in release build')
PYVERIFY
}
verify_app "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")
echo "Source $SOURCE_SHA, version $VERSION ($BUILD), team $TEAM_ID" | tee "$RUN_DIR/build-receipt.txt"
print_success "Verified $APP"
[[ "$NOTARIZE" == true ]] || exit 0
read -r -p "Submit this signed app to Apple for notarization? [y/N] " reply
[[ "$reply" =~ ^[Yy]$ ]] || die "notarization cancelled"

# ---- notarize + staple ----------------------------------------------------
print_step "Zipping for notarization"
ditto -c -k --keepParent "$APP" "$ZIP"
print_step "Submitting to Apple notary service (this can take minutes)"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
print_step "Stapling ticket"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP" && print_success "staple validated"
spctl --assess --type execute --verbose=4 "$APP" 2>&1 | sed 's/^/    /' || print_warn "spctl assessment non-zero (review above)"

# ---- dmg (optional) -------------------------------------------------------
if [[ "$MAKE_DMG" == true ]]; then
  print_step "Building DMG"
  hdiutil create -volname "$SCHEME" -srcfolder "$APP" -ov -format UDZO "$DMG"
  print_step "Stapling DMG"
  xcrun stapler staple "$DMG" || print_warn "DMG staple skipped"
  print_success "DMG: $DMG"
fi

print_success "Release ready in $BUILD_DIR — attach the $([[ "$MAKE_DMG" == true ]] && echo DMG || echo .app/zip) to a GitHub Release."
