package com.yoyocontrol.account

import java.net.URI
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/**
 * The requests against a stand-in account server: their methods, paths, queries, bodies and Bearer; the answers read;
 * the server's refusals as [AccountServerError]; a computer's join code looked up then approved (AccountApproveTests.swift's
 * join code, for this client); and a 401 forgetting only its own sign-in.
 */
class AccountServerClientTest {
    private lateinit var web: MockWebServer
    private val linkA = "ab".repeat(32)

    @Before
    fun setUp() {
        web = MockWebServer()
        web.start()
    }

    @After
    fun tearDown() {
        web.close()
    }

    private fun base() = URI(web.url("/").toString().trimEnd('/'))

    private fun answer(status: Int, json: String, vararg headers: Pair<String, String>) {
        web.enqueue(
            MockResponse.Builder().code(status).body(json).apply {
                addHeader("Content-Type", "application/json")
                for ((k, v) in headers) addHeader(k, v)
            }.build(),
        )
    }

    private fun RecordedRequest.json(): JsonObject = Json.parseToJsonElement(body!!.utf8()).jsonObject

    private suspend fun expectError(expected: AccountServerError, block: suspend () -> Unit) {
        try {
            block()
        } catch (e: AccountServerError) {
            assertEquals(expected, e)
            return
        }
        fail("no error")
    }

    @Test
    fun theCodeIsTradedForTheSession() = runBlocking {
        answer(
            200,
            """{"session":"as_abc","token_type":"Bearer","expiresAt":1802678142836,"account":{"id":"a_1","name":"Alex"},"device":{"id":"d_1","name":"Phone"},"idp":{"issuer":"https://id.example.com","name":"Example ID"}}""",
        )
        val grant = AccountServerClient(base()).token("c0de", "v3rifier", URI("app://account"), "Alex’s Phone", key = "k3y")
        assertEquals("as_abc", grant.session)
        assertEquals(AccountName("a_1", "Alex"), grant.account)
        val r = web.takeRequest()
        assertEquals("POST", r.method)
        assertEquals("/v1/token", r.url.encodedPath)
        assertNull("no session yet", r.headers["Authorization"])
        val b = r.json()
        assertEquals(JsonPrimitive("authorization_code"), b["grant_type"])
        assertEquals(JsonPrimitive("c0de"), b["code"])
        assertEquals(JsonPrimitive("v3rifier"), b["code_verifier"])
        assertEquals(JsonPrimitive("app://account"), b["redirect_uri"])
        assertEquals(
            JsonObject(mapOf("name" to JsonPrimitive("Alex’s Phone"), "platform" to JsonPrimitive("android"), "key" to JsonPrimitive("k3y"))),
            b["device"],
        )
        // without a key: none sent
        answer(200, """{"session":"as_x","account":{"id":"a_1"},"device":{"id":"d_2"}}""")
        AccountServerClient(base()).token("c0de", "v3rifier", URI("app://account"), "Phone", platform = "tv", key = null)
        assertEquals(
            JsonObject(mapOf("name" to JsonPrimitive("Phone"), "platform" to JsonPrimitive("tv"))),
            web.takeRequest().json()["device"],
        )
    }

    @Test
    fun aRefusedCodeIsTheCodesNotASessionsEnd() = runBlocking {
        answer(401, """{"error":"invalid_grant"}""")
        expectError(AccountServerError.Refused(401, "invalid_grant", null)) {
            AccountServerClient(base()).token("c0de", "v", URI("app://account"), "Phone", key = null)
        }
        answer(400, """{"error":"invalid_grant","error_description":"PKCE verifier"}""")
        expectError(AccountServerError.Refused(400, "invalid_grant", "PKCE verifier")) {
            AccountServerClient(base()).token("c0de", "v", URI("app://account"), "Phone", key = null)
        }
    }

    @Test
    fun theAccountsComputersDevicesAndTickets() = runBlocking {
        val c = AccountServerClient(base(), "as_abc")
        answer(200, """{"computers":[{"linkId":"$linkA","name":"Studio","relays":["https://relay.example.com/?token=t"],"info":{"x":1}},{"linkId":"nope"}]}""")
        val computers = c.computers()
        assertEquals(listOf(linkA), computers.map { it.linkId })
        assertEquals("Studio", computers[0].name)
        var r = web.takeRequest()
        assertEquals("GET /v1/computers", "${r.method} ${r.url.encodedPath}")
        assertEquals("Bearer as_abc", r.headers["Authorization"])
        assertEquals("application/json", r.headers["Accept"])

        answer(200, """{"ticket":"eyJ.a.b","expiresIn":120}""")
        assertEquals(AccountTicket("eyJ.a.b", 120.0), c.ticket(linkA))
        r = web.takeRequest()
        assertEquals("POST /v1/tickets", "${r.method} ${r.url.encodedPath}")
        assertEquals(JsonObject(mapOf("computer" to JsonPrimitive(linkA))), r.json())

        answer(200, """{"devices":[{"id":"d_1","name":"Phone","platform":"android","current":true}]}""")
        assertEquals(listOf(AccountDevice("d_1", "Phone", "android", current = true)), c.devices())
        assertEquals("GET /v1/devices", web.takeRequest().let { "${it.method} ${it.url.encodedPath}" })

        answer(200, """{"removed":true}""")
        c.removeComputer(linkA)
        assertEquals("DELETE /v1/computers/$linkA", web.takeRequest().let { "${it.method} ${it.url.encodedPath}" })
        answer(200, """{"removed":true}""")
        c.removeDevice("d_2")
        assertEquals("DELETE /v1/devices/d_2", web.takeRequest().let { "${it.method} ${it.url.encodedPath}" })

        answer(200, """{"ok":true}""")
        c.signOut()
        r = web.takeRequest()
        assertEquals("POST /v1/signout", "${r.method} ${r.url.encodedPath}")
        assertEquals(JsonObject(emptyMap()), r.json())
    }

    /** AccountApproveTests.swift's join code, through this client: looked up, then the approval refused. */
    @Test
    fun aJoinCodeIsLookedUpThenApproved() = runBlocking {
        val c = AccountServerClient(base(), "as_abc")
        answer(
            200,
            """{"computer":{"linkId":"$linkA","name":"Studio"},"requestedAt":1764000000000,"from":"198.51.100.2","status":"pending","expectsAccount":true,"matchesExpected":false,"account":{"id":"a_1","name":""}}""",
        )
        val code = AccountJoinCode.parse("HTTPS://ACCOUNT.EXAMPLE.COM/C/BCDFGHJK")!!
        val j = c.lookup(code.code)
        var r = web.takeRequest()
        assertEquals("/v1/computers/lookup", r.url.encodedPath)
        assertEquals("code=BCDFGHJK", r.url.encodedQuery)
        assertTrue(j.name == "Studio" && j.linkId.length == 64 && j.from == "198.51.100.2" && j.status == "pending")
        assertEquals(false, j.matchesExpected)
        assertEquals("a_1", j.account?.id)
        assertEquals(1_764_000_000.0, j.requestedAt!!, 0.0)

        answer(403, """{"error":"wrong_account"}""")
        expectError(AccountServerError.Refused(403, "wrong_account", null)) { c.approve(code.code) }
        r = web.takeRequest()
        assertEquals("POST /v1/computers/approve", "${r.method} ${r.url.encodedPath}")
        assertEquals(JsonPrimitive("BCDFGHJK"), r.json()["user_code"])

        answer(200, """{"status":"approved","computer":{"linkId":"$linkA","name":"Studio"},"next":"confirm on the computer"}""")
        assertEquals(AccountJoinApproval("approved", linkA), c.approve(code.code))
    }

    @Test
    fun whatGoesWrongIsSaid() = runBlocking {
        val c = AccountServerClient(base(), "as_abc")
        answer(401, """{"error":"invalid_token"}""")
        expectError(AccountServerError.SignedOut) { c.computers() }
        answer(429, """{"error":"slow_down"}""", "Retry-After" to "30")
        expectError(AccountServerError.RateLimited(30.0)) { c.lookup("BCDFGHJK") }
        answer(200, "<html>not json</html>")
        expectError(AccountServerError.Unreadable) { c.computers() }
        answer(200, """{"computers":"nope"}""")
        expectError(AccountServerError.Unreadable) { c.computers() }
        answer(200, """{"ticket":""}""")
        expectError(AccountServerError.Unreadable) { c.ticket(linkA) }
        web.close()
        expectError(AccountServerError.Unreachable(null)) { c.computers() }
    }

    /** A 401 forgets the sign-in it came on and no other; a sign-in that is not kept is signed out. */
    @Test
    fun aSignedOutSessionForgetsOnlyItself() = runBlocking {
        val secrets = object : AccountSecretStore {
            val values = mutableMapOf<String, String>()
            override fun get(name: String) = values[name]
            override fun set(name: String, value: String): Boolean {
                values[name] = value
                return true
            }
            override fun delete(name: String) {
                values.remove(name)
            }
        }
        val store = AccountSessionStore(secrets)
        val server = base().toString()
        val alex = AccountServerSession(server, "as_a", 0.0, AccountName("a_1", "Alex"), AccountName("d_1", "Phone"))
        val sam = AccountServerSession(server, "as_b", 0.0, AccountName("a_2", "Sam"), AccountName("d_9", "Phone"))
        store.keep(alex)
        store.keep(sam)

        answer(200, """{"computers":[]}""")
        assertEquals(emptyList<AccountComputer>(), store.withSession(sam.key) { it.computers() })
        assertEquals("Bearer as_b", web.takeRequest().headers["Authorization"])

        answer(401, """{"error":"invalid_token"}""")
        expectError(AccountServerError.SignedOut) { store.withSession(alex.key) { it.computers() } }
        assertEquals(listOf(sam), store.sessions)
        expectError(AccountServerError.SignedOut) { store.withSession(alex.key) { it.computers() } }

        // a refusal that is not a 401 forgets nothing
        answer(404, """{"error":"not_found"}""")
        expectError(AccountServerError.Refused(404, "not_found", null)) { store.withSession(sam.key) { it.lookup("BCDFGHJK") } }
        assertEquals(listOf(sam), store.sessions)
    }
}
