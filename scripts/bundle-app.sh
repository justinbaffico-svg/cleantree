#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/CleanTree.app"
CONTENTS="$APP_DIR/Contents"

echo "==> Building Rust release binaries (cleantreed, cleantree)..."
cargo build --release --manifest-path "$ROOT_DIR/Cargo.toml" -p cleantree-daemon -p cleantree-cli

echo "==> Building Swift release binary (CleanTreeApp)..."
(cd "$ROOT_DIR/apps/macos" && swift build -c release --product CleanTreeApp)

SWIFT_BIN_DIR="$(cd "$ROOT_DIR/apps/macos" && swift build -c release --show-bin-path)"
APP_BIN="$SWIFT_BIN_DIR/CleanTreeApp"
DAEMON_BIN="$ROOT_DIR/target/release/cleantreed"
CLI_BIN="$ROOT_DIR/target/release/cleantree"

if [[ ! -x "$APP_BIN" ]]; then
  echo "error: CleanTreeApp binary not found at $APP_BIN" >&2
  exit 1
fi

echo "==> Refreshing sample Farmyard theme pack..."
python3 "$ROOT_DIR/scripts/generate-sample-theme.py" >/dev/null

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources/Themes"

cp "$APP_BIN" "$CONTENTS/MacOS/CleanTreeApp"
chmod +x "$CONTENTS/MacOS/CleanTreeApp"

cp "$DAEMON_BIN" "$CONTENTS/Helpers/cleantreed"
cp "$CLI_BIN" "$CONTENTS/Helpers/cleantree"
chmod +x "$CONTENTS/Helpers/cleantreed" "$CONTENTS/Helpers/cleantree"

python3 "$ROOT_DIR/scripts/generate-icon.py" --out "$CONTENTS/Resources/AppIcon.icns"
cp "$ROOT_DIR/assets/cleantree-logo.svg" "$CONTENTS/Resources/cleantree-logo.svg"
cp "$ROOT_DIR/themes/examples/farm-theme.zip" "$CONTENTS/Resources/Themes/farm-theme.zip"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>CleanTree</string>
  <key>CFBundleExecutable</key>
  <string>CleanTreeApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>io.cleantree.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>CleanTree</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSRemovableVolumesUsageDescription</key>
  <string>CleanTree inspects external drives, detects APFS/ExFAT formats, deduplicates files safely, and prepares drives for safe eject.</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>CleanTree scans Desktop folders when you choose them as a scan root.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>CleanTree scans Documents folders when you choose them as a scan root.</string>
</dict>
</plist>
PLIST

echo "==> Ad-hoc codesigning $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "==> Bundle ready: $APP_DIR"
ls -lh "$CONTENTS/MacOS/CleanTreeApp" "$CONTENTS/Helpers/cleantreed" "$CONTENTS/Helpers/cleantree" "$CONTENTS/Resources/AppIcon.icns"
