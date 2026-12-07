import CryptoKit
import Foundation
import Security

// The account server's API for an app that keeps its own sign-ins (docs/ACCOUNT-LIB.md「一部设备登几个账号」): what it
// answers (decoded leniently: a missing, null or unknown field never fails an answer), its errors, the sign-in through
// the operator's identity provider (authorization code + PKCE, in the system's sign-in sheet), the requests at one
// address with one session (`AccountServerClient`), a computer's join code, and the list of this device's sign-ins
// with its device key (`AccountSessionStore`, over the app's own secret store).
//
// `AccountClient` is the other way in: one session kept in the keychain by the kit itself, Sign in with Apple and
// email. Nothing here names an app: the redirect address, the keychain, the words for errors are the app's.

// MARK: - What it answers

/// `{ id, name }` of an account (or of a device).
public struct AccountName: Sendable, Codable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    private enum K: String, CodingKey { case id, name }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
    }
}

/// `POST /v1/token`: this device's session.
public struct AccountGrant: Sendable, Decodable, Equatable {
    /// The Bearer of every later request.
    public var session: String
    /// Unix seconds (the server says milliseconds); 0 = it did not say.
    public var expiresAt: Double
    public var account: AccountName
    public var device: AccountName
    /// What the identity provider is called (for an account page).
    public var idpName: String?

    private struct Idp: Decodable { var name: String? }
    private enum K: String, CodingKey { case session, expiresAt, account, device, idp }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        session = try c.decode(String.self, forKey: .session)
        guard !session.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .session, in: c, debugDescription: "empty") }
        account = try c.decode(AccountName.self, forKey: .account)
        device = try c.decode(AccountName.self, forKey: .device)
        expiresAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .expiresAt)) ?? nil) ?? 0
        idpName = ((try? c.decodeIfPresent(Idp.self, forKey: .idp)) ?? nil)?.name
    }
}

/// One computer of the account (`GET /v1/computers`): where its Link entry is.
public struct AccountComputer: Sendable, Decodable, Equatable, Identifiable {
    /// Its Link entry's id (64 lowercase hex): what it is, to the device and to the account server.
    public var linkId: String
    public var name: String
    /// Its Link entry's WebRTC identity (`sha256:<hex>`) when it says one.
    public var fingerprint: String?
    /// Its relays (a `?token=` is the relay's access token).
    public var relays: [String]
    /// Where its Link entry listens (`ip:port`).
    public var direct: [String]
    /// The signaling service it waits for browsers' offers at (an origin), when it says one.
    public var signal: String?
    /// Unix seconds.
    public var joinedAt: Double?
    public var updatedAt: Double?

    public var id: String { linkId }

    public init(linkId: String, name: String, fingerprint: String? = nil, relays: [String] = [], direct: [String] = [], signal: String? = nil,
                joinedAt: Double? = nil, updatedAt: Double? = nil) {
        self.linkId = linkId
        self.name = name
        self.fingerprint = fingerprint
        self.relays = relays
        self.direct = direct
        self.signal = signal
        self.joinedAt = joinedAt
        self.updatedAt = updatedAt
    }

    public static func isLinkId(_ s: String) -> Bool { s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) } }

    private enum K: String, CodingKey { case linkId, name, fingerprint, relays, direct, signal, joinedAt, updatedAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        linkId = try c.decode(String.self, forKey: .linkId)
        guard Self.isLinkId(linkId) else { throw DecodingError.dataCorruptedError(forKey: .linkId, in: c, debugDescription: "not a Link id") }
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? ""
        fingerprint = (try? c.decodeIfPresent(String.self, forKey: .fingerprint)) ?? nil
        relays = ((try? c.decodeIfPresent([String].self, forKey: .relays)) ?? nil) ?? []
        direct = ((try? c.decodeIfPresent([String].self, forKey: .direct)) ?? nil) ?? []
        signal = (try? c.decodeIfPresent(String.self, forKey: .signal)) ?? nil
        joinedAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .joinedAt)) ?? nil)
        updatedAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? nil)
    }
}

/// `POST /v1/tickets`: into one computer, 120 s, one use (`hello.credential = "Ticket <ticket>"`).
public struct AccountTicket: Sendable, Decodable, Equatable {
    public var ticket: String
    public var expiresIn: Double?

    private enum K: String, CodingKey { case ticket, expiresIn }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        ticket = try c.decode(String.self, forKey: .ticket)
        guard !ticket.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .ticket, in: c, debugDescription: "empty") }
        expiresIn = (try? c.decodeIfPresent(Double.self, forKey: .expiresIn)) ?? nil
    }
}

/// One device of the account (`GET /v1/devices`).
public struct AccountDevice: Sendable, Decodable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var platform: String?
    /// Unix seconds.
    public var createdAt: Double?
    public var lastUsedAt: Double?
    /// This very device.
    public var current: Bool

    private enum K: String, CodingKey { case id, name, platform, createdAt, lastUsedAt, current }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? ""
        platform = (try? c.decodeIfPresent(String.self, forKey: .platform)) ?? nil
        createdAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .createdAt)) ?? nil)
        lastUsedAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .lastUsedAt)) ?? nil)
        current = ((try? c.decodeIfPresent(Bool.self, forKey: .current)) ?? nil) ?? false
    }
}

/// `GET /v1/computers/lookup`: what a join code stands for, for the person to check before approving.
public struct AccountJoinLookup: Sendable, Decodable, Equatable {
    public var linkId: String
    public var name: String
    /// When the computer asked (unix seconds) and from which address.
    public var requestedAt: Double?
    public var from: String?
    public var expiresIn: Double?
    /// `pending`, `approved`, …; anything else is kept as it came.
    public var status: String
    /// The computer said beforehand which account it expects; `matchesExpected` false = not this one.
    public var expectsAccount: Bool
    public var matchesExpected: Bool?
    /// The account it would join: the one this device is signed in to.
    public var account: AccountName?

    private struct Computer: Decodable { var linkId: String; var name: String? }
    private enum K: String, CodingKey { case computer, requestedAt, from, expiresIn, status, expectsAccount, matchesExpected, account }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let computer = try c.decode(Computer.self, forKey: .computer)
        linkId = computer.linkId
        name = computer.name ?? ""
        requestedAt = AccountServerTime.seconds((try? c.decodeIfPresent(Double.self, forKey: .requestedAt)) ?? nil)
        from = (try? c.decodeIfPresent(String.self, forKey: .from)) ?? nil
        expiresIn = (try? c.decodeIfPresent(Double.self, forKey: .expiresIn)) ?? nil
        status = ((try? c.decodeIfPresent(String.self, forKey: .status)) ?? nil) ?? "pending"
        expectsAccount = ((try? c.decodeIfPresent(Bool.self, forKey: .expectsAccount)) ?? nil) ?? false
        matchesExpected = (try? c.decodeIfPresent(Bool.self, forKey: .matchesExpected)) ?? nil
        account = (try? c.decodeIfPresent(AccountName.self, forKey: .account)) ?? nil
    }
}

/// `POST /v1/computers/approve`.
public struct AccountJoinApproval: Sendable, Decodable, Equatable {
    public var status: String
    public var linkId: String?

    private struct Computer: Decodable { var linkId: String? }
    private enum K: String, CodingKey { case status, computer }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        status = ((try? c.decodeIfPresent(String.self, forKey: .status)) ?? nil) ?? ""
        linkId = ((try? c.decodeIfPresent(Computer.self, forKey: .computer)) ?? nil)?.linkId
    }
}

public enum AccountServerTime {
    /// The server's times are milliseconds; a value already in seconds is taken as it is.
    public static func seconds(_ value: Double?) -> Double? {
        guard let value, value > 0 else { return nil }
        return value > 1e11 ? value / 1000 : value
    }
}

/// An array whose elements that do not decode are left out (one computer this app cannot read never hides the others).
public struct AccountLossyList<T: Decodable & Sendable>: Decodable, Sendable {
    public var items: [T]

    private struct Skip: Decodable {}
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [T] = []
        while !c.isAtEnd {
            if let item = try? c.decode(T.self) { out.append(item) } else { _ = try? c.decode(Skip.self) }
        }
        items = out
    }
}

// MARK: - Errors

/// Why a request did not work. The words for a person are the app's (it knows its language).
public enum AccountServerError: Error, Equatable, Sendable {
    /// 401 `invalid_token`: the session is over (signed out elsewhere, removed, expired). Sign in again.
    case signedOut
    /// 429: not before `retryAfter` seconds from now (nil: it did not say).
    case rateLimited(retryAfter: Double?)
    /// Any other answer that is not a success: its status, its `error` and `error_description`.
    case refused(status: Int, code: String, description: String?)
    /// No answer at all.
    case unreachable(String?)
    /// An answer this app cannot read.
    case unreadable
    /// No account server is set (the app's own case).
    case noServer

    /// What an answer that is not a success means.
    public static func from(status: Int, body: Data, retryAfter: String?) -> AccountServerError {
        struct Body: Decodable { var error: String?; var error_description: String? }
        let b = try? JSONDecoder().decode(Body.self, from: body)
        let code = b?.error ?? ""
        if status == 401 { return .signedOut }
        if status == 429 { return .rateLimited(retryAfter: retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) }) }
        return .refused(status: status, code: code.isEmpty ? "http_\(status)" : code, description: b?.error_description)
    }
}

// MARK: - Signing in through the identity provider

/// base64url without padding (RFC 4648 §5).
public enum AccountBase64URL {
    public static func encode(_ data: some DataProtocol) -> String {
        Data(data).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Only text that is exactly the encoding of its bytes (no padding, no stray bits): one text per key.
    public static func decode(_ s: String) -> Data? {
        guard s.utf8.allSatisfy({ c in (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2D || c == 0x5F }) else { return nil }
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), encode(data) == s else { return nil }
        return data
    }
}

/// PKCE (S256): the verifier kept here, the challenge sent.
public struct AccountPKCE: Equatable, Sendable {
    public var verifier: String
    public var challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        challenge = AccountBase64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func random() -> AccountPKCE {
        AccountPKCE(verifier: AccountBase64URL.encode(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }))
    }
}

/// One sign-in at the account server (`/v1/signin` → the operator's identity provider → back to `redirect`): the page
/// the system's sign-in sheet opens, and what its return must be. `state` is random and has to come back as it went.
public struct AccountSignInRequest: Equatable, Sendable {
    public var server: URL
    /// The app's own return address (`<scheme>://<host>`), one the account server lists.
    public var redirect: URL
    public var pkce: AccountPKCE
    public var state: String
    /// `login`: the identity provider asks who it is again, whatever it remembers (signing in to another account).
    public var prompt: String?

    public init(server: URL, redirect: URL, pkce: AccountPKCE = .random(), state: String = AccountSignInRequest.randomState(), prompt: String? = nil) {
        self.server = server
        self.redirect = redirect
        self.pkce = pkce
        self.state = state
        self.prompt = prompt
    }

    public static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return AccountBase64URL.encode(Data(bytes))
    }

    /// `GET /v1/signin?…`.
    public var url: URL {
        var parts = URLComponents(url: server.appendingPathComponent("v1/signin"), resolvingAgainstBaseURL: false) ?? URLComponents()
        parts.queryItems = [
            URLQueryItem(name: "redirect_uri", value: redirect.absoluteString),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ] + (prompt.map { [URLQueryItem(name: "prompt", value: $0)] } ?? [])
        return parts.url ?? server
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Not the app's return address, or without a code and without an error.
        case notOurs
        /// The `state` that came back is not the one sent: someone else's return.
        case wrongState
        /// The server said why not (`access_denied`, `account_disabled`, `account_removed`, `temporarily_unavailable`, …).
        case refused(String)
    }

    /// The one-time code a return carries; throws why there is none.
    public func code(from callback: URL) throws -> String {
        guard callback.scheme?.lowercased() == redirect.scheme?.lowercased(), callback.host?.lowercased() == redirect.host?.lowercased() else {
            throw Failure.notOurs
        }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        // (checked first: an error or a code under another state is not this sign-in's)
        guard value("state") == state else { throw Failure.wrongState }
        if let error = value("error") { throw Failure.refused(error) }
        guard let code = value("code") else { throw Failure.notOurs }
        return code
    }
}

// MARK: - The requests

/// The account server's API at one address; `token`: the session (nil before signing in).
public struct AccountServerClient: Sendable {
    public var base: URL
    public var token: String?
    public var session: URLSession

    public init(base: URL, token: String? = nil, session: URLSession = AccountServerClient.plain) {
        self.base = base
        self.token = token
        self.session = session
    }

    /// No cookies, no cache, no credentials kept: every request says who it is by its Bearer alone.
    public static let plain: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    public func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) -> URLRequest {
        var parts = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) ?? URLComponents()
        if !query.isEmpty { parts.queryItems = query }
        var req = URLRequest(url: parts.url ?? base)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req) } catch is CancellationError { throw CancellationError() } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw AccountServerError.unreachable(nil)
        }
        guard let http = response as? HTTPURLResponse else { throw AccountServerError.unreadable }
        guard (200..<300).contains(http.statusCode) else {
            throw AccountServerError.from(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw AccountServerError.unreadable }
    }

    /// The code a sign-in came back with (`AccountSignInRequest`), traded for this device's session. `platform`: how
    /// the account's lists show the device; `key`: the device's own Ed25519 public key (raw 32 bytes, base64url;
    /// `AccountSessionStore.devicePublicKey`): the same key signing in again is the same device.
    public func token(code: String, verifier: String, redirect: URL, deviceName: String, platform: String = "ios", key: String?) async throws -> AccountGrant {
        var device: [String: Any] = ["name": deviceName, "platform": platform]
        if let key { device["key"] = key }
        let body: [String: Any] = ["grant_type": "authorization_code", "code": code, "code_verifier": verifier,
                                   "redirect_uri": redirect.absoluteString, "device": device]
        do {
            return try decode(AccountGrant.self, try await send(request("POST", "v1/token", body: body)))
        } catch AccountServerError.signedOut {
            // (no session yet: a 401 here is the code's, not a session's)
            throw AccountServerError.refused(status: 401, code: "invalid_grant", description: nil)
        }
    }

    public func signOut() async throws {
        _ = try await send(request("POST", "v1/signout", body: [:]))
    }

    public func computers() async throws -> [AccountComputer] {
        struct Answer: Decodable { var computers: AccountLossyList<AccountComputer> }
        return try decode(Answer.self, try await send(request("GET", "v1/computers"))).computers.items
    }

    /// Out of the account (the computer leaves it within seconds when it is online).
    public func remove(computer linkId: String) async throws {
        _ = try await send(request("DELETE", "v1/computers/\(linkId)"))
    }

    /// A ticket into that computer: 120 s, one use.
    public func ticket(for linkId: String) async throws -> AccountTicket {
        try decode(AccountTicket.self, try await send(request("POST", "v1/tickets", body: ["computer": linkId])))
    }

    public func devices() async throws -> [AccountDevice] {
        struct Answer: Decodable { var devices: AccountLossyList<AccountDevice> }
        return try decode(Answer.self, try await send(request("GET", "v1/devices"))).devices.items
    }

    public func remove(device id: String) async throws {
        _ = try await send(request("DELETE", "v1/devices/\(id)"))
    }

    public func lookup(code: String) async throws -> AccountJoinLookup {
        try decode(AccountJoinLookup.self, try await send(request("GET", "v1/computers/lookup", query: [URLQueryItem(name: "code", value: code)])))
    }

    public func approve(code: String) async throws -> AccountJoinApproval {
        try decode(AccountJoinApproval.self, try await send(request("POST", "v1/computers/approve", body: ["user_code": code])))
    }
}

// MARK: - A computer's join code

/// The code a computer shows to join an account: 8 letters of `BCDFGHJKLMNPQRSTVWXZ`, shown as `XXXX-XXXX`; its QR
/// code says `HTTPS://<account server>/C/<CODE>`.
public struct AccountJoinCode: Equatable, Sendable {
    public static let alphabet = Set("BCDFGHJKLMNPQRSTVWXZ")

    /// The 8 letters, upper case, no dash.
    public var code: String
    /// The account server the QR code names; nil for a code that was typed.
    public var server: URL?

    /// As the computer shows it.
    public var shown: String { "\(code.prefix(4))-\(code.suffix(4))" }

    /// A scanned or pasted `https://host/c/CODE` (any case), or the code alone as typed (`bcdf-ghjk`, `BCDFGHJK`,
    /// spaces allowed). nil = neither.
    public init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = Self.letters(text) {
            self.code = code
            server = nil
            return
        }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
              // (plain http only for a try-out server on this device itself)
              scheme == "https" || (scheme == "http" && Self.isLoopback(host)),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.count == 2, path[0].lowercased() == "c", let code = Self.letters(String(path[1])) else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host.lowercased()
        origin.port = parts.port
        guard let server = origin.url else { return nil }
        self.code = code
        self.server = server
    }

    /// The 8 letters out of what was typed: dashes and spaces dropped, any case; nil when it is not a code.
    public static func letters(_ raw: String) -> String? {
        let code = raw.uppercased().filter { $0 != "-" && $0 != " " }
        guard code.count == 8, code.allSatisfy(alphabet.contains) else { return nil }
        return code
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return h == "localhost" || h == "::1" || h.hasPrefix("127.")
    }
}

// MARK: - This device's sign-ins

/// One of this device's sign-ins, as kept.
public struct AccountServerSession: Codable, Equatable, Sendable {
    /// The account server it was made at (`https://host[:port]`): every request of this session goes there.
    public var server: String
    /// The session's Bearer.
    public var token: String
    /// Unix seconds; 0 = not said.
    public var expiresAt: Double
    public var account: AccountName
    public var device: AccountName
    /// What the identity provider is called.
    public var idpName: String?

    public init(server: String, token: String, expiresAt: Double, account: AccountName, device: AccountName, idpName: String? = nil) {
        self.server = server
        self.token = token
        self.expiresAt = expiresAt
        self.account = account
        self.device = device
        self.idpName = idpName
    }

    /// A grant from `server`, as kept.
    public init(server: URL, grant: AccountGrant) {
        self.init(server: server.absoluteString, token: grant.session, expiresAt: grant.expiresAt, account: grant.account, device: grant.device, idpName: grant.idpName)
    }

    public var serverURL: URL? { URL(string: server) }
    /// Which sign-in of this device it is: the account server and the account's id there.
    public var key: String { "\(server)|\(account.id)" }
    /// What the account is called: its name, else its id.
    public var accountLabel: String { account.name.isEmpty ? account.id : account.name }
}

/// Where an app keeps short secrets (its own keychain group, this device only): text by name.
public protocol AccountSecretStore: Sendable {
    func get(_ name: String) -> String?
    @discardableResult func set(_ value: String, for name: String) -> Bool
    func delete(_ name: String)
}

/// This device's sign-ins — one per account, as many as the person signed in to — and its device key, in the app's
/// secret store under `sessionName` / `deviceKeyName` (`{"v":2,"sessions":[…]}`; a `{"v":1,"session":…}` of an app
/// that kept one reads as a list of it).
public struct AccountSessionStore: Sendable {
    public var secrets: any AccountSecretStore
    public var sessionName: String
    public var deviceKeyName: String

    public init(secrets: any AccountSecretStore, sessionName: String = "account-server-session", deviceKeyName: String = "account-server-device-key") {
        self.secrets = secrets
        self.sessionName = sessionName
        self.deviceKeyName = deviceKeyName
    }

    private struct One: Codable {
        var v: Int
        var session: AccountServerSession
    }

    private struct List: Codable {
        var v: Int
        var sessions: [AccountServerSession]
    }

    /// Every sign-in, in the order they were made.
    public var sessions: [AccountServerSession] {
        get {
            guard let text = secrets.get(sessionName) else { return [] }
            let data = Data(text.utf8)
            if let list = try? JSONDecoder().decode(List.self, from: data), list.v == 2 { return list.sessions.filter { !$0.token.isEmpty } }
            if let one = try? JSONDecoder().decode(One.self, from: data), one.v == 1, !one.session.token.isEmpty { return [one.session] }
            return []
        }
        nonmutating set {
            guard !newValue.isEmpty, let data = try? JSONEncoder().encode(List(v: 2, sessions: newValue)), let text = String(data: data, encoding: .utf8) else {
                secrets.delete(sessionName)
                return
            }
            secrets.set(text, for: sessionName)
        }
    }

    public func session(_ key: String) -> AccountServerSession? { sessions.first { $0.key == key } }

    /// Keeps `s`: in place of the account's earlier sign-in, else after the others. false: the store did not take it.
    @discardableResult
    public func keep(_ s: AccountServerSession) -> Bool {
        var list = sessions
        if let i = list.firstIndex(where: { $0.key == s.key }) { list[i] = s } else { list.append(s) }
        sessions = list
        return session(s.key) == s
    }

    /// Forgets account `key`'s sign-in (the device key stays: the same device next time).
    public func forget(_ key: String) {
        sessions = sessions.filter { $0.key != key }
    }

    /// This device's own key (Ed25519), made the first time it is asked for and kept from then on: every account server
    /// knows the device by it. Its private half never leaves the store. nil: the store keeps nothing (then a sign-in goes
    /// without a key).
    public func deviceKey() -> Curve25519.Signing.PrivateKey? {
        if let text = secrets.get(deviceKeyName), let raw = AccountBase64URL.decode(text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        guard secrets.set(AccountBase64URL.encode(key.rawRepresentation), for: deviceKeyName) else { return nil }
        return key
    }

    /// What `POST /v1/token` takes as `device.key`: the raw 32-byte public key, base64url.
    public func devicePublicKey() -> String? {
        deviceKey().map { AccountBase64URL.encode($0.publicKey.rawRepresentation) }
    }
}
