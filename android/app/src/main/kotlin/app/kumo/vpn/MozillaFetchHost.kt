package app.kumo.vpn

import android.annotation.SuppressLint
import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewFeature
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Executor

/**
 * The calls of the Firefox account sign-in, made by the system's WebView instead of the app's own HTTP client.
 *
 * The edge in front of Mozilla's account servers tells clients apart by their TLS hello and answers a program's with a check (HTTP
 * 406 and a page) that a program may not be able to pass (a CAPTCHA); a browser's page passes it by itself. So the page of the account
 * site is opened here in a hidden WebView, and when its check is through the calls are made with `fetch` from that page, from its own
 * origin and with the cookie it earned. What is signed or hashed is made by the app, and the password never reaches the page.
 *
 * Only the two account hosts are ever called. Nothing is kept afterwards: cookies, storage and the proxy setting are cleared when
 * the page is closed.
 */
object MozillaFetchHost {
    private const val PAGE = "https://accounts.firefox.com/"
    private const val OPEN_LIMIT_MS = 45_000L
    private const val FETCH_LIMIT_MS = 30_000L

    private val allowed = setOf("api.accounts.firefox.com", "oauth.accounts.firefox.com")
    private val handler = Handler(Looper.getMainLooper())
    private val pending = HashMap<Int, MethodChannel.Result>()
    private var counter = 0
    private var web: WebView? = null
    private var proxySet = false
    private var opening: MethodChannel.Result? = null
    private var lastTitle = ""

    private class Bridge {
        /** The answer of a call made by the page. */
        @JavascriptInterface
        fun done(id: Int, status: Int, body: String) {
            handler.post {
                pending.remove(id)?.success(mapOf("status" to status, "body" to body))
            }
        }
    }

    private fun answerOpen(ok: Boolean) {
        val r = opening ?: return
        opening = null
        handler.removeCallbacksAndMessages(OPEN_TOKEN)
        r.success(ok)
    }

    private val OPEN_TOKEN = Any()

    /** Opens the page and answers true once its title is no longer the edge's check. */
    @SuppressLint("SetJavaScriptEnabled")
    fun open(activity: Activity, proxyPort: Int, result: MethodChannel.Result) {
        activity.runOnUiThread {
            close(activity)
            opening = result
            lastTitle = ""
            val view = WebView(activity)
            web = view
            view.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                allowFileAccess = false
                allowContentAccess = false
                setSupportMultipleWindows(false)
                mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                cacheMode = WebSettings.LOAD_NO_CACHE
            }
            wipe()
            CookieManager.getInstance().setAcceptCookie(true)
            CookieManager.getInstance().setAcceptThirdPartyCookies(view, true)
            view.addJavascriptInterface(Bridge(), "KumoFetch")
            view.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(v: WebView?, request: WebResourceRequest?): Boolean {
                    val scheme = request?.url?.scheme
                    return scheme != "https" && scheme != "about"
                }

                override fun onReceivedError(v: WebView?, request: WebResourceRequest?, error: WebResourceError?) {
                    if (request?.isForMainFrame == true) handler.post { if (opening != null) { closeNow(); answerOpen(false) } }
                }
            }
            // Out of sight but attached, so that the engine does not pause the page.
            (activity.window.decorView as? ViewGroup)?.addView(view, ViewGroup.LayoutParams(1, 1))
            val load = Runnable { web?.loadUrl(PAGE); poll(0) }
            if (proxyPort > 0 && WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
                try {
                    val config = ProxyConfig.Builder().addProxyRule("127.0.0.1:$proxyPort").build()
                    ProxyController.getInstance().setProxyOverride(config, Executor { it.run() }, Runnable {
                        proxySet = true
                        activity.runOnUiThread(load)
                    })
                } catch (_: Exception) {
                    load.run()
                }
            } else {
                load.run()
            }
            handler.postAtTime({ if (opening != null) { closeNow(); answerOpen(false) } }, OPEN_TOKEN, android.os.SystemClock.uptimeMillis() + OPEN_LIMIT_MS)
        }
    }

    /** Looks at the title of the page twice a second: the edge's check is titled "Client Challenge", and gives way to the real page. */
    private fun poll(round: Int) {
        val view = web ?: return
        if (opening == null) return
        view.evaluateJavascript("(function(){return document.readyState+'|'+document.title;})()") { raw ->
            val text = (raw ?: "").trim('"')
            lastTitle = text
            val state = text.substringBefore('|')
            val title = text.substringAfter('|', "")
            if (opening == null) return@evaluateJavascript
            if (state == "complete" && title.isNotEmpty() && !title.contains("Client Challenge", ignoreCase = true) &&
                !title.contains("verifying", ignoreCase = true)) {
                answerOpen(true)
            } else {
                handler.postDelayed({ poll(round + 1) }, 500)
            }
        }
    }

    /** One call made by the page. Only the two account hosts are allowed. */
    fun fetch(method: String, url: String, headers: Map<*, *>, body: String?, result: MethodChannel.Result) {
        handler.post {
            val view = web
            val host = try { android.net.Uri.parse(url).host } catch (_: Exception) { null }
            if (view == null || host == null || host !in allowed || !url.startsWith("https://")) {
                result.success(mapOf("status" to 0, "body" to "no page"))
                return@post
            }
            val id = ++counter
            pending[id] = result
            val script = "(async function(id,m,u,h,b){try{var o={method:m,headers:h,credentials:'include'};" +
                "if(b!==null)o.body=b;var r=await fetch(u,o);var t=await r.text();KumoFetch.done(id,r.status,t);}" +
                "catch(e){KumoFetch.done(id,0,String(e));}})(" + id + "," + JSONObject.quote(method) + "," +
                JSONObject.quote(url) + "," + JSONObject(headers).toString() + "," +
                (if (body == null) "null" else JSONObject.quote(body)) + ");"
            view.evaluateJavascript(script, null)
            handler.postDelayed({ pending.remove(id)?.success(mapOf("status" to 0, "body" to "timeout")) }, FETCH_LIMIT_MS)
        }
    }

    private fun wipe() {
        try {
            CookieManager.getInstance().removeAllCookies(null)
            CookieManager.getInstance().flush()
            WebStorage.getInstance().deleteAllData()
        } catch (_: Exception) {
        }
    }

    private fun closeNow() {
        try {
            web?.let { w ->
                w.stopLoading()
                w.clearCache(true)
                w.clearHistory()
                (w.parent as? ViewGroup)?.removeView(w)
                w.destroy()
            }
        } catch (_: Exception) {
        }
        web = null
        wipe()
        if (proxySet) {
            try {
                ProxyController.getInstance().clearProxyOverride(Executor { it.run() }, Runnable { })
            } catch (_: Exception) {
            }
            proxySet = false
        }
        for ((_, r) in pending) r.success(mapOf("status" to 0, "body" to "closed"))
        pending.clear()
    }

    /** Closes the page, its cookies and the proxy setting (it is the whole app's). */
    fun close(activity: Activity?) {
        val run = Runnable { closeNow(); answerOpen(false) }
        if (Looper.myLooper() == Looper.getMainLooper()) run.run() else handler.post(run)
    }
}
