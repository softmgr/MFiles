package com.mfiles.transfer

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.provider.Settings
import java.nio.ByteBuffer

data class LocalIdentity(val deviceId: String, val pairCode: String, val deviceName: String)

object DeviceIdentity {
    @SuppressLint("HardwareIds")
    fun get(context: Context): LocalIdentity {
        val androidId = Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID) ?: "fallback-android"
        val seed = "MFiles-Android-$androidId-${Build.MODEL}".toByteArray(Charsets.UTF_8)
        val hash = CryptoManager.sha256(seed)
        val deviceId = hash.take(8).joinToString("") { "%02X".format(it) }
        val intVal = ByteBuffer.wrap(hash, 8, 4).int.toLong() and 0xFFFFFFFFL
        val pairCode = "%06d".format(intVal % 1_000_000L)
        val name = "${Build.MANUFACTURER} ${Build.MODEL}".trim()
        return LocalIdentity(deviceId, pairCode, name)
    }
}
