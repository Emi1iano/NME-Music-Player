#!/usr/bin/env bash
# Builds Emiliano's Zig backend (backend/simple1/ by default) into the static
# libraries the iPhone app links in:
#     ios/backend/libbackend.a       real iPhones (arm64)
#     ios/backend/libbackend-sim.a   the iOS Simulator on Apple-silicon Macs
# Runs on Windows (Git Bash), macOS or Linux; no Xcode needed.
#
# Why the patched copy of Zig's library: in Zig 0.17.0, std/Io/Threaded.zig
# gives iOS a NullFile without the `fd` field that its own spawnDarwin code
# uses, so ANY program using std.Io.Threaded fails to compile for iOS
# ("no field named 'fd' in struct 'Io.Threaded.NullFile'"). We copy Zig's
# lib folder to a temp folder, let iOS use the normal POSIX NullFile, and
# compile against that copy. Neither Zig's install nor the backend's source
# is changed. Drop the patch once Zig fixes it.
#
# Linking: the Xcode project force-loads these files (OTHER_LDFLAGS) and
# keeps global symbols (STRIP_STYLE = non-global), and the app finds
# clientAPI with DynamicLibrary.process().
#
# Needs: Zig 0.17.0 (ZIG=path/to/zig to override).
# Usage (from frontend/phone):  bash tool/build_backend_ios.sh
set -euo pipefail

ZIG="${ZIG:-$HOME/.zvm/0.17.0/zig.exe}"
[ -x "$ZIG" ] || ZIG="$HOME/.zvm/0.17.0/zig"
[ -x "$ZIG" ] || ZIG="$(command -v zig)"
MIN_IOS=15.0   # = IPHONEOS_DEPLOYMENT_TARGET in the Xcode project

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(git -C "$APP_DIR" rev-parse --show-toplevel)"
SRC="$REPO/${BACKEND_SRC:-backend/simple1}"
[ -f "$SRC/api.zig" ] || { echo "No api.zig in $SRC (merge origin/backend first)"; exit 1; }
REL="${SRC#$REPO/}"
COMMIT="$(git -C "$REPO" log -1 --format=%h -- "$REL")"
echo "Building $REL (last source change: $COMMIT) for iPhone with Zig $("$ZIG" version)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# `zig env` prints  .lib_dir = "C:\\Users\\...\\lib",  (older Zig: JSON "lib_dir": "...")
ZIG_LIB="$("$ZIG" env | grep lib_dir | head -1 | sed 's/^[^=:]*[=:] *"//; s/",* *$//; s#\\\\#/#g')"
[ -d "$ZIG_LIB/std" ] || { echo "Could not find Zig's lib folder"; exit 1; }
cp -r "$ZIG_LIB" "$TMP/lib"
THREADED="$TMP/lib/std/Io/Threaded.zig"
if grep -q '^    \.wasi, \.ios, \.tvos, \.visionos, \.watchos => struct {$' "$THREADED"; then
  sed -i.bak 's/^    \.wasi, \.ios, \.tvos, \.visionos, \.watchos => struct {$/    .wasi, .tvos, .visionos, .watchos => struct {/' "$THREADED"
  echo "  patched Zig's NullFile for iOS (temp copy only)"
else
  echo "  Zig's NullFile looks different: building without the patch"
fi

OUT="$APP_DIR/ios/backend"
mkdir -p "$OUT"
#        file                 zig target
for row in "libbackend.a      aarch64-ios.$MIN_IOS" \
           "libbackend-sim.a  aarch64-ios.$MIN_IOS-simulator"; do
  read -r FILE TARGET <<<"$row"
  (cd "$SRC" && "$ZIG" build-lib api.zig -OReleaseFast -target "$TARGET" -lc \
      --name backend --zig-lib-dir "$TMP/lib" --cache-dir "$TMP/zig-cache" \
      -femit-bin="$OUT/$FILE")
  echo "  $FILE: $(wc -c < "$OUT/$FILE") bytes"
done
echo "Built from $REL ($COMMIT) on $(date +%Y-%m-%d) with Zig $("$ZIG" version)" > "$OUT/BUILT_FROM.txt"
echo "Done. Build the app on a Mac: flutter build ios / flutter run"
