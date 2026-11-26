package com.mfiles.transfer

import android.content.Context
import android.graphics.*
import android.util.Base64
import com.google.zxing.*
import com.google.zxing.common.BitMatrix
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import java.io.ByteArrayOutputStream
import java.net.Inet4Address
import java.net.InetAddress

data class QrDecodedPeer(
    val ip: String,
    val port: Int,
    val pairCode: String,
    val deviceName: String
)

object QrCodeHelper {

    fun buildEncryptedPayload(ip: String, port: Int, pairCode: String, deviceName: String): String {
        var shortName = deviceName
        while (shortName.toByteArray(Charsets.UTF_8).size > 16) {
            shortName = shortName.dropLast(1)
        }
        val cdB = pairCode.toByteArray(Charsets.UTF_8)
        val nmB = shortName.toByteArray(Charsets.UTF_8)

        val plain = ByteArrayOutputStream().apply {
            write("MFQR".toByteArray(Charsets.UTF_8))
            val addr = try { InetAddress.getByName(ip) } catch (_: Exception) { null }
            if (addr is Inet4Address) {
                write(0x02)
                write(addr.address)
            } else {
                val ipB = ip.toByteArray(Charsets.UTF_8)
                write(0x01)
                write(ipB.size); write(ipB)
            }
            write((port shr 8) and 0xFF); write(port and 0xFF)
            write(cdB.size); write(cdB)
            write(nmB.size); write(nmB)
        }.toByteArray()

        val cipher = CryptoManager.encrypt(plain)
        return "MF2:" + Base64.encodeToString(cipher, Base64.NO_WRAP)
    }

    fun decodeEncryptedPayload(raw: String): QrDecodedPeer? {
        val trimmed = raw.trim()
        val b64 = when {
            trimmed.startsWith("MF2:") -> trimmed.removePrefix("MF2:")
            trimmed.startsWith("MFILES1:") -> trimmed.removePrefix("MFILES1:")
            else -> return null
        }
        return try {
            val cipher = Base64.decode(b64, Base64.DEFAULT)
            val plain = CryptoManager.decrypt(cipher) ?: return null
            if (plain.size < 12 ||
                plain[0] != 'M'.code.toByte() || plain[1] != 'F'.code.toByte() ||
                plain[2] != 'Q'.code.toByte() || plain[3] != 'R'.code.toByte()) {
                return null
            }
            val ver = plain[4].toInt() and 0xFF
            var pos = 5
            val ip: String
            if (ver == 0x02) {
                if (pos + 4 > plain.size) return null
                val rawIp = plain.copyOfRange(pos, pos + 4); pos += 4
                ip = InetAddress.getByAddress(rawIp).hostAddress ?: ""
            } else if (ver == 0x01) {
                val ipLen = plain[pos++].toInt() and 0xFF
                if (pos + ipLen > plain.size) return null
                ip = String(plain, pos, ipLen, Charsets.UTF_8); pos += ipLen
            } else {
                return null
            }

            if (pos + 3 > plain.size) return null
            val port = ((plain[pos].toInt() and 0xFF) shl 8) or (plain[pos + 1].toInt() and 0xFF); pos += 2
            val cdLen = plain[pos++].toInt() and 0xFF
            if (pos + cdLen > plain.size) return null
            val code = String(plain, pos, cdLen, Charsets.UTF_8); pos += cdLen
            var name = ""
            if (pos < plain.size) {
                val nmLen = plain[pos++].toInt() and 0xFF
                if (pos + nmLen <= plain.size) {
                    name = String(plain, pos, nmLen, Charsets.UTF_8)
                }
            }
            if (ip.isEmpty()) null else QrDecodedPeer(ip, port, code, name)
        } catch (_: Exception) {
            null
        }
    }

    fun generateQrBitmapWithIcon(context: Context, content: String, sizePx: Int): Bitmap? {
        return try {
            val hints = mapOf(
                EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M,
                EncodeHintType.MARGIN to 0, // 零白边铺满控件，让点阵最大化
                EncodeHintType.CHARACTER_SET to "UTF-8"
            )
            val matrix: BitMatrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
            val w = matrix.width
            val h = matrix.height
            val pixels = IntArray(w * h)
            for (y in 0 until h) {
                val offset = y * w
                for (x in 0 until w) {
                    pixels[offset + x] = if (matrix.get(x, y)) Color.BLACK else Color.WHITE
                }
            }
            val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            bmp.setPixels(pixels, 0, w, 0, 0, w, h)

            @Suppress("DEPRECATION")
            val iconDrawable = context.resources.getDrawable(R.mipmap.mfiles, context.theme)
            if (iconDrawable != null) {
                val canvas = Canvas(bmp)
                val iconSize = (w * 0.18f).toInt()
                val pad = (w * 0.02f).toInt().coerceAtLeast(3)
                val boxSize = iconSize + pad * 2
                val left = (w - boxSize) / 2
                val top = (h - boxSize) / 2
                val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
                canvas.drawRoundRect(
                    RectF(left.toFloat(), top.toFloat(), (left + boxSize).toFloat(), (top + boxSize).toFloat()),
                    8f, 8f, bgPaint
                )
                iconDrawable.setBounds(left + pad, top + pad, left + pad + iconSize, top + pad + iconSize)
                iconDrawable.draw(canvas)
            }
            bmp
        } catch (_: Exception) {
            null
        }
    }

    fun decodeFromBitmap(bitmap: Bitmap): String? {
        val scaled = if (bitmap.width > 1280 || bitmap.height > 1280) {
            val ratio = 1280f / maxOf(bitmap.width, bitmap.height)
            Bitmap.createScaledBitmap(bitmap, (bitmap.width * ratio).toInt(), (bitmap.height * ratio).toInt(), true)
        } else {
            bitmap
        }
        val w = scaled.width
        val h = scaled.height
        val pixels = IntArray(w * h)
        scaled.getPixels(pixels, 0, w, 0, 0, w, h)
        val source = RGBLuminanceSource(w, h, pixels)
        val hints = mapOf(
            DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
            DecodeHintType.TRY_HARDER to true
        )
        val reader = MultiFormatReader()
        // 1. 正常亮暗扫描
        try {
            return reader.decode(BinaryBitmap(HybridBinarizer(source)), hints).text
        } catch (_: Exception) {}
        // 2. 全局直方图扫描（适应屏幕偏暗/反光）
        try {
            return reader.decode(BinaryBitmap(GlobalHistogramBinarizer(source)), hints).text
        } catch (_: Exception) {}
        // 3. 反色扫描（兼容深色模式反色码）
        try {
            return reader.decode(BinaryBitmap(HybridBinarizer(source.invert())), hints).text
        } catch (_: Exception) {}
        return null
    }
}
