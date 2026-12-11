#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDEVICE="$ROOT/Dependencies/idevice-source"
MINIMUXER="$ROOT/Dependencies/minimuxer"
IDEVICE_PATCH="$ROOT/patches/idevice-tailscale.patch"
MINIMUXER_PATCH="$ROOT/patches/minimuxer-tailscale.patch"

apply_patch_once() {
    local repo="$1" patch_file="$2" name="$3"
    if git -C "$repo" apply --reverse --check "$patch_file" 2>/dev/null; then
        echo "$name patch already applied"
    elif git -C "$repo" apply --check "$patch_file" 2>/dev/null; then
        git -C "$repo" apply "$patch_file"
        echo "Applied $name patch"
    else
        echo "ERROR: $name patch no longer applies to its pinned submodule" >&2
        exit 1
    fi
}

[[ -d "$IDEVICE/.git" || -f "$IDEVICE/.git" ]] || { echo "idevice source submodule is missing" >&2; exit 1; }
[[ -d "$MINIMUXER/.git" || -f "$MINIMUXER/.git" ]] || { echo "minimuxer submodule is missing" >&2; exit 1; }

apply_patch_once "$IDEVICE" "$IDEVICE_PATCH" "idevice"
apply_patch_once "$MINIMUXER" "$MINIMUXER_PATCH" "minimuxer"

# Build both modified dependencies from their pinned source. Never fall back to
# the published upstream IDevice.xcframework binary.
(
    cd "$IDEVICE"
    just macos-ci-check
)

bash "$ROOT/scripts/tailscale/build-tailscalekit.sh"

mkdir -p "$MINIMUXER/DeviceGateway"
rm -rf "$MINIMUXER/DeviceGateway/IDevice.xcframework"
ditto "$IDEVICE/swift/IDevice.xcframework" "$MINIMUXER/DeviceGateway/IDevice.xcframework"

rm -rf "$ROOT/Dependencies/TailscaleKit.xcframework"
ditto "$ROOT/build/tailscale/TailscaleKit.xcframework" "$ROOT/Dependencies/TailscaleKit.xcframework"

[[ -d "$MINIMUXER/DeviceGateway/IDevice.xcframework" ]] || { echo "Modified IDevice.xcframework missing" >&2; exit 1; }
[[ -d "$ROOT/Dependencies/TailscaleKit.xcframework" ]] || { echo "TailscaleKit.xcframework missing" >&2; exit 1; }
echo "Prepared locally built IDevice and TailscaleKit frameworks"
