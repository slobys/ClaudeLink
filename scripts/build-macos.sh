#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ARCH="${1:-arm64}"
[[ "$ARCH" == arm64 || "$ARCH" == x64 ]] || exit 2
VERSION="$(python3 -c 'import xml.etree.ElementTree as E; print(E.parse("src/Launcher.App/Launcher.App.csproj").findtext(".//Version"))')"
PACKAGE_VERSION="$VERSION"
if [[ "${GITHUB_REF_NAME:-}" == codex/macos-proxy-test ]]; then PACKAGE_VERSION="$VERSION-proxy-test"; fi
ROOT="$PWD"; TOOLS="$ROOT/.tools/mac-$ARCH"; OUT="$ROOT/artifacts/macos-$ARCH"; APP="$OUT/Claude Link.app"
mkdir -p "$TOOLS" "$OUT"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
SIGN_ARGS=(--force --sign -)
DISK_SIGN_ARGS=()
if [[ -n "${MACOS_SIGN_IDENTITY:-}" ]]; then
  [[ "$MACOS_SIGN_IDENTITY" == "Developer ID Application:"* ]] || { echo 'A Developer ID Application identity is required'; exit 2; }
  : "${MACOS_NOTARY_KEY:?Specify the notarization API key file}"
  : "${MACOS_NOTARY_KEY_ID:?Specify the notarization API key ID}"
  : "${MACOS_NOTARY_ISSUER_ID:?Specify the notarization API issuer ID}"
  SIGN_ARGS=(--force --sign "$MACOS_SIGN_IDENTITY" --timestamp --options runtime)
  DISK_SIGN_ARGS=(--force --sign "$MACOS_SIGN_IDENTITY" --timestamp)
  if [[ -n "${MACOS_SIGN_KEYCHAIN:-}" ]]; then
    SIGN_ARGS+=(--keychain "$MACOS_SIGN_KEYCHAIN")
    DISK_SIGN_ARGS+=(--keychain "$MACOS_SIGN_KEYCHAIN")
  fi
fi

notarize() {
  local package="$1" result="$2"
  xcrun notarytool submit "$package" --key "$MACOS_NOTARY_KEY" \
    --key-id "$MACOS_NOTARY_KEY_ID" --issuer "$MACOS_NOTARY_ISSUER_ID" \
    --wait --timeout 15m --output-format json > "$result"
  python3 - "$result" <<'PY'
import json, sys
with open(sys.argv[1]) as report:
    response = json.load(report)
print("Apple notarization:", response.get("status"), response.get("id"))
if response.get("status") != "Accepted":
    sys.exit(1)
PY
}
python3 - "$ARCH" "$TOOLS" <<'PY'
import sys,json,urllib.request,hashlib,tarfile,pathlib
arch,folder=sys.argv[1:]; folder=pathlib.Path(folder)
def fetch(url,file,algorithm,expected):
    if not file.exists(): urllib.request.urlretrieve(url,file)
    assert hashlib.new(algorithm,file.read_bytes()).hexdigest().lower()==expected.lower(),f'Checksum mismatch: {file.name}'
sdkroot=folder/'dotnet'
if not (sdkroot/'dotnet').exists():
    metadata=json.load(urllib.request.urlopen('https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json'))
    sdk=next(s for r in metadata['releases'] for s in r.get('sdks',[]) if s['version']=='10.0.404')
    asset=next(f for f in sdk['files'] if f.get('rid')=='osx-'+arch and f['name'].endswith('.tar.gz'))
    archive=folder/'sdk.tar.gz'; fetch(asset['url'],archive,'sha512',asset['hash']); sdkroot.mkdir(exist_ok=True)
    with tarfile.open(archive) as package: package.extractall(sdkroot,filter='data')
cpu='arm64' if arch=='arm64' else 'amd64'
name=f'sing-box-1.14.4-darwin-{cpu}.tar.gz'
expected={'arm64':'0d8c7f5ed5d587b0f1a5e9772a708ec3bfa4ac4c9329604b01d8d9c2ba406838','x64':'eae86b9b033bba50b7c44ab719e4bfac0aca05efd28483390ed3aa510f32db25'}[arch]
archive=folder/name; fetch('https://github.com/SagerNet/sing-box/releases/download/v1.14.4/'+name,archive,'sha256',expected)
with tarfile.open(archive) as package:
    member=next(m for m in package.getmembers() if m.name.endswith('/sing-box') and m.isfile())
    (folder/'sing-box').write_bytes(package.extractfile(member).read())
(folder/'sing-box').chmod(0o755)
(folder/'core-manifest.json').write_text(json.dumps({'Version':'1.14.4','Archive':name,'Sha256':expected},indent=2))
PY
DOTNET="$TOOLS/dotnet/dotnet"
mkdir -p "$APP/Contents/"{MacOS,Resources,Helpers}
"$DOTNET" publish src/Launcher.Bridge -c Release -r "osx-$ARCH" --self-contained true -o "$APP/Contents/Resources/bridge" --nologo -v minimal
cp "$TOOLS/sing-box" "$APP/Contents/Resources/sing-box"
cp design/tokens.json "$APP/Contents/Resources/tokens.json"
cp design/regions.json "$APP/Contents/Resources/regions.json"
mkdir -p "$APP/Contents/Resources/Flags"
cp design/flags/*.png "$APP/Contents/Resources/Flags/"
cp design/browser-privacy.js "$APP/Contents/Resources/browser-privacy.js"
mkdir -p "$APP/Contents/Resources/Licenses"
cp LICENSE vendor/*LICENSE*.txt vendor/dotnet-ThirdPartyNotices.txt docs/THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/Licenses/"
cp "$TOOLS/core-manifest.json" "$APP/Contents/Resources/Licenses/"
# Sign nested native code first. Core hashes bind the actual signed binaries staged by the GUI.
find "$APP/Contents/Resources/bridge" -type f -print0 | while IFS= read -r -d '' file; do
  if /usr/bin/file -b "$file" | /usr/bin/grep -q 'Mach-O'; then
    if [[ -n "${MACOS_SIGN_IDENTITY:-}" && "$file" == */bridge/ClaudeLink.Bridge ]]; then
      /usr/bin/codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT/scripts/macos-bridge-entitlements.plist" "$file"
    else
      /usr/bin/codesign "${SIGN_ARGS[@]}" "$file"
    fi
  fi
done
/usr/bin/codesign "${SIGN_ARGS[@]}" "$APP/Contents/Resources/sing-box"
CORE_HASH="$(shasum -a 256 "$APP/Contents/Resources/sing-box" | awk '{print $1}')"
printf 'enum BuildInfo { static let coreHash = "%s" }\n' "$CORE_HASH" > "$OUT/HostBuildInfo.swift"
TARGET_ARCH="$ARCH"; [[ "$ARCH" != x64 ]] || TARGET_ARCH=x86_64
SWIFT=(xcrun swiftc -swift-version 5 -O -target "$TARGET_ARCH-apple-macos15.0" -parse-as-library)
"${SWIFT[@]}" src/Launcher.Mac/Host.swift src/Launcher.Mac/LatencyHost.swift src/Launcher.Mac/TemporaryData.swift src/Launcher.Mac/ProcessStamp.swift "$OUT/HostBuildInfo.swift" -o "$APP/Contents/Helpers/ClaudeLinkHost"
/usr/bin/codesign "${SIGN_ARGS[@]}" "$APP/Contents/Helpers/ClaudeLinkHost"
HOST_HASH="$(shasum -a 256 "$APP/Contents/Helpers/ClaudeLinkHost" | awk '{print $1}')"
printf 'enum BuildInfo { static let version = "%s"; static let arch = "%s"; static let coreHash = "%s"; static let hostHash = "%s" }\n' "$VERSION" "$ARCH" "$CORE_HASH" "$HOST_HASH" > "$OUT/BuildInfo.swift"
FILES=(src/Launcher.Mac/{Models,SubscriptionTraffic,NodePresentation,Utilities,Networking,Session,BrowserPrivacy,TemporaryData,BrowserEnvironment,FingerprintBrowser,Launcher,Updater,SingleInstance,Latency,Maintenance,AppState,Views,NodeCatalog,SubscriptionCatalog,LaunchConfirmationView,ProcessStamp,App}.swift)
"${SWIFT[@]}" "${FILES[@]}" "$OUT/BuildInfo.swift" -o "$APP/Contents/MacOS/ClaudeLink" -framework SwiftUI -framework AppKit -framework Security -framework CryptoKit
python3 - "$APP" "$VERSION" <<'PY'
import sys,plistlib,pathlib
app,version=sys.argv[1:]
plist={'CFBundleIdentifier':'com.slobys.ClaudeLink','CFBundleName':'Claude Link','CFBundleExecutable':'ClaudeLink','CFBundlePackageType':'APPL','CFBundleShortVersionString':version,'CFBundleVersion':version,'LSMinimumSystemVersion':'15.0','NSHighResolutionCapable':True,'CFBundleIconFile':'AppIcon','NSPrincipalClass':'NSApplication','NSAppTransportSecurity':{'NSAllowsArbitraryLoads':True}}
pathlib.Path(app,'Contents/Info.plist').write_bytes(plistlib.dumps(plist))
PY
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do sips -z "$size" "$size" src/Launcher.App/Assets/App.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null; double=$((size*2)); sips -z "$double" "$double" src/Launcher.App/Assets/App.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null; done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
/usr/bin/codesign "${SIGN_ARGS[@]}" "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
"${SWIFT[@]}" src/Launcher.Mac/{Models,SubscriptionTraffic,NodePresentation,Utilities,Networking,Session,BrowserPrivacy,TemporaryData,BrowserEnvironment,FingerprintBrowser,Launcher,Updater,SingleInstance,Latency,Maintenance,AppState,Views,NodeCatalog,SubscriptionCatalog,LaunchConfirmationView,ProcessStamp,Tests}.swift "$OUT/BuildInfo.swift" -o "$APP/Contents/MacOS/ClaudeLinkTests" -framework SwiftUI -framework AppKit -framework Security -framework CryptoKit
/usr/bin/codesign --force --sign - "$APP/Contents/MacOS/ClaudeLinkTests"
"$APP/Contents/MacOS/ClaudeLinkTests" "$OUT/native-results.json"
python3 scripts/test-macos-latency.py "$APP" "$OUT/latency-results.json"
# The auxiliary test executable is kept outside the shipping app after the tests.
mv "$APP/Contents/MacOS/ClaudeLinkTests" "$OUT/ClaudeLinkTests"
/usr/bin/codesign "${SIGN_ARGS[@]}" "$APP"
python3 scripts/test-macos-host.py "$APP" "$OUT"
"$APP/Contents/MacOS/ClaudeLink" --ui-smoke "$OUT/ui" & UI_PID=$!
for iteration in {1..90}; do kill -0 "$UI_PID" 2>/dev/null || break; sleep 1; done
if kill -0 "$UI_PID" 2>/dev/null; then kill "$UI_PID"; echo 'Native UI checks timed out'; exit 1; fi
wait "$UI_PID"
test -f "$OUT/ui/ui-results.json"
"$APP/Contents/MacOS/ClaudeLink" --shutdown-smoke "$OUT/shutdown-results.json" & QUIT_PID=$!
for iteration in {1..20}; do kill -0 "$QUIT_PID" 2>/dev/null || break; sleep 1; done
if kill -0 "$QUIT_PID" 2>/dev/null; then kill "$QUIT_PID"; echo 'Native graceful shutdown timed out'; exit 1; fi
wait "$QUIT_PID"
test -f "$OUT/shutdown-results.json"
/usr/bin/codesign --verify --deep --strict "$APP"
if [[ -n "${MACOS_SIGN_IDENTITY:-}" ]]; then
  # A ZIP cannot carry its own stapled ticket. Staple the app before archiving it for delivery.
  (
    ZIP_TEMP="$(mktemp -d "$OUT/notary-app.XXXXXX")"
    trap 'rm -f "$ZIP_TEMP/app.zip"; rmdir "$ZIP_TEMP"' EXIT
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_TEMP/app.zip"
    notarize "$ZIP_TEMP/app.zip" "$OUT/notary-app-results.json"
  )
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
fi
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ROOT/artifacts/ClaudeLink-$PACKAGE_VERSION-macos-$ARCH.zip"
DMG="$OUT/dmg"; mkdir -p "$DMG"; ditto "$APP" "$DMG/Claude Link.app"; ln -s /Applications "$DMG/Applications"
DMG_OK=0
for attempt in 1 2 3; do
  if hdiutil create -volname "Claude Link $PACKAGE_VERSION" -srcfolder "$DMG" -ov -format UDZO "$ROOT/artifacts/ClaudeLink-$PACKAGE_VERSION-macos-$ARCH.dmg"; then DMG_OK=1; break; fi
  sleep "$((attempt*2))"
done
[[ "$DMG_OK" == 1 ]] || { echo 'DMG creation failed after bounded retries'; exit 1; }
DISK="$ROOT/artifacts/ClaudeLink-$PACKAGE_VERSION-macos-$ARCH.dmg"
if [[ -n "${MACOS_SIGN_IDENTITY:-}" ]]; then
  /usr/bin/codesign "${DISK_SIGN_ARGS[@]}" "$DISK"
  notarize "$DISK" "$OUT/notary-disk-results.json"
  xcrun stapler staple "$DISK"
  xcrun stapler validate "$DISK"
  /usr/bin/codesign --verify --strict "$DISK"
fi
hdiutil verify "$DISK"
