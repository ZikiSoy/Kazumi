package com.example.kazumi

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Intent
import android.content.IntentFilter
import android.content.BroadcastReceiver
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.app.RemoteAction
import android.graphics.Color
import android.graphics.Rect
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Bundle
import android.os.StatFs
import android.net.Uri
import android.app.PictureInPictureParams
import android.graphics.drawable.Icon
import android.util.Rational
import android.view.View
import androidx.annotation.NonNull
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServiceActivity
import java.io.File

class MainActivity: AudioServiceActivity() {
    private val CHANNEL = "com.predidit.kazumi/intent"
    private val STORAGE_CHANNEL = "com.predidit.kazumi/storage"
    private val PIP_CHANNEL = "com.predidit.kazumi/pip"
    private val MX_PLAYER_PRO_PACKAGE = "com.mxtech.videoplayer.pro"
    private val MX_PLAYER_PRO_ACTIVITY = "com.mxtech.videoplayer.pro.ActivityScreen"
    private var intentChannel: MethodChannel? = null
    private var pipChannel: MethodChannel? = null
    private var downloadDirectoryChannel: MethodChannel? = null
    private var downloadDirectoryHandler: DownloadDirectoryHandler? = null
    private var hlsConverterChannel: MethodChannel? = null
    private var hlsToMp4Converter: HlsToMp4Converter? = null

    private var pipIsPlaying = false
    private var pipDanmakuEnabled = false
    private var pipActionReceiverRegistered = false
    private var autoEnterPipOnHomeGesture = false
    private var pipInPlayerPage = false
    private var pipAspectWidth = 16
    private var pipAspectHeight = 9
    private var pipSourceRect: Rect? = null
    private var inPipMode = false
    private var systemBarsHidden = false
    private var originalWindowBackground: Drawable? = null
    private var windowBackgroundOverridden = false

    private val actionPipPlayPause = "com.predidit.kazumi.pip.PLAY_PAUSE"
    private val actionPipForward = "com.predidit.kazumi.pip.FORWARD"
    private val actionPipToggleDanmaku = "com.predidit.kazumi.pip.TOGGLE_DANMAKU"

    // Ratios outside [1:2.39, 2.39:1] make enterPictureInPictureMode throw.
    private val maxPipAspectRatio = 2.39f

    private val pipActionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: android.content.Context?, intent: Intent?) {
            val action = intent?.action ?: return
            when (action) {
                actionPipPlayPause -> notifyFlutterPipAction("play_pause")
                actionPipForward -> notifyFlutterPipAction("forward")
                actionPipToggleDanmaku -> notifyFlutterPipAction("toggle_danmaku")
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        registerPipActionReceiverIfNeeded()
    }

    override fun onDestroy() {
        downloadDirectoryChannel?.setMethodCallHandler(null)
        downloadDirectoryChannel = null
        downloadDirectoryHandler?.dispose()
        downloadDirectoryHandler = null
        hlsConverterChannel?.setMethodCallHandler(null)
        hlsConverterChannel = null
        hlsToMp4Converter?.dispose()
        hlsToMp4Converter = null
        unregisterPipActionReceiverIfNeeded()
        // audio_service stays bound for the whole activity lifetime, so its
        // own stopSelf() never destroys a service started for playback.
        stopService(Intent(this, AudioService::class.java))
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            applySystemBarsState()
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        syncPictureInPictureMode()
    }

    @Suppress("DEPRECATION")
    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode)
        syncPictureInPictureMode()
    }

    override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        downloadDirectoryHandler = DownloadDirectoryHandler(this)
        downloadDirectoryChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, DownloadDirectoryHandler.CHANNEL
        )
        downloadDirectoryChannel?.setMethodCallHandler(downloadDirectoryHandler)
        hlsToMp4Converter = HlsToMp4Converter(applicationContext)
        hlsConverterChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, HlsToMp4Converter.CHANNEL
        )
        hlsConverterChannel?.setMethodCallHandler(hlsToMp4Converter)
        intentChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        intentChannel?.setMethodCallHandler { call, result ->
            if (call.method == "openWithMime") {
                val url = call.argument<String>("url")
                val mimeType = call.argument<String>("mimeType")
                val title = call.argument<String>("title")
                if (url != null && mimeType != null) {
                    try {
                        openWithMime(url, mimeType, title)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("LAUNCH_FAILED", e.message, null)
                    }
                } else {
                    result.error("INVALID_ARGUMENT", "URL and MIME type required", null)
                }
            } else if (call.method == "isMxPlayerProInstalled") {
                result.success(isPackageInstalled(MX_PLAYER_PRO_PACKAGE))
            } else if (call.method == "openWithMxPlayerPro") {
                val url = call.argument<String>("url")
                if (url.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "URL or file path required", null)
                    return@setMethodCallHandler
                }
                if (!isPackageInstalled(MX_PLAYER_PRO_PACKAGE)) {
                    result.error("NOT_INSTALLED", "MX Player Pro is not installed", null)
                    return@setMethodCallHandler
                }
                val mimeType = call.argument<String>("mimeType")
                val title = call.argument<String>("title")
                val headers = call.argument<Map<String, String>>("headers")
                val positionMs = call.argument<Number>("positionMs")?.toInt()
                try {
                    openWithMxPlayerPro(url, mimeType, title, headers, positionMs)
                    result.success(null)
                } catch (e: Exception) {
                    result.error("LAUNCH_FAILED", e.message, null)
                }
            } else if (call.method == "getAndroidSdkVersion") {
                val sdkVersion = getAndroidSdkVersion()
                result.success(sdkVersion)
            } else if (call.method == "setSystemBarsHidden") {
                systemBarsHidden = call.arguments as? Boolean ?: false
                applySystemBarsState()
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "getAvailableStorage") {
                val path = call.argument<String>("path") ?: filesDir.absolutePath
                val availableBytes = getAvailableStorage(path)
                result.success(availableBytes)
            } else {
                result.notImplemented()
            }
        }

        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PIP_CHANNEL)
        pipChannel?.setMethodCallHandler { call, result ->
            if (call.method == "isPictureInPictureSupported") {
                result.success(isPictureInPictureSupported())
            } else if (call.method == "enterPictureInPictureMode") {
                pipAspectWidth = call.argument<Int>("width") ?: pipAspectWidth
                pipAspectHeight = call.argument<Int>("height") ?: pipAspectHeight
                val entered = enterPictureInPicture()
                result.success(entered)
            } else if (call.method == "updatePictureInPictureActions") {
                val playing = call.argument<Boolean>("playing") ?: false
                val danmakuEnabled = call.argument<Boolean>("danmakuEnabled") ?: false
                pipAspectWidth = call.argument<Int>("width") ?: pipAspectWidth
                pipAspectHeight = call.argument<Int>("height") ?: pipAspectHeight
                updatePipSourceRect(call)
                updatePictureInPictureActions(playing, danmakuEnabled)
                result.success(true)
            } else if (call.method == "setAndroidAutoEnterPIPEnabled") {
                autoEnterPipOnHomeGesture = call.argument<Boolean>("enabled") ?: false
                refreshPictureInPictureParamsIfNeeded()
                result.success(true)
            } else if (call.method == "setAndroidPIPInPlayerPage") {
                pipInPlayerPage = call.argument<Boolean>("inPlayerPage") ?: false
                if (!pipInPlayerPage) {
                    pipSourceRect = null
                }
                refreshWindowBackground()
                refreshPictureInPictureParamsIfNeeded()
                result.success(true)
            } else {
                result.notImplemented()
            }
        }
    }

    private fun isPackageInstalled(pkg: String): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(pkg, 0)
            }
            true
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

    private fun resolveMediaUri(urlOrPath: String): Pair<Uri, Boolean> {
        val trimmed = urlOrPath.trim()
        val parsed = Uri.parse(trimmed)
        val scheme = parsed.scheme?.lowercase()
        if (scheme == "http" || scheme == "https" || scheme == "content") {
            return parsed to false
        }
        val localFile = if (scheme == "file") {
            File(parsed.path ?: trimmed)
        } else {
            File(trimmed)
        }
        val contentUri = FileProvider.getUriForFile(
            this,
            "$packageName.kazumi.fileprovider",
            localFile
        )
        return contentUri to true
    }

    private fun inferMimeType(urlOrPath: String, requestedMimeType: String?): String {
        if (!requestedMimeType.isNullOrBlank()) return requestedMimeType
        val cleanPath = Uri.parse(urlOrPath).path?.lowercase() ?: urlOrPath.lowercase()
        return when {
            cleanPath.endsWith(".m3u8") -> "application/x-mpegURL"
            cleanPath.endsWith(".mkv") -> "video/x-matroska"
            cleanPath.endsWith(".ts") -> "video/mp2t"
            cleanPath.endsWith(".webm") -> "video/webm"
            cleanPath.endsWith(".flv") -> "video/x-flv"
            cleanPath.endsWith(".mov") -> "video/quicktime"
            cleanPath.endsWith(".mp4") || cleanPath.endsWith(".m4v") -> "video/mp4"
            else -> "video/*"
        }
    }

    private fun openWithMime(url: String, mimeType: String, title: String? = null) {
        val (uri, isLocal) = resolveMediaUri(url)
        val resolvedMime = inferMimeType(url, mimeType)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, resolvedMime)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (isLocal) {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            if (!title.isNullOrBlank()) {
                putExtra("title", title)
            }
        }
        startActivity(intent)
    }

    private fun openWithMxPlayerPro(
        url: String,
        mimeType: String?,
        title: String?,
        headers: Map<String, String>?,
        positionMs: Int?
    ) {
        val (uri, isLocal) = resolveMediaUri(url)
        val resolvedMime = inferMimeType(url, mimeType)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, resolvedMime)
            setPackage(MX_PLAYER_PRO_PACKAGE)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (isLocal) {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            if (!title.isNullOrBlank()) {
                putExtra("title", title)
            }
            if (positionMs != null && positionMs > 0) {
                putExtra("position", positionMs)
            }
            if (!isLocal && !headers.isNullOrEmpty()) {
                val flatHeaders = ArrayList<String>(headers.size * 2)
                for ((key, value) in headers) {
                    if (key.isNotBlank() && value.isNotBlank()) {
                        flatHeaders.add(key)
                        flatHeaders.add(value)
                    }
                }
                if (flatHeaders.isNotEmpty()) {
                    putExtra("headers", flatHeaders.toTypedArray())
                }
            }
        }
        // Prefer MX Player Pro's direct playback activity when available.
        val directActivity = ComponentName(MX_PLAYER_PRO_PACKAGE, MX_PLAYER_PRO_ACTIVITY)
        val probe = Intent(intent).setComponent(directActivity)
        if (probe.resolveActivity(packageManager) != null) {
            intent.component = directActivity
        }
        if (isLocal) {
            grantUriPermission(MX_PLAYER_PRO_PACKAGE, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(intent)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        downloadDirectoryHandler?.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        downloadDirectoryHandler?.onRequestPermissionsResult(requestCode)
    }

    private fun getAndroidSdkVersion(): Int {
        return Build.VERSION.SDK_INT
    }

    // System bars belong to the full size window; replayed on leaving PiP.
    private fun applySystemBarsState() {
        if (inPipMode) {
            return
        }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        if (systemBarsHidden) {
            controller.systemBarsBehavior =
                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
        } else {
            controller.show(WindowInsetsCompat.Type.systemBars())
        }
    }

    // Either PiP callback may arrive first, depending on the device.
    private fun syncPictureInPictureMode() {
        val current = isInPictureInPictureMode
        if (current != inPipMode) {
            inPipMode = current
            pipChannel?.invokeMethod("onModeChanged", mapOf("isInPipMode" to current))
            refreshWindowBackground()
        }
        applySystemBarsState()
    }

    // Cover the surface with black until Flutter renders the resized frame.
    private fun refreshWindowBackground() {
        val blackBackground = inPipMode || pipInPlayerPage
        if (blackBackground == windowBackgroundOverridden) {
            return
        }
        if (blackBackground) {
            originalWindowBackground = window.decorView.background
            window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        } else {
            window.setBackgroundDrawable(originalWindowBackground)
            originalWindowBackground = null
        }
        windowBackgroundOverridden = blackBackground
    }

    private fun isPictureInPictureSupported(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return false
        }
        return packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    }

    private fun enterPictureInPicture(): Boolean {
        if (!isPictureInPictureSupported()) {
            return false
        }
        if (isInPictureInPictureMode) {
            return true
        }
        return try {
            enterPictureInPictureMode(buildPictureInPictureParams())
        } catch (e: Exception) {
            false
        }
    }

    private fun updatePictureInPictureActions(
        playing: Boolean,
        danmakuEnabled: Boolean
    ) {
        if (!isPictureInPictureSupported()) {
            return
        }
        pipIsPlaying = playing
        pipDanmakuEnabled = danmakuEnabled
        refreshPictureInPictureParamsIfNeeded()
    }

    // In picture in picture the rect would describe the small window, so the
    // pre-PiP one is kept as the expand back target.
    private fun updatePipSourceRect(call: MethodCall) {
        if (inPipMode) {
            return
        }
        val left = call.argument<Int>("sourceLeft") ?: return
        val top = call.argument<Int>("sourceTop") ?: return
        val right = call.argument<Int>("sourceRight") ?: return
        val bottom = call.argument<Int>("sourceBottom") ?: return
        if (right <= left || bottom <= top) {
            return
        }
        pipSourceRect = Rect(left, top, right, bottom)
    }

    private fun buildPipSourceRectHint(): Rect? {
        val rect = pipSourceRect ?: return null
        val contentView = window.decorView.findViewById<View>(android.R.id.content) ?: return null
        val contentBounds = Rect()
        if (!contentView.getGlobalVisibleRect(contentBounds)) {
            return null
        }
        val hint = Rect(rect)
        hint.offset(contentBounds.left, contentBounds.top)
        if (!hint.intersect(contentBounds) || hint.isEmpty) {
            return null
        }
        return hint
    }

    private fun buildPipAspectRatio(): Rational {
        val width = if (pipAspectWidth > 0) pipAspectWidth else 16
        val height = if (pipAspectHeight > 0) pipAspectHeight else 9
        val ratio = width.toFloat() / height.toFloat()
        return when {
            ratio > maxPipAspectRatio -> Rational(239, 100)
            ratio < 1f / maxPipAspectRatio -> Rational(100, 239)
            else -> Rational(width, height)
        }
    }

    private fun buildPictureInPictureParams(): PictureInPictureParams {
        val actions = buildPipActions()
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(buildPipAspectRatio())
        buildPipSourceRectHint()?.let { builder.setSourceRectHint(it) }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(autoEnterPipOnHomeGesture && pipInPlayerPage)
            // The crossfade alternative is driven by a window snapshot, which
            // holds no video surface and fades through an empty window.
            builder.setSeamlessResizeEnabled(true)
        }
        if (actions.isNotEmpty()) {
            builder.setActions(actions)
        }
        return builder.build()
    }

    private fun refreshPictureInPictureParamsIfNeeded() {
        if (!isPictureInPictureSupported()) {
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                setPictureInPictureParams(buildPictureInPictureParams())
            } catch (e: Exception) {
                // The activity can reject params while it is not resumed.
            }
        }
    }

    private fun buildPipActions(): List<RemoteAction> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return emptyList()
        }

        val allActions = mutableListOf<RemoteAction>(
            createPipAction(
                action = actionPipToggleDanmaku,
                requestCode = 1003,
                iconRes = if (pipDanmakuEnabled) R.drawable.ic_pip_danmaku_on else R.drawable.ic_pip_danmaku_off,
                title = if (pipDanmakuEnabled) "Danmaku On" else "Danmaku Off",
                description = if (pipDanmakuEnabled) "Turn off danmaku" else "Turn on danmaku",
                enabled = true
            ),
            createPipAction(
                action = actionPipPlayPause,
                requestCode = 1001,
                iconRes = if (pipIsPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                title = if (pipIsPlaying) "Pause" else "Play",
                description = if (pipIsPlaying) "Pause playback" else "Play playback",
                enabled = true
            ),
            createPipAction(
                action = actionPipForward,
                requestCode = 1002,
                iconRes = R.drawable.ic_pip_forward_80,
                title = "Forward",
                description = "Forward by custom seconds",
                enabled = true
            )
        )

        val maxActions = maxNumPictureInPictureActions
        if (allActions.size > maxActions) {
            allActions.subList(maxActions, allActions.size).clear()
        }
        return allActions
    }

    private fun createPipAction(
        action: String,
        requestCode: Int,
        iconRes: Int,
        title: String,
        description: String,
        enabled: Boolean
    ): RemoteAction {
        val intent = Intent(action).setPackage(packageName)
        val pendingIntent = PendingIntent.getBroadcast(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return RemoteAction(
            Icon.createWithResource(this, iconRes),
            title,
            description,
            pendingIntent
        ).apply {
            setEnabled(enabled)
        }
    }

    private fun notifyFlutterPipAction(action: String) {
        pipChannel?.invokeMethod("onAction", mapOf("action" to action))
    }

    private fun registerPipActionReceiverIfNeeded() {
        if (pipActionReceiverRegistered || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val filter = IntentFilter().apply {
            addAction(actionPipPlayPause)
            addAction(actionPipForward)
            addAction(actionPipToggleDanmaku)
        }
        ContextCompat.registerReceiver(
            this,
            pipActionReceiver,
            filter,
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        pipActionReceiverRegistered = true
    }

    private fun unregisterPipActionReceiverIfNeeded() {
        if (!pipActionReceiverRegistered) {
            return
        }
        unregisterReceiver(pipActionReceiver)
        pipActionReceiverRegistered = false
    }

    private fun getAvailableStorage(path: String): Long {
        return try {
            val stat = StatFs(path)
            stat.availableBlocksLong * stat.blockSizeLong
        } catch (e: Exception) {
            -1L
        }
    }
}
