package com.yoyocontrol.account

import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * The whole way against a real account server: `yoyo-account-dev --app-redirect example://account` (its stand-in
 * sign-in system signs "Alice" in by itself), given as `-DaccountServer=<url>` / `ACCOUNT_SERVER_URL` on the JVM or
 * `-e accountServer <url>` on a device (with `adb reverse` to the computer's port). Skipped without one.
 *
 * Sign-in request → the redirects followed without a browser → the code → `token` → no computers → this device in
 * `devices` → a computer joins with a join code this device looks up and approves (the computer's part played here,
 * signed with a Link key of its own) → it is listed → a ticket for it, signed by the server's key → the same account
 * removed again → the same account signed in again replaces the entry (and is the same device) → `signOut` → its
 * sessions are over. Against a fresh server (the account starts without computers; the test leaves none behind).
 */
class AccountServerLiveTest {
    private val server: String? = given("accountServer")
    private val namespace = given("accountNamespace") ?: "yoyo"
    private val redirect = URI("example://account")
    private val http = OkHttpClient.Builder().followRedirects(false).readTimeout(20, TimeUnit.SECONDS).build()

    private class MemorySecrets : AccountSecretStore {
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

    /** `/v1/signin` → the sign-in system → `/v1/callback` → the app's address, as a sign-in window would go. */
    private fun follow(start: URI): URI {
        var at = start.toString()
        val cookies = mutableListOf<String>()
        repeat(8) {
            val b = Request.Builder().url(at)
            if (cookies.isNotEmpty()) b.header("Cookie", cookies.joinToString("; "))
            http.newCall(b.build()).execute().use { r ->
                cookies += r.headers("Set-Cookie").map { it.substringBefore(';') }
                val to = r.header("Location") ?: error("no redirect from $at: ${r.code} ${r.body.string().take(200)}")
                val next = URI(at).resolve(to)
                if (next.scheme == redirect.scheme) return next
                at = next.toString()
            }
        }
        error("too many redirects")
    }

    private suspend fun signIn(store: AccountSessionStore, base: URI, prompt: String? = null): AccountServerSession {
        val request = AccountSignInRequest(base, redirect, prompt = prompt)
        val code = request.code(follow(request.url))
        val grant = AccountServerClient(base).token(code, request.pkce.verifier, redirect, "Test Phone", key = store.devicePublicKey())
        val session = AccountServerSession(base, grant)
        assertTrue(store.keep(session))
        return session
    }

    private fun post(base: URI, path: String, body: JsonObject): Pair<Int, JsonObject> {
        val req = Request.Builder().url("$base/$path").post(body.toString().toRequestBody("application/json".toMediaType())).build()
        return http.newCall(req).execute().use { r -> r.code to Json.parseToJsonElement(r.body.string()).jsonObject }
    }

    private fun sha256(s: String) = AccountBase64Url.encode(MessageDigest.getInstance("SHA-256").digest(s.toByteArray()))

    @Test
    fun theWholeWay() = runBlocking {
        assumeTrue("no account server given (accountServer)", server != null)
        val base = URI(server!!.trimEnd('/'))
        val store = AccountSessionStore(MemorySecrets())

        // signed in
        val first = signIn(store, base)
        assertEquals("Alice", first.account.name)
        assertTrue(first.expiresAt > System.currentTimeMillis() / 1000.0)
        val client = first.client()
        // (none on a fresh server; this test takes its computer out again, and its device leaves when it signs out)
        assertEquals(emptyList<AccountComputer>(), client.computers())
        val devices = client.devices()
        assertEquals(listOf(first.device.id), devices.map { it.id })
        assertTrue(devices[0].current)
        assertEquals("android", devices[0].platform)
        assertEquals("Test Phone", devices[0].name)

        // a computer asks to join; this device looks the code up and approves it; the computer confirms with its Link key
        val link = AccountDeviceKey.generate()
        val linkId = link.rawPublicKey.joinToString("") { "%02x".format(it) }
        val (enrolled, enroll) = post(base, "v1/computers/enroll", buildJsonObject {
            put("linkId", linkId)
            put("name", "Test Computer")
            put("relays", JsonArray(listOf(JsonPrimitive("https://relay.example.com/?token=t"))))
        })
        assertEquals(200, enrolled)
        val join = AccountJoinCode.parse(enroll.getValue("qr").jsonPrimitive.content)!!
        assertEquals(base, join.server)
        assertEquals(join.shown, enroll.getValue("user_code").jsonPrimitive.content)
        val lookup = client.lookup(join.code)
        assertEquals(linkId, lookup.linkId)
        assertEquals("Test Computer", lookup.name)
        assertEquals("pending", lookup.status)
        assertEquals(first.account.id, lookup.account?.id)
        assertEquals(AccountJoinApproval("approved", linkId), client.approve(join.code))
        val deviceCode = enroll.getValue("device_code").jsonPrimitive.content
        val proof = "$namespace-account-join-v1\n$base\n$linkId\n${first.account.id}\n${sha256(deviceCode)}"
        val (confirmed, joined) = post(base, "v1/computers/confirm", buildJsonObject {
            put("device_code", deviceCode)
            put("proof", AccountBase64Url.encode(link.sign(proof.toByteArray())))
        })
        assertEquals(200, confirmed)

        // listed, and a ticket into it the server signed
        val computers = client.computers()
        assertEquals(listOf(linkId), computers.map { it.linkId })
        assertEquals("Test Computer", computers[0].name)
        assertEquals(listOf("https://relay.example.com/?token=t"), computers[0].relays)
        val ticket = client.ticket(linkId)
        assertEquals(120.0, ticket.expiresIn!!, 0.0)
        val (header, payload, signature) = ticket.ticket.split('.')
        val h = Json.parseToJsonElement(AccountBase64Url.decode(header)!!.decodeToString()).jsonObject
        val p = Json.parseToJsonElement(AccountBase64Url.decode(payload)!!.decodeToString()).jsonObject
        assertEquals("EdDSA", h.getValue("alg").jsonPrimitive.content)
        assertEquals("$namespace-ticket+jwt", h.getValue("typ").jsonPrimitive.content)
        assertEquals(linkId, p.getValue("aud").jsonPrimitive.content)
        assertEquals(first.account.id, p.getValue("sub").jsonPrimitive.content)
        assertEquals(first.device.id, p.getValue("dev").jsonObject.getValue("id").jsonPrimitive.content)
        val kid = h.getValue("kid").jsonPrimitive.content
        val key = joined.getValue("server").jsonObject.getValue("keys").jsonArray.map { it.jsonObject }
            .first { it.getValue("kid").jsonPrimitive.content == kid }
        assertTrue(
            "the ticket is signed by the server's key the computer pinned",
            AccountDeviceKey.verify(
                AccountBase64Url.decode(key.getValue("x").jsonPrimitive.content)!!,
                "$header.$payload".toByteArray(),
                AccountBase64Url.decode(signature)!!,
            ),
        )

        // taken out of the account again
        client.removeComputer(linkId)
        assertEquals(emptyList<AccountComputer>(), client.computers())

        // the same account again (asked who it is again): its entry replaced, the same device (the same key)
        val again = signIn(store, base, prompt = "login")
        assertEquals(first.key, again.key)
        assertNotEquals(first.token, again.token)
        assertEquals(first.device.id, again.device.id)
        assertEquals(listOf(again), store.sessions)
        assertEquals(1, again.client().devices().size)

        // signed out: that session is over and forgotten at its 401; the device left the account (the server revokes
        // it), so the earlier session of the same device is over too
        again.client().signOut()
        try {
            store.withSession(again.key) { it.computers() }
            error("still signed in")
        } catch (_: AccountServerError.SignedOut) {
        }
        assertEquals(emptyList<AccountServerSession>(), store.sessions)
        try {
            client.computers()
            error("the device's earlier session still works")
        } catch (_: AccountServerError.SignedOut) {
        }
    }

    private companion object {
        /** A system property, an environment variable (`ACCOUNT_SERVER_URL` for `accountServer`), or on a device an
         *  instrumentation argument (`-e accountServer …`, read without depending on Android). */
        fun given(name: String): String? {
            System.getProperty(name)?.takeIf { it.isNotEmpty() }?.let { return it }
            if (name == "accountServer") System.getenv("ACCOUNT_SERVER_URL")?.takeIf { it.isNotEmpty() }?.let { return it }
            return runCatching {
                val args = Class.forName("androidx.test.platform.app.InstrumentationRegistry").getMethod("getArguments").invoke(null)
                args.javaClass.getMethod("getString", String::class.java).invoke(args, name) as String?
            }.getOrNull()
        }
    }
}
