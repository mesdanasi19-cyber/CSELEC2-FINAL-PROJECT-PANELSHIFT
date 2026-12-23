package com.example.panelshift // <-- Keep your existing package name here

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.os.Bundle
import kotlin.system.exitProcess
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.zip.CRC32
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "panelshift/saf_picker"

        // Anti-tamper verification constants
        private const val EXPECTED_CERT_SHA256 = "044B4760FCA19BFAA62E8F2DE3C0BB054248DA25D61E5AC5398D6E89B393BA4D"
        private const val EXPECTED_PACKAGE = "com.mesdanasi.panelshift"
        private const val REQ_PICK_COMIC = 4109
        private const val REQ_PICK_FOLDER = 4110
        private const val REQ_PICK_ZIP_PARENT = 4111
        private const val REQ_PICK_WATCH = 4112
        private const val REQ_PICK_AUDIO = 4113
        private const val REQ_PICK_IMAGE = 4114
        private const val REQ_PICK_IMAGE_URI = 4115

        // Watch folder (automatic imports)
        private const val WATCH_INITIAL_URI =
            "content://com.android.externalstorage.documents/document/primary%3ADownload"
        private const val WATCH_PREFS = "panelshift_watch"
        private const val WATCH_PREF_TREE_URI = "treeUri"
        private val WATCH_COMIC_EXTENSIONS = setOf("cbz", "cbr", "rar")
        private val WATCH_PARTIAL_EXTENSIONS = setOf("crdownload", "part", "tmp")

        // A .zip modified less than this long ago may still be being written
        // (browser / file-manager copy): it is left for a later pass.
        private const val WATCH_ZIP_SETTLE_MS = 3_000L
        // A .zip with no end-of-archive record is treated as "still copying"
        // for this long, and as broken afterwards.
        private const val WATCH_ZIP_INCOMPLETE_GRACE_MS = 60_000L
        private const val ZIP_END_RECORD_MAX_BYTES = 65_557L // 64 KB comment + 22 byte record

        // Folder import: how deep sub-folders are scanned, and the copy buffer
        // used when streaming one document into cache/file_picker/ (only done
        // on demand now, to stage a .cbr/.rar for extraction).
        private const val MAX_SCAN_DEPTH = 8
        private const val COPY_BUFFER_BYTES = 64 * 1024

        // Comic identity = MD5 of the first 64 KB + byte size (must match
        // ComicIdentity.fromFile on the Dart side).
        private const val FINGERPRINT_BYTES = 64 * 1024

        private val COMIC_EXTENSIONS = setOf("cbz", "zip", "cbr", "rar")
        private val UNSAFE_NAME_CHARS = Regex("[\\\\/:*?\"<>|]")

        // .zip import
        private const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"
        private const val ZIP_ENTRY_MIME = "application/octet-stream"

        // Image-only folders are packed into a truly STORED .cbz. A STORED
        // entry needs its CRC and size before it is written, so one page is
        // held in memory; a page above this size is written with level-0
        // deflate instead (still no compression, still streamed).
        private const val MAX_STORED_ENTRY_BYTES = 8 * 1024 * 1024

        private val PAGE_IMAGE_EXTENSIONS = setOf("jpg", "jpeg", "png", "webp")
        private val IGNORED_ZIP_DIRECTORIES = setOf(
            "__macosx", ".spotlight-v100", ".trashes", "\$recycle.bin", "system volume information"
        )
        private val IGNORED_ZIP_FILES = setOf("thumbs.db", "ehthumbs.db", "desktop.ini", ".ds_store")
    }

    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingFolderRecursive: Boolean = true
    private var pendingWatchResult: MethodChannel.Result? = null

    private var pendingAudioResult: MethodChannel.Result? = null
    private var pendingImageResult: MethodChannel.Result? = null
    private var pendingImageUriResult: MethodChannel.Result? = null

    // Watch folder: the channel is kept so the ContentObserver can call into Dart.
    private var methodChannel: MethodChannel? = null
    private var watchObserver: ContentObserver? = null

    // One watch scan at a time (a scan may also extract .zip files).
    private val watchScanLock = Any()

    // .zip files that were tried and produced nothing usable (or could not be
    // removed), keyed "docId|size|lastModified", so they are not retried on
    // every scan. Guarded by [watchScanLock]; cleared when the process ends.
    private val failedWatchZips = HashSet<String>()

    // Every SAF read/stat/hash runs here, never on the main (UI) thread.
    private val ioExecutor: ExecutorService = Executors.newFixedThreadPool(4)

    /**
     * Runs [block] on [ioExecutor] and delivers its value (or an error) to
     * [result] on the main thread, as MethodChannel requires.
     */
    private fun <T> runIo(result: MethodChannel.Result, errorCode: String, block: () -> T) {
        try {
            ioExecutor.execute {
                try {
                    val value = block()
                    runOnUiThread { result.success(value) }
                } catch (e: Exception) {
                    runOnUiThread { result.error(errorCode, e.message, null) }
                }
            }
        } catch (e: RejectedExecutionException) {
            result.error(errorCode, "Activity is shutting down.", null)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val isDebuggable = (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (!isDebuggable && !isAppAuthentic()) {
            finishAffinity()
            exitProcess(0)
        }
    }

    private fun isAppAuthentic(): Boolean {
        if (packageName != EXPECTED_PACKAGE) return false

        return try {
            val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.GET_SIGNING_CERTIFICATES
                ).signingInfo?.apkContentsSigners
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.GET_SIGNATURES
                ).signatures
            }

            val certBytes = signatures?.firstOrNull()?.toByteArray() ?: return false
            val digest = MessageDigest.getInstance("SHA-256").digest(certBytes)
            val currentSha256 = digest.joinToString("") { "%02X".format(it) }

            currentSha256.equals(EXPECTED_CERT_SHA256, ignoreCase = true)
        } catch (e: Exception) {
            false
        }
    }

    override fun onResume() {
        super.onResume()
        // The observer dies with the activity; bring it back whenever a watched
        // folder is persisted and Android still honours its grant.
        resumeWatchingPersistedFolder()
    }

    override fun onDestroy() {
        stopWatchingTree()
        ioExecutor.shutdown()
        val params = window.attributes
        params.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        window.attributes = params
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel = channel
        channel
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickComic" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        pendingPickResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_COMIC)
                    }

                    "pickAudio" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null || pendingAudioResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        pendingAudioResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "audio/*"
                            putExtra(
                                Intent.EXTRA_MIME_TYPES,
                                arrayOf("audio/mpeg", "audio/wav", "audio/x-wav", "audio/mp4", "audio/m4a", "audio/aac")
                            )
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_AUDIO)
                    }

                    "pickImage" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null || pendingAudioResult != null ||
                            pendingImageResult != null || pendingImageUriResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        pendingImageResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "image/*"
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_IMAGE)
                    }

                    // Zero-copy image picker for shelf decor PNGs and frame photos:
                    // persists read access and returns URI + metadata only (never copies).
                    "pickImageUri" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null || pendingAudioResult != null ||
                            pendingImageResult != null || pendingImageUriResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        val mimeTypes = call.argument<List<*>>("mimeTypes")
                            ?.filterIsInstance<String>()
                            ?.filter { it.isNotBlank() }
                            ?: emptyList()
                        pendingImageUriResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            when {
                                mimeTypes.size == 1 -> type = mimeTypes.first()
                                mimeTypes.size > 1 -> {
                                    type = "image/*"
                                    putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes.toTypedArray())
                                }
                                else -> type = "image/*"
                            }
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_IMAGE_URI)
                    }

                    // Decodes and downsamples a content:// image in memory without
                    // writing anything to app storage. Keeps transparency as PNG;
                    // encodes opaque frame photos as compact JPEG with EXIF rotation.
                    "readImageScaled" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.error("BAD_ARGS", "Missing image uri.", null)
                            return@setMethodCallHandler
                        }
                        val maxSize = call.argument<Number>("maxSize")?.toInt() ?: 1024
                        val preserveAlpha = call.argument<Boolean>("preserveAlpha") ?: false
                        val quality = call.argument<Number>("quality")?.toInt() ?: 85
                        runIo(result, "READ_IMAGE_FAILED") {
                            decodeSampledImage(Uri.parse(uriString), maxSize, preserveAlpha, quality)
                        }
                    }

                    // Releases a single-file read grant when no decor placement uses it anymore.
                    // Never touches folder (tree) grants used by imported comic folders.
                    "releaseUriPermission" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        val uri = Uri.parse(uriString)
                        if (uri.pathSegments.contains("tree")) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        val released = try {
                            contentResolver.releasePersistableUriPermission(
                                uri,
                                Intent.FLAG_GRANT_READ_URI_PERMISSION
                            )
                            true
                        } catch (_: Exception) {
                            false
                        }
                        result.success(released)
                    }

                    // Folder import, step 1: let the user pick a folder and
                    // return only the *list* of matching child documents
                    // (uri / name / size). Nothing is copied here.
                    "pickComicFolder" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        pendingFolderRecursive = call.argument<Boolean>("recursive") ?: true
                        pendingFolderResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(intent, REQ_PICK_FOLDER)
                        } catch (e: ActivityNotFoundException) {
                            pendingFolderResult = null
                            result.error(
                                "NO_FOLDER_PICKER",
                                "This device has no folder picker.",
                                null
                            )
                        }
                    }

                    // On-demand staging helper: stream ONE document into
                    // cache/file_picker/. Dart uses it ONLY to extract
                    // .cbr/.rar archives (the RAR plugin needs a POSIX path)
                    // and deletes the copy right after extraction.
                    "copyDocumentToCache" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.error("BAD_ARGS", "Missing document uri.", null)
                            return@setMethodCallHandler
                        }
                        val name = call.argument<String>("name")
                        Thread {
                            try {
                                val outFile = copyUriToPickerCache(Uri.parse(uriString), name)
                                runOnUiThread { result.success(outFile.absolutePath) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("COPY_FAILED", e.message, null) }
                            }
                        }.start()
                    }

                    // Opens the document, hashes at most its first 64 KB (MD5,
                    // lowercase hex) and reports name + size. Never copies.
                    "statAndHashUri" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.success(mapOf("exists" to false))
                            return@setMethodCallHandler
                        }
                        runIo(result, "STAT_FAILED") { statAndHash(Uri.parse(uriString)) }
                    }

                    "existsUri" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        runIo(result, "EXISTS_FAILED") { isUriReadable(Uri.parse(uriString)) }
                    }

                    // Random-access read: up to [length] bytes starting at [offset].
                    "readUriRange" -> {
                        val uriString = call.argument<String>("uri")
                        val offset = call.argument<Number>("offset")?.toLong()
                        val length = call.argument<Number>("length")?.toInt()
                        if (uriString.isNullOrBlank() || offset == null || length == null ||
                            offset < 0 || length < 0
                        ) {
                            result.error("BAD_ARGS", "Missing or invalid uri/offset/length.", null)
                            return@setMethodCallHandler
                        }
                        runIo(result, "READ_FAILED") {
                            readUriRange(Uri.parse(uriString), offset, length)
                        }
                    }

                    // Encodes raw 8-bit RGBA pixels (row-major, [width] x [height])
                    // as a JPEG. Used for the small library cover thumbnails.
                    "compressThumbnail" -> {
                        val rgba = call.argument<ByteArray>("rgba")
                        val width = call.argument<Number>("width")?.toInt()
                        val height = call.argument<Number>("height")?.toInt()
                        val quality = call.argument<Number>("quality")?.toInt() ?: 82
                        runIo(result, "COMPRESS_FAILED") {
                            if (rgba == null) {
                                throw IllegalArgumentException("Missing rgba pixels.")
                            }
                            if (width == null || width <= 0 || height == null || height <= 0) {
                                throw IllegalArgumentException("Invalid width/height.")
                            }
                            if (rgba.size.toLong() < width.toLong() * height.toLong() * 4L) {
                                throw IllegalArgumentException("rgba is smaller than width * height * 4.")
                            }
                            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                            try {
                                bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(rgba))
                                val out = ByteArrayOutputStream()
                                bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(1, 100), out)
                                out.toByteArray()
                            } finally {
                                bitmap.recycle()
                            }
                        }
                    }

                    "deleteUri" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        result.success(deleteDocumentUri(Uri.parse(uriString)))
                    }

                    // .zip import: extract next to the original .zip, then
                    // delete it. Reply shape matches pickComicFolder.
                    "extractZipToOriginalFolder" -> {
                        val uriString = call.argument<String>("uri")
                        if (uriString.isNullOrBlank()) {
                            result.error("BAD_ARGS", "Missing .zip uri.", null)
                            return@setMethodCallHandler
                        }
                        val busy = synchronized(zipGate) {
                            if (zipImportRunning || pendingPickResult != null ||
                                pendingFolderResult != null || pendingWatchResult != null
                            ) {
                                true
                            } else {
                                zipImportRunning = true
                                false
                            }
                        }
                        if (busy) {
                            result.error("BUSY", "Another import is already in progress.", null)
                            return@setMethodCallHandler
                        }
                        beginZipImport(Uri.parse(uriString), result)
                    }

                    // Watch folder, step 1: pick (and persist) the folder to watch.
                    // Reply: {treeUri, folderName}, or null when cancelled.
                    "pickWatchFolder" -> {
                        if (pendingPickResult != null || pendingFolderResult != null ||
                            pendingWatchResult != null
                        ) {
                            result.error("BUSY", "File picker is already open.", null)
                            return@setMethodCallHandler
                        }
                        pendingWatchResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                putExtra(
                                    DocumentsContract.EXTRA_INITIAL_URI,
                                    Uri.parse(WATCH_INITIAL_URI)
                                )
                            }
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(intent, REQ_PICK_WATCH)
                        } catch (e: ActivityNotFoundException) {
                            pendingWatchResult = null
                            result.error(
                                "NO_FOLDER_PICKER",
                                "This device has no folder picker.",
                                null
                            )
                        }
                    }

                    // (Re)register the live observer for an already persisted
                    // folder, e.g. at app start. true when the observer is on.
                    "startWatchingFolder" -> {
                        val treeString = call.argument<String>("treeUri")
                        if (treeString.isNullOrBlank()) {
                            result.error("BAD_ARGS", "Missing treeUri.", null)
                            return@setMethodCallHandler
                        }
                        val treeUri = Uri.parse(treeString)
                        if (!hasPersistedTreeGrant(treeUri)) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        val started = startWatchingTree(treeUri)
                        if (started) rememberWatchedTree(treeUri)
                        result.success(started)
                    }

                    "stopWatchingFolder" -> {
                        stopWatchingTree()
                        forgetWatchedTree()
                        result.success(true)
                    }

                    // Incremental scan of the watched tree (see scanWatchFolder).
                    "scanWatchFolder" -> {
                        val treeString = call.argument<String>("treeUri")
                        if (treeString.isNullOrBlank()) {
                            result.error("BAD_ARGS", "Missing treeUri.", null)
                            return@setMethodCallHandler
                        }
                        val treeUri = Uri.parse(treeString)
                        val known = parseKnownDocs(call.argument<Any>("knownDocs"))
                        try {
                            ioExecutor.execute {
                                try {
                                    val reply = scanWatchFolder(treeUri, known)
                                    runOnUiThread { result.success(reply) }
                                } catch (e: WatchAccessException) {
                                    runOnUiThread {
                                        result.error("WATCH_ACCESS_LOST", e.message, null)
                                    }
                                } catch (e: Exception) {
                                    runOnUiThread { result.error("SCAN_FAILED", e.message, null) }
                                }
                            }
                        } catch (e: RejectedExecutionException) {
                            result.error("SCAN_FAILED", "Activity is shutting down.", null)
                        }
                    }
                    "getScreenBrightness" -> {
                        val current = window.attributes.screenBrightness
                        val value = if (current >= 0f) {
                            current.toDouble().coerceIn(0.0, 1.0)
                        } else {
                            val sys = Settings.System.getInt(
                                contentResolver,
                                Settings.System.SCREEN_BRIGHTNESS,
                                128
                            )
                            val maxSys = if (sys > 255) 4095.0 else 255.0
                            (sys / maxSys).coerceIn(0.01, 1.0)
                        }
                        result.success(value)
                    }

                    "setScreenBrightness" -> {
                        val brightness = call.argument<Number>("brightness")?.toDouble()
                        if (brightness == null) {
                            result.error("BAD_ARGS", "Missing brightness.", null)
                            return@setMethodCallHandler
                        }
                        val params = window.attributes
                        params.screenBrightness = if (brightness < 0.0) {
                            WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                        } else {
                            brightness.toFloat().coerceIn(0.01f, 1.0f)
                        }
                        window.attributes = params
                        result.success(true)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQ_PICK_COMIC -> handleComicPicked(resultCode, data)
            REQ_PICK_FOLDER -> handleFolderPicked(resultCode, data)
            REQ_PICK_ZIP_PARENT -> handleZipParentPicked(resultCode, data)
            REQ_PICK_WATCH -> handleWatchFolderPicked(resultCode, data)
            REQ_PICK_AUDIO -> handleAudioPicked(resultCode, data)
            REQ_PICK_IMAGE -> handleImagePicked(resultCode, data)
            REQ_PICK_IMAGE_URI -> handleImageUriPicked(resultCode, data)
        }
    }

    private fun handleImagePicked(resultCode: Int, data: Intent?) {
        val callback = pendingImageResult ?: return
        pendingImageResult = null

        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            callback.success(null)
            return
        }

        runIo(callback, "PICK_IMAGE_FAILED") {
            contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }
    }

    private fun handleImageUriPicked(resultCode: Int, data: Intent?) {
        val callback = pendingImageUriResult ?: return
        pendingImageUriResult = null

        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            callback.success(null)
            return
        }

        // Persist read access so decor PNGs and frame photos survive restarts without copying.
        val persisted = try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
            true
        } catch (_: SecurityException) {
            false
        }

        runIo(callback, "PICK_IMAGE_URI_FAILED") {
            val (name, size) = queryNameAndSize(uri)
            val (width, height, mimeType) = queryImageBounds(uri)
            mapOf(
                "uri" to uri.toString(),
                "fileName" to (name ?: uri.lastPathSegment ?: "image"),
                "size" to size,
                "width" to width,
                "height" to height,
                "mimeType" to (mimeType ?: ""),
                "persisted" to persisted
            )
        }
    }

    private fun queryImageBounds(uri: Uri): Triple<Int, Int, String?> {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use { input ->
            BitmapFactory.decodeStream(input, null, opts)
        }
        return Triple(maxOf(0, opts.outWidth), maxOf(0, opts.outHeight), opts.outMimeType)
    }

    private fun decodeSampledImage(
        uri: Uri,
        maxDim: Int,
        preserveAlpha: Boolean,
        quality: Int
    ): ByteArray? {
        val clampedMax = maxDim.coerceIn(64, 2048)
        val clampedQuality = quality.coerceIn(1, 100)
        val (origW, origH, mime) = queryImageBounds(uri)
        if (origW <= 0 || origH <= 0) return null

        // Already small PNG/WebP decor: stream raw bytes directly without re-encoding.
        val (_, reportedSize) = queryNameAndSize(uri)
        if (preserveAlpha &&
            origW <= clampedMax &&
            origH <= clampedMax &&
            (mime == "image/png" || mime == "image/webp") &&
            reportedSize in 1L..(4L * 1024L * 1024L)
        ) {
            return contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }

        val bitmap: Bitmap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val source = ImageDecoder.createSource(contentResolver, uri)
            ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.isMutableRequired = false
                val w = info.size.width
                val h = info.size.height
                val largest = maxOf(w, h)
                if (largest > clampedMax) {
                    val scale = clampedMax.toFloat() / largest.toFloat()
                    decoder.setTargetSize(
                        maxOf(1, (w * scale).toInt()),
                        maxOf(1, (h * scale).toInt())
                    )
                }
            }
        } else {
            var sample = 1
            val largest = maxOf(origW, origH)
            while (largest / (sample * 2) >= clampedMax) {
                sample *= 2
            }
            val decodeOpts = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = if (preserveAlpha) {
                    Bitmap.Config.ARGB_8888
                } else {
                    Bitmap.Config.RGB_565
                }
            }
            val decoded = contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, decodeOpts)
            } ?: return null
            val dMax = maxOf(decoded.width, decoded.height)
            if (dMax > clampedMax) {
                val scale = clampedMax.toFloat() / dMax.toFloat()
                val scaled = Bitmap.createScaledBitmap(
                    decoded,
                    maxOf(1, (decoded.width * scale).toInt()),
                    maxOf(1, (decoded.height * scale).toInt()),
                    true
                )
                if (scaled !== decoded) decoded.recycle()
                scaled
            } else {
                decoded
            }
        }

        return try {
            val out = ByteArrayOutputStream()
            val format = if (preserveAlpha || bitmap.hasAlpha()) {
                Bitmap.CompressFormat.PNG
            } else {
                Bitmap.CompressFormat.JPEG
            }
            val ok = bitmap.compress(
                format,
                if (format == Bitmap.CompressFormat.PNG) 100 else clampedQuality,
                out
            )
            if (ok) out.toByteArray() else null
        } finally {
            bitmap.recycle()
        }
    }

    private fun handleComicPicked(resultCode: Int, data: Intent?) {
        val callback = pendingPickResult ?: return
        pendingPickResult = null

        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            callback.success(null)
            return
        }

        // Persist read/write access: needed to re-open the comic after a restart
        // and so "Delete" can remove the original later.
        val takeFlags = if ((data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION) != 0) {
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        } else {
            Intent.FLAG_GRANT_READ_URI_PERMISSION
        }
        try {
            contentResolver.takePersistableUriPermission(uri, takeFlags)
        } catch (_: SecurityException) {
            // Provider does not allow persistable grants; reading works for this session.
        }

        // Metadata only: the archive is read in place through the content://
        // URI (see readUriRange); nothing is copied into app storage.
        try {
            ioExecutor.execute {
                try {
                    val (name, size) = queryNameAndSize(uri)
                    val displayName = name ?: uri.lastPathSegment ?: ""
                    runOnUiThread {
                        callback.success(
                            mapOf(
                                "uri" to uri.toString(),
                                "fileName" to displayName,
                                "size" to size
                            )
                        )
                    }
                } catch (e: Exception) {
                    runOnUiThread {
                        callback.error("PICK_FAILED", e.message, null)
                    }
                }
            }
        } catch (e: RejectedExecutionException) {
            callback.error("PICK_FAILED", "Activity is shutting down.", null)
        }
    }

    private fun handleAudioPicked(resultCode: Int, data: Intent?) {
        val callback = pendingAudioResult ?: return
        pendingAudioResult = null

        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            callback.success(null)
            return
        }

        // Persist read access so playback works after app restarts without copying.
        try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (_: SecurityException) {
            // Provider does not allow persistable grants; works for this session.
        }

        try {
            ioExecutor.execute {
                try {
                    val (name, size) = queryNameAndSize(uri)
                    val displayName = name ?: uri.lastPathSegment ?: "audio"
                    runOnUiThread {
                        callback.success(
                            mapOf(
                                "uri" to uri.toString(),
                                "fileName" to displayName,
                                "size" to size
                            )
                        )
                    }
                } catch (e: Exception) {
                    runOnUiThread {
                        callback.error("PICK_AUDIO_FAILED", e.message, null)
                    }
                }
            }
        } catch (e: RejectedExecutionException) {
            callback.error("PICK_AUDIO_FAILED", "Activity is shutting down.", null)
        }
    }

    private fun handleFolderPicked(resultCode: Int, data: Intent?) {
        val callback = pendingFolderResult ?: return
        pendingFolderResult = null
        val recursive = pendingFolderRecursive

        val treeUri = data?.data
        if (resultCode != Activity.RESULT_OK || treeUri == null) {
            callback.success(null)
            return
        }

        // One persisted grant on the tree covers every document below it, so
        // "Delete all read" can still delete each original later (and we do not
        // burn one persisted-permission slot per comic).
        val takeFlags = if ((data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION) != 0) {
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        } else {
            Intent.FLAG_GRANT_READ_URI_PERMISSION
        }
        try {
            contentResolver.takePersistableUriPermission(treeUri, takeFlags)
        } catch (_: SecurityException) {
            // Provider does not allow persistable grants; importing still works.
        }

        // Listing only reads metadata (a few strings per comic), but it can
        // still touch slow storage, so keep it off the UI thread.
        Thread {
            try {
                val files = listComicDocuments(treeUri, recursive)
                val folderName = queryFolderName(treeUri)
                runOnUiThread {
                    callback.success(
                        mapOf(
                            "treeUri" to treeUri.toString(),
                            "folderName" to folderName,
                            "files" to files
                        )
                    )
                }
            } catch (e: Exception) {
                runOnUiThread {
                    callback.error("LIST_FAILED", e.message, null)
                }
            }
        }.start()
    }

    /**
     * Display name of the folder the user picked (shown on the library shelf).
     * The tree URI is resolved to the picked folder's own document URI and its
     * COLUMN_DISPLAY_NAME is read through the content resolver; when the
     * provider reports nothing, falls back to the URI's last path segment.
     */
    private fun queryFolderName(treeUri: Uri): String {
        val fallback = treeUri.lastPathSegment ?: "Imported Folder"
        return try {
            val folderUri = DocumentsContract.buildDocumentUriUsingTree(
                treeUri,
                DocumentsContract.getTreeDocumentId(treeUri)
            )
            var name: String? = null
            contentResolver.query(
                folderUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME
                    )
                    if (idx >= 0 && !cursor.isNull(idx)) name = cursor.getString(idx)
                }
            }
            name?.takeIf { it.isNotBlank() } ?: fallback
        } catch (_: Exception) {
            fallback
        }
    }

    // =====================================================================
    // Watch folder (automatic background imports)
    // =====================================================================

    private class WatchAccessException(message: String) : Exception(message)

    private class WatchChild(
        val docId: String,
        val name: String,
        val mime: String?,
        val size: Long,
        val lastModified: Long
    )

    /** A folder waiting to be listed. [sectionDir] overrides `relativeDir` for everything below it. */
    private class WatchFolder(
        val docId: String,
        val relDir: String,
        val depth: Int,
        val sectionDir: String?
    )

    private class WatchEntry(
        val dir: String,
        val name: String,
        val data: Map<String, Any>
    )

    private fun hasPersistedTreeGrant(treeUri: Uri): Boolean =
        contentResolver.persistedUriPermissions.any {
            it.uri == treeUri && it.isReadPermission && it.isWritePermission
        }

    private fun rememberWatchedTree(treeUri: Uri) {
        getSharedPreferences(WATCH_PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(WATCH_PREF_TREE_URI, treeUri.toString())
            .apply()
    }

    private fun forgetWatchedTree() {
        getSharedPreferences(WATCH_PREFS, Context.MODE_PRIVATE)
            .edit()
            .remove(WATCH_PREF_TREE_URI)
            .apply()
    }

    /**
     * Registers a ContentObserver on the watched folder's children (with
     * notifyForDescendants, so sub-folders count too). Every change is
     * forwarded to Dart on the main thread; Dart debounces it.
     */
    private fun startWatchingTree(treeUri: Uri): Boolean {
        stopWatchingTree()
        return try {
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                treeUri,
                DocumentsContract.getTreeDocumentId(treeUri)
            )
            val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
                override fun onChange(selfChange: Boolean) {
                    methodChannel?.invokeMethod("onWatchFolderChanged", null)
                }
            }
            contentResolver.registerContentObserver(childrenUri, true, observer)
            watchObserver = observer
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun stopWatchingTree() {
        val observer = watchObserver ?: return
        watchObserver = null
        try {
            contentResolver.unregisterContentObserver(observer)
        } catch (_: Exception) {
        }
    }

    private fun resumeWatchingPersistedFolder() {
        val saved = getSharedPreferences(WATCH_PREFS, Context.MODE_PRIVATE)
            .getString(WATCH_PREF_TREE_URI, null)
        if (saved.isNullOrBlank()) return
        val treeUri = Uri.parse(saved)
        if (hasPersistedTreeGrant(treeUri)) {
            startWatchingTree(treeUri)
        } else {
            // The grant was revoked (or never persisted): stop trying. Dart
            // finds out on its next scan (WATCH_ACCESS_LOST).
            stopWatchingTree()
        }
    }

    private fun handleWatchFolderPicked(resultCode: Int, data: Intent?) {
        val callback = pendingWatchResult ?: return
        pendingWatchResult = null

        val treeUri = data?.data
        if (resultCode != Activity.RESULT_OK || treeUri == null) {
            callback.success(null)
            return
        }

        // A watched folder is useless without a grant that survives restarts.
        try {
            contentResolver.takePersistableUriPermission(
                treeUri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
        } catch (e: SecurityException) {
            callback.error(
                "WATCH_PERMISSION",
                "Android would not keep access to that folder. Choose a sub-folder " +
                        "such as Download/Comics.",
                null
            )
            return
        }

        rememberWatchedTree(treeUri)
        startWatchingTree(treeUri)

        try {
            ioExecutor.execute {
                val folderName = queryFolderName(treeUri)
                runOnUiThread {
                    callback.success(
                        mapOf(
                            "treeUri" to treeUri.toString(),
                            "folderName" to folderName
                        )
                    )
                }
            }
        } catch (e: RejectedExecutionException) {
            callback.error("WATCH_FAILED", "Activity is shutting down.", null)
        }
    }

    /** `documentId -> (size, lastModified)` from the Dart manifest. */
    private fun parseKnownDocs(raw: Any?): Map<String, Pair<Long, Long>> {
        val out = HashMap<String, Pair<Long, Long>>()
        val map = raw as? Map<*, *> ?: return out
        for ((key, value) in map) {
            val docId = key as? String ?: continue
            val info = value as? Map<*, *> ?: continue
            val size = (info["size"] as? Number)?.toLong() ?: continue
            val modified = (info["lastModified"] as? Number)?.toLong() ?: 0L
            out[docId] = Pair(size, modified)
        }
        return out
    }

    /** Case-insensitive "natural" order: "Issue 2" before "Issue 10". */
    private fun naturalCompare(a: String, b: String): Int {
        var i = 0
        var j = 0
        while (i < a.length && j < b.length) {
            val ca = a[i]
            val cb = b[j]
            if (ca.isDigit() && cb.isDigit()) {
                var ei = i
                while (ei < a.length && a[ei].isDigit()) ei++
                var ej = j
                while (ej < b.length && b[ej].isDigit()) ej++
                val na = a.substring(i, ei).trimStart('0')
                val nb = b.substring(j, ej).trimStart('0')
                if (na.length != nb.length) return na.length.compareTo(nb.length)
                val c = na.compareTo(nb)
                if (c != 0) return c
                i = ei
                j = ej
            } else {
                val c = ca.lowercaseChar().compareTo(cb.lowercaseChar())
                if (c != 0) return c
                i++
                j++
            }
        }
        return (a.length - i).compareTo(b.length - j)
    }

    private fun joinRelative(parent: String, name: String): String =
        if (parent.isEmpty()) name else "$parent/$name"

    private fun listWatchChildren(treeUri: Uri, parentId: String): List<WatchChild> {
        val children = ArrayList<WatchChild>()
        contentResolver.query(
            DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId),
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED
            ),
            null,
            null,
            null
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                val docId = cursor.getString(0) ?: continue
                val name = cursor.getString(1) ?: continue
                children.add(
                    WatchChild(
                        docId = docId,
                        name = name,
                        mime = if (cursor.isNull(2)) null else cursor.getString(2),
                        size = if (cursor.isNull(3)) -1L else cursor.getLong(3),
                        lastModified = if (cursor.isNull(4)) 0L else cursor.getLong(4)
                    )
                )
            }
        }
        return children
    }

    /** True when the last bytes of the .zip hold an end-of-central-directory record. */
    private fun hasZipEndRecord(zipUri: Uri, size: Long): Boolean {
        return try {
            val length = minOf(size, ZIP_END_RECORD_MAX_BYTES).toInt()
            val bytes = readUriRange(zipUri, size - length, length)
            var i = bytes.size - 22
            while (i >= 0) {
                if (bytes[i] == 0x50.toByte() && bytes[i + 1] == 0x4B.toByte() &&
                    bytes[i + 2] == 0x05.toByte() && bytes[i + 3] == 0x06.toByte()
                ) {
                    return true
                }
                i--
            }
            false
        } catch (_: Exception) {
            false
        }
    }

    private fun acquireZipGate(): Boolean = synchronized(zipGate) {
        if (zipImportRunning) {
            false
        } else {
            zipImportRunning = true
            true
        }
    }

    private fun releaseZipGate() {
        synchronized(zipGate) { zipImportRunning = false }
    }

    /**
     * Breadth-first scan of the watched tree (up to [MAX_SCAN_DEPTH]).
     *
     *  - Hidden entries, OS metadata, partial downloads and empty files are skipped.
     *  - Every .zip met on the way is extracted silently through the watch
     *    folder's own persisted read/write grant (performZipImport, no picker):
     *    comics land in "<parent>/<zip name>/", the .zip is deleted once comics
     *    exist, and everything under that new folder is reported with
     *    relativeDir = that folder, so it forms its own shelf section.
     *  - A comic whose size + lastModified match [known] is reported as
     *    {docId, unchanged: true}; any other as the full entry.
     *
     * Reply: {entries, deferred, partial}. `deferred` means something (a fresh
     * or still-copying .zip) should be looked at again shortly; `partial` means
     * a sub-folder could not be listed, so the absence of a document proves
     * nothing.
     */
    private fun scanWatchFolder(
        treeUri: Uri,
        known: Map<String, Pair<Long, Long>>
    ): Map<String, Any> = synchronized(watchScanLock) {
        if (!hasPersistedTreeGrant(treeUri)) {
            throw WatchAccessException("Access to the watched folder was lost.")
        }

        val entries = ArrayList<WatchEntry>()
        var deferred = false
        var partial = false
        var zipGateHeld = false

        val queue = ArrayList<WatchFolder>()
        queue.add(WatchFolder(DocumentsContract.getTreeDocumentId(treeUri), "", 0, null))

        try {
            var head = 0
            while (head < queue.size) {
                val folder = queue[head++]

                val children = try {
                    listWatchChildren(treeUri, folder.docId)
                } catch (e: Exception) {
                    if (folder.depth == 0) {
                        if (e is SecurityException || e is IllegalArgumentException) {
                            throw WatchAccessException("The watched folder is no longer available.")
                        }
                        throw e
                    }
                    partial = true // an unreadable sub-folder is skipped
                    continue
                }

                val zips = ArrayList<WatchChild>()
                for (child in children) {
                    val name = child.name
                    if (name.startsWith(".")) continue
                    val lower = name.lowercase()

                    if (child.mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                        if (lower == "_macosx" || lower in IGNORED_ZIP_DIRECTORIES) continue
                        if (folder.depth < MAX_SCAN_DEPTH) {
                            queue.add(
                                WatchFolder(
                                    child.docId,
                                    joinRelative(folder.relDir, name),
                                    folder.depth + 1,
                                    folder.sectionDir
                                )
                            )
                        }
                        continue
                    }

                    if (lower in IGNORED_ZIP_FILES) continue
                    val extension = lower.substringAfterLast('.', "")
                    if (extension in WATCH_PARTIAL_EXTENSIONS) continue
                    if (child.size <= 0) continue

                    when {
                        extension in WATCH_COMIC_EXTENSIONS -> {
                            val dir = folder.sectionDir ?: folder.relDir
                            val previous = known[child.docId]
                            val data: Map<String, Any> =
                                if (previous != null &&
                                    previous.first == child.size &&
                                    previous.second == child.lastModified
                                ) {
                                    mapOf("docId" to child.docId, "unchanged" to true)
                                } else {
                                    mapOf(
                                        "docId" to child.docId,
                                        "uri" to DocumentsContract
                                            .buildDocumentUriUsingTree(treeUri, child.docId)
                                            .toString(),
                                        "fileName" to sanitizeFileName(name),
                                        "size" to child.size,
                                        "lastModified" to child.lastModified,
                                        "relativeDir" to dir,
                                        "unchanged" to false
                                    )
                                }
                            entries.add(WatchEntry(dir, name, data))
                        }
                        extension == "zip" -> zips.add(child)
                    }
                }

                // Zips are handled after the folder's listing cursor is closed.
                for (zip in zips) {
                    val key = "${zip.docId}|${zip.size}|${zip.lastModified}"
                    if (key in failedWatchZips) continue

                    val ageMs = if (zip.lastModified > 0L) {
                        System.currentTimeMillis() - zip.lastModified
                    } else {
                        Long.MAX_VALUE
                    }
                    if (ageMs < WATCH_ZIP_SETTLE_MS) {
                        deferred = true
                        continue
                    }
                    if (!zipGateHeld) {
                        zipGateHeld = acquireZipGate()
                        if (!zipGateHeld) {
                            deferred = true // a manual .zip import is running
                            continue
                        }
                    }

                    val zipUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, zip.docId)
                    // Never extract (and then delete) an archive that is still being copied.
                    if (!hasZipEndRecord(zipUri, zip.size)) {
                        if (ageMs < WATCH_ZIP_INCOMPLETE_GRACE_MS) {
                            deferred = true
                        } else {
                            failedWatchZips.add(key)
                        }
                        continue
                    }

                    try {
                        val reply = performZipImport(zipUri, zip.name, treeUri, folder.docId)
                        val destDocId = reply["destDocId"] as? String
                        val destName = reply["destName"] as? String
                        val produced = (reply["files"] as? List<*>)?.isNotEmpty() == true
                        if (destDocId != null && destName != null && produced) {
                            val destRel = joinRelative(folder.relDir, destName)
                            queue.add(WatchFolder(destDocId, destRel, folder.depth + 1, destRel))
                            // Could not delete the .zip: do not extract it again next pass.
                            if (reply["zipDeleted"] != true) failedWatchZips.add(key)
                        } else {
                            failedWatchZips.add(key) // nothing usable inside
                        }
                    } catch (e: Exception) {
                        failedWatchZips.add(key) // corrupt / unsafe archive: left untouched
                    }
                }
            }
        } finally {
            if (zipGateHeld) releaseZipGate()
        }

        val sorted = entries.sortedWith { x, y ->
            val c = naturalCompare(x.dir, y.dir)
            if (c != 0) c else naturalCompare(x.name, y.name)
        }
        mapOf(
            "entries" to sorted.map { it.data },
            "deferred" to deferred,
            "partial" to partial
        )
    }

    private fun sanitizeFileName(name: String): String =
        name.replace(UNSAFE_NAME_CHARS, "_")

    /**
     * Streams [uri] into cache/file_picker/ with a small fixed buffer, so memory
     * stays flat no matter how large the archive is. Returns the written file.
     */
    private fun copyUriToPickerCache(uri: Uri, rawName: String?): File {
        val name = if (rawName.isNullOrBlank()) {
            "comic_${System.currentTimeMillis()}.cbz"
        } else {
            rawName
        }
        val pickerDir = File(cacheDir, "file_picker").apply { mkdirs() }
        val outFile = File(pickerDir, sanitizeFileName(name))

        try {
            contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(outFile).use { output ->
                    input.copyTo(output, COPY_BUFFER_BYTES)
                }
            } ?: throw IllegalStateException("Could not open input stream for $uri")
        } catch (e: Exception) {
            // Never leave a half-written archive behind in the cache.
            try {
                outFile.delete()
            } catch (_: Exception) {
            }
            throw e
        }
        return outFile
    }

    /**
     * Lists every comic archive (.cbz/.zip/.cbr/.rar) below [treeUri] without
     * opening or copying any of them. Sub-folders are scanned breadth-first up
     * to [MAX_SCAN_DEPTH] when [recursive] is true. Each entry carries the
     * child document URI (usable later for deletion through the tree grant),
     * its display name, a file-system-safe name, its path relative to the picked
     * folder (used by Dart for natural ordering) and its byte size (-1 when the
     * provider does not report one).
     */
    private fun listComicDocuments(treeUri: Uri, recursive: Boolean): List<Map<String, Any>> {
        val results = ArrayList<Map<String, Any>>()

        // Breadth-first queue of folders: (document id, relative path prefix, depth).
        val pending = ArrayList<Triple<String, String, Int>>()
        pending.add(Triple(DocumentsContract.getTreeDocumentId(treeUri), "", 0))

        var head = 0
        while (head < pending.size) {
            val (parentId, parentPath, depth) = pending[head++]
            val childrenUri =
                DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)

            try {
                contentResolver.query(
                    childrenUri,
                    arrayOf(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        DocumentsContract.Document.COLUMN_MIME_TYPE,
                        DocumentsContract.Document.COLUMN_SIZE
                    ),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    val idIdx = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID
                    )
                    val nameIdx = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME
                    )
                    val mimeIdx = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_MIME_TYPE
                    )
                    val sizeIdx = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_SIZE
                    )

                    while (cursor.moveToNext()) {
                        val docId = cursor.getString(idIdx) ?: continue
                        val name = cursor.getString(nameIdx) ?: continue
                        if (name.startsWith(".")) continue // hidden files / folders

                        val mime = cursor.getString(mimeIdx)
                        if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                            if (recursive && depth < MAX_SCAN_DEPTH) {
                                pending.add(Triple(docId, "$parentPath$name/", depth + 1))
                            }
                            continue
                        }

                        val extension = name.substringAfterLast('.', "").lowercase()
                        if (extension !in COMIC_EXTENSIONS) continue

                        val size = if (cursor.isNull(sizeIdx)) -1L else cursor.getLong(sizeIdx)
                        val documentUri =
                            DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)

                        results.add(
                            mapOf(
                                "uri" to documentUri.toString(),
                                "name" to name,
                                "fileName" to sanitizeFileName(name),
                                "path" to "$parentPath$name",
                                "size" to size
                            )
                        )
                    }
                }
            } catch (e: Exception) {
                // An unreadable sub-folder is skipped; an unreadable picked
                // folder is a real failure.
                if (depth == 0) throw e
            }
        }
        return results
    }

    /** DISPLAY_NAME and SIZE (-1 when the provider reports none) via ContentResolver. */
    private fun queryNameAndSize(uri: Uri): Pair<String?, Long> {
        var name: String? = null
        var size = -1L
        contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null,
            null,
            null
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameIdx >= 0 && !cursor.isNull(nameIdx)) name = cursor.getString(nameIdx)
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) size = cursor.getLong(sizeIdx)
            }
        }
        return Pair(name, size)
    }

    private fun statAndHash(uri: Uri): Map<String, Any> {
        return try {
            val buffer = ByteArray(FINGERPRINT_BYTES)
            var total = 0
            val stream = contentResolver.openInputStream(uri)
                ?: return mapOf("exists" to false)
            stream.use { input ->
                while (total < FINGERPRINT_BYTES) {
                    val n = input.read(buffer, total, FINGERPRINT_BYTES - total)
                    if (n < 0) break
                    total += n
                }
            }
            val digest = MessageDigest.getInstance("MD5")
            digest.update(buffer, 0, total)
            val hex = digest.digest().joinToString("") { "%02x".format(it) }

            val (name, reportedSize) = queryNameAndSize(uri)
            var size = reportedSize
            if (size < 0) {
                // Provider reports no SIZE: ask the file descriptor, and if the
                // whole file fit in the fingerprint read, we already know it.
                size = try {
                    contentResolver.openFileDescriptor(uri, "r")?.use { it.statSize } ?: -1L
                } catch (_: Exception) {
                    -1L
                }
                if (size < 0 && total < FINGERPRINT_BYTES) size = total.toLong()
            }

            mapOf(
                "exists" to true,
                "fileName" to (name ?: ""),
                "size" to size,
                "md5Prefix" to hex
            )
        } catch (_: Exception) {
            // Missing, permission revoked, provider gone...
            mapOf("exists" to false)
        }
    }

    private fun isUriReadable(uri: Uri): Boolean {
        return try {
            contentResolver.openFileDescriptor(uri, "r")?.use { true } ?: false
        } catch (_: Exception) {
            // Some providers cannot hand out descriptors; a row with a display
            // name still means the document exists and the grant works.
            try {
                queryNameAndSize(uri).first != null
            } catch (_: Exception) {
                false
            }
        }
    }

    private fun readUriRange(uri: Uri, offset: Long, length: Int): ByteArray {
        if (length == 0) return ByteArray(0)
        try {
            val pfd = contentResolver.openFileDescriptor(uri, "r")
                ?: throw IllegalStateException("Could not open $uri")
            return pfd.use { descriptor ->
                FileInputStream(descriptor.fileDescriptor).use { stream ->
                    val channel = stream.channel
                    channel.position(offset)
                    val bytes = ByteArray(length)
                    val buffer = ByteBuffer.wrap(bytes)
                    var total = 0
                    while (total < length) {
                        val n = channel.read(buffer)
                        if (n < 0) break
                        total += n
                    }
                    if (total == length) bytes else bytes.copyOf(total)
                }
            }
        } catch (e: java.io.IOException) {
            // Non-seekable descriptor (some cloud providers): slow but correct.
            return readUriRangeSequential(uri, offset, length)
        }
    }

    private fun readUriRangeSequential(uri: Uri, offset: Long, length: Int): ByteArray {
        val stream = contentResolver.openInputStream(uri)
            ?: throw IllegalStateException("Could not open input stream for $uri")
        return stream.use { input ->
            var skipped = 0L
            while (skipped < offset) {
                val n = input.skip(offset - skipped)
                if (n <= 0) break
                skipped += n
            }
            val bytes = ByteArray(length)
            var total = 0
            if (skipped == offset) {
                while (total < length) {
                    val n = input.read(bytes, total, length - total)
                    if (n < 0) break
                    total += n
                }
            }
            if (total == length) bytes else bytes.copyOf(total)
        }
    }

    private fun deleteDocumentUri(uri: Uri): Boolean {
        val deleted = try {
            DocumentsContract.deleteDocument(contentResolver, uri)
        } catch (_: IllegalArgumentException) {
            // Document was already deleted externally.
            true
        } catch (_: SecurityException) {
            // Storage provider or OS denied deletion.
            false
        } catch (_: Exception) {
            false
        }

        // A document that lives under a picked folder is covered by the folder's
        // (tree) grant, which other comics from that folder still rely on, so
        // only per-file grants are released here.
        val isTreeDocument = uri.pathSegments.contains("tree")

        if (deleted && !isTreeDocument) {
            try {
                contentResolver.releasePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
            } catch (_: Exception) {
            }
        }
        return deleted
    }

    // =====================================================================
    // .zip import
    // =====================================================================

    private class ZipImportException(val code: String, message: String) : Exception(message)

    private class ZipImportJob(
        val result: MethodChannel.Result,
        val zipUri: Uri,
        val zipName: String,
        val parentDocId: String
    )

    private class ZipScan(
        val archiveCount: Int,
        val imageCounts: LinkedHashMap<String, Int>
    )

    private class OpenCbz(
        val uri: Uri,
        val requestedName: String,
        val output: ZipOutputStream,
        var remaining: Int
    ) {
        val usedNames = HashSet<String>()
    }

    // Written from the main thread (manual import) and from ioExecutor (watch
    // scan); the test-and-set is done under [zipGate].
    @Volatile
    private var zipImportRunning = false
    private val zipGate = Any()
    private var pendingZipTreeJob: ZipImportJob? = null

    private fun completeZipImport(result: MethodChannel.Result, reply: Map<String, Any>) {
        runOnUiThread {
            zipImportRunning = false
            result.success(reply)
        }
    }

    private fun failZipImport(result: MethodChannel.Result, e: Exception) {
        runOnUiThread {
            zipImportRunning = false
            val code = (e as? ZipImportException)?.code ?: "ZIP_FAILED"
            result.error(code, e.message ?: "Could not extract the .zip file.", null)
        }
    }

    /**
     * Resolves the .zip's name and parent folder. If a persisted tree grant
     * already covers that folder the extraction starts right away; otherwise
     * the folder picker opens (pre-navigated to the parent) to get one.
     */
    private fun beginZipImport(zipUri: Uri, result: MethodChannel.Result) {
        try {
            ioExecutor.execute {
                try {
                    val zipName = (queryNameAndSize(zipUri).first
                        ?: zipUri.lastPathSegment?.substringAfterLast('/')
                        ?: "").trim()
                    if (!zipName.lowercase().endsWith(".zip")) {
                        throw ZipImportException("ZIP_NOT_ZIP", "The selected file is not a .zip archive.")
                    }
                    val parentId = parentDocumentId(zipUri) ?: throw ZipImportException(
                        "ZIP_PARENT_UNKNOWN",
                        "Android does not say which folder this .zip is in (it was picked from a " +
                                "provider such as Recent or Downloads). Open it from a storage " +
                                "location in the file picker, or move it into a folder, and try again."
                    )
                    val grant = findParentTreeGrant(zipUri, parentId)
                    if (grant != null) {
                        completeZipImport(result, performZipImport(zipUri, zipName, grant, parentId))
                    } else {
                        runOnUiThread {
                            launchParentTreePicker(ZipImportJob(result, zipUri, zipName, parentId))
                        }
                    }
                } catch (e: Exception) {
                    failZipImport(result, e)
                }
            }
        } catch (e: RejectedExecutionException) {
            zipImportRunning = false
            result.error("ZIP_FAILED", "Activity is shutting down.", null)
        }
    }

    private fun launchParentTreePicker(job: ZipImportJob) {
        pendingZipTreeJob = job
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(
                    DocumentsContract.EXTRA_INITIAL_URI,
                    DocumentsContract.buildDocumentUri(job.zipUri.authority, job.parentDocId)
                )
            }
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQ_PICK_ZIP_PARENT)
        } catch (e: ActivityNotFoundException) {
            pendingZipTreeJob = null
            failZipImport(
                job.result,
                ZipImportException("NO_FOLDER_PICKER", "This device has no folder picker.")
            )
        }
    }

    private fun handleZipParentPicked(resultCode: Int, data: Intent?) {
        val job = pendingZipTreeJob ?: return
        pendingZipTreeJob = null

        val treeUri = data?.data
        if (resultCode != Activity.RESULT_OK || treeUri == null) {
            failZipImport(
                job.result,
                ZipImportException(
                    "ZIP_PARENT_DENIED",
                    "Folder access was not granted, so the .zip was left untouched. Android " +
                            "refuses access to the Download folder itself and to the root of " +
                            "storage: move the .zip into a sub-folder and try again."
                )
            )
            return
        }

        val takeFlags = if ((data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION) != 0) {
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        } else {
            Intent.FLAG_GRANT_READ_URI_PERMISSION
        }
        try {
            contentResolver.takePersistableUriPermission(treeUri, takeFlags)
        } catch (_: SecurityException) {
            // Provider does not allow persistable grants; this import still works.
        }

        if (treeUri.authority != job.zipUri.authority || !treeCoversDocument(treeUri, job.parentDocId)) {
            failZipImport(
                job.result,
                ZipImportException(
                    "ZIP_PARENT_MISMATCH",
                    "That folder does not contain the .zip, so it was left untouched. Choose the " +
                            "folder the .zip is in (or one above it)."
                )
            )
            return
        }

        try {
            ioExecutor.execute {
                try {
                    completeZipImport(
                        job.result,
                        performZipImport(job.zipUri, job.zipName, treeUri, job.parentDocId)
                    )
                } catch (e: Exception) {
                    failZipImport(job.result, e)
                }
            }
        } catch (e: RejectedExecutionException) {
            failZipImport(job.result, ZipImportException("ZIP_FAILED", "Activity is shutting down."))
        }
    }

    /** Document id of the folder that contains [zipUri], or null when the provider hides it. */
    private fun parentDocumentId(zipUri: Uri): String? {
        val docId = try {
            DocumentsContract.getDocumentId(zipUri)
        } catch (_: Exception) {
            return null
        }
        if (zipUri.authority == EXTERNAL_STORAGE_AUTHORITY) {
            // Ids are paths: "primary:Download/Comics/Pack.zip".
            val slash = docId.lastIndexOf('/')
            if (slash > 0) return docId.substring(0, slash)
            val colon = docId.indexOf(':')
            return if (colon >= 0) docId.substring(0, colon + 1) else null
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                val ids = DocumentsContract.findDocumentPath(contentResolver, zipUri)?.path
                if (ids != null && ids.size >= 2) return ids[ids.size - 2]
            } catch (_: Exception) {
            }
        }
        return null
    }

    private fun treeCoversDocument(treeUri: Uri, docId: String): Boolean {
        val treeId = try {
            DocumentsContract.getTreeDocumentId(treeUri)
        } catch (_: Exception) {
            return false
        }
        if (docId == treeId) return true
        val prefix = if (treeId.endsWith("/") || treeId.endsWith(":")) treeId else "$treeId/"
        return docId.startsWith(prefix)
    }

    /** A persisted read+write tree grant that covers [parentId], or null. */
    private fun findParentTreeGrant(zipUri: Uri, parentId: String): Uri? {
        for (permission in contentResolver.persistedUriPermissions) {
            if (!permission.isReadPermission || !permission.isWritePermission) continue
            val granted = permission.uri
            if (granted.authority != zipUri.authority) continue
            if (granted.pathSegments.firstOrNull() != "tree") continue
            if (treeCoversDocument(granted, parentId)) return granted
        }
        return null
    }

    private fun cleanSegment(segment: String): String =
        sanitizeFileName(segment).trim().ifEmpty { "_" }

    /**
     * Path components of a zip entry, or null for entries to ignore (hidden
     * files/folders, OS metadata). Throws on ".." so a malicious archive
     * (Zip Slip) is refused as a whole instead of being partly extracted.
     */
    private fun safeEntrySegments(rawName: String): List<String>? {
        val parts = rawName.replace('\\', '/').split('/').filter { it.isNotEmpty() && it != "." }
        if (parts.isEmpty()) return null
        if (parts.any { it == ".." }) {
            throw ZipImportException(
                "ZIP_UNSAFE_PATH",
                "The .zip contains an unsafe path (\"..\") and was not imported."
            )
        }
        for (part in parts) {
            val lower = part.lowercase()
            if (lower.startsWith(".") || lower in IGNORED_ZIP_DIRECTORIES) return null
        }
        if (parts.last().lowercase() in IGNORED_ZIP_FILES) return null
        return parts
    }

    private fun openZipStream(zipUri: Uri): ZipInputStream {
        val raw = contentResolver.openInputStream(zipUri)
            ?: throw IOException("Could not open the .zip file.")
        return ZipInputStream(BufferedInputStream(raw, COPY_BUFFER_BYTES), Charsets.UTF_8)
    }

    /** Pass 1: names only (no disk writes). Counts nested archives and pages per folder. */
    private fun scanZip(zipUri: Uri): ZipScan {
        var archives = 0
        val folders = LinkedHashMap<String, Int>()
        openZipStream(zipUri).use { zin ->
            while (true) {
                val entry = zin.nextEntry ?: break
                if (entry.isDirectory) continue
                val segments = safeEntrySegments(entry.name) ?: continue
                val extension = segments.last().substringAfterLast('.', "").lowercase()
                if (extension in COMIC_EXTENSIONS) {
                    archives++
                } else if (extension in PAGE_IMAGE_EXTENSIONS) {
                    val key = segments.dropLast(1).joinToString("/")
                    folders[key] = (folders[key] ?: 0) + 1
                }
            }
        }
        return ZipScan(archives, folders)
    }

    private fun performZipImport(
        zipUri: Uri,
        zipName: String,
        treeUri: Uri,
        parentId: String
    ): Map<String, Any> {
        val rawBase = zipName.substring(0, zipName.length - 4).trim().ifEmpty { "Comic" }
        val folderBase = cleanSegment(rawBase)

        fun reply(files: List<Map<String, Any>>, zipDeleted: Boolean): Map<String, Any> = mapOf(
            "treeUri" to treeUri.toString(),
            "folderName" to rawBase,
            "files" to files,
            "zipDeleted" to zipDeleted
        )

        val scan = scanZip(zipUri)
        if (scan.archiveCount == 0 && scan.imageCounts.isEmpty()) {
            return reply(emptyList(), false) // nothing created, .zip untouched
        }

        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId)
        val destName = uniqueChildName(treeUri, parentId, folderBase)
        val destUri = createChild(treeUri, parentUri, DocumentsContract.Document.MIME_TYPE_DIR, destName)

        val files = ArrayList<Map<String, Any>>()
        var succeeded = false
        try {
            if (scan.archiveCount > 0) {
                extractNestedArchives(zipUri, treeUri, destUri, files)
            } else {
                packImageFolders(zipUri, treeUri, destUri, folderBase, scan, files)
            }
            if (files.isEmpty()) return reply(emptyList(), false)
            succeeded = true
        } finally {
            // Failure or nothing usable: remove the partial folder, keep the .zip.
            if (!succeeded) deleteQuietly(destUri)
        }

        // Only now, with at least one comic safely on disk, is the .zip removed.
        // destDocId / destName tell the watch scan which folder was created
        // (extra keys; the manual import ignores them).
        return reply(files, deleteOriginalZip(zipUri, treeUri)) + mapOf(
            "destDocId" to DocumentsContract.getDocumentId(destUri),
            "destName" to destName
        )
    }

    private fun uniqueChildName(treeUri: Uri, parentId: String, wanted: String): String {
        val existing = HashSet<String>()
        contentResolver.query(
            DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId),
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                cursor.getString(0)?.let { existing.add(it.lowercase()) }
            }
        }
        var candidate = wanted
        var n = 1
        while (candidate.lowercase() in existing) {
            candidate = "$wanted ($n)"
            n++
        }
        return candidate
    }

    /** Creates a child document and returns its tree-based URI (usable through the tree grant). */
    private fun createChild(treeUri: Uri, parentUri: Uri, mime: String, name: String): Uri {
        val created = DocumentsContract.createDocument(contentResolver, parentUri, mime, name)
            ?: throw IOException("Could not create \"$name\".")
        return DocumentsContract.buildDocumentUriUsingTree(
            treeUri,
            DocumentsContract.getDocumentId(created)
        )
    }

    private fun ensureFolder(treeUri: Uri, cache: HashMap<String, Uri>, parts: List<String>): Uri {
        var key = ""
        var current = cache[""]!!
        for (part in parts) {
            key = if (key.isEmpty()) part else "$key/$part"
            val cached = cache[key]
            current = if (cached != null) {
                cached
            } else {
                createChild(treeUri, current, DocumentsContract.Document.MIME_TYPE_DIR, part)
                    .also { cache[key] = it }
            }
        }
        return current
    }

    private fun fileEntry(
        uri: Uri,
        requestedName: String,
        folderParts: List<String>,
        knownSize: Long?
    ): Map<String, Any> {
        val (reportedName, reportedSize) = queryNameAndSize(uri)
        val name = reportedName ?: requestedName
        return mapOf(
            "uri" to uri.toString(),
            "name" to name,
            "fileName" to sanitizeFileName(name),
            "path" to (folderParts + name).joinToString("/"),
            "size" to (knownSize ?: reportedSize)
        )
    }

    /** Case A: copy every nested comic archive, keeping its relative path. */
    private fun extractNestedArchives(
        zipUri: Uri,
        treeUri: Uri,
        destUri: Uri,
        files: MutableList<Map<String, Any>>
    ) {
        val folders = HashMap<String, Uri>()
        folders[""] = destUri
        val buffer = ByteArray(COPY_BUFFER_BYTES)

        openZipStream(zipUri).use { zin ->
            while (true) {
                val entry = zin.nextEntry ?: break
                if (entry.isDirectory) continue
                val segments = safeEntrySegments(entry.name) ?: continue
                val fileName = cleanSegment(segments.last())
                if (fileName.substringAfterLast('.', "").lowercase() !in COMIC_EXTENSIONS) continue

                val folderParts = segments.dropLast(1).map { cleanSegment(it) }
                val parentUri = ensureFolder(treeUri, folders, folderParts)
                val fileUri = createChild(treeUri, parentUri, ZIP_ENTRY_MIME, fileName)

                var written = 0L
                val out = contentResolver.openOutputStream(fileUri, "w")
                    ?: throw IOException("Could not write \"$fileName\".")
                out.use {
                    while (true) {
                        val n = zin.read(buffer)
                        if (n < 0) break
                        it.write(buffer, 0, n)
                        written += n
                    }
                }
                files.add(fileEntry(fileUri, fileName, folderParts, written))
            }
        }
    }

    /** Case B: one stored .cbz per image folder (root images -> "<ZipName>.cbz"). */
    private fun packImageFolders(
        zipUri: Uri,
        treeUri: Uri,
        destUri: Uri,
        baseName: String,
        scan: ZipScan,
        files: MutableList<Map<String, Any>>
    ) {
        val cbzNames = chooseCbzNames(scan.imageCounts.keys, baseName)
        val open = HashMap<String, OpenCbz>()
        val buffer = ByteArray(COPY_BUFFER_BYTES)

        try {
            openZipStream(zipUri).use { zin ->
                while (true) {
                    val entry = zin.nextEntry ?: break
                    if (entry.isDirectory) continue
                    val segments = safeEntrySegments(entry.name) ?: continue
                    val leaf = segments.last()
                    if (leaf.substringAfterLast('.', "").lowercase() !in PAGE_IMAGE_EXTENSIONS) continue

                    val key = segments.dropLast(1).joinToString("/")
                    var cbz = open[key]
                    if (cbz == null) {
                        val cbzName = (cbzNames[key] ?: throw IllegalStateException("Unexpected image folder.")) + ".cbz"
                        val uri = createChild(treeUri, destUri, ZIP_ENTRY_MIME, cbzName)
                        val out = contentResolver.openOutputStream(uri, "w")
                            ?: throw IOException("Could not write \"$cbzName\".")
                        val zout = ZipOutputStream(BufferedOutputStream(out, COPY_BUFFER_BYTES))
                        zout.setLevel(Deflater.NO_COMPRESSION)
                        cbz = OpenCbz(uri, cbzName, zout, scan.imageCounts[key] ?: 1)
                        open[key] = cbz
                    }

                    writePage(cbz, leaf, zin, buffer)
                    cbz.remaining--
                    if (cbz.remaining <= 0) {
                        finishCbz(cbz, files)
                        open.remove(key)
                    }
                }
            }
            for (cbz in open.values.toList()) finishCbz(cbz, files)
            open.clear()
        } finally {
            for (cbz in open.values) {
                try {
                    cbz.output.close()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun finishCbz(cbz: OpenCbz, files: MutableList<Map<String, Any>>) {
        cbz.output.close()
        files.add(fileEntry(cbz.uri, cbz.requestedName, emptyList(), null))
    }

    /** Writes one page into [cbz] as a STORED entry (falls back to level-0 deflate for huge pages). */
    private fun writePage(cbz: OpenCbz, leafName: String, zin: ZipInputStream, buffer: ByteArray) {
        val clean = cleanSegment(leafName)
        var name = clean
        var n = 1
        while (!cbz.usedNames.add(name.lowercase())) {
            val dot = clean.lastIndexOf('.')
            name = if (dot > 0) {
                "${clean.substring(0, dot)} ($n)${clean.substring(dot)}"
            } else {
                "$clean ($n)"
            }
            n++
        }

        val held = ByteArrayOutputStream()
        var overflow = false
        while (true) {
            val read = zin.read(buffer)
            if (read < 0) break
            held.write(buffer, 0, read)
            if (held.size() > MAX_STORED_ENTRY_BYTES) {
                overflow = true
                break
            }
        }

        val zout = cbz.output
        if (!overflow) {
            val bytes = held.toByteArray()
            held.reset()
            val checksum = CRC32().apply { update(bytes, 0, bytes.size) }
            val stored = ZipEntry(name).apply {
                method = ZipEntry.STORED
                size = bytes.size.toLong()
                compressedSize = bytes.size.toLong()
                crc = checksum.value
            }
            zout.putNextEntry(stored)
            zout.write(bytes)
            zout.closeEntry()
        } else {
            zout.putNextEntry(ZipEntry(name).apply { method = ZipEntry.DEFLATED })
            held.writeTo(zout)
            held.reset()
            while (true) {
                val read = zin.read(buffer)
                if (read < 0) break
                zout.write(buffer, 0, read)
            }
            zout.closeEntry()
        }
    }

    /** Leaf folder name per image folder; clashes fall back to the full folder path. */
    private fun chooseCbzNames(keys: Collection<String>, baseName: String): Map<String, String> {
        fun leaf(key: String) = cleanSegment(if (key.isEmpty()) baseName else key.substringAfterLast('/'))

        val leafUse = HashMap<String, Int>()
        for (key in keys) {
            val lower = leaf(key).lowercase()
            leafUse[lower] = (leafUse[lower] ?: 0) + 1
        }
        val used = HashSet<String>()
        val names = LinkedHashMap<String, String>()
        for (key in keys) {
            var candidate = leaf(key)
            if (key.isNotEmpty() && (leafUse[candidate.lowercase()] ?: 0) > 1) {
                candidate = cleanSegment(key.replace("/", " - "))
            }
            var unique = candidate
            var n = 1
            while (!used.add(unique.lowercase())) {
                unique = "$candidate ($n)"
                n++
            }
            names[key] = unique
        }
        return names
    }

    private fun deleteQuietly(uri: Uri) {
        try {
            DocumentsContract.deleteDocument(contentResolver, uri)
        } catch (_: Exception) {
        }
    }

    /** Deletes the picked .zip: through its own grant first, then through the tree grant. */
    private fun deleteOriginalZip(zipUri: Uri, treeUri: Uri): Boolean {
        if (deleteDocumentUri(zipUri)) return true
        return try {
            val viaTree = DocumentsContract.buildDocumentUriUsingTree(
                treeUri,
                DocumentsContract.getDocumentId(zipUri)
            )
            DocumentsContract.deleteDocument(contentResolver, viaTree)
        } catch (_: Exception) {
            false
        }
    }
}