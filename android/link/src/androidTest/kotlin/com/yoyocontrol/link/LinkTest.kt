package com.yoyocontrol.link

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The Rust core on a device: the library loads, the plain functions answer, and a server and a client endpoint in this
 * process open a session over the loopback (handshake, control messages, an RPC, a datagram, close). With
 * `-e linkProbe <id>@<ip:port>` also a session with `uu-link-probe serve` on another machine (the emulator reaches
 * the host at 10.0.2.2).
 */
@RunWith(AndroidJUnit4::class)
class LinkTest {
    private val handlers = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Before
    fun setUp() {
        YoyoLink.init(InstrumentationRegistry.getInstrumentation().targetContext)
    }

    @Test
    fun theLibraryLoadsAndAnswers() {
        assertTrue(linkVersion().isNotEmpty())
        val key = generateLinkKey()
        assertEquals(32, key.size)
        val pub = linkPublicKey(key)
        assertEquals(64, pub.length)
        assertEquals(pub, linkPublicKey(key))
        assertTrue(defaultGuardSettings().failureLimit > 0u)
        try {
            linkPublicKey(byteArrayOf(1, 2, 3))
            fail("a 3-byte key")
        } catch (_: LinkException) {
        }
    }

    @Test
    fun aKeyIsKeptInAFile() {
        val dir = InstrumentationRegistry.getInstrumentation().targetContext.cacheDir
        val path = java.io.File(dir, "link-key-test").apply { delete() }.path
        val first = loadOrCreateLinkKey(path)
        assertArrayEquals(first, loadOrCreateLinkKey(path))
    }

    @Test
    fun aBindingOfThePinnedComputerIsTrusted() {
        val (identity, fingerprint) = identity()
        val link = linkPublicKey(generateLinkKey())
        val binding = signBinding(identity, link)
        assertEquals(binding.id, verifyBinding(binding, fingerprint))
        val (_, other) = identity()
        try {
            verifyBinding(binding, other)
            fail("another computer's fingerprint")
        } catch (_: LinkException) {
        }
    }

    @Test
    fun aSessionOverTheLoopback() = runBlocking {
        withTimeout(30_000) {
            val server = bindEndpoint(config(Role.SERVER))
            val client = bindEndpoint(config(Role.CLIENT))
            val auth = CompletableDeferred<AuthRequest>()
            val listener = server.listen(
                ServerSettings(
                    server = ServerInfo(id = "test", name = "Test", platform = "android"),
                    features = listOf("rpc"),
                    rpcBlockedPaths = null,
                    maxRequestBody = null,
                    recoveryOnNack = false,
                    identityKey = null,
                    duplex = false,
                ),
                object : Authenticator {
                    override fun authenticate(request: AuthRequest, reply: AuthReply) {
                        auth.complete(request)
                        if (request.hello.credential == "Bearer ok") {
                            reply.accept("""{"device":"${request.hello.device.id}"}""", null)
                        } else {
                            reply.deny(DenyCode.UNAUTHORIZED, "no")
                        }
                    }
                },
                object : RpcHandler {
                    // a callback runs on a native thread and must return at once: the answer comes from a coroutine
                    // (blocking here — runBlocking around the async `respond` — aborts the process)
                    override fun handle(session: LinkSession, request: RpcRequest, body: ByteArray, responder: RpcResponder) {
                        handlers.launch {
                            responder.respond(200u, mapOf("x-path" to request.path), body.reversedArray())
                        }
                    }
                },
            )
            val target = DialTarget(id = server.id(), relays = emptyList(), direct = listOf("127.0.0.1:${server.port()}"))

            try {
                client.dial(target, hello("Bearer wrong"), 5_000u)
                fail("a wrong credential")
            } catch (e: LinkException) {
                assertTrue("$e", e is LinkException.Denied)
            }

            val session = client.dial(target, hello("Bearer ok"), 5_000u)
            assertEquals("phone-1", JSONObject(session.welcome().principalJson).getString("device"))
            assertEquals("test", session.welcome().server.id)
            assertEquals(client.id(), auth.await().clientKey)
            val serverSide = listener.accept() ?: error("no session on the server")
            assertEquals(client.id(), serverSide.remoteId())

            session.sendControl("""{"t":"ping","n":1}""")
            val ping = JSONObject(serverSide.recvControl()!!)
            assertEquals("ping" to 1, ping.getString("t") to ping.getInt("n"))

            val response = session.request(
                RpcRequest(method = "POST", path = "/echo", headers = mapOf("content-type" to "text/plain"), duplex = false),
                "hello".toByteArray(),
            )
            assertEquals(200.toUShort(), response.status())
            assertEquals("/echo", response.headers()["x-path"])
            assertEquals("olleh", String(response.readAll(1_000_000u)))

            session.sendDatagram(14u, byteArrayOf(7, 8, 9))
            // whole, byte 0 the header (channel << 4 | 1)
            assertArrayEquals(byteArrayOf((14 shl 4 or 1).toByte(), 7, 8, 9), serverSide.recvDatagram(14u))

            session.close(0u, "done")
            serverSide.closed()
            assertTrue(serverSide.isClosed())
            client.shutdown()
            server.shutdown()
        }
    }

    @Test
    fun aSessionWithAProbeOnAnotherMachine() = runBlocking {
        val arg = InstrumentationRegistry.getArguments().getString("linkProbe")
        assumeTrue("no -e linkProbe <id>@<ip:port>", arg != null)
        val (id, addr) = arg!!.split("@", limit = 2)
        withTimeout(30_000) {
            val client = bindEndpoint(config(Role.CLIENT))
            val session = client.dial(DialTarget(id = id, relays = emptyList(), direct = listOf(addr)), hello("Bearer probe"), 10_000u)
            val response = session.request(
                RpcRequest(method = "POST", path = "/echo", headers = emptyMap(), duplex = false),
                "from android".toByteArray(),
            )
            assertEquals(200.toUShort(), response.status())
            assertEquals("from android", String(response.readAll(1_000_000u)))
            session.sendControl("""{"t":"ping","n":7}""")
            val pong = JSONObject(session.recvControl()!!)
            assertEquals("pong" to 7, pong.getString("t") to pong.getInt("n"))
            session.sendDatagram(14u, byteArrayOf(1, 2, 3))
            assertArrayEquals(byteArrayOf((14 shl 4 or 1).toByte(), 1, 2, 3), session.recvDatagram(14u))
            session.close(0u, "done")
            client.shutdown()
        }
    }

    private fun config(role: Role) = EndpointConfig(
        role = role,
        secretKey = generateLinkKey(),
        port = 0u,
        relays = emptyList(),
        portmapper = false,
        guard = null,
        bindIps = if (role == Role.SERVER) listOf("127.0.0.1") else emptyList(),
        rtcPort = null,
        rtcStunServers = emptyList(),
        rtcExternalOnly = false,
    )

    private fun hello(credential: String) = Hello(
        credential = credential,
        device = DeviceInfo(id = "phone-1", name = "Phone"),
        app = AppInfo(name = "link-test", version = "1"),
        features = emptyList(),
    )

    /** A computer's identity: the X9.63 private key (04‖X‖Y‖D, 97 bytes) and its fingerprint. */
    private fun identity(): Pair<ByteArray, String> {
        val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val pub = pair.public as ECPublicKey
        val priv = pair.private as ECPrivateKey
        val key = byteArrayOf(4) + fixed(pub.w.affineX) + fixed(pub.w.affineY) + fixed(priv.s)
        return key to identityFingerprint(key)
    }

    private fun fixed(n: BigInteger): ByteArray {
        val b = n.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
        return ByteArray(32 - b.size) + b
    }
}
