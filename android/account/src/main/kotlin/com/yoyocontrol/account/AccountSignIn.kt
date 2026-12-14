// Signing in through the operator's identity provider (authorization code + PKCE) and a computer's join code. The
// sign-in window is the app's (a Custom Tab, say): this gives the page it opens and reads the address it comes back to.
package com.yoyocontrol.account

import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/** base64url without padding (RFC 4648 §5). */
object AccountBase64Url {
    fun encode(data: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(data)

    /** Only text that is exactly the encoding of its bytes (no padding, no stray bits): one text per key. */
    fun decode(s: String): ByteArray? {
        if (!s.all { it in '0'..'9' || it in 'A'..'Z' || it in 'a'..'z' || it == '-' || it == '_' }) return null
        val data = try {
            Base64.getUrlDecoder().decode(s)
        } catch (_: IllegalArgumentException) {
            return null
        }
        return if (encode(data) == s) data else null
    }
}

internal val secureRandom: SecureRandom by lazy { SecureRandom() }

internal fun randomBytes(n: Int): ByteArray = ByteArray(n).also { secureRandom.nextBytes(it) }

/** PKCE (S256): the verifier kept here, the challenge sent. */
data class AccountPkce(val verifier: String) {
    val challenge: String =
        AccountBase64Url.encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))

    companion object {
        fun random(): AccountPkce = AccountPkce(AccountBase64Url.encode(randomBytes(32)))
    }
}

/**
 * One sign-in at the account server (`/v1/signin` → the operator's identity provider → back to `redirect`): the page
 * the app's sign-in window opens ([url]), and what its return must be ([code]). `state` is random and has to come back
 * as it went.
 */
data class AccountSignInRequest(
    val server: URI,
    /** The app's own return address (`<scheme>://<host>`), one the account server lists. */
    val redirect: URI,
    val pkce: AccountPkce = AccountPkce.random(),
    val state: String = randomState(),
    /** `login`: the identity provider asks who it is again, whatever it remembers (signing in to another account). */
    val prompt: String? = null,
) {
    /** `GET /v1/signin?…`. */
    val url: URI
        get() {
            val query = listOfNotNull(
                "redirect_uri" to redirect.toString(),
                "code_challenge" to pkce.challenge,
                "code_challenge_method" to "S256",
                "state" to state,
                prompt?.let { "prompt" to it },
            ).joinToString("&") { (k, v) -> "${formEncode(k)}=${formEncode(v)}" }
            return URI("${withPath(server, "v1/signin")}?$query")
        }

    /** Why a return carries no code. */
    sealed class Failure(message: String) : Exception(message) {
        /** Not the app's return address, or without a code and without an error. */
        data object NotOurs : Failure("not this app's return")

        /** The `state` that came back is not the one sent: someone else's return. */
        data object WrongState : Failure("another sign-in's state")

        /** The server said why not (`access_denied`, `account_disabled`, `account_removed`, `temporarily_unavailable`, …). */
        data class Refused(val code: String) : Failure(code)
    }

    /** The one-time code a return carries; throws [Failure] why there is none. */
    fun code(callback: URI): String {
        if (!callback.scheme.equals(redirect.scheme, ignoreCase = true) || !hostOf(callback).equals(hostOf(redirect), ignoreCase = true)) {
            throw Failure.NotOurs
        }
        val items = queryItems(callback.rawQuery)
        fun value(name: String): String? = items.firstOrNull { it.first == name }?.second?.takeIf { it.isNotEmpty() }
        // (checked first: an error or a code under another state is not this sign-in's)
        if (value("state") != state) throw Failure.WrongState
        value("error")?.let { throw Failure.Refused(it) }
        return value("code") ?: throw Failure.NotOurs
    }

    /** The same, for the address as text (an `Intent`'s data as a string): one that does not parse is not ours. */
    fun code(callback: String): String {
        val uri = try {
            URI(callback)
        } catch (_: Exception) {
            throw Failure.NotOurs
        }
        return code(uri)
    }

    companion object {
        fun randomState(): String = AccountBase64Url.encode(randomBytes(16))
    }
}

/**
 * The code a computer shows to join an account: 8 letters of `BCDFGHJKLMNPQRSTVWXZ`, shown as `XXXX-XXXX`; its QR code
 * says `HTTPS://<account server>/C/<CODE>`.
 */
data class AccountJoinCode(
    /** The 8 letters, upper case, no dash. */
    val code: String,
    /** The account server the QR code names (`https://host[:port]`); null for a code that was typed. */
    val server: URI? = null,
) {
    /** As the computer shows it. */
    val shown: String get() = "${code.take(4)}-${code.takeLast(4)}"

    companion object {
        val alphabet: Set<Char> = "BCDFGHJKLMNPQRSTVWXZ".toSet()

        /**
         * A scanned or pasted `https://host/c/CODE` (any case), or the code alone as typed (`bcdf-ghjk`, `BCDFGHJK`,
         * spaces allowed). null = neither.
         */
        fun parse(raw: String): AccountJoinCode? {
            val text = raw.trim()
            letters(text)?.let { return AccountJoinCode(it, null) }
            val parts = try {
                URI(text)
            } catch (_: Exception) {
                return null
            }
            val scheme = parts.scheme?.lowercase() ?: return null
            val host = parts.host?.takeIf { it.isNotEmpty() } ?: return null
            // (plain http only for a try-out server on this device itself)
            if (!(scheme == "https" || (scheme == "http" && isLoopback(host)))) return null
            if (parts.rawUserInfo != null || parts.rawQuery != null || parts.rawFragment != null) return null
            val path = (parts.path ?: "").split('/').filter { it.isNotEmpty() }
            if (path.size != 2 || path[0].lowercase() != "c") return null
            val code = letters(path[1]) ?: return null
            val server = try {
                URI(scheme, null, host.lowercase(), parts.port, null, null, null)
            } catch (_: Exception) {
                return null
            }
            return AccountJoinCode(code, server)
        }

        /** The 8 letters out of what was typed: dashes and spaces dropped, any case; null when it is not a code. */
        fun letters(raw: String): String? {
            val code = raw.uppercase().filter { it != '-' && it != ' ' }
            return if (code.length == 8 && code.all { it in alphabet }) code else null
        }

        internal fun isLoopback(host: String): Boolean {
            val h = host.lowercase().trim('[', ']')
            return h == "localhost" || h == "::1" || h.startsWith("127.")
        }
    }
}

// --------------------------------------------------------------------------------------------------- addresses

/** `base` with `path` added to its own path (as Foundation's `appendingPathComponent`), without a query. */
internal fun withPath(base: URI, path: String): String {
    val s = base.toString().substringBefore('?').substringBefore('#').trimEnd('/')
    return "$s/${path.trimStart('/')}"
}

/** A query value as a form encodes it, but a space as `%20` (the same in a query and a path, as URLComponents). */
internal fun formEncode(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")

/** A query's name–value pairs, percent-decoded (a `+` stays a `+`, as URLComponents reads it). */
internal fun queryItems(rawQuery: String?): List<Pair<String, String>> {
    if (rawQuery.isNullOrEmpty()) return emptyList()
    fun decode(s: String) = try {
        URLDecoder.decode(s.replace("+", "%2B"), "UTF-8")
    } catch (_: IllegalArgumentException) {
        s
    }
    return rawQuery.split('&').filter { it.isNotEmpty() }.map {
        val i = it.indexOf('=')
        if (i < 0) decode(it) to "" else decode(it.substring(0, i)) to decode(it.substring(i + 1))
    }
}

/** A URI's host; for a host Java does not take as one (`my_app://x`), what is between `//` and the path. */
private fun hostOf(u: URI): String? = u.host ?: u.rawAuthority?.substringAfterLast('@')?.substringBefore(':')
