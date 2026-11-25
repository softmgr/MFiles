package com.mfiles.transfer

import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object CryptoManager {
    private val keySpec: SecretKeySpec by lazy {
        val digest = MessageDigest.getInstance("SHA-256").digest(Constants.PSK_SECRET.toByteArray(Charsets.UTF_8))
        SecretKeySpec(digest, "AES")
    }
    private val random = SecureRandom()

    fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

    fun encrypt(plain: ByteArray): ByteArray {
        val nonce = ByteArray(12).also { random.nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, keySpec, GCMParameterSpec(128, nonce))
        val cipherWithTag = cipher.doFinal(plain)
        return ByteArray(12 + cipherWithTag.size).apply {
            System.arraycopy(nonce, 0, this, 0, 12)
            System.arraycopy(cipherWithTag, 0, this, 12, cipherWithTag.size)
        }
    }

    fun decrypt(nonceAndCipherWithTag: ByteArray): ByteArray? {
        if (nonceAndCipherWithTag.size < 29) return null
        return try {
            val nonce = nonceAndCipherWithTag.copyOfRange(0, 12)
            val cipherWithTag = nonceAndCipherWithTag.copyOfRange(12, nonceAndCipherWithTag.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, keySpec, GCMParameterSpec(128, nonce))
            cipher.doFinal(cipherWithTag)
        } catch (_: Exception) {
            null
        }
    }
}
