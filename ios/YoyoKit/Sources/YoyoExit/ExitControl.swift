import Foundation
import NetworkExtension

/// The app's side of an exit tunnel (docs/LINK.md「出口」): the VPN configuration of the app's Packet Tunnel extension
/// (a `YoyoExitTunnelProvider`) — made the first time it is turned on, when iOS asks the person to allow it — and
/// turning it on and off. The tunnel itself runs in the extension, whether the app is open or not; the system's
/// own VPN switch (Settings, Control Center) works it too, which is why the state is read, never assumed.
@MainActor
public final class YoyoExitControl {
    public enum State: Equatable, Sendable {
        case off
        case connecting
        case on
        /// Up, its session lost and being dialed again.
        case reconnecting
        case stopping
    }

    public let providerBundleIdentifier: String
    public private(set) var state: State = .off
    /// The configuration exists: the person allowed it once.
    public private(set) var isInstalled = false
    /// The state or `isInstalled` changed.
    public var onChange: (@MainActor () -> Void)?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    /// `providerBundleIdentifier`: the app's Packet Tunnel extension.
    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    /// Reads the configuration there is: at launch, and whenever the app comes forward.
    public func refresh() async {
        let all = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        adopt(all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundleIdentifier })
    }

    /// Turns the tunnel on. `name`: what Settings › VPN calls it; `server`: its "server" line there (a label: the
    /// computer's name); `configuration`: what the extension finds in its `protocolConfiguration.providerConfiguration`
    /// (property-list values). The first time iOS asks the person to allow VPN configurations: declined, it throws.
    public func start(name: String, server: String, configuration: [String: Any] = [:]) async throws {
        if manager == nil { await refresh() }
        let m = manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerBundleIdentifier
        proto.serverAddress = server
        proto.providerConfiguration = configuration
        m.protocolConfiguration = proto
        m.localizedDescription = name
        m.isEnabled = true
        try await m.saveToPreferences()
        // (a configuration just saved must be read back before it can start)
        try await m.loadFromPreferences()
        adopt(m)
        try m.connection.startVPNTunnel()
    }

    public func stop() {
        manager?.connection.stopVPNTunnel()
    }

    /// The running tunnel's own word (nil: not running, or it did not answer).
    public func status() async -> YoyoExitStatus? {
        guard let session = manager?.connection as? NETunnelProviderSession, session.status != .disconnected,
              session.status != .invalid else { return nil }
        return await withCheckedContinuation { c in
            do {
                try session.sendProviderMessage(Data([1])) { c.resume(returning: YoyoExitStatus(json: $0)) }
            } catch {
                c.resume(returning: nil)
            }
        }
    }

    /// Why the tunnel last ended by itself — the provider's failure (it could not start, the computer said no) — when
    /// the system kept it (iOS 16 on). nil: turned off, still running, or ended for the system's own reasons.
    public func lastFailure() async -> YoyoExitTunnelProvider.Failure? {
        guard #available(iOS 16.0, macOS 13.0, *), let connection = manager?.connection else { return nil }
        return await withCheckedContinuation { c in
            connection.fetchLastDisconnectError { error in
                c.resume(returning: error.flatMap { YoyoExitTunnelProvider.Failure(nsError: $0 as NSError) })
            }
        }
    }

    private func adopt(_ m: NETunnelProviderManager?) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        manager = m
        if let m {
            observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: m.connection, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.read() }
            }
        }
        read()
    }

    private func read() {
        let next: State = switch manager?.connection.status {
        case .connected: .on
        case .connecting: .connecting
        case .reasserting: .reconnecting
        case .disconnecting: .stopping
        default: .off
        }
        let installed = manager != nil
        guard next != state || installed != isInstalled else { return }
        state = next
        isInstalled = installed
        onChange?()
    }
}
