#if canImport(YoyoLink)
import Foundation
import XCTest
import YoyoLink

// An exit session and its tunnel through the Swift binding, on loopback (docs/LINK.md「出口」「隧道」): a server that
// is an exit (`ServerSettings.exit`), a client that dials for one (`dialExit`), and a UDP packet of a "device" going
// in as an IP packet (`LinkPacketTunnel.send`), out of the exit's socket to an echo server here, and back as an IP
// packet addressed to the device's socket (`recv`).
final class LinkExitTests: XCTestCase {
    private func endpoint(_ role: Role) async throws -> LinkEndpoint {
        try await bindEndpoint(config: EndpointConfig(role: role, secretKey: generateLinkKey(), port: 0, relays: [],
                                                      portmapper: false, guard: nil, bindIps: ["127.0.0.1"]))
    }

    private func hello() -> Hello {
        Hello(credential: "test", device: DeviceInfo(id: "device-0001", name: "test"), app: AppInfo(name: "test", version: "1"),
              features: [])
    }

    /// A UDP socket on loopback that sends back what it gets, until the test ends.
    private func echo() throws -> (port: UInt16, close: () -> Void) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 2048)
            while true {
                var from = sockaddr_storage()
                var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &fromLen) } }
                if n <= 0 { return }
                _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, buf, n, 0, $0, fromLen) } }
            }
        }
        return (UInt16(bigEndian: addr.sin_port), { Darwin.close(fd) })
    }

    private static func sum(_ bytes: [UInt8], _ start: UInt32 = 0) -> UInt32 {
        var s = start
        var i = 0
        while i + 1 < bytes.count {
            s += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { s += UInt32(bytes[i]) << 8 }
        return s
    }

    private static func fold(_ sum: UInt32) -> UInt16 {
        var s = sum
        while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
        return ~UInt16(s)
    }

    /// An IPv4 UDP packet.
    static func udp(from: [UInt8], _ sport: UInt16, to: [UInt8], _ dport: UInt16, _ payload: [UInt8]) -> Data {
        let ulen = UInt16(8 + payload.count)
        var ip: [UInt8] = [0x45, 0, UInt8((20 + ulen) >> 8), UInt8((20 + ulen) & 0xff), 0, 0, 0x40, 0, 64, 17, 0, 0] + from + to
        let ipSum = fold(sum(ip))
        ip[10] = UInt8(ipSum >> 8)
        ip[11] = UInt8(ipSum & 0xff)
        var u: [UInt8] = [UInt8(sport >> 8), UInt8(sport & 0xff), UInt8(dport >> 8), UInt8(dport & 0xff), UInt8(ulen >> 8), UInt8(ulen & 0xff), 0, 0] + payload
        let pseudo = from + to + [0, 17, UInt8(ulen >> 8), UInt8(ulen & 0xff)]
        let uSum = fold(sum(u, sum(pseudo)))
        u[6] = UInt8(uSum >> 8)
        u[7] = UInt8(uSum & 0xff)
        return Data(ip + u)
    }

    func testADevicesPacketLeavesThroughTheExitAndItsAnswerComesBack() async throws {
        let server = try await endpoint(.server)
        let settings = ServerSettings(server: ServerInfo(id: "exit-test", name: "exit", platform: "test"), features: [],
                                      rpcBlockedPaths: nil, maxRequestBody: nil, exit: ExitSettings(lan: false, local: true, dns: []))
        let listener = try server.listen(settings, authenticate: { _ in .accept(principalJSON: "{}") })
        let accepting = Task { () -> [LinkSession] in
            var kept: [LinkSession] = []
            while let s = await listener.accept() { kept.append(s) }
            return kept
        }
        defer { accepting.cancel() }
        let (port, closeEcho) = try echo()
        defer { closeEcho() }

        let client = try await endpoint(.client)
        let target = DialTarget(id: server.id(), relays: [], direct: ["127.0.0.1:\(server.port())"])

        // a session that did not ask is no exit session
        let plain = try await client.dial(target: target, hello: hello(), connectTimeoutMs: 5000)
        XCTAssertFalse(plain.exitAvailable())
        XCTAssertThrowsError(try plain.startTunnel(settings: PacketTunnelSettings(mtu: 1500, dns: [], compact: true)))
        await plain.close(code: 0, reason: "done")

        let session = try await client.dialExit(target: target, hello: hello(), connectTimeoutMs: 5000, compact: true)
        XCTAssertTrue(session.exitAvailable())
        XCTAssertThrowsError(try session.startTunnel(settings: PacketTunnelSettings(mtu: 9000, dns: [], compact: true)), "an MTU out of range")
        let tunnel = try session.startTunnel(settings: PacketTunnelSettings(mtu: 1500, dns: ["198.18.0.1"], compact: true))

        let payload = Array("hello through the exit".utf8)
        let sent = await tunnel.send(packets: [Self.udp(from: [198, 18, 0, 2], 5555, to: [127, 0, 0, 1], port, payload)])
        XCTAssertTrue(sent)
        let back = await tunnel.recv(max: 16)
        let packet = try XCTUnwrap(back?.first).map { $0 }
        XCTAssertEqual(packet.count, 28 + payload.count)
        XCTAssertEqual(Array(packet[12..<16]), [127, 0, 0, 1], "from the echo server")
        XCTAssertEqual(Array(packet[16..<20]), [198, 18, 0, 2], "to the device")
        XCTAssertEqual(UInt16(packet[20]) << 8 | UInt16(packet[21]), port)
        XCTAssertEqual(UInt16(packet[22]) << 8 | UInt16(packet[23]), 5555, "to the socket that sent")
        XCTAssertEqual(Array(packet[28...]), payload)

        let stats = tunnel.stats()
        XCTAssertEqual(stats.udpFlows, 1)
        XCTAssertEqual(stats.packetsIn, 1)
        XCTAssertEqual(stats.packetsOut, 1)

        // stopped: nothing more comes, nothing more goes
        tunnel.stop()
        let after = await tunnel.recv(max: 16)
        XCTAssertNil(after)
        let late = await tunnel.send(packets: [Self.udp(from: [198, 18, 0, 2], 5555, to: [127, 0, 0, 1], port, payload)])
        XCTAssertFalse(late)
        await session.close(code: 0, reason: "done")
        await client.close()
        await server.close()
    }
}
#endif
