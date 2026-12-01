package com.lxmw.musicapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.provider.Settings
import android.view.Gravity
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient

/**
 * Foreground service that owns the YouTube player WebView.
 */
class WebViewPlayerService : Service() {

    companion object {
        const val CHANNEL_ID = "webview_player"
        const val NOTIFICATION_ID = 0x77
        const val ACTION_START = "com.lxmw.musicapp.START"
        const val ACTION_STOP = "com.lxmw.musicapp.STOP"

        @Volatile var instance: WebViewPlayerService? = null
            private set

        val pendingJs = mutableListOf<String>()
    }

    private var _webView: WebView? = null
    val webView: WebView? get() = _webView
    private var wakeLock: PowerManager.WakeLock? = null

    // Pending download state: set before playing the video to download
    @Volatile private var pendingDownloadId: String? = null
    @Volatile private var pendingDownloadPath: String? = null
    @Volatile private var downloadOutput: java.io.FileOutputStream? = null
    @Volatile private var downloadReceived: Long = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) { stopSelf(); return START_NOT_STICKY }
        startAsForeground()
        if (_webView == null) {
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                createWebView()
                ensureOverlayWindow()
            }
        }
        return START_STICKY
    }

    private fun startAsForeground() {
        val n = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
            startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        else
            startForeground(NOTIFICATION_ID, n)
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(CHANNEL_ID, "Background Playback", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Keeps YouTube playback alive when the screen is off"
                setShowBadge(false)
            }
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).createNotificationChannel(ch)
        }
    }

    private fun buildNotification(): Notification {
        val pi = PendingIntent.getActivity(this, 0,
            packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val b = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, CHANNEL_ID)
        else @Suppress("DEPRECATION") Notification.Builder(this)
        return b.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("Music").setContentText("Playing in background")
            .setContentIntent(pi).setOngoing(true).build()
    }

    // ── WebView ────────────────────────────────────────────────────────────

    fun createWebView(): WebView {
        if (_webView != null) return _webView!!

        val wv = WebView(this).apply {
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                mediaPlaybackRequiresUserGesture = false
                cacheMode = WebSettings.LOAD_DEFAULT
                allowFileAccess = false
                allowContentAccess = false
                userAgentString = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
                mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
            }
            webViewClient = object : WebViewClient() {
                override fun shouldInterceptRequest(
                    view: WebView?,
                    request: android.webkit.WebResourceRequest?
                ): android.webkit.WebResourceResponse? {
                    val url = request?.url?.toString() ?: return null
                    if (!url.contains("googlevideo.com") || !url.contains("videoplayback")) return null

                    val dlId = pendingDownloadId ?: return null
                    val dlPath = pendingDownloadPath ?: return null

                    // Skip tiny segment requests (rn= > 2 means subsequent SABR chunks)
                    val rnMatch = Regex("[?&]rn=(\\d+)").find(url)
                    val segNum = rnMatch?.groupValues?.get(1)?.toIntOrNull() ?: 0
                    if (segNum > 2) return null

                    android.util.Log.d("DownloadService", "Intercepting for download (rn=$segNum): ${url.take(100)}")

                    // Strip SABR params to get a plain MP4 response
                    val plainUrl = url
                        .replace(Regex("[&?]sabr=\\d+"), "")
                        .replace(Regex("[&?]alr=yes"), "")
                        .replace(Regex("[&?]sq=\\d+"), "")
                        .replace(Regex("[&?]rn=\\d+"), "")
                        .replace(Regex("[&?]rbuf=\\d+"), "")
                        .replace(Regex("[&?]range=\\d+-\\d+"), "")

                    android.util.Log.d("DownloadService", "Plain URL: ${plainUrl.take(100)}")

                    return try {
                        val client = okhttp3.OkHttpClient.Builder()
                            .connectTimeout(30, java.util.concurrent.TimeUnit.SECONDS)
                            .readTimeout(300, java.util.concurrent.TimeUnit.SECONDS)
                            .build()

                        val cookies = android.webkit.CookieManager.getInstance()
                            .getCookie("https://www.youtube.com") ?: ""

                        // Use the yt-dlp style User-Agent that accompanies the URL extraction
                        val req = okhttp3.Request.Builder()
                            .url(plainUrl)
                            .header("User-Agent", "com.google.android.youtube/19.13.36 (Linux; U; Android 11) gzip")
                            .header("Accept", "*/*")
                            .header("Accept-Encoding", "gzip")
                            .header("X-Goog-Api-Format-Version", "2")
                            .apply { if (cookies.isNotEmpty()) header("Cookie", cookies) }
                            .build()

                        val resp = client.newCall(req).execute()
                        android.util.Log.d("DownloadService", "OkHttp: ${resp.code} ct=${resp.header("Content-Type")} len=${resp.header("Content-Length")}")

                        if (!resp.isSuccessful) {
                            android.util.Log.e("DownloadService", "OkHttp failed: ${resp.code}")
                            return null
                        }

                        val contentType = resp.header("Content-Type", "audio/mp4")!!
                        val contentLength = resp.header("Content-Length")?.toLongOrNull() ?: 0L

                        MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                            """{"id":"$dlId","total":$contentLength,"started":true}""")

                        // TeeInputStream: pipe bytes to file while Chromium reads
                        val file = java.io.File(dlPath)
                        file.parentFile?.mkdirs()
                        val fos = java.io.FileOutputStream(file)
                        downloadOutput = fos
                        downloadReceived = 0L

                        val bodyStream = resp.body!!.byteStream()
                        val tee = object : java.io.InputStream() {
                            override fun read(): Int {
                                val b = bodyStream.read()
                                if (b != -1) {
                                    fos.write(b)
                                    downloadReceived++
                                    if (downloadReceived % (512 * 1024) == 0L) {
                                        MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                            """{"id":"$dlId","received":$downloadReceived}""")
                                    }
                                } else {
                                    fos.flush()
                                    fos.close()
                                    android.util.Log.d("DownloadService", "Tee complete, bytes=$downloadReceived")
                                    MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                        """{"id":"$dlId","received":$downloadReceived}""")
                                    MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                        """{"id":"$dlId","done":true}""")
                                    pendingDownloadId = null
                                    pendingDownloadPath = null
                                }
                                return b
                            }
                            override fun read(b: ByteArray, off: Int, len: Int): Int {
                                val n = bodyStream.read(b, off, len)
                                if (n > 0) {
                                    fos.write(b, off, n)
                                    downloadReceived += n
                                    if (downloadReceived % (512 * 1024) < n) {
                                        MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                            """{"id":"$dlId","received":$downloadReceived}""")
                                    }
                                } else if (n == -1) {
                                    fos.flush()
                                    fos.close()
                                    android.util.Log.d("DownloadService", "Tee complete, bytes=$downloadReceived")
                                    MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                        """{"id":"$dlId","received":$downloadReceived}""")
                                    MainActivity.forwardDownloadChunk(this@WebViewPlayerService,
                                        """{"id":"$dlId","done":true}""")
                                    pendingDownloadId = null
                                    pendingDownloadPath = null
                                }
                                return n
                            }
                            override fun close() { bodyStream.close() }
                        }

                        val headers = mutableMapOf<String, String>()
                        resp.headers.forEach { (k, v) -> headers[k] = v }
                        headers["Access-Control-Allow-Origin"] = "*"

                        android.webkit.WebResourceResponse(contentType, "UTF-8", resp.code, "OK", headers, tee)
                    } catch (e: Exception) {
                        android.util.Log.e("DownloadService", "Intercept error: ${e.message}")
                        null
                    }
                }
            }
            webChromeClient = WebChromeClient()
            addJavascriptInterface(JsBridge(), "AndroidBridge")
        }

        android.webkit.CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true)
        wv.loadUrl("https://music-app-server-950104611859.us-central1.run.app/player")

        _webView = wv

        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            pendingJs.forEach { wv.evaluateJavascript(it, null) }
            pendingJs.clear()
        }, 2000)

        return wv
    }

    fun ensureOverlayWindow() {
        val wv = _webView ?: return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        if (!Settings.canDrawOverlays(this)) return
        if (wv.parent != null) return

        val density = resources.displayMetrics.density
        val widthPx = (200 * density).toInt()
        val heightPx = (112 * density).toInt()

        val params = WindowManager.LayoutParams(
            widthPx, heightPx,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = -widthPx
            y = 0
        }

        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        try { wm.addView(wv, params) } catch (e: Exception) { }
    }

    fun sendCommand(js: String) {
        val wv = _webView
        if (wv == null) pendingJs.add(js)
        else wv.evaluateJavascript(js, null)
    }

    fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MusicApp:WebViewPlayer").also {
            it.setReferenceCounted(false)
            it.acquire(6 * 60 * 60 * 1000L)
        }
    }

    fun releaseWakeLock() {
        if (wakeLock?.isHeld == true) wakeLock?.release()
        wakeLock = null
    }

    /**
     * Prime the interceptor to tee the NEXT googlevideo audio requests to file.
     * Does NOT reload the video — if the song is currently playing, its ongoing
     * segments get captured. If not playing, caller should ensure the song loads.
     */
    fun startWebViewDownload(videoId: String, destPath: String) {
        android.util.Log.d("DownloadService", "startWebViewDownload: $videoId → $destPath")
        downloadOutput?.runCatching { close() }
        downloadOutput = null
        downloadReceived = 0L
        pendingDownloadPath = destPath
        pendingDownloadId = videoId

        // Resolve the audio URL from our server proxy (URL will be locked to
        // server IP, but we'll try fetching it with Android's DownloadManager
        // which uses a different HTTP stack than OkHttp/HttpURLConnection)
        Thread {
            try {
                val client = okhttp3.OkHttpClient.Builder()
                    .connectTimeout(30, java.util.concurrent.TimeUnit.SECONDS)
                    .readTimeout(30, java.util.concurrent.TimeUnit.SECONDS)
                    .build()

                val resolveResp = client.newCall(
                    okhttp3.Request.Builder()
                        .url("https://music-app-server-950104611859.us-central1.run.app/player/resolve/$videoId")
                        .build()
                ).execute()

                val body = resolveResp.body?.string() ?: ""
                android.util.Log.d("DownloadService", "resolve: ${body.take(200)}")
                val json = org.json.JSONObject(body)

                if (json.has("error")) {
                    MainActivity.forwardDownloadChunk(this,
                        """{"id":"$videoId","error":"${json.getString("error").take(100)}"}""")
                    return@Thread
                }

                val audioUrl = json.getString("url")
                val totalSize = json.optLong("contentLength", 0L)
                android.util.Log.d("DownloadService", "Trying DownloadManager for $videoId")

                // Use Android's DownloadManager — different HTTP stack than OkHttp
                val cookies = android.webkit.CookieManager.getInstance()
                    .getCookie("https://www.youtube.com") ?: ""

                val dm = getSystemService(Context.DOWNLOAD_SERVICE) as android.app.DownloadManager
                val dmReq = android.app.DownloadManager.Request(android.net.Uri.parse(audioUrl)).apply {
                    addRequestHeader("User-Agent", "com.google.android.youtube/19.13.36 (Linux; U; Android 11) gzip")
                    if (cookies.isNotEmpty()) addRequestHeader("Cookie", cookies)
                    setDestinationUri(android.net.Uri.fromFile(java.io.File(destPath)))
                    setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_HIDDEN)
                }
                val dmId = dm.enqueue(dmReq)
                android.util.Log.d("DownloadService", "DownloadManager enqueued: $dmId")

                MainActivity.forwardDownloadChunk(this,
                    """{"id":"$videoId","total":$totalSize,"started":true}""")

                // Poll progress
                val query = android.app.DownloadManager.Query().setFilterById(dmId)
                var done = false
                while (!done) {
                    Thread.sleep(1000)
                    val cursor = dm.query(query)
                    if (cursor.moveToFirst()) {
                        val statusIdx = cursor.getColumnIndex(android.app.DownloadManager.COLUMN_STATUS)
                        val bytesIdx = cursor.getColumnIndex(android.app.DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)
                        val reasonIdx = cursor.getColumnIndex(android.app.DownloadManager.COLUMN_REASON)
                        val status = cursor.getInt(statusIdx)
                        val bytes = cursor.getLong(bytesIdx)
                        val reason = cursor.getInt(reasonIdx)
                        android.util.Log.d("DownloadService", "DM status=$status bytes=$bytes reason=$reason")
                        when (status) {
                            android.app.DownloadManager.STATUS_SUCCESSFUL -> {
                                MainActivity.forwardDownloadChunk(this, """{"id":"$videoId","received":$bytes}""")
                                MainActivity.forwardDownloadChunk(this, """{"id":"$videoId","done":true}""")
                                done = true
                            }
                            android.app.DownloadManager.STATUS_FAILED -> {
                                MainActivity.forwardDownloadChunk(this,
                                    """{"id":"$videoId","error":"DownloadManager failed reason=$reason"}""")
                                done = true
                            }
                            android.app.DownloadManager.STATUS_RUNNING -> {
                                MainActivity.forwardDownloadChunk(this, """{"id":"$videoId","received":$bytes}""")
                            }
                        }
                    }
                    cursor.close()
                }
            } catch (e: Exception) {
                android.util.Log.e("DownloadService", "download failed: ${e.message}")
                MainActivity.forwardDownloadChunk(this,
                    """{"id":"$videoId","error":"${e.message?.take(100)?.replace("\"","'")}"}""")
            }
        }.start()
    }

    // ── JS Bridge ─────────────────────────────────────────────────────────

    private inner class JsBridge {
        @JavascriptInterface
        fun onEvent(json: String) {
            MainActivity.forwardWebEvent(this@WebViewPlayerService, json)
        }

        @JavascriptInterface
        fun onDownloadChunk(json: String) {
            MainActivity.forwardDownloadChunk(this@WebViewPlayerService, json)
        }
    }

    override fun onDestroy() {
        releaseWakeLock()
        _webView?.let { wv ->
            (wv.parent as? android.view.ViewGroup)?.removeView(wv)
            wv.destroy()
        }
        _webView = null
        instance = null
        super.onDestroy()
    }
}
