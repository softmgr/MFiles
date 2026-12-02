package com.mfiles.transfer

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri
import android.provider.MediaStore
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

data class TransferHistoryRecord(
    val id: Long,
    val createdAt: String,
    val timestampMs: Long,
    val category: Int,      // 1 = 文件, 2 = 剪贴板
    val direction: Int,     // 1 = 接收, 2 = 发送
    val content: String,
    val peerName: String,
    val peerIp: String,
    val filePath: String,
    val byteSize: Long
)

class HistoryDatabase private constructor(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION) {

    @Volatile
    var onHistoryChanged: (() -> Unit)? = null

    companion object {
        private const val DB_NAME = "mfiles_transfer_history.db"
        private const val DB_VERSION = 1
        private const val TABLE_NAME = "transfer_history"

        const val CATEGORY_FILE = 1
        const val CATEGORY_CLIPBOARD = 2

        const val DIRECTION_RECEIVE = 1
        const val DIRECTION_SEND = 2

        private const val MAX_CLIPBOARD_BYTES = 1024 * 1024 // 1MB = 1048576 bytes
        private const val LIMIT_CLIPBOARD = 20
        private const val LIMIT_FILE = 200

        @Volatile
        private var instance: HistoryDatabase? = null

        fun getInstance(context: Context): HistoryDatabase {
            return instance ?: synchronized(this) {
                instance ?: HistoryDatabase(context).also { instance = it }
            }
        }

        fun resolveDisplayPath(context: Context, uri: Uri, fallbackName: String): String {
            if (uri.scheme.equals("file", ignoreCase = true)) {
                return uri.path ?: fallbackName
            }
            try {
                context.contentResolver.query(
                    uri,
                    arrayOf(MediaStore.MediaColumns.DATA, MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                        if (dataIdx >= 0) {
                            val rawPath = cursor.getString(dataIdx)
                            if (!rawPath.isNullOrBlank()) return rawPath
                        }
                        val relIdx = cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
                        val nameIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                        val rel = if (relIdx >= 0) cursor.getString(relIdx).orEmpty() else ""
                        val disp = if (nameIdx >= 0) cursor.getString(nameIdx).orEmpty() else fallbackName
                        if (rel.isNotEmpty()) {
                            return "/storage/emulated/0/${rel.trimEnd('/')}/$disp"
                        }
                    }
                }
            } catch (_: Exception) {
            }
            return "$fallbackName ($uri)"
        }
    }

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.enableWriteAheadLogging()
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_NAME (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at TEXT NOT NULL,
                timestamp_ms INTEGER NOT NULL,
                category INTEGER NOT NULL,
                direction INTEGER NOT NULL,
                content TEXT NOT NULL,
                peer_name TEXT NOT NULL DEFAULT '',
                peer_ip TEXT NOT NULL DEFAULT '',
                file_path TEXT NOT NULL DEFAULT '',
                byte_size INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_history_cat_ts ON $TABLE_NAME (category, timestamp_ms DESC, id DESC)")
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        // 预留后续版本平滑升级
    }

    @Synchronized
    fun initializeAndPrune() {
        val db = writableDatabase
        pruneOldRecordsLocked(db)
    }

    fun recordFile(
        direction: Int,
        peerName: String,
        peerIp: String,
        filePath: String,
        byteSize: Long
    ) {
        synchronized(this) {
            val nowMs = System.currentTimeMillis()
            val createdAt = formatDateTime(nowMs)
            val safePeer = peerName.ifBlank { peerIp }
            val contentText = "设备：$safePeer ($peerIp)\n路径：$filePath"

            val db = writableDatabase
            val values = ContentValues().apply {
                put("created_at", createdAt)
                put("timestamp_ms", nowMs)
                put("category", CATEGORY_FILE)
                put("direction", direction)
                put("content", contentText)
                put("peer_name", safePeer)
                put("peer_ip", peerIp)
                put("file_path", filePath)
                put("byte_size", byteSize)
            }
            db.insert(TABLE_NAME, null, values)
            pruneOldRecordsLocked(db)
        }
        onHistoryChanged?.invoke()
    }

    fun recordClipboard(
        direction: Int,
        peerName: String,
        peerIp: String,
        text: String
    ) {
        synchronized(this) {
            val nowMs = System.currentTimeMillis()
            val createdAt = formatDateTime(nowMs)
            val safePeer = peerName.ifBlank { peerIp }
            val utf8Bytes = text.toByteArray(Charsets.UTF_8)
            val byteLen = utf8Bytes.size

            val contentText = if (byteLen < MAX_CLIPBOARD_BYTES) {
                text
            } else {
                val mbStr = String.format(Locale.US, "%.2f", byteLen / (1024.0 * 1024.0))
                "[剪贴板超过1MB未保存正文] 时间：$createdAt，字节长度：$byteLen 字节（${mbStr} MB），字符数：${text.length}"
            }

            val db = writableDatabase
            val values = ContentValues().apply {
                put("created_at", createdAt)
                put("timestamp_ms", nowMs)
                put("category", CATEGORY_CLIPBOARD)
                put("direction", direction)
                put("content", contentText)
                put("peer_name", safePeer)
                put("peer_ip", peerIp)
                put("file_path", "")
                put("byte_size", byteLen.toLong())
            }
            db.insert(TABLE_NAME, null, values)
            pruneOldRecordsLocked(db)
        }
        onHistoryChanged?.invoke()
    }

    @Synchronized
    fun queryRecordsByCategory(category: Int): List<TransferHistoryRecord> {
        val list = mutableListOf<TransferHistoryRecord>()
        val db = readableDatabase
        db.query(
            TABLE_NAME,
            arrayOf("id", "created_at", "timestamp_ms", "category", "direction", "content", "peer_name", "peer_ip", "file_path", "byte_size"),
            "category = ?",
            arrayOf(category.toString()),
            null,
            null,
            "timestamp_ms DESC, id DESC"
        ).use { c ->
            while (c.moveToNext()) {
                list.add(
                    TransferHistoryRecord(
                        id = c.getLong(0),
                        createdAt = c.getString(1),
                        timestampMs = c.getLong(2),
                        category = c.getInt(3),
                        direction = c.getInt(4),
                        content = c.getString(5),
                        peerName = c.getString(6),
                        peerIp = c.getString(7),
                        filePath = c.getString(8),
                        byteSize = c.getLong(9)
                    )
                )
            }
        }
        return list
    }

    fun clearByCategory(category: Int) {
        synchronized(this) {
            val db = writableDatabase
            db.delete(TABLE_NAME, "category = ?", arrayOf(category.toString()))
            try {
                db.execSQL("PRAGMA wal_checkpoint(TRUNCATE)")
                db.execSQL("VACUUM")
            } catch (_: Exception) {
            }
        }
        onHistoryChanged?.invoke()
    }

    private fun pruneOldRecordsLocked(db: SQLiteDatabase) {
        db.execSQL(
            """
            DELETE FROM $TABLE_NAME
            WHERE category = $CATEGORY_CLIPBOARD AND id NOT IN (
                SELECT id FROM $TABLE_NAME WHERE category = $CATEGORY_CLIPBOARD ORDER BY timestamp_ms DESC, id DESC LIMIT $LIMIT_CLIPBOARD
            )
            """.trimIndent()
        )
        db.execSQL(
            """
            DELETE FROM $TABLE_NAME
            WHERE category = $CATEGORY_FILE AND id NOT IN (
                SELECT id FROM $TABLE_NAME WHERE category = $CATEGORY_FILE ORDER BY timestamp_ms DESC, id DESC LIMIT $LIMIT_FILE
            )
            """.trimIndent()
        )
    }

    private fun formatDateTime(tsMs: Long): String {
        return SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault()).format(Date(tsMs))
    }
}
