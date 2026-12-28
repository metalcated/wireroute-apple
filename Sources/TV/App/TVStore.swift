// SPDX-License-Identifier: MIT

import SwiftUI
@preconcurrency import NetworkExtension

@MainActor
final class TVStore: ObservableObject {
    @Published private(set) var managers: [NETunnelProviderManager] = []
    @Published var selected: String?
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var status = NEVPNStatus.disconnected
    @Published private(set) var statistics: TVStatistics?
    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "") + ".network-extension" }

    func id(_ manager: NETunnelProviderManager) -> String? {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?["profile"] as? String
    }

    var current: NETunnelProviderManager? {
        managers.first { id($0) == selected }
    }

    var mode: TunnelRouteMode {
        let settings = (current?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        return (settings?["mode"] as? String).flatMap(TunnelRouteMode.init(rawValue:)) ?? .split
    }

    var canSwitch: Bool {
        guard let selected, let profile = try? TVVault.load(selected) else { return false }
        return !profile.split.isEmpty && idle
    }

    var clientPublicKey: String? {
        guard let selected, let profile = try? TVVault.load(selected) else { return nil }
        return profile.config.interface.privateKey.publicKey.base64Key
    }

    var idle: Bool {
        managers.allSatisfy { [.disconnected, .invalid].contains($0.connection.status) }
    }

    func reload() async {
        #if targetEnvironment(simulator)
        // No NETunnelProviderManager service on the simulator. Allow validation only.
        return
        #else
        do {
            let items = try await NETunnelProviderManager.loadAllFromPreferences()
            managers = items.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == extensionID
                    && id($0) != nil
            }.sorted { ($0.localizedDescription ?? "") < ($1.localizedDescription ?? "") }
            if let active = managers.first(where: { ![.disconnected, .invalid].contains($0.connection.status) }) {
                selected = id(active)
            } else if current == nil { selected = managers.first.flatMap(id) }
            update()
        } catch {
            message = "Couldn’t load VPN settings. Check that WireRoute has permission to use Network Extensions."
        }
        #endif
    }

    func update() {
        status = current?.connection.status ?? .disconnected
        if status != .connected { statistics = nil }
    }

    func refreshStatistics() {
        update()
        guard let session = current?.connection as? NETunnelProviderSession, status == .connected else { return }
        let profile = selected
        do {
            try session.sendProviderMessage(Data([3])) { [weak self] data in
                Task { @MainActor in
                    guard let self, self.selected == profile, self.current?.connection.status == .connected else { return }
                    self.statistics = data.flatMap { try? JSONDecoder().decode(TVStatistics.self, from: $0) }
                }
            }
        } catch { statistics = nil }
    }

    func add(name: String, text: String) async -> Bool {
        guard !busy, idle else { message = "Disconnect before adding a profile."; return false }
        busy = true
        defer { busy = false }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 60, !managers.contains(where: {
            $0.localizedDescription?.localizedCaseInsensitiveCompare(title) == .orderedSame
        }) else { message = "Enter a unique profile name of up to 60 characters."; return false }
        let key = UUID().uuidString
        do {
            let profile = try TVProfile(text)
            _ = try profile.runtime(mode: profile.importedMode)
            #if targetEnvironment(simulator)
            message = "Valid configuration. Saving a VPN requires a physical Apple TV."
            return false
            #else
            for item in managers {
                guard let profileID = id(item) else { continue }
                let existing = try TVVault.load(profileID)
                if profile.config.interface.privateKey.publicKey == existing.config.interface.privateKey.publicKey {
                    message = "This client key is already saved on Apple TV."
                    return false
                }
            }
            let manager = NETunnelProviderManager()
            manager.localizedDescription = title
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = extensionID
            configuration.serverAddress = title
            configuration.providerConfiguration = ["profile": key, "mode": profile.importedMode.rawValue]
            manager.protocolConfiguration = configuration
            manager.isEnabled = true
            try TVVault.save(profile, id: key)
            do { try await manager.saveToPreferences() } catch {
                try TVVault.discard(key)
                throw error
            }
            selected = key
            await reload()
            return true
            #endif
        } catch is TunnelConfiguration.ParseError {
            message = "Check the WireGuard configuration and try again. Paste the full configuration or its Base64 encoding."
        } catch TVError.keychain {
            message = "The shared Keychain is unavailable. Check the app and extension signing settings."
        } catch is TVError {
            message = "Use one peer with an endpoint, tunnel addresses and allowed routes. Default routes must cover all configured address families."
        } catch { message = "Couldn’t save the profile. Check VPN permissions and try again." }
        return false
    }

    func toggle() async {
        guard let manager = current, let key = id(manager), !busy else { return }
        if [.connecting, .connected, .reasserting].contains(manager.connection.status) {
            manager.connection.stopVPNTunnel()
            update()
            return
        }
        guard idle else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try TVVault.load(key).runtime(mode: mode)
            if !manager.isEnabled {
                manager.isEnabled = true
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            }
            try manager.connection.startVPNTunnel()
            update()
        } catch { message = "Couldn’t start this VPN. Check the profile and try again."; await reload() }
    }

    func switchMode() async {
        guard let manager = current, let key = id(manager), !busy, canSwitch,
              let configuration = manager.protocolConfiguration?.copy() as? NETunnelProviderProtocol else { return }
        busy = true
        defer { busy = false }
        do {
            let next: TunnelRouteMode = mode == .full ? .split : .full
            _ = try TVVault.load(key).runtime(mode: next)
            configuration.providerConfiguration = ["profile": key, "mode": next.rawValue]
            let previous = manager.protocolConfiguration
            manager.protocolConfiguration = configuration
            do { try await manager.saveToPreferences() } catch {
                manager.protocolConfiguration = previous
                throw error
            }
        } catch { message = "Routing could not be updated." }
        await reload()
    }

    func remove() async {
        guard let manager = current, let key = id(manager), !busy, idle else { return }
        busy = true
        defer { busy = false }
        do {
            try await manager.removeFromPreferences()
            try TVVault.discard(key)
        } catch { message = "The profile could not be fully removed." }
        await reload()
    }
}
