// The account server's API for an app that keeps its own sign-ins (docs/ACCOUNT-LIB.md「一部设备登几个账号」), the
// Kotlin of YoyoKit's AccountServerAPI.swift: what the server answers (decoded leniently: a missing, null or unknown field
// never fails an answer), its errors, the sign-in through the operator's identity provider (authorization code + PKCE,
// in the app's own sign-in window: AccountSignIn.kt), the requests at one address with one session
// (AccountServerClient.kt), a computer's join code, and the list of this device's sign-ins with its device key
// (AccountSessionStore.kt, over the app's own secret store). Nothing here names an app: the redirect address, the
// secret store, the words for errors are the app's.
package com.yoyocontrol.account

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull

/** `{ id, name }` of an account (or of a device). */
data class AccountName(val id: String, val name: String) {
    companion object {
        /** `id` must be text; a missing or odd `name` is "". */
        fun decode(json: JsonElement?): AccountName {
            val o = json.obj()
            return AccountName(o.requireString("id"), o.string("name") ?: "")
        }
    }
}

/** `POST /v1/token`: this device's session. */
data class AccountGrant(
    /** The Bearer of every later request. */
    val session: String,
    /** Unix seconds (the server says milliseconds); 0 = it did not say. */
    val expiresAt: Double,
    val account: AccountName,
    val device: AccountName,
    /** What the identity provider is called (for an account page). */
    val idpName: String? = null,
) {
    companion object {
        fun decode(json: String): AccountGrant = decode(parseJson(json))

        fun decode(json: JsonElement): AccountGrant {
            val o = json.obj()
            val session = o.requireString("session")
            if (session.isEmpty()) throw AccountServerError.Unreadable
            return AccountGrant(
                session = session,
                expiresAt = AccountServerTime.seconds(o.number("expiresAt")) ?: 0.0,
                account = AccountName.decode(o["account"]),
                device = AccountName.decode(o["device"]),
                idpName = (o["idp"] as? JsonObject)?.string("name"),
            )
        }
    }
}

/** One computer of the account (`GET /v1/computers`): where its Link entry is. */
data class AccountComputer(
    /** Its Link entry's id (64 lowercase hex): what it is, to the device and to the account server. */
    val linkId: String,
    val name: String,
    /** Its Link entry's WebRTC identity (`sha256:<hex>`) when it says one. */
    val fingerprint: String? = null,
    /** Its relays (a `?token=` is the relay's access token). */
    val relays: List<String> = emptyList(),
    /** Where its Link entry listens (`ip:port`). */
    val direct: List<String> = emptyList(),
    /** The signaling service it waits for browsers' offers at (an origin), when it says one. */
    val signal: String? = null,
    /** Unix seconds. */
    val joinedAt: Double? = null,
    val updatedAt: Double? = null,
) {
    val id: String get() = linkId

    companion object {
        fun isLinkId(s: String): Boolean = s.length == 64 && s.all { it in '0'..'9' || it in 'a'..'f' }

        fun decode(json: JsonElement): AccountComputer {
            val o = json.obj()
            val linkId = o.requireString("linkId")
            if (!isLinkId(linkId)) throw AccountServerError.Unreadable
            return AccountComputer(
                linkId = linkId,
                name = o.string("name") ?: "",
                fingerprint = o.string("fingerprint"),
                relays = o.strings("relays") ?: emptyList(),
                direct = o.strings("direct") ?: emptyList(),
                signal = o.string("signal"),
                joinedAt = AccountServerTime.seconds(o.number("joinedAt")),
                updatedAt = AccountServerTime.seconds(o.number("updatedAt")),
            )
        }
    }
}

/** `POST /v1/tickets`: into one computer, 120 s, one use (`hello.credential = "Ticket <ticket>"`). */
data class AccountTicket(val ticket: String, val expiresIn: Double? = null) {
    companion object {
        fun decode(json: String): AccountTicket = decode(parseJson(json))

        fun decode(json: JsonElement): AccountTicket {
            val o = json.obj()
            val ticket = o.requireString("ticket")
            if (ticket.isEmpty()) throw AccountServerError.Unreadable
            return AccountTicket(ticket, o.number("expiresIn"))
        }
    }
}

/** One device of the account (`GET /v1/devices`). */
data class AccountDevice(
    val id: String,
    val name: String,
    val platform: String? = null,
    /** Unix seconds. */
    val createdAt: Double? = null,
    val lastUsedAt: Double? = null,
    /** This very device. */
    val current: Boolean = false,
) {
    companion object {
        fun decode(json: JsonElement): AccountDevice {
            val o = json.obj()
            return AccountDevice(
                id = o.requireString("id"),
                name = o.string("name") ?: "",
                platform = o.string("platform"),
                createdAt = AccountServerTime.seconds(o.number("createdAt")),
                lastUsedAt = AccountServerTime.seconds(o.number("lastUsedAt")),
                current = o.bool("current") ?: false,
            )
        }
    }
}

/** `GET /v1/computers/lookup`: what a join code stands for, for the person to check before approving. */
data class AccountJoinLookup(
    val linkId: String,
    val name: String,
    /** When the computer asked (unix seconds) and from which address. */
    val requestedAt: Double? = null,
    val from: String? = null,
    val expiresIn: Double? = null,
    /** `pending`, `approved`, …; anything else is kept as it came. */
    val status: String = "pending",
    /** The computer said beforehand which account it expects; `matchesExpected` false = not this one. */
    val expectsAccount: Boolean = false,
    val matchesExpected: Boolean? = null,
    /** The account it would join: the one this device is signed in to. */
    val account: AccountName? = null,
) {
    companion object {
        fun decode(json: String): AccountJoinLookup = decode(parseJson(json))

        fun decode(json: JsonElement): AccountJoinLookup {
            val o = json.obj()
            val computer = o["computer"].obj()
            return AccountJoinLookup(
                linkId = computer.requireString("linkId"),
                name = computer.string("name") ?: "",
                requestedAt = AccountServerTime.seconds(o.number("requestedAt")),
                from = o.string("from"),
                expiresIn = o.number("expiresIn"),
                status = o.string("status") ?: "pending",
                expectsAccount = o.bool("expectsAccount") ?: false,
                matchesExpected = o.bool("matchesExpected"),
                account = runCatching { AccountName.decode(o["account"]) }.getOrNull(),
            )
        }
    }
}

/** `POST /v1/computers/approve`. */
data class AccountJoinApproval(val status: String, val linkId: String? = null) {
    companion object {
        fun decode(json: String): AccountJoinApproval = decode(parseJson(json))

        fun decode(json: JsonElement): AccountJoinApproval {
            val o = json.obj()
            return AccountJoinApproval(o.string("status") ?: "", (o["computer"] as? JsonObject)?.string("linkId"))
        }
    }
}

object AccountServerTime {
    /** The server's times are milliseconds; a value already in seconds is taken as it is. */
    fun seconds(value: Double?): Double? {
        if (value == null || !(value > 0)) return null
        return if (value > 1e11) value / 1000 else value
    }
}

/** An array whose elements that do not decode are left out (one computer this app cannot read never hides the others). */
object AccountLossyList {
    /** `json` must be an array; each element `item` cannot read is skipped. */
    fun <T> decode(json: JsonElement?, item: (JsonElement) -> T): List<T> {
        val array = json as? JsonArray ?: throw AccountServerError.Unreadable
        return array.mapNotNull { e ->
            try {
                item(e)
            } catch (_: AccountServerError) {
                null
            }
        }
    }
}

// ----------------------------------------------------------------------------------------------------- errors

/** Why a request did not work. The words for a person are the app's (it knows its language). */
sealed class AccountServerError(message: String) : Exception(message) {
    /** 401 `invalid_token`: the session is over (signed out elsewhere, removed, expired). Sign in again. */
    data object SignedOut : AccountServerError("signed out")

    /** 429: not before `retryAfter` seconds from now (null: it did not say). */
    data class RateLimited(val retryAfter: Double?) : AccountServerError("rate limited")

    /** Any other answer that is not a success: its status, its `error` and `error_description`. */
    data class Refused(val status: Int, val code: String, val description: String?) : AccountServerError("$status $code")

    /** No answer at all. */
    data class Unreachable(val reason: String?) : AccountServerError("unreachable")

    /** An answer this app cannot read. */
    data object Unreadable : AccountServerError("unreadable")

    /** No account server is set (the app's own case). */
    data object NoServer : AccountServerError("no account server")

    companion object {
        /** What an answer that is not a success means. */
        fun from(status: Int, body: ByteArray, retryAfter: String?): AccountServerError {
            if (status == 401) return SignedOut
            if (status == 429) return RateLimited(retryAfter?.trim()?.toDoubleOrNull()?.takeIf { !it.isNaN() }?.coerceAtLeast(0.0))
            val o = runCatching { Json.parseToJsonElement(body.decodeToString()) as? JsonObject }.getOrNull()
            val code = o?.string("error") ?: ""
            return Refused(status, code.ifEmpty { "http_$status" }, o?.string("error_description"))
        }
    }
}

// ------------------------------------------------------------------------------------------- reading JSON leniently

internal fun parseJson(text: String): JsonElement =
    try {
        Json.parseToJsonElement(text)
    } catch (_: Exception) {
        throw AccountServerError.Unreadable
    }

internal fun JsonElement?.obj(): JsonObject = this as? JsonObject ?: throw AccountServerError.Unreadable

/** Text, else null (a number is not text). */
internal fun JsonObject.string(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

internal fun JsonObject.requireString(key: String): String = string(key) ?: throw AccountServerError.Unreadable

/** A number, else null (text that looks like one is not). */
internal fun JsonObject.number(key: String): Double? = (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull

internal fun JsonObject.bool(key: String): Boolean? = (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull

/** A list of text; null when it is not one (any element not text). */
internal fun JsonObject.strings(key: String): List<String>? {
    val a = this[key] as? JsonArray ?: return null
    return a.map { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content ?: return null }
}
