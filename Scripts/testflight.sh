#!/usr/bin/env bash
# testflight.sh archive   compile a release archive without Apple credentials
# testflight.sh upload    sign that archive, check it, and send it to TestFlight
set -euo pipefail
cd "$(dirname "$0")/.."
archive=.build/SkyPhone.xcarchive
app="$archive/Products/Applications/CellUseDemo.app"

case "${1:-}" in
archive)
  : "${BUNDLE_ID:?}" "${BUILD_NUMBER:?}"
  [[ "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { echo "Invalid bundle ID" >&2; exit 1; }
  # Feedback would otherwise go to the upstream developer's server.
  printf 'PROBE_BUNDLE_ID = %s\nSKYPHONE_FEEDBACK_ENABLED = NO\n' "$BUNDLE_ID" > Config/Local.xcconfig
  python3 Scripts/set-build-number.py "$BUILD_NUMBER"
  python3 Scripts/bootstrap.py
  export RUSTUP_TOOLCHAIN=1.95.0
  rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
  rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
  bash Scripts/build-glide-pairing.sh
  xcodegen generate --spec project.yml
  xcodebuild archive -project CellUseDemo.xcodeproj -scheme CellUseDemo \
    -configuration Release -destination 'generic/platform=iOS' -skipMacroValidation \
    -derivedDataPath .build/DerivedData -archivePath "$archive" CODE_SIGNING_ALLOWED=NO
  test -d "$app"
  # Export copies entitlements from the existing signature, so record them with
  # a local (ad hoc) signature, innermost code first.
  if [[ -d "$app/Frameworks" ]]; then
    find "$app/Frameworks" -mindepth 1 -maxdepth 1 -exec codesign -f -s - {} \;
  fi
  codesign -f -s - "$app/PlugIns/SkydiveActivity.appex"
  codesign -f -s - --entitlements Templates/EmbeddedTunnel/Tunnel.entitlements "$app/PlugIns/GlideTunnel.appex"
  codesign -f -s - --entitlements Config/SkyPhone.entitlements "$app"
  codesign --verify --deep --strict "$app"
  ;;
upload)
  : "${APPLE_TEAM_ID:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_P8:?}"
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  key="$work/key.p8"
  # Phones often lose the line breaks when a key is pasted, so rebuild them.
  (umask 077; python3 Scripts/normalize-p8.py > "$key")
  for destination in export upload; do
    python3 - "$work/$destination.plist" "$destination" <<'PY'
import os, plistlib, sys
with open(sys.argv[1], "wb") as file:
    plistlib.dump({
        "method": "app-store-connect", "destination": sys.argv[2],
        "teamID": os.environ["APPLE_TEAM_ID"], "signingStyle": "automatic",
        "uploadSymbols": True, "manageAppVersionAndBuildNumber": False,
    }, file)
PY
    python3 Scripts/export-app-store.py "$archive" "$work/$destination.plist" "$work/$destination" \
      --allow-provisioning-updates --authentication-key-path "$key" \
      --authentication-key-id "$ASC_KEY_ID" --authentication-key-issuer-id "$ASC_ISSUER_ID"
    if [[ "$destination" == export ]]; then
      # Without this entitlement the app installs but can never control the phone.
      unzip -q "$work"/export/*.ipa -d "$work/ipa"
      signed=("$work"/ipa/Payload/*.app)
      for code in "${signed[0]}" "${signed[0]}/PlugIns/GlideTunnel.appex"; do
        codesign -d --entitlements - --xml "$code" 2>/dev/null > "$work/entitlements.plist"
        grep -q packet-tunnel-provider "$work/entitlements.plist" || {
          echo "::error::Network Extensions is missing from $(basename "$code"). Turn it on for its App ID." >&2; exit 1; }
        # The Keychain, which holds the pairing and sign-in, needs this one.
        grep -q '<key>application-identifier</key>' "$work/entitlements.plist" || {
          echo "::error::$(basename "$code") is signed without an application identifier." >&2; exit 1; }
      done
    fi
  done
  ;;
*) echo "Usage: testflight.sh archive|upload" >&2; exit 2 ;;
esac
