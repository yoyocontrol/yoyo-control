// This device's sign-ins and its device key.
package com.yoyocontrol.account

import java.net.URI
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer

/** One of this device's sign-ins, as kept. */
data class AccountServerSession(
    /** The account server it was made at (`https://host[:port]`): every request of this session goes there. */
    val server: String,
    /** The session's Bearer. */
    val token: String,
    /** Unix seconds; 0 = not said. */
    val expiresAt: Double,
    val account: AccountName,
    val device: AccountName,
    /** What the identity provider is called. */
    val idpName: String? = null,
) {
    /** A grant from `server`, as kept. */
    constructor(server: URI, grant: AccountGrant) :
        this(server.toString(), grant.session, grant.expiresAt, grant.account, grant.device, grant.idpName)

    val serverUri: URI? get() = runCatching { URI(server) }.getOrNull()

    /** Which sign-in of this device it is: the account server and the account's id there. */
    val key: String get() = "$server|${account.id}"

    /** What the account is called: its name, else its id. */
    val accountLabel: String get() = account.name.ifEmpty { account.id }

    /** A client for this sign-in's requests. */
    fun client(http: OkHttpClient = AccountServerClient.plain): AccountServerClient = AccountServerClient(URI(server), token, http)

    internal fun toJson(): JsonObject = buildJsonObject {
        put("server", server)
        put("token", token)
        put("expiresAt", expiresAt)
        put("account", name(account))
        put("device", name(device))
        if (idpName != null) put("idpName", idpName)
    }

    internal companion object {
        private fun name(n: AccountName) = buildJsonObject {
            put("id", n.id)
            put("name", n.name)
        }

        fun fromJson(json: JsonElement): AccountServerSession {
            val o = json.obj()
            return AccountServerSession(
                server = o.requireString("server"),
                token = o.requireString("token"),
                expiresAt = o.number("expiresAt") ?: throw AccountServerError.Unreadable,
                account = AccountName.decode(o["account"]),
                device = AccountName.decode(o["device"]),
                idpName = o.string("idpName"),
            )
        }
    }
}

/**
 * Where an app keeps short secrets (on Android: in its private storage, encrypted with a key of the Android Keystore,
 * this device only): text by name.
 */
interface AccountSecretStore {
    fun get(name: String): String?

    /** false: it did not keep it. */
    fun set(name: String, value: String): Boolean

    fun delete(name: String)
}

/**
 * This device's own key (Ed25519): every account server knows the device by its public half. [rawPrivateKey] is the
 * 32-byte seed (RFC 8032; what CryptoKit calls a signing key's `rawRepresentation`), [rawPublicKey] the 32-byte public
 * key.
 */
class AccountDeviceKey(rawPrivateKey: ByteArray) {
    private val key: Ed25519PrivateKeyParameters

    init {
        require(rawPrivateKey.size == 32) { "an Ed25519 private key is 32 bytes" }
        key = Ed25519PrivateKeyParameters(rawPrivateKey, 0)
    }

    val rawPrivateKey: ByteArray get() = key.encoded
    val rawPublicKey: ByteArray get() = key.generatePublicKey().encoded

    /** What `POST /v1/token` takes as `device.key`: the raw public key, base64url. */
    val publicKeyBase64Url: String get() = AccountBase64Url.encode(rawPublicKey)

    /** An Ed25519 signature (64 bytes) of `message`. */
    fun sign(message: ByteArray): ByteArray = Ed25519Signer().run {
        init(true, key)
        update(message, 0, message.size)
        generateSignature()
    }

    companion object {
        fun generate(): AccountDeviceKey = AccountDeviceKey(randomBytes(32))

        /** Whether `signature` is `publicKey`'s (raw 32 bytes) of `message`. */
        fun verify(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
            if (publicKey.size != 32 || signature.size != 64) return false
            return Ed25519Signer().run {
                init(false, Ed25519PublicKeyParameters(publicKey, 0))
                update(message, 0, message.size)
                verifySignature(signature)
            }
        }
    }
}

/**
 * This device's sign-ins — one per account, as many as the person signed in to — and its device key, in the app's
 * secret store under `sessionName` / `deviceKeyName` (`{"v":2,"sessions":[…]}`; a `{"v":1,"session":…}` of an app that
 * kept one reads as a list of it). Safe to use from several threads.
 */
class AccountSessionStore(
    val secrets: AccountSecretStore,
    val sessionName: String = "account-server-session",
    val deviceKeyName: String = "account-server-device-key",
) {
    private val lock = Any()

    /** Every sign-in, in the order they were made. */
    var sessions: List<AccountServerSession>
        get() = synchronized(lock) { read() }
        set(value) = synchronized(lock) { write(value) }

    private fun read(): List<AccountServerSession> {
        val text = secrets.get(sessionName) ?: return emptyList()
        val o = runCatching { parseJson(text) as? JsonObject }.getOrNull() ?: return emptyList()
        val v = (o["v"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull
        if (v == 2) {
            val list = runCatching { (o["sessions"] as JsonArray).map(AccountServerSession::fromJson) }.getOrNull()
            if (list != null) return list.filter { it.token.isNotEmpty() }
        }
        if (v == 1) {
            val one = runCatching { AccountServerSession.fromJson(o["session"]!!) }.getOrNull()
            if (one != null && one.token.isNotEmpty()) return listOf(one)
        }
        return emptyList()
    }

    private fun write(list: List<AccountServerSession>) {
        if (list.isEmpty()) {
            secrets.delete(sessionName)
            return
        }
        val text = buildJsonObject {
            put("v", 2)
            put("sessions", JsonArray(list.map { it.toJson() }))
        }.toString()
        secrets.set(sessionName, text)
    }

    fun session(key: String): AccountServerSession? = sessions.firstOrNull { it.key == key }

    /** Keeps `s`: in place of the account's earlier sign-in, else after the others. false: the store did not take it. */
    fun keep(s: AccountServerSession): Boolean = synchronized(lock) {
        val list = read().toMutableList()
        val i = list.indexOfFirst { it.key == s.key }
        if (i >= 0) list[i] = s else list.add(s)
        write(list)
        read().firstOrNull { it.key == s.key } == s
    }

    /** Forgets account `key`'s sign-in (the device key stays: the same device next time). */
    fun forget(key: String): Unit = synchronized(lock) { write(read().filter { it.key != key }) }

    /**
     * Runs `block` with sign-in `key`'s client; when the server says that session is over ([AccountServerError.SignedOut]),
     * forgets that sign-in alone and throws on. A sign-in that is not kept is [AccountServerError.SignedOut] too.
     */
    suspend fun <T> withSession(key: String, http: OkHttpClient = AccountServerClient.plain, block: suspend (AccountServerClient) -> T): T {
        val s = session(key) ?: throw AccountServerError.SignedOut
        try {
            return block(s.client(http))
        } catch (e: AccountServerError.SignedOut) {
            // (only if it is still that session: a sign-in again meanwhile is not over)
            synchronized(lock) { if (read().any { it.key == key && it.token == s.token }) write(read().filter { it.key != key }) }
            throw e
        }
    }

    /**
     * This device's own key (Ed25519), made the first time it is asked for and kept from then on: every account server
     * knows the device by it. Its private half never leaves the store. null: the store keeps nothing (then a sign-in goes
     * without a key).
     */
    fun deviceKey(): AccountDeviceKey? = synchronized(lock) {
        secrets.get(deviceKeyName)?.let(AccountBase64Url::decode)?.takeIf { it.size == 32 }?.let { return AccountDeviceKey(it) }
        val key = AccountDeviceKey.generate()
        if (!secrets.set(deviceKeyName, AccountBase64Url.encode(key.rawPrivateKey))) return null
        key
    }

    /** What `POST /v1/token` takes as `device.key`: the raw 32-byte public key, base64url. */
    fun devicePublicKey(): String? = deviceKey()?.publicKeyBase64Url
}
