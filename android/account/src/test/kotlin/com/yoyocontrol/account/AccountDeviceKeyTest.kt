package com.yoyocontrol.account

import java.security.KeyFactory
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What the library does with the platform's crypto and encodings — the device key (Ed25519), SHA-256, SecureRandom,
 * base64url — checked against published test vectors. `:account-device` runs these on an Android below 13, where
 * java.security has no Ed25519.
 */
class AccountDeviceKeyTest {
    private fun hex(s: String): ByteArray = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** RFC 8032 §7.1, test 1 and test 2: the public key of a seed, and the signature. */
    @Test
    fun theDeviceKeyIsEd25519() {
        val one = AccountDeviceKey(hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"))
        assertArrayEquals(hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"), one.rawPublicKey)
        assertArrayEquals(
            hex("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
            one.sign(ByteArray(0)),
        )
        val two = AccountDeviceKey(hex("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"))
        assertArrayEquals(hex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"), two.rawPublicKey)
        val sig = two.sign(hex("72"))
        assertArrayEquals(
            hex("92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
            sig,
        )
        assertTrue(AccountDeviceKey.verify(two.rawPublicKey, hex("72"), sig))
        assertFalse(AccountDeviceKey.verify(two.rawPublicKey, hex("73"), sig))
        assertFalse(AccountDeviceKey.verify(one.rawPublicKey, hex("72"), sig))
        assertArrayEquals(hex("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"), two.rawPrivateKey)
    }

    /** A made key is a real pair: what it signs checks out with its public half, here and (where it has Ed25519) with java.security. */
    @Test
    fun aMadeKeyIsARealPair() {
        val a = AccountDeviceKey.generate()
        val b = AccountDeviceKey.generate()
        assertFalse(a.rawPrivateKey.contentEquals(b.rawPrivateKey))
        assertEquals(32, a.rawPublicKey.size)
        val message = "account-device-key-test".toByteArray()
        val sig = a.sign(message)
        assertEquals(64, sig.size)
        assertTrue(AccountDeviceKey.verify(a.rawPublicKey, message, sig))
        assertFalse(AccountDeviceKey.verify(b.rawPublicKey, message, sig))
        val platform = runCatching { KeyFactory.getInstance("Ed25519") }.getOrNull() ?: return
        // (the platform's: an X.509 SubjectPublicKeyInfo is a fixed prefix and the raw key)
        val spki = hex("302a300506032b6570032100") + a.rawPublicKey
        val v = Signature.getInstance("Ed25519")
        v.initVerify(platform.generatePublic(X509EncodedKeySpec(spki)))
        v.update(message)
        assertTrue(v.verify(sig))
    }

    @Test
    fun base64UrlIsStrict() {
        assertEquals("", AccountBase64Url.encode(ByteArray(0)))
        assertEquals("-_8", AccountBase64Url.encode(byteArrayOf(0xfb.toByte(), 0xff.toByte())))
        assertArrayEquals(byteArrayOf(0xfb.toByte(), 0xff.toByte()), AccountBase64Url.decode("-_8"))
        assertNull("padding", AccountBase64Url.decode("-_8="))
        assertNull("the other alphabet", AccountBase64Url.decode("+/8"))
        assertNull("stray bits", AccountBase64Url.decode("-_9"))
        assertNull("not a length", AccountBase64Url.decode("abcde"))
        assertArrayEquals(ByteArray(0), AccountBase64Url.decode(""))
        val random = ByteArray(33).also { SecureRandom().nextBytes(it) }
        assertArrayEquals(random, AccountBase64Url.decode(AccountBase64Url.encode(random)))
    }

    /** RFC 7636 appendix B, and a random verifier is 43 characters of base64url (32 bytes). */
    @Test
    fun pkceIsS256() {
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", AccountPkce("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge)
        val p = AccountPkce.random()
        assertEquals(43, p.verifier.length)
        assertEquals(32, AccountBase64Url.decode(p.verifier)?.size)
        assertEquals(43, p.challenge.length)
    }
}
