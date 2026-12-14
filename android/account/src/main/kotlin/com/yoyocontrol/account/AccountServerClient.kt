// The account server's API at one address with one session.
package com.yoyocontrol.account

import java.io.IOException
import java.net.URI
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.CacheControl
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

/** The account server's API at one address; `token`: the session (null before signing in). */
class AccountServerClient(
    val base: URI,
    val token: String? = null,
    val http: OkHttpClient = plain,
) {
    companion object {
        /** No cookies, no cache, no credentials kept: every request says who it is by its Bearer alone. */
        val plain: OkHttpClient by lazy {
            OkHttpClient.Builder()
                .connectTimeout(20, TimeUnit.SECONDS)
                .readTimeout(20, TimeUnit.SECONDS)
                .writeTimeout(20, TimeUnit.SECONDS)
                .build()
        }

        private val JSON = "application/json".toMediaType()
    }

    /** `query`: name–value pairs; `body`: sent as JSON. */
    fun request(method: String, path: String, query: List<Pair<String, String>> = emptyList(), body: JsonObject? = null): Request {
        val url = withPath(base, path).toHttpUrlOrNull()?.newBuilder()?.apply {
            for ((k, v) in query) addQueryParameter(k, v)
        }?.build() ?: throw AccountServerError.NoServer
        val b = Request.Builder()
            .url(url)
            .header("Accept", "application/json")
            .cacheControl(CacheControl.FORCE_NETWORK)
        token?.let { b.header("Authorization", "Bearer $it") }
        val content = body?.toString()?.toRequestBody(JSON)
        // (OkHttp wants a body for a POST; an empty one for a POST without)
        return b.method(method, content ?: if (method == "POST" || method == "PUT" || method == "PATCH") ByteArray(0).toRequestBody(null) else null).build()
    }

    private suspend fun send(req: Request): String {
        val response = try {
            http.newCall(req).await()
        } catch (e: IOException) {
            throw AccountServerError.Unreachable(null)
        }
        return response.use { r ->
            val bytes = try {
                r.body.bytes()
            } catch (_: IOException) {
                throw AccountServerError.Unreachable(null)
            }
            if (!r.isSuccessful) throw AccountServerError.from(r.code, bytes, r.header("Retry-After"))
            bytes.decodeToString()
        }
    }

    private suspend fun <T> get(req: Request, decode: (JsonElement) -> T): T = decode(parseJson(send(req)))

    /**
     * The code a sign-in came back with ([AccountSignInRequest]), traded for this device's session. `platform`: how
     * the account's lists show the device; `key`: the device's own Ed25519 public key (raw 32 bytes, base64url;
     * [AccountSessionStore.devicePublicKey]): the same key signing in again is the same device.
     */
    suspend fun token(code: String, verifier: String, redirect: URI, deviceName: String, platform: String = "android", key: String?): AccountGrant {
        val body = buildJsonObject {
            put("grant_type", "authorization_code")
            put("code", code)
            put("code_verifier", verifier)
            put("redirect_uri", redirect.toString())
            put("device", buildJsonObject {
                put("name", deviceName)
                put("platform", platform)
                if (key != null) put("key", key)
            })
        }
        try {
            return get(request("POST", "v1/token", body = body), AccountGrant::decode)
        } catch (_: AccountServerError.SignedOut) {
            // (no session yet: a 401 here is the code's, not a session's)
            throw AccountServerError.Refused(401, "invalid_grant", null)
        }
    }

    suspend fun signOut() {
        send(request("POST", "v1/signout", body = JsonObject(emptyMap())))
    }

    suspend fun computers(): List<AccountComputer> =
        get(request("GET", "v1/computers")) { AccountLossyList.decode(it.obj()["computers"], AccountComputer::decode) }

    /** Out of the account (the computer leaves it within seconds when it is online). */
    suspend fun removeComputer(linkId: String) {
        send(request("DELETE", "v1/computers/$linkId"))
    }

    /** A ticket into that computer: 120 s, one use. */
    suspend fun ticket(linkId: String): AccountTicket =
        get(request("POST", "v1/tickets", body = JsonObject(mapOf("computer" to JsonPrimitive(linkId)))), AccountTicket::decode)

    suspend fun devices(): List<AccountDevice> =
        get(request("GET", "v1/devices")) { AccountLossyList.decode(it.obj()["devices"], AccountDevice::decode) }

    suspend fun removeDevice(id: String) {
        send(request("DELETE", "v1/devices/$id"))
    }

    suspend fun lookup(code: String): AccountJoinLookup =
        get(request("GET", "v1/computers/lookup", query = listOf("code" to code)), AccountJoinLookup::decode)

    suspend fun approve(code: String): AccountJoinApproval =
        get(request("POST", "v1/computers/approve", body = JsonObject(mapOf("user_code" to JsonPrimitive(code)))), AccountJoinApproval::decode)
}

/** The call, cancelled with the coroutine. */
private suspend fun Call.await(): Response = suspendCancellableCoroutine { c ->
    c.invokeOnCancellation { cancel() }
    enqueue(object : Callback {
        override fun onResponse(call: Call, response: Response) {
            c.resume(response) { _, r, _ -> r.close() }
        }

        override fun onFailure(call: Call, e: IOException) {
            c.resumeWithException(e)
        }
    })
}
