package com.bishare.app

import android.app.Activity
import android.app.KeyguardManager
import android.app.UiModeManager
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.provider.OpenableColumns
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * Native share-target handling — replaces the receive_sharing_intent plugin.
 *
 * When another app shares files into BIShare (ACTION_SEND / ACTION_SEND_MULTIPLE),
 * we copy the incoming content:// streams into our cache and hand the local file
 * paths to Dart over a MethodChannel. Dart drops them into the compose tray.
 *
 * Cold start: the launching intent is captured in [configureFlutterEngine] and
 * buffered in [pending] until Dart pulls it via `getInitialShare`.
 * Warm start: [onNewIntent] pushes paths straight to Dart via `onShare`
 * (MainActivity is launchMode=singleTop, so resumes reuse this instance).
 */
class MainActivity : FlutterActivity() {
    private val shareChannelName = "app.bishare/share"
    private val downloadsChannelName = "app.bishare/android_downloads"
    private val clipboardChannelName = "app.bishare/clipboard"
    private val appsChannelName = "app.bishare/apps"
    private val deviceChannelName = "app.bishare/device"
    private var shareChannel: MethodChannel? = null
    private var downloadsChannel: MethodChannel? = null
    private var clipboardChannel: MethodChannel? = null
    private var appsChannel: MethodChannel? = null
    private var deviceChannel: MethodChannel? = null

    /// Cheap clipboard generation counter for the Dart poll loop (mirrors
    /// NSPasteboard.changeCount). Bumped by the primary-clip listener; note
    /// Android 10+ only delivers clip events while the app has focus, so the
    /// counter (like clipboard reads themselves) is foreground-only.
    private var clipChanges = 0
    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var pending: List<String>? = null
    private var hotspot: HotspotChannel? = null

    /// The Dart call waiting for the lock screen confirmation (Drive recovery
    /// phrase, see lib/core/platform/device_lock.dart).
    private var pendingLock: MethodChannel.Result? = null
    private val lockRequest = 0x5641 // "VA"

    /// A secret copied with setSecretText (the Drive recovery phrase): its
    /// clip's time, and when it is to leave the clipboard.
    private var secretStamp: Long? = null
    private var secretDue = 0L
    private val secretLabel = "BIShare secret"
    private val secretHandler = Handler(Looper.getMainLooper())
    private val secretClear = Runnable { clearSecret(focused = false) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Share channel (existing)
        shareChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, shareChannelName)
        shareChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialShare" -> {
                    result.success(pending)
                    pending = null
                }
                else -> result.notImplemented()
            }
        }
        // Android Downloads channel: get public Downloads directory
        downloadsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, downloadsChannelName)
        downloadsChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getPublicDownloads" -> {
                    // Return public Downloads path (e.g. /storage/emulated/0/Download)
                    // Works on all Android versions, no permissions needed on Android 10+
                    val downloadsDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                    result.success(downloadsDir.absolutePath)
                }
                // The modification time (Unix ms) of the ORIGINAL behind a picked
                // content URI. The file picker hands Dart a copy in the cache,
                // whose mtime is the moment of copying; the receiver is supposed
                // to get the real "Date modified", so Dart asks for it here and
                // stamps the copy. Null when the provider has no such column.
                "lastModifiedOf" -> {
                    val uri = call.argument<String>("uri")?.let { Uri.parse(it) }
                    result.success(uri?.let { lastModifiedOf(it) })
                }
                // A photo or video picked with the Photo Picker arrives as a
                // copy with its GPS position taken out and stamped "now". Find
                // the original in MediaStore (same base name, same size), put
                // its untouched bytes over the copy when this app may read
                // them (All files access, or ACCESS_MEDIA_LOCATION), and
                // return its file name and modification time (Unix ms) for
                // Dart to put on the copy. Null when there is no single match.
                "originalMedia" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.success(null)
                    } else {
                        val main = Handler(Looper.getMainLooper())
                        Thread {
                            val ms = try {
                                originalMedia(File(path))
                            } catch (e: Exception) {
                                android.util.Log.w("BIShare", "originalMedia: $e")
                                null
                            }
                            main.post { result.success(ms) }
                        }.start()
                    }
                }
                // Received photos and videos into MediaStore, so the gallery
                // and the Send tab's Photos list show them where they were
                // saved (no copy). A path that no longer exists is taken out.
                "scanMedia" -> {
                    val paths = call.argument<List<String>>("paths").orEmpty()
                    if (paths.isEmpty()) {
                        result.success(0)
                    } else {
                        val main = Handler(Looper.getMainLooper())
                        var left = paths.size
                        var indexed = 0
                        MediaScannerConnection.scanFile(applicationContext, paths.toTypedArray(), null) { _, uri ->
                            main.post {
                                if (uri != null) indexed++
                                left--
                                if (left == 0) result.success(indexed)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        // Image clipboard for Universal Clipboard sync (Flutter's Clipboard API
        // is text-only). See ClipboardImageChannel on the Dart side.
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        if (clipListener == null) {
            clipListener = ClipboardManager.OnPrimaryClipChangedListener { clipChanges++ }
            clipboard.addPrimaryClipChangedListener(clipListener)
        }
        clipboardChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, clipboardChannelName)
        clipboardChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getImage" -> result.success(clipboardImage(clipboard))
                "setImage" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val mime = call.argument<String>("mime") ?: "image/png"
                    result.success(setClipboardImage(clipboard, bytes, mime))
                }
                "changeCount" -> result.success(clipChanges)
                "isSensitive" -> result.success(clipboardIsSensitive(clipboard))
                "setSecretText" -> {
                    val text = call.argument<String>("text")
                    if (text == null) {
                        result.success(false)
                    } else {
                        // Marked sensitive: no clipboard preview, no keyboard
                        // suggestion (Android 13+; the plain key before that).
                        val clip = ClipData.newPlainText(secretLabel, text)
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean(
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                    ClipDescription.EXTRA_IS_SENSITIVE
                                } else {
                                    "android.content.extra.IS_SENSITIVE"
                                },
                                true,
                            )
                        }
                        clipboard.setPrimaryClip(clip)
                        // Taken off again here: Dart cannot read the clipboard
                        // from the background to check it is still the secret.
                        val ms = (call.argument<Int>("seconds") ?: 60) * 1000L
                        secretStamp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            clipboard.primaryClipDescription?.timestamp ?: 0L
                        } else {
                            0L
                        }
                        secretDue = System.currentTimeMillis() + ms
                        secretHandler.removeCallbacks(secretClear)
                        secretHandler.postDelayed(secretClear, ms)
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }
        // App Share: list launcher apps so Dart can stage their APKs.
        appsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, appsChannelName)
        appsChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "list" -> listLauncherApps(result)
                else -> result.notImplemented()
            }
        }
        // Device kind: lets Dart pick the TV (Leanback) UI vs the touch UI.
        deviceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, deviceChannelName)
        deviceChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "isTv" -> result.success(isTvDevice())
                "confirmDeviceLock" -> confirmDeviceLock(
                    call.argument<String>("title"),
                    call.argument<String>("reason"),
                    result,
                )
                else -> result.notImplemented()
            }
        }
        // "Hotspot" and "Wi-Fi" on the Send tab.
        hotspot?.dispose()
        hotspot = HotspotChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        // A LAN transfer in progress: foreground service + wake/Wi-Fi locks.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.bishare/transfer_keepalive")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "show" -> result.success(
                        TransferKeepAliveService.show(
                            applicationContext,
                            call.argument<String>("channel") ?: "Transfers",
                            call.argument<String>("title") ?: "",
                            call.argument<String>("body") ?: "",
                            call.argument<Int>("progress") ?: -1,
                        ),
                    )
                    "stop" -> {
                        TransferKeepAliveService.stop(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        // The intent that launched us (cold start) may be a share.
        handleShareIntent(intent, initial = true)
    }

    /**
     * The system's own lock screen confirmation (PIN, pattern, password or
     * biometrics, as the person set it up). Answers "ok", "cancelled", or
     * "none" when the device has no screen lock. KeyguardManager rather than
     * BiometricPrompt via local_auth, which would need a FragmentActivity.
     */
    private fun confirmDeviceLock(title: String?, reason: String?, result: MethodChannel.Result) {
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (!keyguard.isDeviceSecure) {
            result.success("none")
            return
        }
        @Suppress("DEPRECATION")
        val intent = keyguard.createConfirmDeviceCredentialIntent(title, reason)
        if (intent == null) {
            result.success("none")
            return
        }
        pendingLock?.success("cancelled")
        pendingLock = result
        @Suppress("DEPRECATION")
        startActivityForResult(intent, lockRequest)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == lockRequest) {
            pendingLock?.success(if (resultCode == Activity.RESULT_OK) "ok" else "cancelled")
            pendingLock = null
        }
    }

    /** True on Android TV / Leanback devices (no touchscreen, remote-driven). */
    private fun isTvDevice(): Boolean {
        val pm = packageManager
        if (pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            pm.hasSystemFeature(PackageManager.FEATURE_TELEVISION)
        ) {
            return true
        }
        val uiMode = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
        return uiMode?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION
    }

    /**
     * App Share (send installed apps as APKs). Visibility comes from the
     * MAIN/LAUNCHER `<queries>` declaration — deliberately NOT the Play-restricted
     * QUERY_ALL_PACKAGES, so only apps with a launcher icon are listed (which is
     * exactly the shareable set). Icon rasterizing for ~200 apps takes a moment,
     * so the query runs off the main thread; the result hops back to it.
     */
    private fun listLauncherApps(result: MethodChannel.Result) {
        val mainThread = Handler(Looper.getMainLooper())
        Thread {
            val apps = try {
                queryLauncherApps()
            } catch (e: Exception) {
                emptyList()
            }
            mainThread.post { result.success(apps) }
        }.start()
    }

    private fun queryLauncherApps(): List<Map<String, Any?>> {
        val pm = packageManager
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        @Suppress("DEPRECATION")
        val resolved = if (Build.VERSION.SDK_INT >= 33) {
            pm.queryIntentActivities(launcher, PackageManager.ResolveInfoFlags.of(0L))
        } else {
            pm.queryIntentActivities(launcher, 0)
        }
        return resolved
            .mapNotNull { it.activityInfo?.applicationInfo }
            .distinctBy { it.packageName } // multiple launcher activities → one row
            .filter { it.packageName != packageName }
            .mapNotNull { app ->
                val apkPath = app.sourceDir ?: return@mapNotNull null
                val baseSize = File(apkPath).length()
                if (baseSize <= 0L) return@mapNotNull null
                // An App Bundle install is a base APK plus config splits (ABI,
                // density, language) and marks the base `isSplitRequired`: on
                // its own it fails to install with INSTALL_FAILED_MISSING_SPLIT.
                // Hand every part to Dart, which bundles them into one archive.
                val splits = app.splitSourceDirs?.filter { File(it).length() > 0L }.orEmpty()
                val size = baseSize + splits.sumOf { File(it).length() }
                mapOf(
                    "name" to app.loadLabel(pm).toString(),
                    "package" to app.packageName,
                    "version" to versionNameOf(app.packageName).orEmpty(),
                    "apkPath" to apkPath,
                    "sizeBytes" to size,
                    "splitCount" to splits.size,
                    "splitPaths" to splits,
                    "icon" to iconPngOf(app),
                )
            }
            .sortedBy { (it["name"] as String).lowercase() }
    }

    private fun versionNameOf(pkg: String): String? = try {
        @Suppress("DEPRECATION")
        if (Build.VERSION.SDK_INT >= 33) {
            packageManager.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0L)).versionName
        } else {
            packageManager.getPackageInfo(pkg, 0).versionName
        }
    } catch (e: Exception) {
        null
    }

    /** Rasterize the launcher icon (adaptive/vector safe) to a small PNG. */
    private fun iconPngOf(app: ApplicationInfo): ByteArray? = try {
        val drawable = app.loadIcon(packageManager)
        val px = 96
        val bitmap = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        drawable.setBounds(0, 0, px, px)
        drawable.draw(Canvas(bitmap))
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        bitmap.recycle()
        out.toByteArray()
    } catch (e: Exception) {
        null
    }

    /** Read the primary clip's image (a content:// item) as `{bytes, mime}`, or null. */
    /// Whether the current clip is flagged as sensitive — a password manager
    /// or a password field sets `EXTRA_IS_SENSITIVE` (API 33+; the same extra
    /// is honoured by earlier OEM builds under its literal key). Such a clip is
    /// never synced: it is exactly the content that must not leave the device.
    private fun clipboardIsSensitive(clipboard: ClipboardManager): Boolean {
        val extras = clipboard.primaryClipDescription?.extras ?: return false
        val key = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ClipDescription.EXTRA_IS_SENSITIVE
        } else {
            "android.content.extra.IS_SENSITIVE"
        }
        return extras.getBoolean(key, false)
    }

    private fun clipboardImage(clipboard: ClipboardManager): Map<String, Any>? {
        return try {
            val clip = clipboard.primaryClip ?: return null
            val description = clip.description
            var mime: String? = null
            for (i in 0 until description.mimeTypeCount) {
                val t = description.getMimeType(i)
                if (t.startsWith("image/")) { mime = t; break }
            }
            for (i in 0 until clip.itemCount) {
                val uri = clip.getItemAt(i).uri ?: continue
                val resolvedMime = contentResolver.getType(uri) ?: mime ?: continue
                if (!resolvedMime.startsWith("image/")) continue
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: continue
                if (bytes.isEmpty()) continue
                return mapOf("bytes" to bytes, "mime" to resolvedMime)
            }
            null
        } catch (e: Exception) {
            null // no permission / provider gone — clipboard reads are best-effort
        }
    }

    /**
     * Put encoded image bytes on the clipboard: stage them in cache/clipboard/
     * and clip a FileProvider content:// URI (the system clipboard grants the
     * pasting app read access to clip URIs).
     */
    private fun setClipboardImage(clipboard: ClipboardManager, bytes: ByteArray?, mime: String): Boolean {
        if (bytes == null || bytes.isEmpty()) return false
        return try {
            val dir = File(cacheDir, "clipboard").apply { mkdirs() }
            // A single rotating name keeps stale staged clips from accumulating.
            val ext = when (mime) {
                "image/jpeg" -> "jpg"
                "image/gif" -> "gif"
                "image/webp" -> "webp"
                else -> "png"
            }
            val file = File(dir, "clip.$ext")
            file.writeBytes(bytes)
            val uri = FileProvider.getUriForFile(this, "$packageName.clipboard", file)
            clipboard.setPrimaryClip(ClipData.newUri(contentResolver, "image", uri))
            true
        } catch (e: Exception) {
            false
        }
    }

    /**
     * Android 10+ only delivers OnPrimaryClipChanged while the app has focus, so
     * an image copied in another app while we were backgrounded never bumps
     * [clipChanges] and the Dart poll skips it. Bump once on focus-gain so exactly
     * one clipboard re-read happens on resume, catching that missed copy.
     */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            clipChanges++
            clearSecret(focused = true)
        }
    }

    /**
     * Takes the copied secret off the clipboard once it is due, if it is still
     * the one copied. Android 10+ shows the clipboard only to the app in front,
     * so from the background nothing can be checked and it is tried again when
     * the app has focus.
     */
    private fun clearSecret(focused: Boolean) {
        val stamp = secretStamp ?: return
        if (System.currentTimeMillis() < secretDue) return
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val desc = clipboard.primaryClipDescription
        if (desc == null) {
            // In front, nothing there: emptied meanwhile. Behind: wait for focus.
            if (focused) secretStamp = null
            return
        }
        val ours = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            desc.timestamp == stamp
        } else {
            desc.label == secretLabel
        }
        if (ours) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                clipboard.clearPrimaryClip()
            } else {
                clipboard.setPrimaryClip(ClipData.newPlainText("", ""))
            }
        }
        secretStamp = null
    }

    /**
     * Back on the app's first screen sends the app to the background instead
     * of closing it, as Android 12 and later do for every app. Closing ended
     * the Flutter engine, and a Drive upload with it (2026-10-22, logcat).
     */
    override fun popSystemNavigator(): Boolean {
        moveTaskToBack(true)
        return true
    }

    override fun onDestroy() {
        hotspot?.dispose()
        hotspot = null
        secretHandler.removeCallbacks(secretClear)
        clipListener?.let {
            (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager)
                .removePrimaryClipChangedListener(it)
        }
        clipListener = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent, initial = false)
    }

    private fun handleShareIntent(intent: Intent?, initial: Boolean) {
        intent ?: return
        val uris = ArrayList<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> extractStream(intent)?.let { uris.add(it) }
            Intent.ACTION_SEND_MULTIPLE -> extractStreams(intent)?.let { uris.addAll(it) }
            else -> return
        }
        if (uris.isEmpty()) return

        val paths = uris.mapNotNull { copyToCache(it) }
        // Consume the intent so a rotation / resume doesn't re-deliver the share.
        intent.action = null
        intent.removeExtra(Intent.EXTRA_STREAM)
        if (paths.isEmpty()) return

        if (initial) {
            pending = paths
        } else {
            shareChannel?.invokeMethod("onShare", paths)
        }
    }

    @Suppress("DEPRECATION")
    private fun extractStream(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }

    @Suppress("DEPRECATION")
    private fun extractStreams(intent: Intent): ArrayList<Uri>? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
        }

    /** Copy a shared content:// (or file://) URI into cache; returns its path. */
    private fun copyToCache(uri: Uri): String? {
        return try {
            val name = queryName(uri) ?: "shared-${System.currentTimeMillis()}"
            val dir = File(cacheDir, "shared").apply { mkdirs() }
            var out = File(dir, name)
            // Avoid clobbering a same-named file from a previous share.
            if (out.exists()) {
                val dot = name.lastIndexOf('.')
                val stem = if (dot > 0) name.substring(0, dot) else name
                val ext = if (dot > 0) name.substring(dot) else ""
                out = File(dir, "$stem-${System.currentTimeMillis()}$ext")
            }
            contentResolver.openInputStream(uri)?.use { input ->
                out.outputStream().use { input.copyTo(it) }
            } ?: return null
            out.absolutePath
        } catch (e: Exception) {
            null
        }
    }

    private fun queryName(uri: Uri): String? {
        if (uri.scheme == "file") return uri.lastPathSegment
        var name: String? = null
        contentResolver.query(uri, null, null, null, null)?.use { c ->
            val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (idx >= 0 && c.moveToFirst()) name = c.getString(idx)
        }
        return name
    }

    private fun originalMedia(copy: File): Map<String, Any>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || !copy.exists()) return null
        val size = copy.length()
        val base = copy.nameWithoutExtension
        data class Hit(val uri: Uri, val name: String, val path: String?, val modifiedS: Long)
        val hits = mutableListOf<Hit>()
        for (collection in listOf(
            android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            android.provider.MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        )) {
            contentResolver.query(
                collection,
                arrayOf(
                    android.provider.BaseColumns._ID,
                    android.provider.MediaStore.MediaColumns.DISPLAY_NAME,
                    android.provider.MediaStore.MediaColumns.DATE_MODIFIED,
                    android.provider.MediaStore.MediaColumns.DATA,
                ),
                "${android.provider.MediaStore.MediaColumns.SIZE} = ?",
                arrayOf(size.toString()),
                null,
            )?.use { c ->
                while (c.moveToNext()) {
                    val name = c.getString(1) ?: continue
                    if (name.substringBeforeLast('.') != base) continue
                    hits.add(
                        Hit(
                            android.content.ContentUris.withAppendedId(collection, c.getLong(0)),
                            name,
                            c.getString(3),
                            c.getLong(2),
                        ),
                    )
                }
            }
        }
        // Two different files with one name and size: no way to tell.
        val hit = hits.singleOrNull() ?: return null
        val raw = hit.path?.let { File(it) }?.takeIf {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                Environment.isExternalStorageManager() && it.canRead()
        }
        val located = checkSelfPermission(android.Manifest.permission.ACCESS_MEDIA_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        val input = when {
            raw != null -> raw.inputStream()
            located -> contentResolver.openInputStream(
                android.provider.MediaStore.setRequireOriginal(hit.uri),
            )
            else -> null
        }
        if (input != null) {
            val tmp = File(copy.parentFile, ".${copy.name}.original")
            input.use { inp -> tmp.outputStream().use { inp.copyTo(it) } }
            if (tmp.length() == size) {
                if (!tmp.renameTo(copy)) tmp.delete()
            } else {
                tmp.delete()
            }
        }
        val ms = raw?.lastModified()?.takeIf { it > 0 } ?: (hit.modifiedS * 1000)
        return mapOf("name" to hit.name, "mtime" to ms)
    }

    private fun lastModifiedOf(uri: Uri): Long? {
        // DocumentsProvider rows (Files app, Drive, …) expose `last_modified` in
        // ms; MediaStore rows expose `date_modified` in seconds. Ask for both,
        // use whichever the provider filled in. A provider may throw on an
        // unknown column, so the two are queried separately.
        val cols = listOf(
            android.provider.DocumentsContract.Document.COLUMN_LAST_MODIFIED to 1L,
            android.provider.MediaStore.MediaColumns.DATE_MODIFIED to 1000L,
        )
        for ((column, scale) in cols) {
            try {
                contentResolver.query(uri, arrayOf(column), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val i = c.getColumnIndex(column)
                        if (i >= 0 && !c.isNull(i)) {
                            val v = c.getLong(i) * scale
                            if (v > 0) return v
                        }
                    }
                }
            } catch (_: Exception) {
                // Column unsupported by this provider — try the next.
            }
        }
        return null
    }
}
