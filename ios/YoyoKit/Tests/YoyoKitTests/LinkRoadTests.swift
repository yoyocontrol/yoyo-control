#if canImport(YoyoLinkClient)
import Foundation
import Testing
@testable import YoyoLinkClient

/// The choice between the phone's two roads to a computer (docs/LINK.md「另一条路」): what the pings say about a road,
/// which road a session being taken goes on, and which addresses the cellular one can use.
@Suite("Link roads")
struct LinkRoadTests {
    let policy = LinkRoadPolicy()

    private func health(rtt: Double? = 20, quiet: Double = 400, waiting: Double? = nil, streak: Int = 3, answers: Bool = true) -> LinkHealth {
        LinkHealth(answers: answers, rttMs: rtt, quietMs: quiet, waitingMs: waiting, streak: streak)
    }

    @Test func theNetworkLineOfTheLog() {
        #expect(YoyoLinkClient.networkLine(satisfied: true, iface: .wifi, interfaces: ["en0", "pdp_ip0"], ipv4: true, ipv6: true,
                                           expensive: false, constrained: false) == "link[phone]: network: wifi en0+pdp_ip0 ipv4 ipv6")
        #expect(YoyoLinkClient.networkLine(satisfied: true, iface: .cellular, interfaces: ["pdp_ip0"], ipv4: false, ipv6: true,
                                           expensive: true, constrained: true) == "link[phone]: network: cellular pdp_ip0 ipv6 expensive low data mode")
        #expect(YoyoLinkClient.networkLine(satisfied: false, iface: nil, interfaces: [], ipv4: false, ipv6: false,
                                           expensive: false, constrained: false) == "link[phone]: network: none")
    }

    @Test func whatThePingsSay() {
        #expect(policy.verdict(health()) == .good)
        // just up, nothing asked yet: the handshake was its answer
        #expect(policy.verdict(health(rtt: nil, quiet: 5, streak: 0)) == .good)
        // a ping in the air, not late yet
        #expect(policy.verdict(health(waiting: 120)) == .good)
        #expect(policy.verdict(health(waiting: 250)) == .bad)
        // in use a stall has to show before the road is left
        #expect(policy.verdict(health(waiting: 300), late: policy.stallMs) == .good)
        #expect(policy.verdict(health(waiting: 500), late: policy.stallMs) == .bad)
        #expect(policy.verdict(health(rtt: 1700)) == .bad)
        // a computer that doesn't answer pings, or a road nobody asked for a while: nothing is known
        #expect(policy.verdict(health(rtt: nil, waiting: nil, answers: false)) == .unknown)
        #expect(policy.verdict(health(quiet: 20_000)) == .unknown)
    }

    @Test func theMainRoadUnlessItDoesNotAnswer() {
        let good = LinkRoadPolicy.State.up(health())
        let late = LinkRoadPolicy.State.up(health(waiting: 800))
        let unknown = LinkRoadPolicy.State.up(health(rtt: nil, answers: false))
        // answering, or nothing known against it: the main road, whatever the other one does
        for other in [LinkRoadPolicy.State.none, .dialing, good, late, .failed] {
            #expect(policy.choose(main: good, other: other, waitedMs: 0) == .main)
            #expect(policy.choose(main: unknown, other: other, waitedMs: 0) == .main)
        }
        // not answering: the other road when it does
        #expect(policy.choose(main: late, other: good, waitedMs: 0) == .other)
        #expect(policy.choose(main: late, other: unknown, waitedMs: 0) == .other)
        // both bad, or no other road: the main one (where the system sends everything else)
        #expect(policy.choose(main: late, other: late, waitedMs: 0) == .main)
        #expect(policy.choose(main: late, other: .none, waitedMs: 0) == .main)
        #expect(policy.choose(main: late, other: .failed, waitedMs: 0) == .main)
        // the other still dialing: waited for a while, not forever
        #expect(policy.choose(main: late, other: .dialing, waitedMs: 300) == .wait)
        #expect(policy.choose(main: late, other: .dialing, waitedMs: policy.otherPatienceMs) == .main)
    }

    @Test func aMainRoadStillDialing() {
        let good = LinkRoadPolicy.State.up(health())
        // alone: waited for, as ever
        #expect(policy.choose(main: .dialing, other: .none, waitedMs: 5000) == .wait)
        #expect(policy.choose(main: .dialing, other: .dialing, waitedMs: 5000) == .wait)
        #expect(policy.choose(main: .dialing, other: .failed, waitedMs: 5000) == .wait)
        // the other road just came up (both were dialed at once): a short grace for the main one, then the other
        #expect(policy.choose(main: .dialing, other: good, waitedMs: 400, otherUpMs: 40) == .wait)
        #expect(policy.choose(main: .dialing, other: good, waitedMs: 400, otherUpMs: policy.mainGraceMs) == .other)
        // the other has waited for long (dialed ahead): at once
        #expect(policy.choose(main: .dialing, other: good, waitedMs: 0, otherUpMs: 4000) == .other)
        #expect(policy.choose(main: .dialing, other: .up(health(waiting: 900)), waitedMs: 1000, otherUpMs: 4000) == .wait)
    }

    @Test func aMainRoadThatIsGone() {
        let good = LinkRoadPolicy.State.up(health())
        #expect(policy.choose(main: .failed, other: good, waitedMs: 0) == .other)
        #expect(policy.choose(main: .none, other: good, waitedMs: 0) == .other)
        #expect(policy.choose(main: .failed, other: .dialing, waitedMs: 0) == .wait)
        #expect(policy.choose(main: .failed, other: .failed, waitedMs: 0) == .fail)
        #expect(policy.choose(main: .failed, other: .none, waitedMs: 0) == .fail)
    }

    @Test func whatTheCellularRoadReaches() {
        #expect(LinkCellularRoad.isLocal("192.168.1.20") && LinkCellularRoad.isLocal("10.0.0.3") && LinkCellularRoad.isLocal("172.16.4.1"))
        #expect(LinkCellularRoad.isLocal("172.31.255.1") && !LinkCellularRoad.isLocal("172.32.0.1"))
        #expect(LinkCellularRoad.isLocal("169.254.3.4") && LinkCellularRoad.isLocal("127.0.0.1"))
        #expect(LinkCellularRoad.isLocal("fe80::1") && LinkCellularRoad.isLocal("fd7a:115c::1") && LinkCellularRoad.isLocal("::1"))
        // the shared range (a carrier's NAT, an overlay network): not reached from the cellular network either
        #expect(LinkCellularRoad.isLocal("100.72.3.4") && !LinkCellularRoad.isLocal("100.128.0.1") && !LinkCellularRoad.isLocal("100.63.9.9"))
        #expect(!LinkCellularRoad.isLocal("203.0.113.9") && !LinkCellularRoad.isLocal("2001:db8::7"))
        // the phone's own cellular address may be a private one (translated by the carrier): still one to bind
        #expect(!LinkCellularRoad.isLinkOnly("10.20.30.40") && !LinkCellularRoad.isLinkOnly("100.72.3.4") && !LinkCellularRoad.isLinkOnly("2001:db8::7"))
        #expect(LinkCellularRoad.isLinkOnly("169.254.3.4") && LinkCellularRoad.isLinkOnly("127.0.0.1") && LinkCellularRoad.isLinkOnly("fe80::1")
            && LinkCellularRoad.isLinkOnly("::1") && LinkCellularRoad.isLinkOnly("junk"))
        #expect(LinkCellularRoad.isLocal("not an address"))
        #expect(LinkCellularRoad.reachable(["192.168.1.20:47820", "203.0.113.9:47820", "[fe80::1]:47820", "[2001:db8::7]:47820", "junk"])
            == ["203.0.113.9:47820", "[2001:db8::7]:47820"])
        // one socket per family
        #expect(LinkCellularRoad.bindable(["2001:db8::1", "10.20.30.40", "2001:db8::2", "10.20.30.41"]) == ["10.20.30.40", "2001:db8::1"])
        #expect(LinkCellularRoad.bindable([]).isEmpty)
    }

    @Test func aSignalWakesWhoWaits() async {
        let signal = LinkSignal()
        // fired between the look and the wait: no waiting
        var generation = signal.generation
        signal.fire()
        var started = Date()
        await signal.wait(after: generation, seconds: 2)
        #expect(Date().timeIntervalSince(started) < 0.5)
        // fired while waiting
        generation = signal.generation
        started = Date()
        Task { try? await Task.sleep(nanoseconds: 50_000_000); signal.fire() }
        await signal.wait(after: generation, seconds: 2)
        #expect(Date().timeIntervalSince(started) < 1)
        // nothing fires: the time runs out
        generation = signal.generation
        started = Date()
        await signal.wait(after: generation, seconds: 0.05)
        #expect(Date().timeIntervalSince(started) >= 0.04)
    }
}
#endif
