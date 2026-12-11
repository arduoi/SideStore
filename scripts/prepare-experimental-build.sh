#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MINIMUXER="$ROOT/Dependencies/minimuxer"
TAILSCALE_FRAMEWORK="$ROOT/Dependencies/TailscaleKit.xcframework"

[[ -d "$MINIMUXER/.git" || -f "$MINIMUXER/.git" ]] || {
    echo "ERROR: Minimuxer submodule is missing" >&2
    exit 1
}

bash "$MINIMUXER/scripts/build-idevice-xcframework.sh" --ios-device-only
bash "$ROOT/scripts/tailscale/build-tailscalekit.sh" --ios-device-only

[[ -d "$MINIMUXER/DeviceGateway/idevice-source/swift/IDevice.xcframework" ]] || {
    echo "ERROR: pinned IDevice.xcframework is missing after its source build" >&2
    exit 1
}
rm -rf "$TAILSCALE_FRAMEWORK"
ditto "$ROOT/build/tailscale/TailscaleKit.xcframework" "$TAILSCALE_FRAMEWORK"
[[ -d "$TAILSCALE_FRAMEWORK" ]] || {
    echo "ERROR: locally built TailscaleKit.xcframework is missing" >&2
    exit 1
}
echo "Prepared the git-pinned IDevice and locally built TailscaleKit frameworks"
