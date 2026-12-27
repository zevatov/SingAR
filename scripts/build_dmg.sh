#!/bin/bash
# Builds SingAR.app (Release) and packages it into a drag-and-drop DMG
# at the repo root ("SingAR.dmg").
#
# GitHub ad-hoc distribution path (conscious decision, no Developer ID / notarization
# per owner condition):
#   - codesign --sign - (ad-hoc) with hardened runtime + entitlements, stable identifier.
#   - --timestamp is intentionally OMITTED: Apple timestamp server applies only to
#     Developer ID signatures; with ad-hoc (`-`) it is not applicable.
#   - Verify: codesign --verify --deep --strict (fatal) + spctl -a (informational only:
#     without notarization spctl reports rejection — expected for GitHub ad-hoc).
#   - SHA256 checksum is written next to the DMG for manual verification.
#   - Previous DMG (+ .sha256) is preserved as *.prev.dmg for rollback.
#
# Single source of truth for version: Sources/SingAR/Config/AppVersion.swift
#   (`static let current`). No hardcoded fallback — script FAILS if version is missing.
#   CFBundleShortVersionString / CFBundleVersion are derived from that single VERSION variable.
#
# Usage:
#   ./scripts/build_dmg.sh [--dry-run] [--require-tag] [--help]
#     --dry-run      Validate version/entitlements/git-tag without building (for CI).
#     --require-tag  Fail if git tag v<VERSION> does not exist (CI release gate).
#     --help         Print this help.
set -euo pipefail

DRY_RUN=0
REQUIRE_TAG=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --require-tag) REQUIRE_TAG=1 ;;
        --help|-h)
            sed -n '1,30p' "$0"
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $arg (see --help)" >&2
            exit 1
            ;;
    esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BIN_NAME="SingAR"
APPVERSION_FILE="$ROOT/Sources/SingAR/Config/AppVersion.swift"
ENTITLEMENTS="$ROOT/Resources/SingAR.entitlements"

# --- Single source of truth: AppVersion.current, no fallback ---
VERSION=$(grep 'static let current' "$APPVERSION_FILE" 2>/dev/null | sed -E 's/.*"([^"]+)".*/\1/' || true)
if [ -z "${VERSION:-}" ]; then
    echo "ERROR: version not found in $APPVERSION_FILE (static let current). Refusing to use hardcoded fallback." >&2
    exit 1
fi
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: version '$VERSION' from AppVersion.current is not SemVer X.Y.Z" >&2
    exit 1
fi
echo "==> Version source: AppVersion.current = $VERSION (single source of truth)"

APP_BUNDLE_NAME="SingAR.app"
DMG_TITLE="SingAR"
DMG_PATH="$ROOT/SingAR.dmg"
SHA_PATH="$DMG_PATH.sha256"
BUILD_DIR="$ROOT/build"
APP_PATH="$BUILD_DIR/$APP_BUNDLE_NAME"
TEMP_STAGING=$(mktemp -d /tmp/singar-dmg-staging.XXXXXX)
trap 'rm -rf "${TEMP_STAGING}"' EXIT

# --- Git-tag check (release hygiene, non-fatal unless --require-tag) ---
if git rev-parse --git-dir >/dev/null 2>&1; then
    if git tag --list | grep -qx "v$VERSION"; then
        echo "==> Git tag check: v$VERSION exists."
    else
        MSG="WARNING: git tag v$VERSION not found (expected release tag for AppVersion.current=$VERSION). Create it with: git tag v$VERSION && git push origin v$VERSION"
        if [ "$REQUIRE_TAG" -eq 1 ]; then
            echo "ERROR: $MSG" >&2
            exit 1
        else
            echo "$MSG" >&2
        fi
    fi
else
    echo "WARNING: not a git checkout — skipping git-tag check." >&2
fi

if [ ! -f "$ENTITLEMENTS" ]; then
    echo "ERROR: entitlements not found: $ENTITLEMENTS" >&2
    exit 1
fi
echo "==> Entitlements: $ENTITLEMENTS (minimal set: audio-input, speech-recognition, network.client)"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "==> DRY-RUN OK: version=$VERSION, bundle=$APP_BUNDLE_NAME, dmg=$(basename "$DMG_PATH"), entitlements present, git-tag checked."
    echo "==> DRY-RUN: CFBundleShortVersionString=$VERSION, CFBundleVersion=$VERSION, DMG_PATH derived from single source."
    exit 0
fi

echo "==> Building Release configuration via Swift PM (v$VERSION)..."
swift build -c release

RELEASE_BIN=$(swift build -c release --show-bin-path)/$BIN_NAME

if [ ! -f "$RELEASE_BIN" ]; then
    echo "ERROR: Release binary $RELEASE_BIN not found" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE_NAME bundle (v$VERSION)..."
rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS"
mkdir -p "$APP_PATH/Contents/Resources"

cp "$RELEASE_BIN" "$APP_PATH/Contents/MacOS/$BIN_NAME"
chmod +x "$APP_PATH/Contents/MacOS/$BIN_NAME"

if [ -f "$ROOT/scripts/dmg_assets/icon.icns" ]; then
    cp "$ROOT/scripts/dmg_assets/icon.icns" "$APP_PATH/Contents/Resources/AppIcon.icns"
fi

# --- Optional self-contained whisper-cli + whisper-server + dylibs bundling (Apple Silicon / Homebrew) ---
WHISPER_CLI_SRC=""
if [ -x "/opt/homebrew/bin/whisper-cli" ]; then
    WHISPER_CLI_SRC="/opt/homebrew/bin/whisper-cli"
elif [ -x "/usr/local/bin/whisper-cli" ]; then
    WHISPER_CLI_SRC="/usr/local/bin/whisper-cli"
fi

WHISPER_SERVER_SRC=""
if [ -x "/opt/homebrew/bin/whisper-server" ]; then
    WHISPER_SERVER_SRC="/opt/homebrew/bin/whisper-server"
elif [ -x "/usr/local/bin/whisper-server" ]; then
    WHISPER_SERVER_SRC="/usr/local/bin/whisper-server"
fi

if [ -n "$WHISPER_CLI_SRC" ] || [ -n "$WHISPER_SERVER_SRC" ]; then
    WHISPER_DST="$APP_PATH/Contents/Resources/whisper"
    mkdir -p "$WHISPER_DST"
    if [ -n "$WHISPER_CLI_SRC" ]; then
        echo "==> Bundling self-contained whisper-cli from $WHISPER_CLI_SRC..."
        cp -L "$WHISPER_CLI_SRC" "$WHISPER_DST/whisper-cli"
        chmod 755 "$WHISPER_DST/whisper-cli"
    fi
    if [ -n "$WHISPER_SERVER_SRC" ]; then
        echo "==> Bundling self-contained whisper-server from $WHISPER_SERVER_SRC..."
        cp -L "$WHISPER_SERVER_SRC" "$WHISPER_DST/whisper-server"
        chmod 755 "$WHISPER_DST/whisper-server"
    fi

    # Copy required shared libraries and ggml backend plugins
    for lib in \
        /opt/homebrew/opt/whisper-cpp/lib/libwhisper.1.dylib \
        /opt/homebrew/opt/ggml/lib/libggml.1.dylib \
        /opt/homebrew/opt/ggml/lib/libggml-base.1.dylib \
        /opt/homebrew/opt/libomp/lib/libomp.dylib \
        /usr/local/opt/whisper-cpp/lib/libwhisper.1.dylib \
        /usr/local/opt/ggml/lib/libggml.1.dylib \
        /usr/local/opt/ggml/lib/libggml-base.1.dylib \
        /usr/local/opt/libomp/lib/libomp.dylib; do
        if [ -f "$lib" ]; then
            cp -L "$lib" "$WHISPER_DST/$(basename "$lib")"
            chmod 755 "$WHISPER_DST/$(basename "$lib")"
        fi
    done

    for plugin_dir in /opt/homebrew/opt/ggml/libexec /usr/local/opt/ggml/libexec; do
        if [ -d "$plugin_dir" ]; then
            for so in "$plugin_dir"/libggml-*.so; do
                [ -f "$so" ] || continue
                cp -L "$so" "$WHISPER_DST/$(basename "$so")"
                chmod 755 "$WHISPER_DST/$(basename "$so")"
            done
        fi
    done

    # Bundle Silero VAD v6.2.0 (~885 KB) when present so long-dictation VAD works offline out-of-the-box
    VAD_SRC=""
    for candidate in \
        "$ROOT/models/ggml-silero-v6.2.0.bin" \
        "$HOME/Library/Application Support/SingAR/models/ggml-silero-v6.2.0.bin"; do
        if [ -f "$candidate" ]; then
            VAD_SRC="$candidate"
            break
        fi
    done
    if [ -n "$VAD_SRC" ]; then
        echo "==> Bundling Silero VAD v6.2.0 from $VAD_SRC..."
        cp "$VAD_SRC" "$WHISPER_DST/ggml-silero-v6.2.0.bin"
        chmod 644 "$WHISPER_DST/ggml-silero-v6.2.0.bin"
    fi

    # Rewrite Homebrew paths to @loader_path / @executable_path so the app works without Homebrew
    for exe in "$WHISPER_DST/whisper-cli" "$WHISPER_DST/whisper-server"; do
        [ -f "$exe" ] || continue
        install_name_tool -add_rpath "@executable_path" "$exe" 2>/dev/null || true
    done
    for bin in "$WHISPER_DST"/whisper-cli "$WHISPER_DST"/whisper-server "$WHISPER_DST"/*.dylib "$WHISPER_DST"/*.so; do
        [ -f "$bin" ] || continue
        if [[ "$bin" == *.dylib ]]; then
            install_name_tool -id "@rpath/$(basename "$bin")" "$bin" 2>/dev/null || true
        fi
        install_name_tool -add_rpath "@loader_path" "$bin" 2>/dev/null || true
        for dep in $(otool -L "$bin" | awk 'NR>1 {print $1}' | grep -E '^(/opt/homebrew/|/usr/local/)' || true); do
            dep_name=$(basename "$dep")
            if [ -f "$WHISPER_DST/$dep_name" ]; then
                install_name_tool -change "$dep" "@loader_path/$dep_name" "$bin"
            fi
        done
    done

    # Neutralize Homebrew's baked-in GGML_BACKEND_DIR inside bundled libggml.1.dylib
    # so ggml_backend_load_all() always loads backends from @executable_path (this bundle)
    # instead of dlopen-ing Homebrew's libggml-cpu-*.so + a second libomp.dylib (which causes
    # OpenMP collision SIGSEGV inside Silero VAD on Macs that also have Homebrew ggml installed).
    if [ -f "$WHISPER_DST/libggml.1.dylib" ]; then
        python3 - "$WHISPER_DST/libggml.1.dylib" <<'PY'
import re, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
pattern = re.compile(rb"/(?:opt/homebrew|usr/local)/(?:Cellar|opt)/ggml/[^\x00]+")
matches = list(pattern.finditer(data))
for m in matches:
    orig = m.group(0)
    prefix = b"/nonexistent/"
    repl = (prefix + b"singar-ggml-" + b"x" * len(orig))[:len(orig)]
    if len(orig) < len(prefix):
        repl = b"/" + b"x" * (len(orig) - 1)
    assert len(repl) == len(orig)
    data[m.start():m.end()] = repl
if matches:
    open(path, "wb").write(data)
    print(f"==> Isolated bundled libggml.1.dylib ({len(matches)} Homebrew backend path(s) neutralized)")
PY
    fi

    echo "==> Bundled whisper files:"
    ls -lh "$WHISPER_DST"
else
    echo "WARNING: whisper-cli / whisper-server not found on build host; local Whisper will require Homebrew whisper-cpp on target Mac." >&2
fi

# Create Info.plist with interpolated version (single source: $VERSION)
cat << EOF > "$APP_PATH/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$BIN_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>com.singar.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SingAR</string>
    <key>CFBundleDisplayName</key>
    <string>SingAR</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>SingAR требует доступ к микрофону для записи речи и голосовой диктовки.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>SingAR использует распознавание речи для транскрипции вашего голоса в текст.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SingAR требует доступ для автоматической вставки распознанного текста.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>SingAR временно приглушает звук плееров и браузеров только на время голосовой диктовки.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Cleaning extended attributes..."
xattr -cr "$APP_PATH" 2>/dev/null || true

SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
        SIGN_IDENTITY="Apple Development"
    else
        SIGN_IDENTITY="-"
    fi
fi

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "==> Signing the bundle (ad-hoc fallback; no Apple Development certificate on keychain)..."
    if [ -d "$APP_PATH/Contents/Resources/whisper" ]; then
        for nested in "$APP_PATH/Contents/Resources/whisper"/*.dylib "$APP_PATH/Contents/Resources/whisper"/*.so "$APP_PATH/Contents/Resources/whisper/whisper-cli" "$APP_PATH/Contents/Resources/whisper/whisper-server"; do
            [ -f "$nested" ] || continue
            codesign --force --sign - "$nested"
        done
    fi
    codesign --force --sign - --identifier "com.singar.app" --requirement '=designated => identifier "com.singar.app"' --entitlements "$ENTITLEMENTS" --options runtime "$APP_PATH"
else
    echo "==> Signing the bundle with $SIGN_IDENTITY (hardened runtime)..."
    if [ -d "$APP_PATH/Contents/Resources/whisper" ]; then
        for nested in "$APP_PATH/Contents/Resources/whisper"/*.dylib "$APP_PATH/Contents/Resources/whisper"/*.so "$APP_PATH/Contents/Resources/whisper/whisper-cli" "$APP_PATH/Contents/Resources/whisper/whisper-server"; do
            [ -f "$nested" ] || continue
            codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$nested"
        done
    fi
    codesign --force --sign "$SIGN_IDENTITY" --entitlements "$ENTITLEMENTS" --options runtime --timestamp=none "$APP_PATH"
fi

echo "==> Verifying signature (fatal)..."
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign -dv --verbose=4 "$APP_PATH" 2>&1 | head -20 || true

echo "==> spctl assessment (informational only — without notarization rejection is EXPECTED for ad-hoc)..."
spctl -a -t exec -vv "$APP_PATH" || echo "INFO: spctl rejected as expected for ad-hoc without notarization (see README Gatekeeper section)."

echo "==> App size:"
du -sh "$APP_PATH"

# --- Preserve previous DMG for rollback ---
if [ -f "$DMG_PATH" ]; then
    PREV_DMG="${DMG_PATH%.dmg}.prev.dmg"
    echo "==> Preserving previous DMG for rollback: $PREV_DMG"
    mv -f "$DMG_PATH" "$PREV_DMG"
    if [ -f "$SHA_PATH" ]; then
        mv -f "$SHA_PATH" "${PREV_DMG}.sha256"
    fi
fi

DMGBUILD_BIN=""
if [ -x "/opt/anaconda3/bin/dmgbuild" ]; then
    DMGBUILD_BIN="/opt/anaconda3/bin/dmgbuild"
elif command -v dmgbuild >/dev/null 2>&1; then
    DMGBUILD_BIN=$(command -v dmgbuild)
fi

if [ -n "$DMGBUILD_BIN" ] && [ -f "$ROOT/dmg_settings.py" ] && [ -f "$ROOT/dmg_background.png" ]; then
    echo "==> Creating styled DMG via dmgbuild ($DMGBUILD_BIN)..."
    "$DMGBUILD_BIN" -s "$ROOT/dmg_settings.py" \
        -D app="$APP_PATH" \
        -D background="$ROOT/dmg_background.png" \
        -D icon="$ROOT/scripts/dmg_assets/icon.icns" \
        "$DMG_TITLE" "$DMG_PATH"
else
    echo "==> Creating fallback DMG via hdiutil..."
    cp -R "$APP_PATH" "${TEMP_STAGING}/"
    ln -s /Applications "${TEMP_STAGING}/Applications"
    hdiutil create -volname "$DMG_TITLE" \
        -srcfolder "${TEMP_STAGING}" \
        -ov -format UDZO \
        "$DMG_PATH"
fi

if [ -f "$ROOT/scripts/set_dmg_icon.swift" ] && [ -f "$ROOT/scripts/dmg_assets/app_icon.png" ]; then
    echo "==> Setting custom icon on DMG file..."
    swift "$ROOT/scripts/set_dmg_icon.swift" "$DMG_PATH" "$ROOT/scripts/dmg_assets/app_icon.png" || true
fi

echo "==> Generating SHA256 checksum next to artifact..."
(cd "$ROOT" && shasum -a 256 "$(basename "$DMG_PATH")") | tee "$SHA_PATH"

echo "==> Done: $DMG_PATH"
ls -lh "$DMG_PATH" "$SHA_PATH"
echo "==> Rollback: previous DMG (if any) kept as '${DMG_PATH%.dmg}.prev.dmg'. Revert via: mv -f '${DMG_PATH%.dmg}.prev.dmg' '$DMG_PATH'"
