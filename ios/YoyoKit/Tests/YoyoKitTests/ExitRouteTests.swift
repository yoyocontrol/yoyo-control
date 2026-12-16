#if canImport(YoyoExit)
import Foundation
import NetworkExtension
import Testing
@testable import YoyoExit

/// The exit's interface: everything goes into the tunnel but the computer's own public addresses.
@Suite("Exit routes")
struct ExitRouteTests {
    @Test func anAddressIsReadFromWhatLinkDials() {
        #expect(YoyoExitTunnelProvider.host(of: "203.0.113.7:47823") == "203.0.113.7")
        #expect(YoyoExitTunnelProvider.host(of: "[2001:db8::7]:47823") == "2001:db8::7")
        #expect(YoyoExitTunnelProvider.host(of: "192.168.1.20:47823") == "192.168.1.20")
        // no address, itself, a zone: no route
        for junk in ["", "mac.local:1", "127.0.0.1:47823", "[::1]:47823", "0.0.0.0:1", "[fe80::1%en0]:47823", "[2001:db8::7"] {
            #expect(YoyoExitTunnelProvider.host(of: junk) == nil, "\(junk)")
        }
    }

    @Test func onlyTheInternetsAddressesArePublic() {
        for a in ["8.8.8.8", "172.32.0.1", "100.128.0.1", "192.169.1.1", "2606:4700::1111", "2001:db8::1"] {
            #expect(YoyoExitTunnelProvider.isPublic(a), "\(a)")
        }
        for a in ["10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.1.20", "100.64.0.1", "100.127.1.1", "169.254.1.1", "127.0.0.1",
                  "224.0.0.1", "0.0.0.0", "fd00::1", "fe80::1", "::1", "ff02::1", "nonsense"] {
            #expect(!YoyoExitTunnelProvider.isPublic(a), "\(a)")
        }
    }

    @Test func everythingGoesIntoTheTunnelButTheComputersOwnAddresses() throws {
        let s = YoyoExitTunnelProvider.settings(around: ["198.51.100.4", "2606:4700::1111"])
        let v4 = try #require(s.ipv4Settings), v6 = try #require(s.ipv6Settings)
        #expect(v4.includedRoutes?.map(\.destinationAddress) == ["0.0.0.0"])
        #expect(v4.excludedRoutes?.map(\.destinationAddress) == ["198.51.100.4"])
        #expect(v4.excludedRoutes?.first?.destinationSubnetMask == "255.255.255.255")
        #expect(v6.includedRoutes?.map(\.destinationAddress) == ["::"])
        #expect(v6.excludedRoutes?.map(\.destinationAddress) == ["2606:4700::1111"])
        #expect(v6.excludedRoutes?.first?.destinationNetworkPrefixLength == 128)
        #expect(s.dnsSettings?.matchDomains == [""])
        #expect(s.mtu == 1500)
        // nothing to go around: no routes left out
        let plain = YoyoExitTunnelProvider.settings()
        #expect(plain.ipv4Settings?.excludedRoutes?.isEmpty ?? true)
        #expect(plain.ipv6Settings?.excludedRoutes?.isEmpty ?? true)
    }

    @Test func aFailureCrossesToTheAppWithItsCaseAndWords() {
        typealias Failure = YoyoExitTunnelProvider.Failure
        for f in [Failure.nobody("signed out"), .refused("unauthorized: token not accepted"), .notAnExit, .unreachable("timed out")] {
            // (as the system hands it over: archived in one process, read in another)
            let data = try? NSKeyedArchiver.archivedData(withRootObject: f.nsError, requiringSecureCoding: true)
            let back = data.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSError.self, from: $0) }
            #expect(back.flatMap(Failure.init(nsError:)) == f, "\(f)")
        }
        #expect(Failure(nsError: NSError(domain: NEVPNErrorDomain, code: 1)) == nil)
        #expect(Failure(nsError: NSError(domain: Failure.errorDomain, code: 99)) == nil)
    }
}
#endif
