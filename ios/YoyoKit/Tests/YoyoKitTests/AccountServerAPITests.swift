import CryptoKit
import Foundation
import Testing
@testable import YoyoAccount

/// The account server's API for an app that keeps its own sign-ins (AccountServerAPI.swift): the sign-in's URL and
/// return, a computer's join code, what the server answers, its errors, the requests, and what the device keeps.
@Suite struct AccountServerAPITests {
    private let server = URL(string: "https://account.example.com")!
    private let redirect = URL(string: "app://account")!
    private let linkA = String(repeating: "a", count: 64)
    private let linkB = String(repeating: "b", count: 64)

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    // MARK: Signing in

    @Test func theSignInPageCarriesPKCEAndState() throws {
        let request = AccountSignInRequest(server: server, redirect: redirect, pkce: AccountPKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), state: "st4te")
        let parts = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "https" && parts.host == "account.example.com" && parts.path == "/v1/signin")
        let items = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["redirect_uri"] == "app://account")
        #expect(items["code_challenge_method"] == "S256")
        // RFC 7636 appendix B
        #expect(items["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(items["state"] == "st4te")
        #expect(items.count == 4)
    }

    /// Signing in to one more account: the identity provider is asked to ask who it is again.
    @Test func anotherAccountsSignInAsksWhoItIs() throws {
        let request = AccountSignInRequest(server: server, redirect: redirect, state: "st4te", prompt: "login")
        let parts = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        #expect(parts.queryItems?.first { $0.name == "prompt" }?.value == "login")
    }

    @Test func everySignInHasItsOwnStateAndVerifier() {
        let a = AccountSignInRequest(server: server, redirect: redirect), b = AccountSignInRequest(server: server, redirect: redirect)
        #expect(a.state != b.state && a.pkce.verifier != b.pkce.verifier)
        #expect(a.state.count >= 20, "16 random bytes")
    }

    @Test func theReturnGivesTheCodeOnlyUnderTheSameState() throws {
        let request = AccountSignInRequest(server: server, redirect: redirect, state: "st4te")
        #expect(try request.code(from: URL(string: "app://account?code=abc123&state=st4te")!) == "abc123")
        #expect(try request.code(from: URL(string: "APP://ACCOUNT?state=st4te&code=abc123")!) == "abc123")
        #expect(throws: AccountSignInRequest.Failure.wrongState) { try request.code(from: URL(string: "app://account?code=abc123&state=other")!) }
        #expect(throws: AccountSignInRequest.Failure.wrongState) { try request.code(from: URL(string: "app://account?code=abc123")!) }
        #expect(throws: AccountSignInRequest.Failure.notOurs) { try request.code(from: URL(string: "app://auth?code=abc123&state=st4te")!) }
        #expect(throws: AccountSignInRequest.Failure.notOurs) { try request.code(from: URL(string: "https://account.example.com/?code=abc123&state=st4te")!) }
        #expect(throws: AccountSignInRequest.Failure.notOurs) { try request.code(from: URL(string: "app://account?state=st4te")!) }
    }

    @Test func aRefusedSignInSaysWhy() {
        let request = AccountSignInRequest(server: server, redirect: redirect, state: "st4te")
        #expect(throws: AccountSignInRequest.Failure.refused("access_denied")) {
            try request.code(from: URL(string: "app://account?error=access_denied&state=st4te")!)
        }
        // (an error under another state is not this sign-in's)
        #expect(throws: AccountSignInRequest.Failure.wrongState) {
            try request.code(from: URL(string: "app://account?error=access_denied&state=nope")!)
        }
    }

    // MARK: A computer's join code

    @Test func aJoinCodeIsScannedOrTyped() throws {
        let scanned = try #require(AccountJoinCode("HTTPS://ACCOUNT.EXAMPLE.COM/C/BCDFGHJK"))
        #expect(scanned.code == "BCDFGHJK" && scanned.server?.absoluteString == "https://account.example.com")
        #expect(scanned.shown == "BCDF-GHJK")
        #expect(AccountJoinCode("https://account.example.com/c/bcdf-ghjk")?.code == "BCDFGHJK")
        #expect(AccountJoinCode("https://account.example.com:8443/c/BCDFGHJK/")?.server?.port == 8443)
        let typed = try #require(AccountJoinCode(" bcdf-ghjk "))
        #expect(typed.code == "BCDFGHJK" && typed.server == nil)
        #expect(AccountJoinCode("BCDF GHJK")?.code == "BCDFGHJK")
        #expect(AccountJoinCode("lmnpqrst")?.code == "LMNPQRST")
    }

    @Test func whatIsNotAJoinCode() {
        #expect(AccountJoinCode("ABCDEFGH") == nil, "vowels are not in the alphabet")
        #expect(AccountJoinCode("BCDFGHJ") == nil && AccountJoinCode("BCDFGHJKL") == nil, "8 letters")
        #expect(AccountJoinCode("BCDF1HJK") == nil)
        #expect(AccountJoinCode("https://account.example.com/c/ABCDEFGH") == nil)
        #expect(AccountJoinCode("https://account.example.com/x/BCDFGHJK") == nil)
        #expect(AccountJoinCode("https://account.example.com/c/BCDFGHJK/approve") == nil)
        #expect(AccountJoinCode("https://account.example.com/c/BCDFGHJK?x=1") == nil)
        #expect(AccountJoinCode("http://account.example.com/c/BCDFGHJK") == nil, "plain http only for this device itself")
        #expect(AccountJoinCode("http://127.0.0.1:14490/c/BCDFGHJK")?.server?.port == 14490)
        #expect(AccountJoinCode("app://pair?v=1&c=abc") == nil)
        #expect(AccountJoinCode("") == nil)
    }

    // MARK: What it answers

    @Test func theGrantDecodesWithItsTimeInSeconds() throws {
        let t = try decode(AccountGrant.self, """
        {"session":"as_abc","token_type":"Bearer","expiresAt":1802678142836,"account":{"id":"a_1","name":"Alex"},
         "device":{"id":"d_1","name":"Alex’s iPhone"},"idp":{"issuer":"https://id.example.com","name":"Example ID"}}
        """)
        #expect(t.session == "as_abc" && t.account == AccountName(id: "a_1", name: "Alex") && t.device.id == "d_1")
        #expect(t.expiresAt == 1_802_678_142.836 && t.idpName == "Example ID")
        let bare = try decode(AccountGrant.self, #"{"session":"as_abc","account":{"id":"a_1"},"device":{"id":"d_1","name":null}}"#)
        #expect(bare.expiresAt == 0 && bare.account.name == "" && bare.device.name == "" && bare.idpName == nil)
        #expect(throws: (any Error).self) { try decode(AccountGrant.self, #"{"session":"","account":{"id":"a_1"},"device":{"id":"d_1"}}"#) }
        #expect(throws: (any Error).self) { try decode(AccountGrant.self, #"{"account":{"id":"a_1"},"device":{"id":"d_1"}}"#) }
    }

    @Test func computersDecodeAndOneBadEntryHidesNoOther() throws {
        struct Answer: Decodable { var computers: AccountLossyList<AccountComputer> }
        let list = try decode(Answer.self, """
        {"computers":[
          {"linkId":"\(linkA)","name":"Alex’s Mac","fingerprint":null,"relays":["https://relay.example.com/?token=t"],"direct":["192.168.1.20:47833"],"signal":"https://signal.example.com","joinedAt":1794901899657,"updatedAt":1794901899657},
          {"linkId":"not-a-link-id","name":"Broken"},
          {"name":"No id"},
          "nonsense",
          {"linkId":"\(linkB)","relays":null,"somethingNew":{"x":1}}
        ]}
        """).computers.items
        #expect(list.map(\.linkId) == [linkA, linkB])
        #expect(list[0].name == "Alex’s Mac" && list[0].fingerprint == nil && list[0].joinedAt == 1_794_901_899.657)
        #expect(list[0].relays == ["https://relay.example.com/?token=t"] && list[0].direct == ["192.168.1.20:47833"] && list[0].signal == "https://signal.example.com")
        #expect(list[1].name == "" && list[1].relays.isEmpty && list[1].direct.isEmpty && list[1].signal == nil && list[1].joinedAt == nil)
        #expect(try decode(Answer.self, #"{"computers":[]}"#).computers.items.isEmpty)
    }

    @Test func ticketsDevicesAndJoinAnswersDecode() throws {
        let ticket = try decode(AccountTicket.self, #"{"ticket":"eyJ.a.b","expiresIn":120}"#)
        #expect(ticket.ticket == "eyJ.a.b" && ticket.expiresIn == 120)
        #expect(try decode(AccountTicket.self, #"{"ticket":"eyJ.a.b"}"#).expiresIn == nil)
        #expect(throws: (any Error).self) { try decode(AccountTicket.self, #"{"ticket":""}"#) }

        struct Devices: Decodable { var devices: AccountLossyList<AccountDevice> }
        let devices = try decode(Devices.self, """
        {"devices":[{"id":"d_1","name":"iPhone","platform":"ios","createdAt":1794902142836,"lastUsedAt":1794902142974,"current":true},
                    {"id":"d_2","name":null,"platform":null},{"name":"no id"}]}
        """).devices.items
        #expect(devices.map(\.id) == ["d_1", "d_2"])
        #expect(devices[0].current && devices[0].platform == "ios" && devices[0].lastUsedAt == 1_794_902_142.974)
        #expect(!devices[1].current && devices[1].name == "" && devices[1].platform == nil && devices[1].lastUsedAt == nil)

        let lookup = try decode(AccountJoinLookup.self, """
        {"computer":{"linkId":"\(linkA)","name":"Alex’s Mac","fingerprint":null},"requestedAt":1794901899657,"from":"203.0.113.7","expiresIn":540,
         "status":"pending","expectsAccount":false,"matchesExpected":null,"account":{"id":"a_1","name":"Alex"}}
        """)
        #expect(lookup.linkId == linkA && lookup.name == "Alex’s Mac" && lookup.from == "203.0.113.7" && lookup.status == "pending")
        #expect(!lookup.expectsAccount && lookup.matchesExpected == nil && lookup.account?.name == "Alex" && lookup.requestedAt == 1_794_901_899.657)
        let bare = try decode(AccountJoinLookup.self, #"{"computer":{"linkId":"\#(linkA)"},"expectsAccount":true,"matchesExpected":false}"#)
        #expect(bare.name == "" && bare.status == "pending" && bare.expectsAccount && bare.matchesExpected == false && bare.account == nil)

        let approval = try decode(AccountJoinApproval.self, #"{"status":"approved","computer":{"linkId":"\#(linkA)","name":"Alex’s Mac"},"next":"confirm on the computer"}"#)
        #expect(approval.status == "approved" && approval.linkId == linkA)
        #expect(try decode(AccountJoinApproval.self, "{}").linkId == nil)
    }

    @Test func errorsSayWhatTheyAre() {
        let body = Data(#"{"error":"invalid_token","error_description":"sign in again"}"#.utf8)
        #expect(AccountServerError.from(status: 401, body: body, retryAfter: nil) == .signedOut)
        #expect(AccountServerError.from(status: 401, body: Data(), retryAfter: nil) == .signedOut)
        #expect(AccountServerError.from(status: 429, body: Data(#"{"error":"slow_down"}"#.utf8), retryAfter: " 17 ") == .rateLimited(retryAfter: 17))
        #expect(AccountServerError.from(status: 429, body: Data(), retryAfter: nil) == .rateLimited(retryAfter: nil))
        #expect(AccountServerError.from(status: 429, body: Data(), retryAfter: "soon") == .rateLimited(retryAfter: nil))
        #expect(AccountServerError.from(status: 404, body: Data(#"{"error":"not_found","error_description":"no such code (or it expired)"}"#.utf8), retryAfter: nil)
            == .refused(status: 404, code: "not_found", description: "no such code (or it expired)"))
        #expect(AccountServerError.from(status: 502, body: Data("<html>".utf8), retryAfter: nil) == .refused(status: 502, code: "http_502", description: nil))
    }

    @Test func requestsCarryTheSessionAndJSON() throws {
        let client = AccountServerClient(base: server, token: "as_abc")
        let ticket = client.request("POST", "v1/tickets", body: ["computer": linkA])
        #expect(ticket.url?.absoluteString == "https://account.example.com/v1/tickets" && ticket.httpMethod == "POST")
        #expect(ticket.value(forHTTPHeaderField: "Authorization") == "Bearer as_abc")
        #expect(ticket.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(ticket.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(sent == ["computer": linkA])
        let lookup = client.request("GET", "v1/computers/lookup", query: [URLQueryItem(name: "code", value: "BCDFGHJK")])
        #expect(lookup.url?.absoluteString == "https://account.example.com/v1/computers/lookup?code=BCDFGHJK" && lookup.httpBody == nil)
        #expect(AccountServerClient(base: server).request("GET", "v1/config").value(forHTTPHeaderField: "Authorization") == nil)
    }

    // MARK: What the device keeps

    private final class MemorySecrets: AccountSecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        var snapshot: [String: String] { lock.withLock { values } }
        func get(_ name: String) -> String? { lock.withLock { values[name] } }
        @discardableResult func set(_ value: String, for name: String) -> Bool { lock.withLock { values[name] = value }; return true }
        func delete(_ name: String) { _ = lock.withLock { values.removeValue(forKey: name) } }
    }

    private func store() -> (AccountSessionStore, MemorySecrets) {
        let secrets = MemorySecrets()
        return (AccountSessionStore(secrets: secrets), secrets)
    }

    @Test func theDeviceKeyIsMadeOnceAndKept() throws {
        let (s, secrets) = store()
        let first = try #require(s.devicePublicKey())
        #expect(AccountBase64URL.decode(first)?.count == 32, "the raw Ed25519 public key, base64url")
        #expect(s.devicePublicKey() == first, "the same device the next time it signs in")
        let kept = try #require(secrets.snapshot["account-server-device-key"])
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: try #require(AccountBase64URL.decode(kept)))
        #expect(AccountBase64URL.encode(key.publicKey.rawRepresentation) == first)
        // another install's store: another device
        #expect(store().0.devicePublicKey() != first)
    }

    @Test func aSessionIsKeptAndForgottenButNotTheDeviceKey() throws {
        let (s, _) = store()
        #expect(s.sessions.isEmpty)
        let session = AccountServerSession(server: "https://account.example.com", token: "as_abc", expiresAt: 1_802_678_142,
                                           account: AccountName(id: "a_1", name: "Alex"), device: AccountName(id: "d_1", name: "iPhone"), idpName: "Example ID")
        #expect(s.keep(session))
        #expect(s.session(session.key) == session && s.sessions.first?.serverURL?.host() == "account.example.com")
        #expect(session.key == "https://account.example.com|a_1" && session.accountLabel == "Alex")
        let key = try #require(s.devicePublicKey())
        s.forget(session.key)
        #expect(s.sessions.isEmpty)
        #expect(s.devicePublicKey() == key)
    }

    /// Several accounts at once: each kept beside the others, a sign-in again to one replaces only it, forgetting one
    /// forgets only it.
    @Test func severalAccountsAreKeptSideBySide() throws {
        let (s, _) = store()
        let alex = AccountServerSession(server: "https://account.example.com", token: "as_a", expiresAt: 0,
                                        account: AccountName(id: "a_1", name: "Alex"), device: AccountName(id: "d_1", name: "iPhone"))
        let sam = AccountServerSession(server: "https://account.example.com", token: "as_b", expiresAt: 0,
                                       account: AccountName(id: "a_2", name: "Sam"), device: AccountName(id: "d_9", name: "iPhone"))
        s.keep(alex)
        s.keep(sam)
        var again = alex
        again.token = "as_a2"
        s.keep(again)
        #expect(s.sessions == [again, sam], "the same account signed in again: still one, in its place")
        s.forget(alex.key)
        #expect(s.sessions == [sam])
    }

    /// What an app that kept one sign-in wrote reads as that one sign-in.
    @Test func oneKeptSignInReadsAsAList() throws {
        let (s, secrets) = store()
        secrets.set(#"{"v":1,"session":{"server":"https://account.example.com","token":"as_abc","expiresAt":0,"account":{"id":"a_1","name":"Alex"},"device":{"id":"d_1","name":"iPhone"}}}"#,
                    for: "account-server-session")
        #expect(s.sessions.map(\.token) == ["as_abc"])
        // a grant from the server, as kept
        let grant = try decode(AccountGrant.self, #"{"session":"as_new","account":{"id":"a_1","name":"Alex"},"device":{"id":"d_1"}}"#)
        let kept = AccountServerSession(server: server, grant: grant)
        #expect(kept.server == "https://account.example.com" && kept.token == "as_new")
    }
}
