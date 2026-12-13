#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
gateway="$root/Dependencies/minimuxer/DeviceGateway"
mkdir -p "$gateway/.build"
test_package="$(mktemp -d "$gateway/.build/gateway-api-tests.XXXXXX")"
trap 'rm -rf "$test_package"' EXIT

mkdir -p "$test_package/Sources/DeviceGatewayAPI" "$test_package/Tests/DeviceGatewayAPITests"
cp \
  "$gateway/BaseDeviceGateway.swift" \
  "$gateway/DeviceGatewayAPI.swift" \
  "$gateway/DeviceGatewayError.swift" \
  "$gateway/DeviceGatewayLogging.swift" \
  "$test_package/Sources/DeviceGatewayAPI/"
cp "$gateway/Tests/GatewayConnectionConfigurationTests.swift" \
  "$test_package/Tests/DeviceGatewayAPITests/"

cat > "$test_package/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GatewayConnectionSnapshotTests",
    platforms: [.macOS(.v11)],
    dependencies: [.package(path: "../../../Common")],
    targets: [
        .target(
            name: "DeviceGatewayAPI",
            dependencies: [.product(name: "MinimuxerCommon", package: "Common")]
        ),
        .testTarget(
            name: "DeviceGatewayAPITests",
            dependencies: [
                "DeviceGatewayAPI",
                .product(name: "MinimuxerCommon", package: "Common")
            ]
        )
    ]
)
PACKAGE

swift test --package-path "$test_package" --filter GatewayConnectionConfigurationTests
