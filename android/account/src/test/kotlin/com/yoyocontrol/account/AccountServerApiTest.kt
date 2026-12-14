package com.yoyocontrol.account

import java.net.URI
import java.net.URLDecoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * The account server's API for an app that keeps its own sign-ins: the sign-in's URL and return, a computer's join
 * code, what the server answers, its errors, the requests, and what the device keeps (YoyoKit's
 * AccountServerAPITests.swift, case for case).
 */
class AccountServerApiTest {
    private val server = URI("https://account.example.com")
    private val redirect = URI("app://account")
    private val linkA = "a".repeat(64)
    private val linkB = "b".repeat(64)

    private inline fun <reified E : Throwable> assertThrows(expected: E? = null, block: () -> Unit) {
        try {
            block()
        } catch (e: Throwable) {
            if (e !is E) throw AssertionError("threw $e, not ${E::class.simpleName}", e)
            if (expected != null) assertEquals(expected, e)
            return
        }
        fail("did not throw")
    }

    private fun query(u: URI): Map<String, String> =
        u.rawQuery.split('&').associate { it.substringBefore('=') to URLDecoder.decode(it.substringAfter('='), "UTF-8") }

    // ------------------------------------------------------------------------------------------- signing in

    @Test
    fun theSignInPageCarriesPkceAndState() {
        val request = AccountSignInRequest(server, redirect, AccountPkce("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "st4te")
        val u = request.url
        assertEquals("https", u.scheme)
        assertEquals("account.example.com", u.host)
        assertEquals("/v1/signin", u.path)
        val items = query(u)
        assertEquals("app://account", items["redirect_uri"])
        assertEquals("S256", items["code_challenge_method"])
        // RFC 7636 appendix B
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", items["code_challenge"])
        assertEquals("st4te", items["state"])
        assertEquals(4, items.size)
    }

    /** Signing in to one more account: the identity provider is asked to ask who it is again. */
    @Test
    fun anotherAccountsSignInAsksWhoItIs() {
        val request = AccountSignInRequest(server, redirect, state = "st4te", prompt = "login")
        assertEquals("login", query(request.url)["prompt"])
    }

    @Test
    fun everySignInHasItsOwnStateAndVerifier() {
        val a = AccountSignInRequest(server, redirect)
        val b = AccountSignInRequest(server, redirect)
        assertTrue(a.state != b.state && a.pkce.verifier != b.pkce.verifier)
        assertTrue("16 random bytes", a.state.length >= 20)
        assertEquals("32 random bytes", 43, a.pkce.verifier.length)
    }

    @Test
    fun theReturnGivesTheCodeOnlyUnderTheSameState() {
        val request = AccountSignInRequest(server, redirect, state = "st4te")
        assertEquals("abc123", request.code(URI("app://account?code=abc123&state=st4te")))
        assertEquals("abc123", request.code(URI("APP://ACCOUNT?state=st4te&code=abc123")))
        assertEquals("abc123", request.code("app://account?code=abc123&state=st4te"))
        assertThrows(AccountSignInRequest.Failure.WrongState) { request.code(URI("app://account?code=abc123&state=other")) }
        assertThrows(AccountSignInRequest.Failure.WrongState) { request.code(URI("app://account?code=abc123")) }
        assertThrows(AccountSignInRequest.Failure.NotOurs) { request.code(URI("app://auth?code=abc123&state=st4te")) }
        assertThrows(AccountSignInRequest.Failure.NotOurs) { request.code(URI("https://account.example.com/?code=abc123&state=st4te")) }
        assertThrows(AccountSignInRequest.Failure.NotOurs) { request.code(URI("app://account?state=st4te")) }
        assertThrows(AccountSignInRequest.Failure.NotOurs) { request.code("not a uri at all") }
    }

    @Test
    fun aRefusedSignInSaysWhy() {
        val request = AccountSignInRequest(server, redirect, state = "st4te")
        assertThrows(AccountSignInRequest.Failure.Refused("access_denied")) {
            request.code(URI("app://account?error=access_denied&state=st4te"))
        }
        // (an error under another state is not this sign-in's)
        assertThrows(AccountSignInRequest.Failure.WrongState) {
            request.code(URI("app://account?error=access_denied&state=nope"))
        }
    }

    // ------------------------------------------------------------------------------------ a computer's join code

    @Test
    fun aJoinCodeIsScannedOrTyped() {
        val scanned = assertNotNull(AccountJoinCode.parse("HTTPS://ACCOUNT.EXAMPLE.COM/C/BCDFGHJK"))
        assertEquals("BCDFGHJK", scanned.code)
        assertEquals("https://account.example.com", scanned.server.toString())
        assertEquals("BCDF-GHJK", scanned.shown)
        assertEquals("BCDFGHJK", AccountJoinCode.parse("https://account.example.com/c/bcdf-ghjk")?.code)
        assertEquals(8443, AccountJoinCode.parse("https://account.example.com:8443/c/BCDFGHJK/")?.server?.port)
        val typed = assertNotNull(AccountJoinCode.parse(" bcdf-ghjk "))
        assertEquals("BCDFGHJK", typed.code)
        assertNull(typed.server)
        assertEquals("BCDFGHJK", AccountJoinCode.parse("BCDF GHJK")?.code)
        assertEquals("LMNPQRST", AccountJoinCode.parse("lmnpqrst")?.code)
    }

    @Test
    fun whatIsNotAJoinCode() {
        assertNull("vowels are not in the alphabet", AccountJoinCode.parse("ABCDEFGH"))
        assertNull("8 letters", AccountJoinCode.parse("BCDFGHJ"))
        assertNull("8 letters", AccountJoinCode.parse("BCDFGHJKL"))
        assertNull(AccountJoinCode.parse("BCDF1HJK"))
        assertNull(AccountJoinCode.parse("https://account.example.com/c/ABCDEFGH"))
        assertNull(AccountJoinCode.parse("https://account.example.com/x/BCDFGHJK"))
        assertNull(AccountJoinCode.parse("https://account.example.com/c/BCDFGHJK/approve"))
        assertNull(AccountJoinCode.parse("https://account.example.com/c/BCDFGHJK?x=1"))
        assertNull("plain http only for this device itself", AccountJoinCode.parse("http://account.example.com/c/BCDFGHJK"))
        assertEquals(14490, AccountJoinCode.parse("http://127.0.0.1:14490/c/BCDFGHJK")?.server?.port)
        assertEquals("http://[::1]:14490", AccountJoinCode.parse("http://[::1]:14490/c/BCDFGHJK")?.server.toString())
        assertNull(AccountJoinCode.parse("https://user@account.example.com/c/BCDFGHJK"))
        assertNull(AccountJoinCode.parse("https://account.example.com/c/BCDFGHJK#x"))
        assertNull(AccountJoinCode.parse("app://pair?v=1&c=abc"))
        assertNull(AccountJoinCode.parse(""))
    }

    // ------------------------------------------------------------------------------------------- what it answers

    @Test
    fun theGrantDecodesWithItsTimeInSeconds() {
        val t = AccountGrant.decode(
            """
            {"session":"as_abc","token_type":"Bearer","expiresAt":1802678142836,"account":{"id":"a_1","name":"Alex"},
             "device":{"id":"d_1","name":"Alex’s Phone"},"idp":{"issuer":"https://id.example.com","name":"Example ID"}}
            """,
        )
        assertEquals("as_abc", t.session)
        assertEquals(AccountName("a_1", "Alex"), t.account)
        assertEquals("d_1", t.device.id)
        assertEquals(1_802_678_142.836, t.expiresAt, 0.0)
        assertEquals("Example ID", t.idpName)
        val bare = AccountGrant.decode("""{"session":"as_abc","account":{"id":"a_1"},"device":{"id":"d_1","name":null}}""")
        assertEquals(0.0, bare.expiresAt, 0.0)
        assertEquals("", bare.account.name)
        assertEquals("", bare.device.name)
        assertNull(bare.idpName)
        assertThrows<AccountServerError> { AccountGrant.decode("""{"session":"","account":{"id":"a_1"},"device":{"id":"d_1"}}""") }
        assertThrows<AccountServerError> { AccountGrant.decode("""{"account":{"id":"a_1"},"device":{"id":"d_1"}}""") }
        assertThrows<AccountServerError> { AccountGrant.decode("<html>") }
    }

    @Test
    fun computersDecodeAndOneBadEntryHidesNoOther() {
        val json = Json.parseToJsonElement(
            """
            {"computers":[
              {"linkId":"$linkA","name":"Alex’s Mac","fingerprint":null,"relays":["https://relay.example.com/?token=t"],"direct":["192.168.1.20:47833"],"signal":"https://signal.example.com","joinedAt":1794901899657,"updatedAt":1794901899657},
              {"linkId":"not-a-link-id","name":"Broken"},
              {"name":"No id"},
              "nonsense",
              {"linkId":"$linkB","relays":null,"somethingNew":{"x":1}}
            ]}
            """,
        )
        val list = AccountLossyList.decode(json.jsonObject["computers"], AccountComputer::decode)
        assertEquals(listOf(linkA, linkB), list.map { it.linkId })
        assertEquals("Alex’s Mac", list[0].name)
        assertNull(list[0].fingerprint)
        assertEquals(1_794_901_899.657, list[0].joinedAt!!, 0.0)
        assertEquals(listOf("https://relay.example.com/?token=t"), list[0].relays)
        assertEquals(listOf("192.168.1.20:47833"), list[0].direct)
        assertEquals("https://signal.example.com", list[0].signal)
        assertEquals("", list[1].name)
        assertTrue(list[1].relays.isEmpty() && list[1].direct.isEmpty())
        assertNull(list[1].signal)
        assertNull(list[1].joinedAt)
        assertTrue(AccountLossyList.decode(Json.parseToJsonElement("""{"computers":[]}""").jsonObject["computers"], AccountComputer::decode).isEmpty())
    }

    @Test
    fun ticketsDevicesAndJoinAnswersDecode() {
        val ticket = AccountTicket.decode("""{"ticket":"eyJ.a.b","expiresIn":120}""")
        assertEquals("eyJ.a.b", ticket.ticket)
        assertEquals(120.0, ticket.expiresIn!!, 0.0)
        assertNull(AccountTicket.decode("""{"ticket":"eyJ.a.b"}""").expiresIn)
        assertThrows<AccountServerError> { AccountTicket.decode("""{"ticket":""}""") }

        val devices = AccountLossyList.decode(
            Json.parseToJsonElement(
                """
                {"devices":[{"id":"d_1","name":"Phone","platform":"android","createdAt":1794902142836,"lastUsedAt":1794902142974,"current":true},
                            {"id":"d_2","name":null,"platform":null},{"name":"no id"}]}
                """,
            ).jsonObject["devices"],
            AccountDevice::decode,
        )
        assertEquals(listOf("d_1", "d_2"), devices.map { it.id })
        assertTrue(devices[0].current)
        assertEquals("android", devices[0].platform)
        assertEquals(1_794_902_142.974, devices[0].lastUsedAt!!, 0.0)
        assertFalse(devices[1].current)
        assertEquals("", devices[1].name)
        assertNull(devices[1].platform)
        assertNull(devices[1].lastUsedAt)

        val lookup = AccountJoinLookup.decode(
            """
            {"computer":{"linkId":"$linkA","name":"Alex’s Mac","fingerprint":null},"requestedAt":1794901899657,"from":"203.0.113.7","expiresIn":540,
             "status":"pending","expectsAccount":false,"matchesExpected":null,"account":{"id":"a_1","name":"Alex"}}
            """,
        )
        assertEquals(linkA, lookup.linkId)
        assertEquals("Alex’s Mac", lookup.name)
        assertEquals("203.0.113.7", lookup.from)
        assertEquals("pending", lookup.status)
        assertFalse(lookup.expectsAccount)
        assertNull(lookup.matchesExpected)
        assertEquals("Alex", lookup.account?.name)
        assertEquals(1_794_901_899.657, lookup.requestedAt!!, 0.0)
        val bare = AccountJoinLookup.decode("""{"computer":{"linkId":"$linkA"},"expectsAccount":true,"matchesExpected":false}""")
        assertEquals("", bare.name)
        assertEquals("pending", bare.status)
        assertTrue(bare.expectsAccount)
        assertEquals(false, bare.matchesExpected)
        assertNull(bare.account)

        val approval = AccountJoinApproval.decode("""{"status":"approved","computer":{"linkId":"$linkA","name":"Alex’s Mac"},"next":"confirm on the computer"}""")
        assertEquals("approved", approval.status)
        assertEquals(linkA, approval.linkId)
        assertNull(AccountJoinApproval.decode("{}").linkId)
    }

    @Test
    fun errorsSayWhatTheyAre() {
        val body = """{"error":"invalid_token","error_description":"sign in again"}""".toByteArray()
        assertEquals(AccountServerError.SignedOut, AccountServerError.from(401, body, null))
        assertEquals(AccountServerError.SignedOut, AccountServerError.from(401, ByteArray(0), null))
        assertEquals(AccountServerError.RateLimited(17.0), AccountServerError.from(429, """{"error":"slow_down"}""".toByteArray(), " 17 "))
        assertEquals(AccountServerError.RateLimited(null), AccountServerError.from(429, ByteArray(0), null))
        assertEquals(AccountServerError.RateLimited(null), AccountServerError.from(429, ByteArray(0), "soon"))
        assertEquals(
            AccountServerError.Refused(404, "not_found", "no such code (or it expired)"),
            AccountServerError.from(404, """{"error":"not_found","error_description":"no such code (or it expired)"}""".toByteArray(), null),
        )
        assertEquals(AccountServerError.Refused(502, "http_502", null), AccountServerError.from(502, "<html>".toByteArray(), null))
    }

    @Test
    fun requestsCarryTheSessionAndJson() {
        val client = AccountServerClient(server, "as_abc")
        val ticket = client.request("POST", "v1/tickets", body = JsonObject(mapOf("computer" to JsonPrimitive(linkA))))
        assertEquals("https://account.example.com/v1/tickets", ticket.url.toString())
        assertEquals("POST", ticket.method)
        assertEquals("Bearer as_abc", ticket.header("Authorization"))
        assertEquals("application/json; charset=utf-8", ticket.body?.contentType()?.toString())
        val sent = Buffer().also { ticket.body!!.writeTo(it) }.readUtf8()
        assertEquals(mapOf("computer" to JsonPrimitive(linkA)), Json.parseToJsonElement(sent).jsonObject)
        val lookup = client.request("GET", "v1/computers/lookup", query = listOf("code" to "BCDFGHJK"))
        assertEquals("https://account.example.com/v1/computers/lookup?code=BCDFGHJK", lookup.url.toString())
        assertNull(lookup.body)
        assertNull(AccountServerClient(server).request("GET", "v1/config").header("Authorization"))
    }

    // ------------------------------------------------------------------------------------ what the device keeps

    private class MemorySecrets : AccountSecretStore {
        private val values = mutableMapOf<String, String>()
        val snapshot: Map<String, String> get() = synchronized(this) { values.toMap() }
        override fun get(name: String): String? = synchronized(this) { values[name] }
        override fun set(name: String, value: String): Boolean = synchronized(this) { values[name] = value; true }
        override fun delete(name: String): Unit = synchronized(this) { values.remove(name) }
    }

    private fun store(): Pair<AccountSessionStore, MemorySecrets> {
        val secrets = MemorySecrets()
        return AccountSessionStore(secrets) to secrets
    }

    @Test
    fun theDeviceKeyIsMadeOnceAndKept() {
        val (s, secrets) = store()
        val first = assertNotNull(s.devicePublicKey())
        assertEquals("the raw Ed25519 public key, base64url", 32, AccountBase64Url.decode(first)?.size)
        assertEquals("the same device the next time it signs in", first, s.devicePublicKey())
        val kept = assertNotNull(secrets.snapshot["account-server-device-key"])
        val key = AccountDeviceKey(assertNotNull(AccountBase64Url.decode(kept)))
        assertEquals(first, AccountBase64Url.encode(key.rawPublicKey))
        // another install's store: another device
        assertNotEquals(first, store().first.devicePublicKey())
    }

    @Test
    fun aSessionIsKeptAndForgottenButNotTheDeviceKey() {
        val (s, _) = store()
        assertTrue(s.sessions.isEmpty())
        val session = AccountServerSession(
            "https://account.example.com", "as_abc", 1_802_678_142.0,
            AccountName("a_1", "Alex"), AccountName("d_1", "Phone"), "Example ID",
        )
        assertTrue(s.keep(session))
        assertEquals(session, s.session(session.key))
        assertEquals("account.example.com", s.sessions.first().serverUri?.host)
        assertEquals("https://account.example.com|a_1", session.key)
        assertEquals("Alex", session.accountLabel)
        val key = assertNotNull(s.devicePublicKey())
        s.forget(session.key)
        assertTrue(s.sessions.isEmpty())
        assertEquals(key, s.devicePublicKey())
    }

    /** Several accounts at once: each kept beside the others, a sign-in again to one replaces only it, forgetting one forgets only it. */
    @Test
    fun severalAccountsAreKeptSideBySide() {
        val (s, _) = store()
        val alex = AccountServerSession("https://account.example.com", "as_a", 0.0, AccountName("a_1", "Alex"), AccountName("d_1", "Phone"))
        val sam = AccountServerSession("https://account.example.com", "as_b", 0.0, AccountName("a_2", "Sam"), AccountName("d_9", "Phone"))
        s.keep(alex)
        s.keep(sam)
        val again = alex.copy(token = "as_a2")
        s.keep(again)
        assertEquals("the same account signed in again: still one, in its place", listOf(again, sam), s.sessions)
        s.forget(alex.key)
        assertEquals(listOf(sam), s.sessions)
    }

    /** What an app that kept one sign-in wrote reads as that one sign-in. */
    @Test
    fun oneKeptSignInReadsAsAList() {
        val (s, secrets) = store()
        secrets.set(
            "account-server-session",
            """{"v":1,"session":{"server":"https://account.example.com","token":"as_abc","expiresAt":0,"account":{"id":"a_1","name":"Alex"},"device":{"id":"d_1","name":"Phone"}}}""",
        )
        assertEquals(listOf("as_abc"), s.sessions.map { it.token })
        // a grant from the server, as kept
        val grant = AccountGrant.decode("""{"session":"as_new","account":{"id":"a_1","name":"Alex"},"device":{"id":"d_1"}}""")
        val kept = AccountServerSession(server, grant)
        assertEquals("https://account.example.com", kept.server)
        assertEquals("as_new", kept.token)
    }

    /** What the store writes reads back as it was (and is the list form, `v` 2). */
    @Test
    fun theListIsWrittenAsVersion2() {
        val (s, secrets) = store()
        val alex = AccountServerSession("https://account.example.com", "as_a", 1.5, AccountName("a_1", "Alex"), AccountName("d_1", "Phone"), "Example ID")
        s.keep(alex)
        val written = Json.parseToJsonElement(secrets.snapshot.getValue("account-server-session")).jsonObject
        assertEquals(JsonPrimitive(2), written["v"])
        assertEquals(listOf(alex), AccountSessionStore(secrets).sessions)
        secrets.set("account-server-session", "not json")
        assertTrue(s.sessions.isEmpty())
        s.sessions = emptyList()
        assertNull(secrets.snapshot["account-server-session"])
    }
}

private fun <T : Any> assertNotNull(value: T?): T {
    org.junit.Assert.assertNotNull(value)
    return value!!
}
