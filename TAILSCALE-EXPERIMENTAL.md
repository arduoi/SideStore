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

When Embedded Tailscale is selected, SideStore bypasses Minimuxer's Wi-Fi-only precheck, but not its endpoint check: the configured device endpoint is TCP-probed through the authenticated runtime SOCKS5 proxy, followed by a live Remote Pairing/UDID request and the normal Minimuxer readiness probe. Health Check reports the cellular path, TCP reachability, Remote Pairing verification, and TLS-PSK/CDTunnel readiness separately. Existing non-Tailscale modes retain their Wi-Fi and Cellular Refresh behavior. The Cellular Refresh Shortcuts are not used to enable this transport.

The existing `idevice` FFI already routes both the initial Remote Pairing socket and the dynamically negotiated TLS-PSK socket through the same authenticated SOCKS5 configuration. No Minimuxer or `idevice` source change is required for this cellular experiment.

RoamRun uses a different, Mac-side bridge: Bonjour discovery and the Remote Pairing control connection are relayed through a Mac, while a previously negotiated tunnel is monitored for device-originated traffic. On cellular, its Remote Pairing control port may be silent; the optional **Keep debugging on cellular** setting retains an already-established tunnel rather than opening a new Remote Pairing session. This does not establish that SideStore's direct, explicitly addressed SOCKS5 path cannot start a new session over cellular. Therefore, this branch first tests new sessions over the embedded node; no session-persistence workaround is added unless physical logs show it is needed. See [RoamRun's architecture notes](https://github.com/mh-mobile/RoamRun/blob/main/docs/how-it-works.md) and its [bridge state logic](https://github.com/mh-mobile/RoamRun/blob/main/Sources/RoamRun/Bridge/ProxyBridge.swift).

The owner has validated the existing Embedded Tailscale implementation on an iPhone 16 Pro Max running iOS 27.2.1 for self-signing, reinstalling SideStore, and refreshing over Tailscale without USB or LocalDevVPN. **Cellular connectivity remains unverified until the `feature/tailscale-cellular` build is tested on-device.**

## Build and artifact

A push to `feature/tailscale-transport` starts the experimental build. The cellular branch uses an in-fork pull request targeting that branch so GitHub Actions can restore its exact dependency-framework caches; the build job is limited to that cellular PR and fails before framework compilation if either verified cache is unavailable. The PR is not merged, and no upstream repository is changed. The workflow also defines `workflow_dispatch` for manual runs; on `feature/tailscale-cellular`, its cache gate prevents fallback framework compilation when the exact caches cannot be restored. The workflow initializes Minimuxer's nested, commit-pinned `DeviceGateway/idevice-source` submodule and builds only the physical iOS ARM64 IDevice framework when its exact cache is unavailable. It builds only the physical iOS ARM64 TailscaleKit framework from the pinned `Dependencies/libtailscale` checkout when its exact cache is unavailable, then runs SideStore's existing `scripts/ci/workflow.py build` (`make build`, `make fakesign`, `make ipa`). Full multi-platform validation remains available separately through `just macos-ci-check`. Framework caches use exact source revisions, patch and build-script hashes, target architecture, and actual toolchain versions; a restored framework's manifest and XCFramework slice are verified before use. Each cache is saved immediately after its framework build, before IPA compilation. The workflow does not use Apple signing secrets and uploads the IPA, SHA-256 file, source-commit metadata, cache-input manifests, and dSYMs as a GitHub Actions artifact.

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

Record separate results for: embedded-node authorisation; reachability of the official Tailscale node; Remote Pairing verification; TLS-PSK/CDTunnel; RSD/device information; installed-app listing; harmless IPA installation; SideStore refresh; other-app refresh; and persistence after app termination and reboot. For the cellular experiment, first record the four Health Check results (cellular path, authenticated SOCKS5 TCP probe, live Remote Pairing verification, and TLS-PSK/CDTunnel readiness), then attempt a refresh over 5G. If TCP succeeds but Remote Pairing fails, capture the app logs and separately test whether an already-established tunnel survives a Wi-Fi-to-cellular transition; do not infer that a retained-session workaround is required from the Wi-Fi gate alone. The Rust SOCKS5 tests exercise a local simulated proxy; they are not iPhone validation. Background refresh is not claimed or guaranteed by this change.

**Status:** the existing Embedded Tailscale transport passed the owner's stated self-sign/reinstall/refresh test on iPhone 16 Pro Max, iOS 27.2.1, over Tailscale without USB or LocalDevVPN. The cellular branch remains experimental; no cellular refresh success is claimed until the owner validates it on-device.
