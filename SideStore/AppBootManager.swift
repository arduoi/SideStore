//
//  AppBootManager.swift
//  SideStore
//
//  Created by Magesh K on 9/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer

public final class AppBootManager {
    public static let shared = AppBootManager()
    
    private let lock = NSLock()
    
    private var cachedNeedsPairingPrompt = false
    public var needsPairingPrompt: Bool {
        get { lock.withLock { cachedNeedsPairingPrompt } }
        set { lock.withLock { cachedNeedsPairingPrompt = newValue } }
    }
    
    private var cachedNeedsSideJITPrompt = false
    public var needsSideJITPrompt: Bool {
        get { lock.withLock { cachedNeedsSideJITPrompt } }
        set { lock.withLock { cachedNeedsSideJITPrompt = newValue } }
    }
    
    private init() {}
    

    public nonisolated func startMinimuxer(pairingFile: String) async throws {
        try await startMinimuxer(
            pairingFile: pairingFile,
            embeddedTransportAlreadyReady: false,
            validatePairing: true
        )
    }

    nonisolated func startMinimuxerForForegroundRecovery(pairingFile: String) async throws {
        try await startMinimuxer(
            pairingFile: pairingFile,
            embeddedTransportAlreadyReady: true,
            validatePairing: false
        )
    }

    private nonisolated func startMinimuxer(
        pairingFile: String,
        embeddedTransportAlreadyReady: Bool,
        validatePairing: Bool
    ) async throws {
        debugLog("[AppBootManager] startMinimuxer() entered")
        defer { debugLog("[AppBootManager] startMinimuxer() exited") }
        syncMinimuxerBackendFromUserDefaults()
        
        if UserDefaults.standard.enableEMPforWireguard {
            debugLog("[AppBootManager] Starting EMProxy before minimuxer...")
            try await startEMProxy()
        }

        let preferred = PairingFileManager.shared.preferredProtocol
        #if os(iOS)
        if ConnectionConfig.shared.useTailscaleTransport {
            guard #available(iOS 17.0, *) else {
                throw OperationError.notReachable(reason: "Embedded Tailscale requires iOS 17 or later.")
            }
            let activePairingProtocol = preferred ?? PairingFileManager.shared.persistedActiveProtocol
            guard activePairingProtocol == .rppairing else {
                throw OperationError.notReachable(reason: "Embedded Tailscale currently requires a Remote Pairing pairing file.")
            }
            // Install the runtime SOCKS route before minimuxer can start any device socket.
            if !embeddedTransportAlreadyReady {
                try await TailscaleNodeManager.shared.startIfConfigured()
            }
        }
        #endif

        try await minimuxerStart(pairingFile, preferred: preferred)
        
        if validatePairing {
            // Validate the pairing during normal boot. Foreground recovery has
            // already validated the retained route and must not issue a second
            // RSD request before readiness consumes that result.
            do {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection starting...")
                let deviceUDID = try await fetchUDID(forceLive: true)
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test SUCCEEDED. UDID: \(deviceUDID)")
                self.needsPairingPrompt = false
            } catch {
                if case MinimuxerError.invalidPairing = error {
                    debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED. \(error)")
                    self.needsPairingPrompt = true
                    throw error
                } else {
                    debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED but PAIRING FILE IS VALID. \(error)")
                }
            }
        }
    }
    
    @MainActor
    public func promptForPairing(on vc: UIViewController) async {
        var isRetry = false
        while true {
            guard let selectedURL = await withCheckedContinuation({ (continuation: CheckedContinuation<URL?, Never>) in
                PairingViewController.shared.presentPairingFileAlert(on: vc, isRetry: isRetry) { selectedURL in
                    debugLog("[AppBootManager] promptForPairing: alert completed with selectedURL: \(selectedURL?.path ?? "nil")")
                    continuation.resume(returning: selectedURL)
                }
            }) else {
                debugLog("[AppBootManager] promptForPairing: user skipped or cancelled pairing prompt")
                break
            }
            
            debugLog("[AppBootManager] promptForPairing: fetching pairing file at selectedURL: \(selectedURL.path)")
            guard let pairingString = PairingFileManager.shared.fetchPairingFile() else {
                debugLog("[AppBootManager] promptForPairing: failed to read saved pairing file from disk")
                isRetry = true
                continue
            }
            
            do {
                try await self.startMinimuxer(pairingFile: pairingString)
                self.needsPairingPrompt = false
                break
            } catch {
                debugLog("[AppBootManager] startMinimuxer failed with pairing file: \(error)")
                let didSwitch = await PairingViewController.shared.handlePotentialProtocolMismatch(
                    on: vc,
                    pairingContent: pairingString
                )
                if didSwitch {
                    do {
                        try await self.startMinimuxer(pairingFile: pairingString)
                        self.needsPairingPrompt = false
                        break
                    } catch {
                        debugLog("[AppBootManager] startMinimuxer retry after protocol switch failed: \(error)")
                    }
                }
                isRetry = true
            }
        }
    }
    
    public nonisolated func performBootSequence() async {
        debugLog("[AppBootManager] performBootSequence() entered")
        defer { debugLog("[AppBootManager] performBootSequence() exited") }
        
        async let jitCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): JIT check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): JIT check completed") }
            if #available(iOS 17, *), !UserDefaults.standard.isSideJITServerEnabled {
                do {
                    try await SideJITManager.shared.isSideJITServerDetected()
                    self.needsSideJITPrompt = true
                } catch {
                    debugLog("[AppBootManager] Cannot find sideJITServer")
                }
            }
            
            if #available(iOS 17, *), UserDefaults.standard.isSideJITServerEnabled {
                await SideJITManager.shared.askForNetwork()
                debugLog("[AppBootManager] SideJITServer Enabled")
            }
        }()
        
        async let minimuxerCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): Minimuxer check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): Minimuxer check completed") }
            
            debugLog("[AppBootManager] Migrating pairing files if needed...")
            PairingFileManager.shared.migratePairingFilesIfNeeded()
            
            guard let pf = PairingFileManager.shared.fetchPairingFile() else {
                #if !targetEnvironment(simulator)
                self.needsPairingPrompt = true
                #endif
                return
            }

            do {
                try await self.startMinimuxer(pairingFile: pf)
            } catch {
                debugLog("[AppBootManager] Failed to start minimuxer: \(error)")
            }
        }()
        
        _ = await (jitCheck, minimuxerCheck)
    }
}
