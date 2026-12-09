package app.kumo.vpn

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import org.json.JSONObject

/** What the FreeSocks page ended with, handed to the app once (see [take]). */
object FreeSocksResult {
    @Volatile var url: String? = null
    @Volatile var account: String? = null
    @Volatile var method: String? = null
    @Volatile var switched = false

    /** The result as JSON, or null when the page ended with nothing. The values are cleared. */
    fun take(): String? {
        val json = JSONObject()
        url?.let { json.put("url", it) }
        account?.let { json.put("account", it) }
        method?.let { json.put("method", it) }
        if (switched) json.put("switched", true)
        url = null
        account = null
        method = null
        switched = false
        return if (json.length() == 0) null else json.toString()
    }
}

/**
 * freesocks.org in a WebView, driven by a script so that the user only does what a program may not do for them (the check
 * "I'm human"). Two jobs: "create" makes an account and its key with the chosen way of connecting and place, and "login" signs in
 * with the saved account number and switches the key to the chosen way. What the page ends with is put in [FreeSocksResult].
 */
class FreeSocksActivity : Activity() {
    private var web: WebView? = null
    private var done = false
    private var mode = "create"
    private var statusView: TextView? = null
    private val texts = HashMap<String, String>()

    // The script that does the steps in the page comes from the app (lib/core/freesocks_script.dart: Windows runs the same one).
    private var script = ""

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        mode = intent.getStringExtra("mode") ?: "create"
        for (key in listOf("title", "human", "working", "done", "error", "failed")) {
            intent.getStringExtra("t_$key")?.let { texts[key] = it }
        }
        FreeSocksResult.take()
        script = intent.getStringExtra("script") ?: ""
        val dp = resources.displayMetrics.density

        val title = TextView(this).apply {
            text = texts["title"] ?: "FreeSocks"
            textSize = 17f
            setTextColor(Color.BLACK)
            gravity = Gravity.CENTER_VERTICAL
            setPadding((16 * dp).toInt(), 0, 0, 0)
        }
        fun barButton(label: String, onClick: () -> Unit) = TextView(this).apply {
            text = label
            textSize = 20f
            setTextColor(Color.BLACK)
            gravity = Gravity.CENTER
            setOnClickListener { onClick() }
            minWidth = (52 * dp).toInt()
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(Color.parseColor("#EEEEEE"))
        }
        bar.addView(title, LinearLayout.LayoutParams(0, (52 * dp).toInt(), 1f))
        bar.addView(barButton("↻") { web?.reload() }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, (52 * dp).toInt()))
        bar.addView(barButton("✕") { finish() }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, (52 * dp).toInt()))

        val status = TextView(this).apply {
            textSize = 14f
            setTextColor(Color.parseColor("#37474F"))
            setBackgroundColor(Color.parseColor("#F5F5F5"))
            setPadding((16 * dp).toInt(), (8 * dp).toInt(), (16 * dp).toInt(), (8 * dp).toInt())
            visibility = View.GONE
        }
        statusView = status
        val progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal)

        val webView = WebView(this)
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            cacheMode = WebSettings.LOAD_DEFAULT
            javaScriptCanOpenWindowsAutomatically = false
        }
        CookieManager.getInstance().apply {
            setAcceptCookie(true)
            setAcceptThirdPartyCookies(webView, true)
        }
        webView.addJavascriptInterface(Bridge(), "KumoFreeSocks")
        webView.webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                progress.visibility = View.VISIBLE
            }

            override fun onPageFinished(view: WebView, url: String) {
                progress.visibility = View.GONE
                if (script.isNotEmpty()) view.evaluateJavascript(script, null)
            }

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                if (request.isForMainFrame) showStatus(texts["failed"] ?: "The page could not be loaded. Check the connection and press reload.")
            }

            @Suppress("OVERRIDE_DEPRECATION")
            override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean = blocked(url)

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.isForMainFrame && blocked(request.url.toString())
        }
        web = webView

        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        root.addView(bar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(status, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(progress, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(webView, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            insets
        }
        setContentView(root)

        // Every run starts with nothing kept from the one before: a page that remembers an account would show its key, and the
        // app would take it for the new one.
        val start = if (mode == "login") "https://freesocks.org/login" else "https://freesocks.org/get-account"
        CookieManager.getInstance().removeAllCookies {
            runOnUiThread {
                WebStorage.getInstance().deleteAllData()
                webView.clearCache(true)
                webView.loadUrl(start)
            }
        }
    }

    private fun showStatus(text: String?) {
        statusView?.let {
            if (text.isNullOrEmpty()) {
                it.visibility = View.GONE
            } else {
                it.text = text
                it.visibility = View.VISIBLE
            }
        }
    }

    /** Pages of the site and of its checks are loaded; the links of apps (hiddify://, clash://, ssconf://) and mail are not opened. */
    private fun blocked(url: String): Boolean {
        val id = Regex("/api/v1/sub/([0-9A-Za-z_-]{16,})").find(url)?.groupValues?.get(1)
        if (id != null) {
            if (mode == "create") bridgeFound("https://freesocks.org/api/v1/sub/$id")
            return true
        }
        return !url.startsWith("https://") && !url.startsWith("about:")
    }

    private fun bridgeFound(url: String) {
        if (done) return
        done = true
        FreeSocksResult.url = url
        runOnUiThread { finish() }
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() {
        val w = web
        if (w != null && w.canGoBack()) w.goBack() else super.onBackPressed()
    }

    override fun onDestroy() {
        web?.destroy()
        web = null
        super.onDestroy()
    }

    inner class Bridge {
        @JavascriptInterface
        fun account(number: String) {
            FreeSocksResult.account = number.filter { it.isDigit() }
        }

        @JavascriptInterface
        fun found(url: String) {
            if (mode == "create") bridgeFound(url)
        }

        @JavascriptInterface
        fun switched(method: String) {
            if (done) return
            done = true
            FreeSocksResult.method = method
            FreeSocksResult.switched = true
            runOnUiThread { finish() }
        }

        @JavascriptInterface
        fun status(code: String) {
            runOnUiThread { showStatus(texts[code]) }
        }
    }
}
