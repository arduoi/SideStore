#!/usr/bin/env bash
# Build from the pinned libtailscale checkout.
# Usage: bash scripts/tailscale/build-tailscalekit.sh [--ios-device-only]
# Omitting the option preserves the full iOS + Simulator + macOS build.
set -euo pipefail

BUILD_PROFILE="${1:-full}"
case "$BUILD_PROFILE" in
  full) ;;
  --ios-device-only) BUILD_PROFILE="ios-device" ;;
  *)
    echo "Usage: $0 [--ios-device-only]" >&2
    exit 2
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

run_timed_stage() {
  local name="$1"
  shift
  bash "$REPO_ROOT/scripts/ci/timed-stage.sh" "$name" "$@"
}
LIBTAILSCALE_DIR="$REPO_ROOT/Dependencies/libtailscale"
SWIFT_DIR="$LIBTAILSCALE_DIR/swift"
OUTPUT_DIR="$REPO_ROOT/build/tailscale"
mkdir -p "$OUTPUT_DIR"
OUTPUT_XCFW="$OUTPUT_DIR/TailscaleKit.xcframework"
PRIVACY_PLIST="$SCRIPT_DIR/PrivacyInfo.xcprivacy"

if [[ "$BUILD_PROFILE" == "ios-device" ]]; then
  echo "=== Building TailscaleKit xcframework (iOS device arm64 only) ==="
else
  echo "=== Building TailscaleKit xcframework (iOS + iOS Simulator + macOS arm64) ==="
fi
echo "libtailscale: $LIBTAILSCALE_DIR"
echo "Go version: $(go version)"
echo "Xcode: $(xcodebuild -version | head -1)"

# Verify submodule is present
if [ ! -f "$SWIFT_DIR/Makefile" ]; then
  echo "ERROR: vendor/libtailscale/swift/Makefile not found"
  echo "Run: git submodule update --init --recursive"
  exit 1
fi

# Clean previous build artifacts
rm -rf "$SWIFT_DIR/build/"

# --------------------------------------------------------------------------
# vendor/libtailscale tracks UPSTREAM tailscale/libtailscale.
#
# Upstream is slow-moving — it pinned tailscale.com v1.94.1 for six months
# while Tailscale shipped through v1.102.3 — so this repo used to carry a fork
# (indiagrams/libtailscale) purely to bump that pin and add nine lines of
# NSLog tracing. A whole second repository, plus a cross-repo PAT, for nine
# lines and a `go get`.
#
# Both are now reproduced here at build time instead:
#   1. the version comes from tailscale/TAILSCALE_VERSION (this repo)
#   2. local changes live in tailscale/patches/*.patch (this repo)
#
# Everything that made the fork necessary is visible and reviewable in one
# place, and there is no second repo to keep in sync.
# --------------------------------------------------------------------------
TSNET_VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/TAILSCALE_VERSION")"
if [ -z "$TSNET_VERSION" ]; then
  echo "ERROR: tailscale/TAILSCALE_VERSION is empty"
  exit 1
fi
case "$TSNET_VERSION" in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "ERROR: TAILSCALE_VERSION must look like v1.102.3 (got '$TSNET_VERSION')"; exit 1 ;;
esac
echo "--- tailscale.com ${TSNET_VERSION} (from tailscale/TAILSCALE_VERSION) ---"

# Apply local patches to the submodule working tree.
#
# `git apply --check` first so a patch that no longer applies is a hard error
# rather than a half-patched tree. This is the same discipline as the
# module-cache patches below: never build silently from a source that is not
# what we think it is.
if [ -d "$SCRIPT_DIR/patches" ]; then
  for patch in "$SCRIPT_DIR"/patches/*.patch; do
    [ -e "$patch" ] || continue
    name="$(basename "$patch")"
    if git -C "$LIBTAILSCALE_DIR" apply --reverse --check "$patch" 2>/dev/null; then
      echo "--- Patch already applied, skipping: $name ---"
    elif git -C "$LIBTAILSCALE_DIR" apply --check "$patch" 2>/dev/null; then
      git -C "$LIBTAILSCALE_DIR" apply "$patch"
      echo "--- Applied patch: $name ---"
    else
      echo "ERROR: patch does not apply to vendor/libtailscale: $name"
      echo "Upstream libtailscale has changed underneath it. Decide which case this is:"
      echo "  - upstream ABSORBED the fix  -> DELETE the patch, do not rebase it"
      echo "    (read the upstream file and confirm the mechanism is present;"
      echo "     a patch that merely stopped applying proves only that text moved)"
      echo "  - upstream moved around it   -> REBASE the patch"
      echo "Do not remove the patch until its intended behavior has been verified upstream."
      exit 1
    fi
  done
fi

# Move the submodule's go.mod onto the version we actually want to build.
# Upstream's pin is only a starting point; TAILSCALE_VERSION above is the
# source of truth. This edits the submodule working tree, which is why
# vendor/libtailscale is expected to be dirty during a build.
echo "--- go get tailscale.com@${TSNET_VERSION} ---"
if ! run_timed_stage "Resolve Tailscale Go module graph" \
  bash -c 'cd "$1" && go get "tailscale.com@$2" && go mod tidy' \
  _ "$LIBTAILSCALE_DIR" "$TSNET_VERSION"; then
  echo "ERROR: could not move libtailscale onto tailscale.com@${TSNET_VERSION}"
  echo "The bindings may not compile against this version."
  exit 1
fi

cd "$SWIFT_DIR"

# Both module-cache patches target the same file — define the path once here.
#
# The path is derived from TSNET_VERSION rather than hardcoded. It used to be
# pinned to v1.96.4, which silently rotted the moment the dependency was bumped: the
# path stopped resolving, both patches below hit their "not found" WARNING branch, and
# the build produced an xcframework missing the Bus nil guard — a crash fix — with no
# error. Deriving it keeps the patches attached to whatever version is actually built.
# PATCH-REGISTRY: @module-cache-bus-guard
# Inline patch, no .patch file. ci/check-patch-registry.sh requires this
# marker for every module-cache path the script derives, so a second inline
# patch cannot be added without a registry row (W-5).
TSNET_GO="$(go env GOMODCACHE)/tailscale.com@${TSNET_VERSION}/tsnet/tsnet.go"
if [ ! -f "$TSNET_GO" ]; then
  echo "ERROR: $TSNET_GO not found — run 'go mod download' in $LIBTAILSCALE_DIR first"
  exit 1
fi

# Patch 1 (darwin os.Executable fallback, tailscale#19052) was REMOVED 2026-08-29.
#
# It merged upstream 2026-03-21 and shipped in v1.98.0. The pin has been v1.102.3
# since the last bump, so the block did nothing but print "already applied" on
# every build — verified by reading `case "ios", "darwin":` in tsnet.go at the
# tag, not by trusting the release date.
#
# It was kept "in case the dependency is ever pinned back below v1.98". That is a
# real scenario and it is now unguarded: pinning below v1.98 will fail
# TailscaleNode.init() with "tsnet: cannot find executable path". The guard below
# turns that into a clear error instead of a confusing runtime one, which is the
# trade v0.2 asks for — carry nothing an adopter would inherit.
case "$TSNET_VERSION" in
  v1.9[0-7].*|v1.[0-8][0-9].*)
    echo "ERROR: TAILSCALE_VERSION is $TSNET_VERSION, below v1.98.0."
    echo "       The darwin os.Executable fallback (tailscale#19052) first shipped in"
    echo "       v1.98.0, and this repo no longer carries it as a patch. Without it,"
    echo "       TailscaleNode.init() fails with 'tsnet: cannot find executable path'"
    echo "       when TailscaleKit runs as a macOS framework."
    echo "       Either pin v1.98.0 or newer, or restore the patch from git history:"
    echo "         git log -S 'darwin os.Executable fallback' -- tailscale/build-tailscalekit.sh"
    exit 1
    ;;
esac

# Patch 2: Bus nil guard in tsnet.close().
# STILL REQUIRED — this one is NOT upstream. Verified present in unpatched form
# (`s.sys.Bus.Get().Close()`) in v1.102.3. Unlike Patch 1 it has no upstream PR, so it
# must be re-applied on every dependency bump until it is contributed and released.
# s.sys.Bus.Get().Close() crashes (EXC_BAD_ACCESS) if close() runs while Bus
# hasn't been initialised. SubSystem.Get() panics (→ EXC_BAD_ACCESS at 0x0 via
# Go runtime nil-deref) when the subsystem value hasn't been Set().
# Fix: use GetOK() which returns (value, bool) without panicking, guarded by
# s.sys != nil so we only attempt Bus access when s.start() completed.
if [ -f "$TSNET_GO" ]; then
  chmod u+w "$TSNET_GO" 2>/dev/null || true
  if grep -q 'Bus.GetOK()' "$TSNET_GO"; then
    echo "--- Bus nil guard (GetOK) already applied ---"
  elif grep -q 'if s.sys != nil' "$TSNET_GO" || grep -q 's.sys.Bus.Get().Close()' "$TSNET_GO"; then
    # Rewrite in place with python3, NOT `sed -i`. The Go module cache directory is
    # read-only, and `sed -i` writes a temp file into the target's directory, so it fails
    # with "Permission denied" even after chmod u+w on the file itself. python3 opens the
    # existing file for writing, which only needs the file bit. (Patch 1 above always used
    # python3 and worked; Patch 2 used sed and silently did nothing.)
    #
    # W-6. The "intermediate" state is this repo's OWN earlier patch, left in a
    # stale GOMODCACHE. Upgrading it used to rewrite only the inner line:
    #
    #     if bus := s.sys.Bus.Get(); bus != nil {
    #       ->  if bus, ok := s.sys.Bus.GetOK(); ok && bus != nil {
    #
    # That swaps Get() for GetOK() but leaves the block WITHOUT the
    # 'if s.sys != nil' wrapper the fresh path produces. GetOK() stops
    # SubSystem.Get() panicking on an unset subsystem; it does nothing about
    # s.sys itself being nil, which is the EXC_BAD_ACCESS this patch exists to
    # fix. The result then PASSED the post-patch assertion, because that grepped
    # only for 'Bus.GetOK()' -- which the weaker form satisfies. A check the
    # broken output passes is not a check.
    #
    # So the whole intermediate block is replaced, producing output identical to
    # the fresh path, and an unrecognised stale block is refused rather than
    # half-upgraded. The assertion below now requires both halves.
    python3 -c "
import sys
p = '$TSNET_GO'
with open(p) as f:
    c = f.read()

original = '\to.sys.Bus.Get().Close()'.replace('o.', 's.')
guard = ('\tif s.sys != nil {\n'
         '\t\tif bus, ok := s.sys.Bus.GetOK(); ok && bus != nil {\n'
         '\t\t\tbus.Close()\n'
         '\t\t}\n'
         '\t}')

# W-6: replace the whole intermediate BLOCK, not just its first line -- see the
# shell comment above this python invocation for why.
intermediate_block = ('\tif bus := s.sys.Bus.Get(); bus != nil {\n'
                      '\t\tbus.Close()\n'
                      '\t}')
intermediate_marker = 'if bus := s.sys.Bus.Get(); bus != nil {'

if intermediate_block in c:
    c = c.replace(intermediate_block, guard)
    label = 'Upgraded Bus nil guard to GetOK() (full guard restored)'
elif original in c:
    c = c.replace(original, guard)
    label = 'Applied Bus nil guard (GetOK) patch'
elif intermediate_marker in c:
    sys.exit('ERROR: Bus nil guard — found a partial older guard whose block shape '
             'is not recognised, so upgrading it would be guesswork. '
             'Clear the module cache and rebuild: go clean -modcache')
else:
    sys.exit('ERROR: Bus nil guard — no known pattern matched in tsnet.go')

with open(p, 'w') as f:
    f.write(c)
print('--- ' + label + ' ---')
"
  else
    echo "ERROR: could not apply Bus nil guard — tsnet.go structure unexpected"
    exit 1
  fi

  # Fail loudly if the guard is not present. This patch is a crash fix
  # (EXC_BAD_ACCESS in tsnet.close()) and is NOT upstream, so shipping an
  # xcframework without it must never be silent.
  # Both halves, not just GetOK(). The weaker form -- GetOK() with no
  # `if s.sys != nil` wrapper -- satisfied a grep for 'Bus.GetOK()' alone while
  # still nil-dereferencing s.sys, so this assertion used to pass on precisely
  # the output that was broken (W-6).
  if ! grep -q 'Bus.GetOK()' "$TSNET_GO"; then
    echo "ERROR: Bus nil guard missing from $TSNET_GO after patching — refusing to build"
    exit 1
  fi
  if ! grep -q 'if s.sys != nil' "$TSNET_GO"; then
    echo "ERROR: Bus nil guard is present but NOT wrapped in 'if s.sys != nil' in $TSNET_GO."
    echo "       GetOK() alone stops the unset-subsystem panic; it does not stop s.sys"
    echo "       itself being nil, which is the EXC_BAD_ACCESS this patch exists to fix."
    echo "       Usually a stale module cache: go clean -modcache, then rebuild."
    exit 1
  fi
else
  echo "WARNING: $TSNET_GO not found — run 'go mod download' in vendor/libtailscale first"
fi

# Deployment floors for the built slices.
#
# TailscaleKit.xcodeproj defaults to iOS 18.1 and macOS 15.0/15.6. The app
# still supports iOS 15, so the iOS XCFramework must not require iOS 17 merely
# because its optional URLSession proxy helper uses ProxyConfiguration. The
# tracked 0002 patch availability-annotates those helper methods (iOS 17 / macOS
# 14); the core tsnet APIs used by SideStore have no such requirement. The Go
# iOS archive already targets iOS 12.0. The iOS 15 slice is compile-validated
# by this workflow; physical iOS 15 launch compatibility remains unverified.
#
# The macOS slice stays at 14.0, the minimum required by the helper API.
IOS_MIN=15.0
MACOS_MIN=14.0

if [[ "$BUILD_PROFILE" == "ios-device" ]]; then
  echo "=== Building TailscaleKit.xcframework (iOS device arm64 only) ==="
  run_timed_stage "Tailscale Go iOS arm64 archive" \
    bash -c 'cd "$1" && make c-archive-ios' _ "$LIBTAILSCALE_DIR"

  IOS_FW="./build/Build/Products/Release-iphoneos/TailscaleKit.framework"
  run_timed_stage "TailscaleKit iOS arm64 framework compile" \
    xcodebuild build -scheme "TailscaleKit (iOS)" \
      -derivedDataPath build -configuration Release \
      -destination 'generic/platform=iOS' \
      CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN"

  if [[ ! -d "$IOS_FW" ]]; then
    echo "ERROR: expected iOS device framework not found: $IOS_FW" >&2
    exit 1
  fi
  cp "$PRIVACY_PLIST" "$IOS_FW/PrivacyInfo.xcprivacy"

  IOS_ONLY_XCFW="./build/Build/Products/Release-ios-device/TailscaleKit.xcframework"
  rm -rf "$IOS_ONLY_XCFW"
  mkdir -p "$(dirname "$IOS_ONLY_XCFW")"
  run_timed_stage "TailscaleKit iOS arm64 XCFramework assembly" \
    xcodebuild -create-xcframework \
      -framework "$IOS_FW" \
      -output "$IOS_ONLY_XCFW"

  rm -rf "$OUTPUT_XCFW"
  cp -R "$IOS_ONLY_XCFW" "$OUTPUT_XCFW"
  [[ -d "$OUTPUT_XCFW/ios-arm64" ]] || {
    echo "ERROR: expected ios-arm64 slice not found in $OUTPUT_XCFW" >&2
    exit 1
  }
  echo "=== TailscaleKit iOS device XCFramework built successfully ==="
  ls "$OUTPUT_XCFW/"
  exit 0
fi

# Deliberately not piped to a prettifier: piping reports the PRETTIFIER's exit
# code, so a failed build reads as success. This repo has paid for that once.
echo "--- Building iOS slice (device arm64, min $IOS_MIN, ~2-3 min) ---"
run_timed_stage "Tailscale Go iOS arm64 archive" bash -c 'cd "$1" && make c-archive-ios' _ "$LIBTAILSCALE_DIR"
mkdir -p build
run_timed_stage "TailscaleKit iOS arm64 framework compile" xcodebuild build -scheme "TailscaleKit (iOS)" \
  -derivedDataPath build -configuration Release \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN"

echo "--- Building iOS Simulator slice (arm64+x86_64, min $IOS_MIN, ~2-3 min) ---"
run_timed_stage "Tailscale Go iOS simulator archives" bash -c 'cd "$1" && make c-archive-ios-sim' _ "$LIBTAILSCALE_DIR"
run_timed_stage "TailscaleKit iOS simulator framework compile" xcodebuild build -scheme "TailscaleKit (Simulator)" \
  -derivedDataPath build -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN"

echo "--- Building macOS slice (arm64, min $MACOS_MIN, ~2-3 min) ---"
run_timed_stage "Tailscale Go macOS archive" bash -c 'cd "$1" && make MACOS_TARGET="$2" c-archive' _ "$LIBTAILSCALE_DIR" "$MACOS_MIN"
run_timed_stage "TailscaleKit macOS framework compile" xcodebuild build -scheme "TailscaleKit (macOS)" \
  -derivedDataPath build -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"

# Framework paths after build
IOS_FW="./build/Build/Products/Release-iphoneos/TailscaleKit.framework"
SIM_FW="./build/Build/Products/Release-iphonesimulator/TailscaleKit.framework"
MACOS_FW="./build/Build/Products/Release/TailscaleKit.framework"

# Verify all three frameworks were produced
for fw in "$IOS_FW" "$SIM_FW" "$MACOS_FW"; do
  if [ ! -d "$fw" ]; then
    echo "ERROR: expected framework not found: $fw"
    ls -la "./build/Build/Products/" || true
    exit 1
  fi
done
echo "--- All three slices verified ---"

# Re-sign the macOS framework with a fresh ad-hoc signature (no linker-signed flag).
# Must be done AFTER PrivacyInfo.xcprivacy is injected into Versions/A/Resources/ below
# (see deferred injection note), but we sign the FRAMEWORK (not just the binary) so that
# Versions/A/_CodeSignature/CodeResources covers all content including PrivacyInfo.xcprivacy.
# Done at the end of this script after all injections are complete.

# Inject PrivacyInfo.xcprivacy into each slice.
# iOS/Simulator: flat bundles — PrivacyInfo.xcprivacy goes at the bundle root.
# macOS: versioned bundle — PrivacyInfo.xcprivacy must be in Versions/A/Resources/ so that
# it is covered by the Versions/A/_CodeSignature/CodeResources seal. Placing it at the
# versioned bundle root (outside Versions/) leaves it unsealed, causing App Store error 90238.
echo "--- Injecting PrivacyInfo.xcprivacy into all slices ---"
cp "$PRIVACY_PLIST" "$IOS_FW/PrivacyInfo.xcprivacy"
cp "$PRIVACY_PLIST" "$SIM_FW/PrivacyInfo.xcprivacy"
cp "$PRIVACY_PLIST" "$MACOS_FW/Versions/A/Resources/PrivacyInfo.xcprivacy"
# Also remove Info.plist from the macOS versioned bundle root if present.
# It is a duplicate (canonical copy: Versions/A/Resources/Info.plist accessible via Resources->
# symlink) and its presence at the versioned bundle root triggers the same 90238 unsealed error.
rm -f "$MACOS_FW/Info.plist"

# Create 3-slice xcframework (xcodebuild auto-generates Info.plist with all platform metadata)
echo "--- Creating xcframework with iOS + Simulator + macOS ---"
mkdir -p "./build/Build/Products/Release-all"
run_timed_stage "TailscaleKit full XCFramework assembly" xcodebuild -create-xcframework \
  -framework "$IOS_FW" \
  -framework "$SIM_FW" \
  -framework "$MACOS_FW" \
  -output "./build/Build/Products/Release-all/TailscaleKit.xcframework"

# Copy to vendor/ for Xcode to consume
echo "--- Copying to $OUTPUT_XCFW ---"
rm -rf "$OUTPUT_XCFW"
cp -R "./build/Build/Products/Release-all/TailscaleKit.xcframework" "$OUTPUT_XCFW"

# Re-sign the macOS slice in vendor/ with a fresh ad-hoc (no linker-signed flag).
# The Go linker embeds adhoc,linker-signed; without --force Xcode's archive step can't
# replace the signature. Signing the FRAMEWORK (not just the binary) ensures the seal
# covers Versions/A/Resources/PrivacyInfo.xcprivacy.
#
# CRITICAL: Sign from a temp copy that has Headers/ and Modules/ removed (mirroring
# what Xcode's builtin-copy -exclude Headers -exclude Modules does when embedding).
# If we seal the full vendor (including Headers/Modules), the _CodeSignature/CodeResources
# references those files, but Xcode strips them on embed → "invalid resource directory".
# By signing the stripped copy, the resulting CodeResources covers exactly the same set
# of files that will survive the Xcode embed step, so codesign --verify passes on the
# embedded framework and macOS can load it.
VENDOR_MACOS_FW="$OUTPUT_XCFW/macos-arm64/TailscaleKit.framework"
echo "--- Re-signing macOS framework (from embed-equivalent temp copy) ---"
SIGN_TEMP=$(mktemp -d)
cp -R "$VENDOR_MACOS_FW" "$SIGN_TEMP/TailscaleKit.framework"
rm -rf "$SIGN_TEMP/TailscaleKit.framework/Versions/A/Headers"
rm -rf "$SIGN_TEMP/TailscaleKit.framework/Versions/A/Modules"
rm -f  "$SIGN_TEMP/TailscaleKit.framework/Headers"
rm -f  "$SIGN_TEMP/TailscaleKit.framework/Modules"
codesign --force --sign - "$SIGN_TEMP/TailscaleKit.framework"
# Copy _CodeSignature and re-signed binary back to vendor
mkdir -p "$VENDOR_MACOS_FW/Versions/A/_CodeSignature"
cp "$SIGN_TEMP/TailscaleKit.framework/Versions/A/_CodeSignature/CodeResources" \
   "$VENDOR_MACOS_FW/Versions/A/_CodeSignature/CodeResources"
cp "$SIGN_TEMP/TailscaleKit.framework/Versions/A/TailscaleKit" \
   "$VENDOR_MACOS_FW/Versions/A/TailscaleKit"
rm -rf "$SIGN_TEMP"
echo "--- Verification (vendor verifies as-is; embedded copy verifies after Headers/Modules stripped) ---"

echo "=== TailscaleKit.xcframework built successfully ==="
echo "Slices:"
ls "$OUTPUT_XCFW/"