# Experimental embedded Tailscale transport

This branch adds an **app-scoped** Tailscale userspace node for Remote Pairing. It does not create a Network Extension, change the iOS VPN configuration, or replace the official Tailscale app. Existing Local VPN and Remote Server modes remain available.

## Connection path

1. SideStore starts a persistent `TailscaleNode` using the pinned `libtailscale`/`TailscaleKit` source. Interactive browser authorisation is handled by the in-app `ASWebAuthenticationSession` flow.
2. TailscaleKit supplies its runtime loopback SOCKS5 endpoint and credential. SideStore keeps those values in memory only; the Rust transport rejects non-loopback proxies.
3. Minimuxer passes the proxy configuration to the modified `IdeviceGateway`.
4. The rebuilt Rust `IDevice.xcframework` sends both the initial Remote Pairing connection and the dynamically negotiated TLS-PSK connection through authenticated SOCKS5. The established CDTunnel then carries RSD and the device services (including AFC and installation proxy).

The target is entered in **Settings → Advanced → Connection Config**. Supply the official iPhone Tailscale IP and RemotePairing port, and select **Remote Pairing** as SideStore's preferred pairing protocol. Bonjour discovery is local-network scoped, so it is not used to find the port across the tailnet. The experimental transport currently supports the `idevice` gateway with a Remote Pairing pairing file. The SOCKS endpoint, port and password come from the running node at runtime; TailscaleKit specifies the fixed SOCKS username `tsnet`. Do not copy proxy credentials into settings.

The generated TailscaleKit XCFramework is built with an iOS 15 minimum so merely embedding it does not raise SideStore's existing iOS 15 floor. The optional URLSession proxy helpers and the LocalAPI client are availability-annotated for iOS 17/macOS 14; the experimental SideStore controls remain gated to iOS 17 or later. Existing iOS 15 connection modes remain available, although physical launch compatibility on iOS 15 is still unverified.

## Build and artifact

A push to `feature/tailscale-transport` starts the experimental build; the workflow also defines `workflow_dispatch` for manual runs when GitHub exposes the branch workflow in the Actions UI. The workflow builds the patched Rust library from the pinned `Dependencies/idevice-source` checkout, builds TailscaleKit from the pinned `Dependencies/libtailscale` checkout, and then runs SideStore's existing `scripts/ci/workflow.py build` (`make build`, `make fakesign`, `make ipa`). It does not use Apple signing secrets. The workflow uploads the IPA, SHA-256 file, source-commit metadata and dSYMs as a GitHub Actions artifact.

The Rust and Minimuxer changes are committed on `feature/tailscale-transport` in the `arduoi/idevice` and `arduoi/minimuxer` forks, and the parent gitlinks pin those exact commits. Matching patch files in `patches/` provide an auditable, idempotent build check; the preparation script applies them only if the pinned source does not already contain them. It builds the modified IDevice XCFramework and copies it into Minimuxer's local package path, so the upstream binary cannot silently substitute for it. No upstream development branch is changed.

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

Record separate results for: embedded-node authorisation; reachability of the official Tailscale node; Remote Pairing verification; TLS-PSK/CDTunnel; RSD/device information; installed-app listing; harmless IPA installation; SideStore refresh; other-app refresh; and persistence after app termination and reboot. The Rust SOCKS5 tests exercise a local simulated proxy; they are not iPhone validation. Background refresh is not claimed or guaranteed by this change.

**Status:** experimental. No end-to-end operation is considered functional until the physical iPhone test sequence is completed.
