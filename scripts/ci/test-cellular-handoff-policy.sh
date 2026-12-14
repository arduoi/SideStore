#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
minimuxer="$root/Dependencies/minimuxer"
policy_source="$minimuxer/Sources/Services/CellularHandoffPolicy.swift"
policy_gate="$minimuxer/Sources/Services/AsyncLifecycleGate.swift"
policy_tests="$minimuxer/Tests/CellularHandoffPolicyTests.swift"

for source in "$policy_source" "$policy_gate" "$policy_tests"; do
    if [[ ! -f "$source" ]]; then
        echo "ERROR: required cellular policy source is missing: $source" >&2
        exit 1
    fi
done

mkdir -p "$minimuxer/.build"
test_package="$(mktemp -d "$minimuxer/.build/cellular-policy-tests.XXXXXX")"
trap 'rm -rf "$test_package"' EXIT
mkdir -p \
    "$test_package/Sources/DeviceGatewayAPI" \
    "$test_package/Sources/MinimuxerCommon" \
    "$test_package/Sources/Minimuxer" \
    "$test_package/Tests/MinimuxerTests"

cp "$policy_source" "$test_package/Sources/Minimuxer/"
cp "$policy_gate" "$test_package/Sources/Minimuxer/"
cp "$policy_tests" "$test_package/Tests/MinimuxerTests/"

cat > "$test_package/Sources/DeviceGatewayAPI/ProbeResult.swift" <<'SWIFT'
public enum DeviceConnectionProbeResult: Sendable, Equatable {
    case reachable
    case endpointUnreachable
    case proxyUnavailable
    case proxyAuthenticationFailed
    case timedOut
    case transportFailure
    case invalidConfiguration

    public var isReachable: Bool { self == .reachable }
}

public enum RetainedRPPairingTunnelProbeResult: Sendable, Equatable {
    case notAvailable
    case alive
    case stale
    case transientFailure
}
SWIFT

cat > "$test_package/Sources/MinimuxerCommon/PairingProtocol.swift" <<'SWIFT'
public enum PairingProtocol: String, Codable, Sendable {
    case rppairing
    case lockdown
}
SWIFT

cat > "$test_package/Sources/Minimuxer/DeviceConnectionMode.swift" <<'SWIFT'
enum DeviceConnectionMode: String, Codable, Sendable {
    case localVPN
    case remoteServer
    case notConfigured
}
SWIFT

cat > "$test_package/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CellularHandoffPolicyTests",
    targets: [
        .target(name: "DeviceGatewayAPI", path: "Sources/DeviceGatewayAPI"),
        .target(name: "MinimuxerCommon", path: "Sources/MinimuxerCommon"),
        .target(
            name: "Minimuxer",
            dependencies: ["DeviceGatewayAPI", "MinimuxerCommon"],
            path: "Sources/Minimuxer"
        ),
        .testTarget(
            name: "MinimuxerTests",
            dependencies: ["Minimuxer", "DeviceGatewayAPI", "MinimuxerCommon"],
            path: "Tests/MinimuxerTests"
        )
    ]
)
PACKAGE

swift test --package-path "$test_package" --filter CellularHandoffPolicyTests
