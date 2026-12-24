package com.souljalazian.lotus_player

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Handles saving downloaded MP3 audio files into the dedicated
 * Lotus Player public Download directory (`Download/Lotus Player/music`) using
 * Scoped Storage (Android 10+) and legacy external public directories (Android 9
 * and below), followed by MediaScanner indexing so Vault & Files see them immediately.
 */
class LotusDownloadStorageHelper private constructor(
    private val appContext: Context
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "LotusDownloadStorage"
        private const val CHANNEL_NAME = "com.souljalazian.lotus_player/youtube_storage"
        private const val SUBDIR_MUSIC = "Lotus Player/music"
        private const val LEGACY_SUBDIR_VIDEOS = "Lotus Player/videos"
        private const val LEGACY_SUBDIR_VIDEOS_CAP = "Lotus Player/Videos"

        fun registerWith(
            messenger: BinaryMessenger,
            context: Context
        ): LotusDownloadStorageHelper {
            val helper = LotusDownloadStorageHelper(context.applicationContext)
            MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler(helper)
            return helper
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "LotusDownloadStorageWorker").apply {
            isDaemon = true
            priority = Thread.NORM_PRIORITY
        }
    }

    @Volatile
    private var isDisposed = false

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ensureLotusFolders" -> {
                ioExecutor.execute {
                    val info = ensureLotusDirectories()
                    deliverResult(result) { it.success(info) }
                }
            }

            "saveToPublicDownloads" -> {
                val sourcePath = call.argument<String>("sourceFilePath")?.trim().orEmpty()
                val fileName = call.argument<String>("fileName")?.trim().orEmpty()
                val isAudio = call.argument<Boolean>("isAudio") ?: true
                val mimeType = call.argument<String>("mimeType")?.trim()

                if (sourcePath.isEmpty() || fileName.isEmpty()) {
                    result.error("INVALID_ARGS", "sourceFilePath and fileName are required", null)
                    return
                }

                val sourceFile = File(sourcePath)
                if (!sourceFile.exists() || !sourceFile.isFile) {
                    result.error("SOURCE_NOT_FOUND", "Temporary file missing: $sourcePath", null)
                    return
                }

                ioExecutor.execute {
                    try {
                        val saved = saveFileToDownloads(
                            sourceFile = sourceFile,
                            rawFileName = fileName,
                            isAudio = isAudio,
                            explicitMimeType = mimeType
                        )
                        deliverResult(result) { it.success(saved) }
                    } catch (e: Exception) {
                        Log.e(TAG, "saveToPublicDownloads failed: ${e.message}", e)
                        deliverResult(result) {
                            it.error("SAVE_FAILED", e.message ?: "Failed to save download", null)
                        }
                    }
                }
            }

            "logError" -> {
                val tag = call.argument<String>("tag")?.takeIf { it.isNotBlank() } ?: "LOTUS_403"
                val message = call.argument<String>("message").orEmpty()
                if (message.isNotEmpty()) {
                    Log.e(tag, message)
                }
                result.success(true)
            }

            else -> result.notImplemented()
        }
    }

    private fun ensureLotusDirectories(): Map<String, Any> {
        val downloadsDir =
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        val musicDir = File(downloadsDir, SUBDIR_MUSIC)

        var musicReady = musicDir.exists()
        if (!musicReady) {
            musicReady = try {
                musicDir.mkdirs() || musicDir.exists()
            } catch (_: Exception) {
                false
            }
        }

        // Clean up legacy empty "Videos" folder inside Lotus Player directories if previously created.
        deleteDirectoryIfEmpty(File(downloadsDir, LEGACY_SUBDIR_VIDEOS))
        deleteDirectoryIfEmpty(File(downloadsDir, LEGACY_SUBDIR_VIDEOS_CAP))
        try {
            @Suppress("DEPRECATION")
            val rootStorage = Environment.getExternalStorageDirectory()
            if (rootStorage != null) {
                deleteDirectoryIfEmpty(File(rootStorage, LEGACY_SUBDIR_VIDEOS))
                deleteDirectoryIfEmpty(File(rootStorage, LEGACY_SUBDIR_VIDEOS_CAP))
            }
        } catch (_: Exception) {}

        return mapOf(
            "musicPath" to musicDir.absolutePath,
            "musicReady" to musicReady
        )
    }

    private fun deleteDirectoryIfEmpty(dir: File) {
        try {
            if (dir.exists() && dir.isDirectory) {
                val children = dir.listFiles()
                if (children != null && children.isEmpty()) {
                    dir.delete()
                }
            }
        } catch (_: Exception) {}
    }

    private fun saveFileToDownloads(
        sourceFile: File,
        rawFileName: String,
        @Suppress("UNUSED_PARAMETER") isAudio: Boolean,
        explicitMimeType: String?
    ): Map<String, Any?> {
        val mimeType = explicitMimeType?.takeIf { it.isNotEmpty() } ?: "audio/mpeg"
        val relativeSubdir = SUBDIR_MUSIC

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            return saveWithMediaStoreDownloads(
                sourceFile = sourceFile,
                fileName = rawFileName,
                relativeSubdir = relativeSubdir,
                mimeType = mimeType
            )
        }

        return saveWithLegacyPublicDirectory(
            sourceFile = sourceFile,
            rawFileName = rawFileName,
            relativeSubdir = relativeSubdir,
            mimeType = mimeType
        )
    }

    private fun saveWithMediaStoreDownloads(
        sourceFile: File,
        fileName: String,
        relativeSubdir: String,
        mimeType: String
    ): Map<String, Any?> {
        val resolver = appContext.contentResolver
        val downloadsCollection: Uri =
            MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val relativePath = "${Environment.DIRECTORY_DOWNLOADS}/$relativeSubdir"

        // Ensure directory also exists on filesystem if accessible
        val expectedDir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
            relativeSubdir
        )
        try {
            if (!expectedDir.exists()) expectedDir.mkdirs()
        } catch (_: Exception) {}

        val uniqueName = resolveUniqueFileName(expectedDir, fileName)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, uniqueName)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }

        val itemUri = resolver.insert(downloadsCollection, values)
            ?: throw IllegalStateException("MediaStore.Downloads.insert returned null")

        try {
            resolver.openOutputStream(itemUri, "w")?.use { output ->
                FileInputStream(sourceFile).use { input ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = input.read(buffer)
                        if (read <= 0) break
                        output.write(buffer, 0, read)
                    }
                    output.flush()
                }
            } ?: throw IllegalStateException("Could not open MediaStore output stream for $itemUri")

            val publishValues = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            resolver.update(itemUri, publishValues, null, null)
        } catch (e: Exception) {
            try {
                resolver.delete(itemUri, null, null)
            } catch (_: Exception) {}
            throw e
        }

        val resolvedPath = queryRealPathForUri(itemUri)
            ?: File(expectedDir, uniqueName).absolutePath

        scanPathSync(resolvedPath, mimeType)

        return mapOf(
            "success" to true,
            "savedPath" to resolvedPath,
            "uri" to itemUri.toString(),
            "fileName" to uniqueName
        )
    }

    @Suppress("DEPRECATION")
    private fun saveWithLegacyPublicDirectory(
        sourceFile: File,
        rawFileName: String,
        relativeSubdir: String,
        mimeType: String
    ): Map<String, Any?> {
        val downloadsRoot =
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        val targetDir = File(downloadsRoot, relativeSubdir)
        if (!targetDir.exists() && !targetDir.mkdirs()) {
            throw IllegalStateException("Could not create folder: ${targetDir.absolutePath}")
        }

        val uniqueName = resolveUniqueFileName(targetDir, rawFileName)
        val destFile = File(targetDir, uniqueName)

        FileInputStream(sourceFile).use { input ->
            FileOutputStream(destFile).use { output ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        }

        val scannedUri = scanPathSync(destFile.absolutePath, mimeType)

        return mapOf(
            "success" to true,
            "savedPath" to destFile.absolutePath,
            "uri" to scannedUri?.toString(),
            "fileName" to uniqueName
        )
    }

    private fun resolveUniqueFileName(directory: File, requestedName: String): String {
        val dotIdx = requestedName.lastIndexOf('.')
        val base = if (dotIdx > 0) requestedName.substring(0, dotIdx) else requestedName
        val ext = if (dotIdx > 0) requestedName.substring(dotIdx) else ""

        if (!File(directory, requestedName).exists()) {
            return requestedName
        }
        var counter = 1
        while (counter < 1000) {
            val candidate = "$base ($counter)$ext"
            if (!File(directory, candidate).exists()) {
                return candidate
            }
            counter++
        }
        return "${base}_${System.currentTimeMillis()}$ext"
    }

    @Suppress("DEPRECATION")
    private fun queryRealPathForUri(uri: Uri): String? {
        return try {
            appContext.contentResolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DATA),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val col = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    if (col >= 0) cursor.getString(col) else null
                } else {
                    null
                }
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun scanPathSync(filePath: String, mimeType: String): Uri? {
        var resultUri: Uri? = null
        val latch = CountDownLatch(1)
        try {
            MediaScannerConnection.scanFile(
                appContext,
                arrayOf(filePath),
                arrayOf(mimeType)
            ) { _, uri ->
                resultUri = uri
                latch.countDown()
            }
            latch.await(3, TimeUnit.SECONDS)
        } catch (e: Exception) {
            Log.w(TAG, "scanPathSync notice for $filePath: ${e.message}")
        }
        return resultUri
    }

    private inline fun deliverResult(
        result: MethodChannel.Result,
        crossinline block: (MethodChannel.Result) -> Unit
    ) {
        if (isDisposed) return
        mainHandler.post {
            if (!isDisposed) {
                try {
                    block(result)
                } catch (e: Exception) {
                    Log.w(TAG, "deliverResult notice: ${e.message}")
                }
            }
        }
    }

    fun dispose() {
        isDisposed = true
        try {
            ioExecutor.shutdownNow()
        } catch (_: Exception) {}
    }
}
