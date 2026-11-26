package com.mfiles.transfer

import android.content.Context
import android.graphics.*
import android.util.Base64
import com.google.zxing.*
import com.google.zxing.common.BitMatrix
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import java.io.ByteArrayOutputStream

data class QrDecodedPeer(
    val ip: String,
    val port: Int,
    val pairCode: String,
    val deviceName: String
)

object QrCodeHelper {

    fun buildEncryptedPayload(ip: String, port: Int, pairCode: String, deviceName: String, deviceId: String): String {
        val ipB = ip.toByteArray(Charsets.UTF_8)
        val cdB = pairCode.toByteArray(Charsets.UTF_8)
        val nmB = deviceName.toByteArray(Charsets.UTF_8)
        val idB = deviceId.toByteArray(Charsets.UTF_8)

        val plain = ByteArrayOutputStream().apply {
            write("MFQR".toByteArray(Charsets.UTF_8))
            write(0x01)
            write(ipB.size); write(ipB)
            write((port shr 8) and 0xFF); write(port and 0xFF)
            write(cdB.size); write(cdB)
            write(nmB.size); write(nmB)
            write(idB.size); write(idB)
        }.toByteArray()

        val cipher = CryptoManager.encrypt(plain)
        return "MFILES1:" + Base64.encodeToString(cipher, Base64.NO_WRAP)
    }

    fun decodeEncryptedPayload(raw: String): QrDecodedPeer? {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("MFILES1:")) return null
        return try {
            val cipher = Base64.decode(trimmed.removePrefix("MFILES1:"), Base64.DEFAULT)
            val plain = CryptoManager.decrypt(cipher) ?: return null
            if (plain.size < 10 ||
                plain[0] != 'M'.code.toByte() || plain[1] != 'F'.code.toByte() ||
                plain[2] != 'Q'.code.toByte() || plain[3] != 'R'.code.toByte() || plain[4] != 0x01.toByte()) {
                return null
            }
            var pos = 5
            val ipLen = plain[pos++].toInt() and 0xFF
            if (pos + ipLen + 3 > plain.size) return null
            val ip = String(plain, pos, ipLen, Charsets.UTF_8); pos += ipLen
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
                EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.H,
                EncodeHintType.MARGIN to 1,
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
                val iconSize = (w * 0.22f).toInt()
                val pad = (w * 0.02f).toInt().coerceAtLeast(3)
                val boxSize = iconSize + pad * 2
                val left = (w - boxSize) / 2
                val top = (h - boxSize) / 2
                val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
                canvas.drawRoundRect(
                    RectF(left.toFloat(), top.toFloat(), (left + boxSize).toFloat(), (top + boxSize).toFloat()),
                    10f, 10f, bgPaint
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
        val scaled = if (bitmap.width > 1200 || bitmap.height > 1200) {
            val ratio = 1200f / maxOf(bitmap.width, bitmap.height)
            Bitmap.createScaledBitmap(bitmap, (bitmap.width * ratio).toInt(), (bitmap.height * ratio).toInt(), true)
        } else {
            bitmap
        }
        val w = scaled.width
        val h = scaled.height
        val pixels = IntArray(w * h)
        scaled.getPixels(pixels, 0, w, 0, 0, w, h)
        val source = RGBLuminanceSource(w, h, pixels)
        val binaryBitmap = BinaryBitmap(HybridBinarizer(source))
        return try {
            val hints = mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.TRY_HARDER to true
            )
            MultiFormatReader().decode(binaryBitmap, hints).text
        } catch (_: Exception) {
            null
        }
    }
}
