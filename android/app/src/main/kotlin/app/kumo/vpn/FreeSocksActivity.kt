package app.kumo.vpn

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Bitmap
import android.os.Bundle
import android.view.View
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.ProgressBar

object FreeSocksResult {
    @Volatile var subscriptionUrl: String? = null

    fun take(): String? {
        val r = subscriptionUrl
        subscriptionUrl = null
        return r
    }
}

/** FreeSocks.org account creation in a WebView; posts the subscription URL to [FreeSocksResult] when done. */
class FreeSocksActivity : Activity() {
    private var web: WebView? = null
    private var done = false

    // Injected on every page load: watches for the subscription link and reports it.
    private val detectScript = """
        (function() {
            if (window.__kumofs) return;
            window.__kumofs = true;
            function check() {
                var links = document.querySelectorAll('a[href*="/api/v1/sub/"]');
                for (var i = 0; i < links.length; i++) {
                    var href = links[i].href || links[i].getAttribute('href') || '';
                    var idx = href.indexOf('/api/v1/sub/');
                    if (idx < 0) continue;
                    var rest = href.substring(idx + 12);
                    var id = rest.split(/[#?\/]/)[0];
                    if (id.length > 0) {
                        KumoFreeSocks.found('https://freesocks.org/api/v1/sub/' + id + '#FreeSocks');
                        return;
                    }
                }
            }
            check();
            new MutationObserver(check).observe(
                document.body || document.documentElement,
                {subtree: true, childList: true}
            );
        })();
    """.trimIndent()

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal)

        val webView = WebView(this)
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            cacheMode = WebSettings.LOAD_DEFAULT
        }
        webView.addJavascriptInterface(FreeSocksInterface(), "KumoFreeSocks")
        webView.webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView, url: String, favicon: Bitmap?) {
                progress.visibility = View.VISIBLE
            }

            override fun onPageFinished(view: WebView, url: String) {
                progress.visibility = View.GONE
                view.evaluateJavascript(detectScript, null)
            }

            @Suppress("OVERRIDE_DEPRECATION")
            override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean =
                handleUrl(url)

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                handleUrl(request.url.toString())
        }
        web = webView

        val root = FrameLayout(this)
        root.addView(
            webView,
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT),
        )
        root.addView(
            progress,
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT),
        )
        setContentView(root)
        webView.loadUrl("https://freesocks.org/get-account")
    }

    private fun handleUrl(url: String): Boolean {
        val idx = url.indexOf("/api/v1/sub/")
        if (idx >= 0) {
            val rest = url.substring(idx + 12)
            val id = rest.split(Regex("[#?/]")).firstOrNull { it.isNotEmpty() } ?: ""
            if (id.isNotEmpty() && !done) {
                done = true
                FreeSocksResult.subscriptionUrl = "https://freesocks.org/api/v1/sub/$id#FreeSocks"
                runOnUiThread { finish() }
            }
            return true
        }
        return !url.startsWith("https://") && !url.startsWith("about:") && !url.startsWith("data:")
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

    inner class FreeSocksInterface {
        @JavascriptInterface
        fun found(url: String) {
            handleUrl(url)
        }
    }
}
