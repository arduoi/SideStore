# Experimental embedded Tailscale transport

This branch adds an **app-scoped** Tailscale userspace node for Remote Pairing. It does not create a Network Extension, change the iOS VPN configuration, or replace the official Tailscale app. Existing Local VPN and Remote Server modes remain available.

## Connection path

1. SideStore starts a persistent `TailscaleNode` using the pinned `libtailscale`/`TailscaleKit` source. Interactive browser authorisation is handled by the in-app `ASWebAuthenticationSession` flow.
2. TailscaleKit supplies its runtime loopback SOCKS5 endpoint and credential. SideStore keeps those values in memory only; the Rust transport rejects non-loopback proxies.
3. Minimuxer passes the proxy configuration to the modified `IdeviceGateway`.
4. The rebuilt Rust `IDevice.xcframework` sends both the initial Remote Pairing connection and the dynamically negotiated TLS-PSK connection through authenticated SOCKS5. The established CDTunnel then carries RSD and the device services (including AFC and installation proxy).

The target is entered in **Settings → Advanced → Connection Config**. Supply the official iPhone Tailscale IP and RemotePairing port, and select **Remote Pairing** as SideStore's preferred pairing protocol. Bonjour discovery is local-network scoped, so it is not used to find the port across the tailnet. The experimental transport currently supports the `idevice` gateway with a Remote Pairing pairing file. The SOCKS endpoint, port and password come from the running node at runtime; TailscaleKit specifies the fixed SOCKS username `tsnet`. Do not copy proxy credentials into settings.

The generated TailscaleKit XCFramework is built with an iOS 15 minimum so merely embedding it does not raise SideStore's existing iOS 15 floor. The optional URLSession proxy helpers and the LocalAPI client are availability-annotated for iOS 17/macOS 14; the experimental SideStore controls remain gated to iOS 17 or later. Existing iOS 15 connection modes remain available, although physical launch compatibility on iOS 15 is still unverified.

## Cellular experiment (`feature/tailscale-cellular`)

When Embedded Tailscale is selected, the configured device endpoint is TCP-probed through the authenticated runtime SOCKS5 proxy. If that probe fails on cellular, Minimuxer may preserve the endpoint only when the exact, already-cached Remote Pairing/CDTunnel identity still matches the endpoint, port, connection configuration generation and pairing generation. Readiness then sends a fresh `UniqueDeviceID` GetValue request over that existing adapter; it does not open a new tunnel for a missing or mismatched session. A stale matching session is released before the normal verified recovery path is attempted. Existing non-Tailscale modes retain their Wi-Fi and Cellular Refresh behavior. The Cellular Refresh Shortcuts are not used to enable this transport.

The existing `idevice` FFI routes both the initial Remote Pairing socket and the dynamically negotiated TLS-PSK socket through the authenticated runtime SOCKS5 configuration. The Minimuxer prototype adds session-identity checks, safe invalidation, endpoint retention during a foreground Wi-Fi-to-cellular transition, and a live RSD liveness probe. Credentials remain runtime-only and are not logged.

RoamRun uses a different, Mac-side bridge: Bonjour discovery and the Remote Pairing control connection are relayed through a Mac, while a previously negotiated tunnel is monitored for device-originated traffic. The comparison motivated testing the already-established tunnel; it does not establish that SideStore's direct, explicitly addressed SOCKS5 path can or cannot start a new session over cellular. See [RoamRun's architecture notes](https://github.com/mh-mobile/RoamRun/blob/main/docs/how-it-works.md) and its [bridge state logic](https://github.com/mh-mobile/RoamRun/blob/main/Sources/RoamRun/Bridge/ProxyBridge.swift).

The owner has validated the existing Embedded Tailscale implementation on an iPhone 16 Pro Max running iOS 27.2.1 for self-signing, reinstalling SideStore, and refreshing over Tailscale without USB or LocalDevVPN. **Cellular connectivity remains unverified until the `feature/tailscale-cellular` build is tested on-device.**

## Build and artifact

The experimental workflow supports `workflow_dispatch`; run it directly against `feature/tailscale-cellular` on the personal fork, without opening a pull request. Its build job verifies the pinned Minimuxer checkout, restores or source-builds the physical iOS ARM64 IDevice and TailscaleKit frameworks, then runs SideStore's existing `scripts/ci/workflow.py build` (`make build`, `make fakesign`, `make ipa`). Full multi-platform validation remains available separately through `just macos-ci-check`. Framework caches use exact source revisions, patch and build-script hashes, target architecture, and actual toolchain versions; a restored framework's manifest and XCFramework slice are verified before use. Each cache is saved immediately after its framework build, before IPA compilation. The workflow does not use Apple signing secrets and uploads the IPA, SHA-256 file, source-commit metadata, cache-input manifests, and dSYMs as a GitHub Actions artifact.

The Rust transport is committed on `feature/tailscale-transport` in `arduoi/idevice`; `arduoi/minimuxer` pins that exact source commit as a nested git submodule and contains the corresponding gateway integration. SideStore pins the Minimuxer revision as its submodule. The build uses those committed forks and generated source-built frameworks rather than parent-side transport patch files or an unmodified upstream IDevice binary. No upstream development branch is changed.

## NixOS / iLoader installation

1. Install iLoader from the unstable Nix package set, or its official flake:
   ```sh
   nix profile install github:NixOS/nixpkgs/nixpkgs-unstable#iloader
   # Or use the official iLoader flake's default package:
   nix profile install github:nab138/iloader
   ```
   On Linux, ensure `usbmuxd` is installed and running.
2. Download `SideStore.ipa` from the workflow artifact and verify it against the included `SideStore.ipa.sha256`.
3. Connect the iPhone by USB, unlock it, trust the computer, and complete the one-time pairing/installation flow in iLoader. Allow iLoader to install the pairing files and free-Apple-ID signing certificate as prompted.
4. Open SideStore, select **Remote Pairing** as the preferred pairing protocol, choose **Embedded Tailscale** in Connection Config, enter the iPhone's official Tailscale IP and RemotePairing port, and authenticate the embedded node in the browser sheet.
5. Save the settings, foreground SideStore, and refresh. Use Health Check and logs to record which boundary succeeds or fails before attempting app installation.

## Device test sequence

Record separate results for: embedded-node authorisation; reachability of the official Tailscale node; Remote Pairing verification; TLS-PSK/CDTunnel; RSD/device information; installed-app listing; harmless IPA installation; SideStore refresh; other-app refresh; and persistence after app termination and reboot. For the cellular acceptance test, first complete a normal refresh on Wi-Fi and note the CDTunnel session ID in the logs. Keep SideStore foregrounded, turn Wi-Fi off so the path is cellular-only, and trigger a real SideStore app refresh. Record the authenticated SOCKS5 TCP probe result, the fresh retained-tunnel RSD probe, the subsequent reuse/session ID, and whether the refresh completes. Acceptance requires the existing session ID to be reused and the real refresh to succeed; Health Check alone is insufficient. Then restore Wi-Fi and confirm the baseline remains intact. A separate cold-launch-on-cellular trial is diagnostic only and must not be reported as retained-session success. The Rust SOCKS5 tests exercise a local simulated proxy; they are not iPhone validation. Background refresh is not claimed or guaranteed by this change.

**Status:** the existing Embedded Tailscale transport passed the owner's stated self-sign/reinstall/refresh test on iPhone 16 Pro Max, iOS 27.2.1, over Tailscale without USB or LocalDevVPN. The cellular branch remains experimental; no cellular refresh success is claimed until the owner validates it on-device.
