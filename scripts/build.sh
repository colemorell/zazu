#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
version=0.1.0
identity="${ZAZU_SIGN_IDENTITY:--}"
app=build/Zazu.app
work=build/work
src=Sources/Helper
rm -rf build/Zazu.app build/work
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work"

sdk=$(xcrun --sdk macosx --show-sdk-path)
ios="$sdk/System/iOSSupport"
frameworks="$ios/System/Library/Frameworks"

helper() (
  arch=$1
  target=$arch-apple-ios16.0-macabi
  out="$work/helper-$arch"
  mkdir -p "$out"
  xcrun clang -c -fobjc-arc -O2 -Wall -target "$target" -isysroot "$sdk" -F "$frameworks" -o "$out/helper.o" "$src/ZazuHelper.m"
  for module in FindMyUICore FindMyLocate; do
    xcrun swiftc -target "$target" -sdk "$sdk" -F "$frameworks" -I "$ios/usr/lib/swift" -parse-as-library \
      -enable-library-evolution -emit-module -module-name "$module" -emit-module-path "$out/$module.swiftmodule" \
      "$src/stub/$module.swift"
  done
  xcrun swiftc -emit-library -O -target "$target" -sdk "$sdk" -F "$frameworks" -I "$ios/usr/lib/swift" \
    -L "$ios/usr/lib/swift" -I "$out" -F "$src/stub" -framework FindMyUICore -framework FindMyLocate -framework Messages \
    -module-name ZazuHelper -o "$work/helper-$arch.dylib" "$src/FindMy.swift" "$out/helper.o"
)

agent() {
  xcrun swiftc -O -target "$1-apple-macos13" -module-name Zazu -o "$work/Zazu-$1" "$work/HelperHash.swift" $sources
}

helper arm64e & first=$!
helper arm64 & second=$!
helper x86_64
wait $first
wait $second
dylib="$app/Contents/Resources/ZazuHelper.dylib"
lipo -create -output "$dylib" "$work/helper-arm64e.dylib" "$work/helper-arm64.dylib" "$work/helper-x86_64.dylib"
codesign --force --sign "$identity" "$dylib"
hash=$(shasum -a 256 "$dylib" | cut -d' ' -f1)
printf 'let helperSHA256: String? = "%s"\n' "$hash" > "$work/HelperHash.swift"

sources=$(find Sources/Zazu -name '*.swift' ! -name HelperHash.swift | sort)
agent arm64 & first=$!
agent x86_64
wait $first
lipo -create -output "$app/Contents/MacOS/Zazu" "$work/Zazu-arm64" "$work/Zazu-x86_64"

cp scripts/hold_phone_location.py "$app/Contents/Resources/"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.colemorell.zazu</string>
  <key>CFBundleName</key><string>Zazu</string>
  <key>CFBundleExecutable</key><string>Zazu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSBackgroundOnly</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Zazu sends iMessages through Messages.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Zazu turns voice messages into text on this Mac.</string>
  <key>NSContactsUsageDescription</key><string>Zazu adds a card for each person who writes and may be answered, so it can find their chat.</string>
</dict>
</plist>
PLIST
cat > build/work/entitlements.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.automation.apple-events</key><true/>
  <key>com.apple.security.personal-information.addressbook</key><true/>
</dict>
</plist>
PLIST
codesign --force --options runtime --entitlements build/work/entitlements.plist --sign "$identity" "$app"
[ "$(shasum -a 256 "$dylib" | cut -d' ' -f1)" = "$hash" ] || { echo "helper changed after hashing" >&2; exit 1; }
rm -rf build/work
echo "$PWD/$app"
