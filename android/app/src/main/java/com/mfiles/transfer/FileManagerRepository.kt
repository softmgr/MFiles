package com.mfiles.transfer

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

data class ManagedFileItem(
    val file: File,
    val name: String,
    val isDirectory: Boolean,
    val lastModifiedMs: Long,
    val byteSize: Long,
    val childCount: Int = 0,
    val contentUri: Uri? = null,
    val formattedDate: String = "",
    val formattedSize: String = "",
    val extLower: String = ""
)

data class TrashFileItem(
    val trashId: String,
    val name: String,
    val originalRelativePath: String,
    val isDirectory: Boolean,
    val deletedAtMs: Long,
    val byteSize: Long,
    val formattedDate: String = "",
    val formattedSize: String = "",
    val extLower: String = ""
)

object FileManagerRepository {
    private const val TRASH_DIR_NAME = ".mfiles_trash"
    private const val MANIFEST_NAME = "manifest.json"

    const val SORT_COL_NONE = 0
    const val SORT_COL_NAME = 1
    const val SORT_COL_DATE = 2
    const val SORT_COL_SIZE = 3

    const val SORT_ORDER_NONE = 0
    const val SORT_ORDER_ASC = 1
    const val SORT_ORDER_DESC = 2

    private val threadLocalDateFormat = object : ThreadLocal<SimpleDateFormat>() {
        override fun initialValue(): SimpleDateFormat {
            return SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault())
        }
    }

    fun hasAllFilesAccess(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            true
        }
    }

    fun getRootDir(context: Context): File {
        val dlDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        val dir = if (dlDir != null) File(dlDir, "MFiles") else File(context.filesDir, "MFiles")
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    private fun getTrashDir(context: Context): File {
        val trashDir = File(getRootDir(context), TRASH_DIR_NAME)
        if (!trashDir.exists()) {
            trashDir.mkdirs()
        }
        return trashDir
    }

    private fun getManifestFile(context: Context): File {
        return File(getTrashDir(context), MANIFEST_NAME)
    }

    fun getRelativePath(rootDir: File, target: File): String {
        val rootPath = rootDir.canonicalPath
        val targetPath = target.canonicalPath
        if (targetPath == rootPath) return ""
        return if (targetPath.startsWith(rootPath + File.separator)) {
            targetPath.substring(rootPath.length + 1).replace(File.separatorChar, '/')
        } else {
            target.name
        }
    }

    fun listDirectory(
        context: Context,
        currentDir: File,
        sortColumn: Int,
        sortOrder: Int
    ): List<ManagedFileItem> {
        val rootDir = getRootDir(context)
        val targetDir = if (currentDir.exists() && currentDir.isDirectory) currentDir else rootDir

        val dirMap = LinkedHashMap<String, ManagedFileItem>()
        val fileMap = LinkedHashMap<String, ManagedFileItem>()

        // 1. 直接读取文件系统目录项
        val rawFiles = targetDir.listFiles()
        if (rawFiles != null) {
            for (f in rawFiles) {
                val fname = f.name
                if (fname == TRASH_DIR_NAME) continue
                val isDir = f.isDirectory
                val mod = f.lastModified()
                val dateText = formatDateTime(mod)
                if (isDir) {
                    val count = f.list()?.count { it != TRASH_DIR_NAME } ?: 0
                    dirMap[fname] = ManagedFileItem(
                        file = f,
                        name = fname,
                        isDirectory = true,
                        lastModifiedMs = mod,
                        byteSize = 0L,
                        childCount = count,
                        contentUri = null,
                        formattedDate = dateText,
                        formattedSize = "$count 项",
                        extLower = ""
                    )
                } else {
                    val len = f.length()
                    fileMap[fname] = ManagedFileItem(
                        file = f,
                        name = fname,
                        isDirectory = false,
                        lastModifiedMs = mod,
                        byteSize = len,
                        childCount = 0,
                        contentUri = null,
                        formattedDate = dateText,
                        formattedSize = formatFileSize(len),
                        extLower = fname.substringAfterLast('.', "").lowercase(Locale.US)
                    )
                }
            }
        }

        // 2. 仅在 Android 10+ 未授予所有文件访问权限时，补充检索 MediaStore 中同目录的外部文件
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && (!hasAllFilesAccess() || rawFiles == null)) {
            mergeMediaStoreEntries(context, rootDir, targetDir, dirMap, fileMap)
        }

        val dirs = dirMap.values.toMutableList()
        val files = fileMap.values.toMutableList()

        val comparator = buildComparator(sortColumn, sortOrder)
        if (comparator != null) {
            dirs.sortWith(comparator)
            files.sortWith(comparator)
        } else {
            // 默认自然顺序（不排序时按系统/名称自然序保持稳定）
            dirs.sortWith { a, b -> naturalCompare(a.name, b.name) }
            files.sortWith { a, b -> naturalCompare(a.name, b.name) }
        }

        // 子目录永远排在文件上方
        val merged = ArrayList<ManagedFileItem>(dirs.size + files.size)
        merged.addAll(dirs)
        merged.addAll(files)
        return merged
    }

    private fun mergeMediaStoreEntries(
        context: Context,
        rootDir: File,
        targetDir: File,
        dirMap: LinkedHashMap<String, ManagedFileItem>,
        fileMap: LinkedHashMap<String, ManagedFileItem>
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val relSub = getRelativePath(rootDir, targetDir).trim('/')
        val expectedRelPrefix = if (relSub.isEmpty()) "Download/MFiles/" else "Download/MFiles/$relSub/"
        val expectedAbsPrefix = targetDir.absolutePath.trimEnd('/') + "/"

        val urisToQuery = listOf(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            MediaStore.Files.getContentUri("external")
        )
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.SIZE
        )
        val selection = "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?"
        val selectionArgs = arrayOf("$expectedRelPrefix%")

        val subDirChildSets = HashMap<String, HashSet<String>>()

        for (baseUri in urisToQuery) {
            try {
                context.contentResolver.query(baseUri, projection, selection, selectionArgs, null)?.use { c ->
                    val idIdx = c.getColumnIndex(MediaStore.MediaColumns._ID)
                    val nameIdx = c.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                    val relIdx = c.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
                    val dataIdx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
                    val modIdx = c.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
                    val sizeIdx = c.getColumnIndex(MediaStore.MediaColumns.SIZE)

                    while (c.moveToNext()) {
                        val rowId = if (idIdx >= 0) c.getLong(idIdx) else -1L
                        val dispName = if (nameIdx >= 0) c.getString(nameIdx).orEmpty() else ""
                        val relPath = if (relIdx >= 0) c.getString(relIdx).orEmpty() else ""
                        val rawData = if (dataIdx >= 0) c.getString(dataIdx).orEmpty() else ""
                        val modSec = if (modIdx >= 0) c.getLong(modIdx) else 0L
                        val sizeVal = if (sizeIdx >= 0) c.getLong(sizeIdx) else 0L

                        if (dispName.isEmpty() || dispName == TRASH_DIR_NAME) continue
                        if (relPath.contains(TRASH_DIR_NAME) || rawData.contains("/$TRASH_DIR_NAME/")) continue

                        val normRel = if (relPath.isNotEmpty()) {
                            if (relPath.endsWith("/")) relPath else "$relPath/"
                        } else ""

                        val restAfterCurrent: String? = when {
                            normRel.startsWith(expectedRelPrefix, ignoreCase = true) -> {
                                normRel.substring(expectedRelPrefix.length)
                            }
                            rawData.startsWith(expectedAbsPrefix) -> {
                                val tail = rawData.substring(expectedAbsPrefix.length)
                                val slash = tail.lastIndexOf('/')
                                if (slash >= 0) tail.substring(0, slash + 1) else ""
                            }
                            else -> null
                        }

                        if (restAfterCurrent == null) continue

                        if (restAfterCurrent.isEmpty()) {
                            // 直接位于当前目录下
                            val diskFile = File(targetDir, dispName)
                            val itemUri = if (rowId >= 0) ContentUris.withAppendedId(baseUri, rowId) else null
                            if (diskFile.exists() && diskFile.isDirectory) {
                                if (!dirMap.containsKey(dispName)) {
                                    val modMs = diskFile.lastModified()
                                    dirMap[dispName] = ManagedFileItem(
                                        diskFile, dispName, true, modMs, 0L, 0, itemUri,
                                        formatDateTime(modMs), "0 项", ""
                                    )
                                }
                            } else if (!fileMap.containsKey(dispName)) {
                                val modMs = if (diskFile.exists()) diskFile.lastModified() else modSec * 1000L
                                val finalSize = if (diskFile.exists() && diskFile.length() > 0L) diskFile.length() else sizeVal
                                fileMap[dispName] = ManagedFileItem(
                                    diskFile, dispName, false, modMs, finalSize, 0, itemUri,
                                    formatDateTime(modMs), formatFileSize(finalSize),
                                    dispName.substringAfterLast('.', "").lowercase(Locale.US)
                                )
                            } else if (fileMap[dispName]?.contentUri == null && itemUri != null) {
                                val prev = fileMap[dispName]!!
                                fileMap[dispName] = prev.copy(contentUri = itemUri)
                            }
                        } else {
                            // 位于当前目录的某一级子目录中，推断出直接子目录名
                            val firstSeg = restAfterCurrent.substringBefore('/')
                            if (firstSeg.isNotEmpty() && firstSeg != TRASH_DIR_NAME) {
                                val subDirFile = File(targetDir, firstSeg)
                                val set = subDirChildSets.getOrPut(firstSeg) { HashSet() }
                                set.add(restAfterCurrent.substringAfter('/') + "/" + dispName)
                                if (!dirMap.containsKey(firstSeg)) {
                                    val modMs = if (subDirFile.exists()) subDirFile.lastModified() else modSec * 1000L
                                    dirMap[firstSeg] = ManagedFileItem(
                                        subDirFile,
                                        firstSeg,
                                        true,
                                        modMs,
                                        0L,
                                        set.size,
                                        null,
                                        formatDateTime(modMs),
                                        "${set.size} 项",
                                        ""
                                    )
                                }
                            }
                        }
                    }
                }
            } catch (_: Exception) {
            }
        }

        // 更新由 MediaStore 推断出的子目录项目数
        for ((dirName, children) in subDirChildSets) {
            val existing = dirMap[dirName]
            if (existing != null && existing.childCount == 0 && children.isNotEmpty()) {
                dirMap[dirName] = existing.copy(
                    childCount = children.size,
                    formattedSize = "${children.size} 项"
                )
            }
        }
    }

    private fun buildComparator(sortColumn: Int, sortOrder: Int): Comparator<ManagedFileItem>? {
        if (sortColumn == SORT_COL_NONE || sortOrder == SORT_ORDER_NONE) return null
        val asc = (sortOrder == SORT_ORDER_ASC)
        return Comparator { a, b ->
            val cmp = when (sortColumn) {
                SORT_COL_NAME -> naturalCompare(a.name, b.name)
                SORT_COL_DATE -> a.lastModifiedMs.compareTo(b.lastModifiedMs)
                SORT_COL_SIZE -> {
                    if (a.isDirectory && b.isDirectory) {
                        a.childCount.compareTo(b.childCount)
                    } else {
                        a.byteSize.compareTo(b.byteSize)
                    }
                }
                else -> 0
            }
            if (asc) cmp else -cmp
        }
    }

    fun renameItem(item: ManagedFileItem, newNameRaw: String): Result<File> {
        val newName = newNameRaw.trim()
        if (newName.isEmpty()) return Result.failure(IllegalArgumentException("名称不能为空"))
        if (newName == "." || newName == ".." || newName.contains('/') || newName.contains('\\')) {
            return Result.failure(IllegalArgumentException("名称不能包含斜杠或非法字符"))
        }
        if (newName == item.name) {
            return Result.success(item.file)
        }
        if (!hasAllFilesAccess() && !item.file.canWrite()) {
            return Result.failure(IllegalStateException("无写入权限，请先在页面顶部开启「所有文件访问权限」"))
        }
        val parent = item.file.parentFile ?: return Result.failure(IllegalStateException("无法获取父目录"))
        val dest = File(parent, newName)
        if (dest.exists()) {
            return Result.failure(IllegalStateException("当前目录已存在同名文件或文件夹"))
        }
        return if (item.file.renameTo(dest)) {
            Result.success(dest)
        } else {
            Result.failure(IllegalStateException("重命名失败，请检查文件是否被占用或是否已授予所有文件访问权限"))
        }
    }

    @Synchronized
    fun moveToTrash(context: Context, items: List<ManagedFileItem>): Int {
        if (items.isEmpty()) return 0
        val rootDir = getRootDir(context)
        val trashDir = getTrashDir(context)
        val manifest = loadManifestLocked(context).toMutableList()
        var movedCount = 0

        for (item in items) {
            if (!item.file.exists()) continue
            val relPath = getRelativePath(rootDir, item.file)
            val trashId = UUID.randomUUID().toString()
            val slotDir = File(trashDir, trashId)
            if (!slotDir.exists() && !slotDir.mkdirs()) continue

            val dest = File(slotDir, item.name)
            val sizeBytes = calculateTotalSize(item.file)
            val isDir = item.file.isDirectory
            val ok = moveFileOrDir(item.file, dest)
            if (ok) {
                val nowMs = System.currentTimeMillis()
                manifest.add(
                    0,
                    TrashFileItem(
                        trashId = trashId,
                        name = item.name,
                        originalRelativePath = relPath,
                        isDirectory = isDir,
                        deletedAtMs = nowMs,
                        byteSize = sizeBytes,
                        formattedDate = formatDateTime(nowMs),
                        formattedSize = formatFileSize(sizeBytes),
                        extLower = if (isDir) "" else item.name.substringAfterLast('.', "").lowercase(Locale.US)
                    )
                )
                movedCount++
            } else {
                slotDir.deleteRecursively()
            }
        }
        saveManifestLocked(context, manifest)
        return movedCount
    }

    @Synchronized
    fun listTrash(context: Context, sortColumn: Int, sortOrder: Int): List<TrashFileItem> {
        val manifest = loadManifestLocked(context)
        val trashDir = getTrashDir(context)
        val valid = manifest.filter { File(File(trashDir, it.trashId), it.name).exists() }
        if (valid.size != manifest.size) {
            saveManifestLocked(context, valid)
        }
        if (sortColumn == SORT_COL_NONE || sortOrder == SORT_ORDER_NONE) {
            return valid
        }
        val asc = (sortOrder == SORT_ORDER_ASC)
        return valid.sortedWith { a, b ->
            val cmp = when (sortColumn) {
                SORT_COL_NAME -> naturalCompare(a.name, b.name)
                SORT_COL_DATE -> a.deletedAtMs.compareTo(b.deletedAtMs)
                SORT_COL_SIZE -> a.byteSize.compareTo(b.byteSize)
                else -> 0
            }
            if (asc) cmp else -cmp
        }
    }

    /**
     * 还原回收站项目到原始相对路径：
     * - 若子目录不存在，自动创建
     * - 若路径中有同名普通文件占用目录位置，或目标已存在同名文件/目录，提示冲突并停止还原
     */
    @Synchronized
    fun restoreFromTrash(context: Context, itemsToRestore: List<TrashFileItem>): Result<Int> {
        if (itemsToRestore.isEmpty()) return Result.success(0)
        val rootDir = getRootDir(context)
        val trashDir = getTrashDir(context)
        val manifest = loadManifestLocked(context).toMutableList()
        var restored = 0

        for (item in itemsToRestore) {
            val slotDir = File(trashDir, item.trashId)
            val srcFile = File(slotDir, item.name)
            if (!srcFile.exists()) {
                manifest.removeAll { it.trashId == item.trashId }
                continue
            }

            val segments = item.originalRelativePath
                .split('/')
                .filter { it.isNotEmpty() && it != "." && it != ".." }
            if (segments.isEmpty()) {
                saveManifestLocked(context, manifest)
                return Result.failure(IllegalStateException("无法还原「${item.name}」：原始路径无效"))
            }

            // 逐级检查并创建父目录，若发现同名普通文件占用目录名则报错中止
            var cursor = rootDir
            for (i in 0 until segments.size - 1) {
                val nextDir = File(cursor, segments[i])
                if (nextDir.exists()) {
                    if (!nextDir.isDirectory) {
                        saveManifestLocked(context, manifest)
                        return Result.failure(
                            IllegalStateException("路径冲突：同名文件「${segments[i]}」占用了目录路径，已停止还原「${item.name}」")
                        )
                    }
                } else {
                    if (!nextDir.mkdir()) {
                        saveManifestLocked(context, manifest)
                        return Result.failure(
                            IllegalStateException("创建目录「${segments[i]}」失败，已停止还原「${item.name}」")
                        )
                    }
                }
                cursor = nextDir
            }

            val destTarget = File(cursor, segments.last())
            if (destTarget.exists()) {
                saveManifestLocked(context, manifest)
                return Result.failure(
                    IllegalStateException("还原冲突：目标位置已存在同名${if (destTarget.isDirectory) "文件夹" else "文件"}「${destTarget.name}」，已停止还原")
                )
            }

            if (moveFileOrDir(srcFile, destTarget)) {
                slotDir.deleteRecursively()
                manifest.removeAll { it.trashId == item.trashId }
                restored++
            } else {
                saveManifestLocked(context, manifest)
                return Result.failure(IllegalStateException("还原「${item.name}」失败，请检查存储权限"))
            }
        }

        saveManifestLocked(context, manifest)
        return Result.success(restored)
    }

    @Synchronized
    fun deletePermanently(context: Context, itemsToDelete: List<TrashFileItem>): Int {
        if (itemsToDelete.isEmpty()) return 0
        val trashDir = getTrashDir(context)
        val manifest = loadManifestLocked(context).toMutableList()
        var deleted = 0

        for (item in itemsToDelete) {
            val slotDir = File(trashDir, item.trashId)
            if (slotDir.exists()) {
                slotDir.deleteRecursively()
            }
            if (manifest.removeAll { it.trashId == item.trashId }) {
                deleted++
            }
        }
        saveManifestLocked(context, manifest)
        return deleted
    }

    @Synchronized
    fun emptyTrash(context: Context) {
        val trashDir = getTrashDir(context)
        trashDir.listFiles()?.forEach { it.deleteRecursively() }
        saveManifestLocked(context, emptyList())
    }

    private fun loadManifestLocked(context: Context): List<TrashFileItem> {
        val mf = getManifestFile(context)
        if (!mf.exists()) return emptyList()
        return try {
            val arr = JSONArray(mf.readText(Charsets.UTF_8))
            val out = ArrayList<TrashFileItem>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.getJSONObject(i)
                val name = obj.getString("name")
                val isDir = obj.optBoolean("isDirectory", false)
                val delMs = obj.optLong("deletedAtMs", 0L)
                val sz = obj.optLong("byteSize", 0L)
                out.add(
                    TrashFileItem(
                        trashId = obj.getString("trashId"),
                        name = name,
                        originalRelativePath = obj.getString("originalRelativePath"),
                        isDirectory = isDir,
                        deletedAtMs = delMs,
                        byteSize = sz,
                        formattedDate = formatDateTime(delMs),
                        formattedSize = formatFileSize(sz),
                        extLower = if (isDir) "" else name.substringAfterLast('.', "").lowercase(Locale.US)
                    )
                )
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun saveManifestLocked(context: Context, items: List<TrashFileItem>) {
        val mf = getManifestFile(context)
        val arr = JSONArray()
        for (item in items) {
            val obj = JSONObject().apply {
                put("trashId", item.trashId)
                put("name", item.name)
                put("originalRelativePath", item.originalRelativePath)
                put("isDirectory", item.isDirectory)
                put("deletedAtMs", item.deletedAtMs)
                put("byteSize", item.byteSize)
            }
            arr.put(obj)
        }
        mf.writeText(arr.toString(), Charsets.UTF_8)
    }

    private fun moveFileOrDir(src: File, dst: File): Boolean {
        if (src.renameTo(dst)) return true
        return try {
            if (src.isDirectory) {
                src.copyRecursively(dst, overwrite = false)
                src.deleteRecursively()
            } else {
                src.copyTo(dst, overwrite = false)
                src.delete()
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun calculateTotalSize(file: File): Long {
        if (!file.exists()) return 0L
        if (!file.isDirectory) return file.length()
        var sum = 0L
        file.listFiles()?.forEach { sum += calculateTotalSize(it) }
        return sum
    }

    fun formatFileSize(bytes: Long): String {
        if (bytes < 1024L) return "$bytes B"
        val kb = bytes / 1024.0
        if (kb < 1024.0) return String.format(Locale.US, "%.1f KB", kb)
        val mb = kb / 1024.0
        if (mb < 1024.0) return String.format(Locale.US, "%.2f MB", mb)
        val gb = mb / 1024.0
        return String.format(Locale.US, "%.2f GB", gb)
    }

    fun formatDateTime(tsMs: Long): String {
        val fmt = threadLocalDateFormat.get() ?: SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault())
        return fmt.format(Date(tsMs))
    }

    // Filza 风格自然文件名排序（支持数字大小自然顺序与中文拼音/Unicode）
    fun naturalCompare(s1: String, s2: String): Int {
        val len1 = s1.length
        val len2 = s2.length
        var i = 0
        var j = 0
        while (i < len1 && j < len2) {
            val c1 = s1[i].lowercaseChar()
            val c2 = s2[j].lowercaseChar()
            if (c1 in '0'..'9' && c2 in '0'..'9') {
                var end1 = i
                while (end1 < len1 && s1[end1] in '0'..'9') end1++
                var end2 = j
                while (end2 < len2 && s2[end2] in '0'..'9') end2++

                var start1 = i
                while (start1 < end1 && s1[start1] == '0') start1++
                var start2 = j
                while (start2 < end2 && s2[start2] == '0') start2++

                val digits1 = end1 - start1
                val digits2 = end2 - start2
                if (digits1 != digits2) return digits1.compareTo(digits2)
                for (k in 0 until digits1) {
                    val d1 = s1[start1 + k]
                    val d2 = s2[start2 + k]
                    if (d1 != d2) return d1.compareTo(d2)
                }
                i = end1
                j = end2
            } else {
                if (c1 != c2) return c1.compareTo(c2)
                i++
                j++
            }
        }
        return len1.compareTo(len2)
    }
}
