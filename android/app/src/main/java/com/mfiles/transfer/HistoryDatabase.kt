package com.mfiles.transfer

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import java.io.File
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

        private fun queryMediaStorePathByUri(
            context: Context,
            queryUri: Uri,
            selection: String?,
            selectionArgs: Array<String>?,
            fallbackName: String
        ): String? {
            try {
                val projection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    arrayOf(
                        MediaStore.MediaColumns.DATA,
                        MediaStore.MediaColumns.RELATIVE_PATH,
                        MediaStore.MediaColumns.DISPLAY_NAME
                    )
                } else {
                    arrayOf(
                        MediaStore.MediaColumns.DATA,
                        MediaStore.MediaColumns.DISPLAY_NAME
                    )
                }
                context.contentResolver.query(queryUri, projection, selection, selectionArgs, null)?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val dataIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                        if (dataIdx >= 0) {
                            val rawPath = cursor.getString(dataIdx)
                            if (!rawPath.isNullOrBlank()) return rawPath
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            val relIdx = cursor.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
                            val nameIdx = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                            val rel = if (relIdx >= 0) cursor.getString(relIdx).orEmpty() else ""
                            val disp = if (nameIdx >= 0) cursor.getString(nameIdx).orEmpty().ifBlank { fallbackName } else fallbackName
                            if (rel.isNotEmpty() && disp.isNotEmpty()) {
                                return "/storage/emulated/0/${rel.trimEnd('/')}/$disp"
                            }
                        }
                    }
                }
            } catch (_: Exception) {
            }
            return null
        }

        fun resolveDisplayPath(context: Context, uri: Uri, fallbackName: String): String {
            if (uri.scheme.equals("file", ignoreCase = true)) {
                return uri.path ?: fallbackName
            }

            if (DocumentsContract.isDocumentUri(context, uri)) {
                val docId = DocumentsContract.getDocumentId(uri)
                val authority = uri.authority.orEmpty()

                if (authority == "com.android.externalstorage.documents") {
                    val split = docId.split(":", limit = 2)
                    val type = split.getOrNull(0).orEmpty()
                    val relPath = split.getOrNull(1).orEmpty()
                    if (type.equals("primary", ignoreCase = true)) {
                        return if (relPath.isNotEmpty()) "/storage/emulated/0/$relPath" else "/storage/emulated/0/$fallbackName"
                    } else if (type.isNotEmpty() && relPath.isNotEmpty()) {
                        return "/storage/$type/$relPath"
                    }
                } else if (authority == "com.android.providers.downloads.documents") {
                    if (docId.startsWith("raw:")) {
                        return docId.removePrefix("raw:")
                    }
                    val idStr = docId.substringAfter(":", docId)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        queryMediaStorePathByUri(
                            context,
                            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                            "${MediaStore.MediaColumns._ID} = ?",
                            arrayOf(idStr),
                            fallbackName
                        )?.let { return it }
                    }
                    queryMediaStorePathByUri(
                        context,
                        MediaStore.Files.getContentUri("external"),
                        "${MediaStore.MediaColumns._ID} = ?",
                        arrayOf(idStr),
                        fallbackName
                    )?.let { return it }

                    idStr.toLongOrNull()?.let { numId ->
                        val prefixes = arrayOf(
                            "content://downloads/public_downloads",
                            "content://downloads/my_downloads",
                            "content://downloads/all_downloads"
                        )
                        for (prefix in prefixes) {
                            val contentUri = ContentUris.withAppendedId(Uri.parse(prefix), numId)
                            queryMediaStorePathByUri(context, contentUri, null, null, fallbackName)?.let { return it }
                        }
                    }

                    // 兜底检查 Download/MFiles 或 Download 下同名文件
                    if (fallbackName.isNotEmpty()) {
                        val dlDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                        val mfilesCandidate = File(File(dlDir, "MFiles"), fallbackName)
                        if (mfilesCandidate.exists()) return mfilesCandidate.absolutePath
                        val dlCandidate = File(dlDir, fallbackName)
                        if (dlCandidate.exists()) return dlCandidate.absolutePath
                    }
                } else if (authority == "com.android.providers.media.documents") {
                    val split = docId.split(":", limit = 2)
                    val type = split.getOrNull(0).orEmpty()
                    val idStr = split.getOrNull(1).orEmpty()
                    val targetUri: Uri = when (type) {
                        "image" -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                        "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                        else -> MediaStore.Files.getContentUri("external")
                    }
                    if (idStr.isNotEmpty()) {
                        queryMediaStorePathByUri(
                            context,
                            targetUri,
                            "${MediaStore.MediaColumns._ID} = ?",
                            arrayOf(idStr),
                            fallbackName
                        )?.let { return it }
                    }
                }
            }

            queryMediaStorePathByUri(context, uri, null, null, fallbackName)?.let { return it }

            val rawUriPath = uri.path.orEmpty()
            val storageIdx = rawUriPath.indexOf("/storage/")
            if (storageIdx >= 0) {
                return rawUriPath.substring(storageIdx)
            }
            return fallbackName.ifBlank { uri.toString() }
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
