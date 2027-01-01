#!/bin/zsh
# Builds dist/Bandstand.app. Signs with your Apple development certificate when there is one, so macOS
# remembers the audio permission between builds; otherwise signs ad hoc.
#   ./scripts/build-app.sh                    for this Mac
#   ./scripts/build-app.sh --release 1.0.0    universal and ad hoc signed, zipped as dist/release/Bandstand.zip
set -e
cd "${0:A:h}/.."
version=1.0.0 arch=() app=dist/Bandstand.app
if [[ $1 == --release ]]; then version=${2:?version} arch=(--arch arm64 --arch x86_64) app=dist/release/Bandstand.app; fi
swift build -c release $arch --product Bandstand 2>&1 | grep -E "error:|warning: [a-z]" | cut -c1-240 || true
bin="$(swift build -c release $arch --show-bin-path)/Bandstand"
mkdir -p $app/Contents/MacOS $app/Contents/Resources
cp "$bin" $app/Contents/MacOS/Bandstand
if [[ $1 == --release ]]; then strip -rSTx $app/Contents/MacOS/Bandstand 2>/dev/null; fi  # debug info holds the builder's folder names
if [[ ! -f $app/Contents/Resources/Bandstand.icns || scripts/make-icon.swift -nt $app/Contents/Resources/Bandstand.icns ]]; then
  swift scripts/make-icon.swift dist/Bandstand.iconset
  iconutil -c icns dist/Bandstand.iconset -o $app/Contents/Resources/Bandstand.icns
fi
cat > $app/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.bandstand.Bandstand</string>
<key>CFBundleName</key><string>Bandstand</string>
<key>CFBundleExecutable</key><string>Bandstand</string>
<key>CFBundleIconFile</key><string>Bandstand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>LSApplicationCategoryType</key><string>public.app-category.music</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>Bandstand reads what your Mac is playing so it can equalize it. Audio stays on this Mac and is never recorded.</string>
</dict></plist>
P
[[ $1 == --release ]] && id=- || id=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ {print $2; exit}')
codesign --force --options runtime --sign "${id:--}" $app 2>&1 | grep -v "replacing existing" || true
codesign --verify --strict $app && echo "Built $app"
if [[ $1 == --release ]]; then
  rm -f dist/release/Bandstand.zip
  ditto -c -k --norsrc --keepParent $app dist/release/Bandstand.zip && echo "Zipped dist/release/Bandstand.zip"
fi
