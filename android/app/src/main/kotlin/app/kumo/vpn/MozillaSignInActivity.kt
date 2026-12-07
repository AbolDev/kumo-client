package app.kumo.vpn

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.ProxyConfig
import androidx.webkit.ProxyController
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.util.concurrent.Executor

/**
 * What the sign-in page ended with, kept in memory until KumoActivity hands it to the Dart side. It holds an authorization
 * code (and, when the page was asked to, the answer of the token call): it is never logged, never written, and cleared when taken.
 */
object MozillaSignInResult {
    @Volatile var status = "cancel"          // ok | cancel | error
    @Volatile var url = ""                   // the redirect address, or the data of the web channel's message
    @Volatile var exchangeStatus = -1        // the status of the token call made in the page (-1: none, 0: it did not finish)
    @Volatile var exchangeBody = ""
    @Volatile var error = ""

    /** The calls of the page to Mozilla that were refused (method, path without a query, status, the server's errno and message): no secret is in them. */
    @Volatile var trace = ""

    fun clear() {
        status = "cancel"; url = ""; exchangeStatus = -1; exchangeBody = ""; error = ""; trace = ""
    }

    fun take(): Map<String, Any> {
        val m = mapOf(
            "status" to status, "url" to url, "exchangeStatus" to exchangeStatus,
            "exchangeBody" to exchangeBody, "error" to error, "trace" to trace,
        )
        clear()
        return m
    }
}

/**
 * Mozilla's own sign-in page in a browser engine (the system's WebView), so that what the account server asks of a browser (its
 * check of the client, a CAPTCHA, the code it e-mails) is shown to the user by Mozilla's page itself. The page ends in a redirect
 * (or a message of the web channel) that carries an authorization code; this screen stops there and gives the code back.
 *
 * Only https pages are loaded. The connections go through the loopback proxy of the app when one is given (it cuts the TLS hello
 * where the network filters by the name), and nothing is kept afterwards: cookies, storage, cache and history are cleared at the
 * start and at the end.
 */
class MozillaSignInActivity : Activity() {
    private var web: WebView? = null
    private var progress: ProgressBar? = null
    private var done = false
    private var cleaned = false
    private var proxySet = false
    private var redirectPrefix = ""
    private var channel = false
    private var state = ""
    private var exchangeUrl = ""
    private var exchangeBody = ""
    private var exchanging = false
    private val handler = Handler(Looper.getMainLooper())

    private val channelScript = """
        (function(){
          if (window.__kumoCh) return; window.__kumoCh = true;
          function reply(id, m, data) {
            window.dispatchEvent(new CustomEvent('WebChannelMessageToContent',
              {detail: {id: id, message: {command: m.command, data: data, messageId: m.messageId}}}));
          }
          window.addEventListener('WebChannelMessageToChrome', function(e) {
            try {
              var d = typeof e.detail === 'string' ? JSON.parse(e.detail) : e.detail;
              var m = d.message || {};
              if (m.command === 'fxaccounts:oauth_login') KumoSignIn.channel(JSON.stringify(m.data || {}));
              else if (m.command === 'fxaccounts:can_link_account') reply(d.id, m, {ok: true});
              else if (m.command === 'fxaccounts:fxa_status') reply(d.id, m, {signedInUser: null, clientId: '5882386c6d801776', capabilities: {engines: []}});
            } catch (x) {}
          });
        })();
    """.trimIndent()

    /**
     * Tells the app which of the page's calls to Mozilla were refused (the page itself only says "something went wrong"): the path
     * without its query, the status, and the errno and message of the server's answer. No body, header or cookie leaves the page.
     */
    private val diagScript = """
        (function(){
          if (window.__kumoDiag || !window.fetch) return; window.__kumoDiag = true;
          var f = window.fetch;
          function path(u){ try { return String(u).split('?')[0].replace(/^https?:\/\/[^\/]+/, ''); } catch (x) { return ''; } }
          window.fetch = function(input, init){
            var url = (typeof input === 'string') ? input : ((input && input.url) || '');
            var method = (init && init.method) || (input && input.method) || 'GET';
            return f.apply(this, arguments).then(function(r){
              try {
                if (r.status >= 400 && String(url).indexOf('firefox.com') >= 0) {
                  r.clone().text().then(function(t){
                    var errno = '', msg = '';
                    try { var j = JSON.parse(t); errno = j.errno || ''; msg = j.message || j.error || ''; } catch (e) { msg = String(t).slice(0, 60); }
                    KumoSignIn.trace(method + ' ' + path(url) + ' ' + r.status + ' errno=' + errno + ' ' + String(msg).slice(0, 80));
                  }).catch(function(){});
                }
              } catch (x) {}
              return r;
            }, function(e){
              try { KumoSignIn.trace(method + ' ' + path(url) + ' network error'); } catch (x) {}
              throw e;
            });
          };
        })();
    """.trimIndent()

    /** A refused call of the page, kept for the app to show (the last few only). */
    private fun addTrace(line: String) {
        val lines = MozillaSignInResult.trace.split("\n").filter { it.isNotEmpty() } + line.take(160)
        MozillaSignInResult.trace = lines.takeLast(6).joinToString("\n")
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        MozillaSignInResult.clear()
        val url = intent.getStringExtra("url") ?: ""
        val title = intent.getStringExtra("title") ?: ""
        val closeLabel = intent.getStringExtra("close") ?: "X"
        val proxyPort = intent.getIntExtra("proxyPort", 0)
        redirectPrefix = intent.getStringExtra("redirect") ?: ""
        channel = intent.getStringExtra("mode") == "webChannel"
        state = intent.getStringExtra("state") ?: ""
        exchangeUrl = intent.getStringExtra("exchangeUrl") ?: ""
        exchangeBody = intent.getStringExtra("exchangeBody") ?: ""

        // Only the sign-in page of the account server is ever opened.
        if (!url.startsWith("https://accounts.firefox.com/authorization?")) {
            fail("bad address")
            return
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.WHITE)
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.WHITE)
        }
        val label = TextView(this).apply {
            text = title
            textSize = 16f
            setTextColor(Color.BLACK)
            setPadding(32, 24, 16, 24)
        }
        bar.addView(label, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        bar.addView(Button(this).apply {
            text = closeLabel
            setOnClickListener { cancel() }
        })
        root.addView(bar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        val barProgress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply { max = 100 }
        progress = barProgress
        root.addView(barProgress, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 8))

        val view = WebView(this)
        web = view
        root.addView(view, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        setContentView(root)
        // The app is drawn edge to edge on Android 15: keep the page clear of the system bars and the keyboard.
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            WindowInsetsCompat.CONSUMED
        }

        view.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            setSupportMultipleWindows(false)
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            cacheMode = WebSettings.LOAD_NO_CACHE
        }
        WebView.setWebContentsDebuggingEnabled(false)
        // A fresh page each time: no account of an earlier visit is signed in, and the CAPTCHA frames may set their cookies.
        wipe()
        CookieManager.getInstance().setAcceptThirdPartyCookies(view, true)
        view.addJavascriptInterface(Bridge(), "KumoSignIn")
        view.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(v: WebView?, newProgress: Int) {
                progress?.progress = newProgress
                progress?.visibility = if (newProgress >= 100) android.view.View.GONE else android.view.View.VISIBLE
            }
        }
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(v: WebView?, request: WebResourceRequest?): Boolean {
                val target = request?.url ?: return true
                val text = target.toString()
                if (redirectPrefix.isNotEmpty() && text.startsWith(redirectPrefix)) {
                    captured(text)
                    return true
                }
                // Nothing but https (and the blank page) is followed: no other app is opened, no file is read.
                return target.scheme != "https" && target.scheme != "about"
            }

            override fun onPageStarted(v: WebView?, pageUrl: String?, favicon: android.graphics.Bitmap?) {
                if (pageUrl != null && redirectPrefix.isNotEmpty() && pageUrl.startsWith(redirectPrefix)) {
                    captured(pageUrl)
                    return
                }
                v?.evaluateJavascript(pageScripts(), null)
            }

            // The status of a refused call of the page (the page's own message does not tell it).
            override fun onReceivedHttpError(v: WebView?, request: WebResourceRequest?, errorResponse: android.webkit.WebResourceResponse?) {
                val target = request?.url ?: return
                val code = errorResponse?.statusCode ?: return
                val host = target.host ?: return
                if (code >= 400 && host.endsWith("firefox.com") && (request.method != "GET" || request.isForMainFrame)) {
                    addTrace("${request.method} ${target.path} $code (${host.substringBefore('.')})")
                }
            }
        }
        if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
            try {
                WebViewCompat.addDocumentStartJavaScript(view, pageScripts(), setOf("https://accounts.firefox.com"))
            } catch (_: Exception) {
            }
        }

        val load = Runnable { if (!done) view.loadUrl(url) }
        if (proxyPort > 0 && WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
            try {
                val config = ProxyConfig.Builder().addProxyRule("127.0.0.1:$proxyPort").build()
                ProxyController.getInstance().setProxyOverride(config, Executor { it.run() }, Runnable {
                    proxySet = true
                    runOnUiThread(load)
                })
            } catch (_: Exception) {
                load.run()
            }
        } else {
            load.run()
        }
    }

    /** What is run in the page: the report of its refused calls, and the web channel's answers when the code comes by that way. */
    private fun pageScripts(): String = diagScript + "\n" + (if (channel) channelScript else "")

    private inner class Bridge {
        /** A refused call of the page (see [diagScript]). */
        @JavascriptInterface
        fun trace(line: String) {
            runOnUiThread { addTrace(line) }
        }

        /** The data of the web channel's login message (the code and the state). */
        @JavascriptInterface
        fun channel(json: String) {
            runOnUiThread { if (channel && !exchanging) captured(json) }
        }

        /** The answer of the token call that the page made. */
        @JavascriptInterface
        fun exchanged(status: Int, body: String) {
            runOnUiThread { if (exchanging) exchangeDone(status, body) }
        }
    }

    private fun codeOf(returned: String): String? = try {
        if (returned.startsWith("{")) {
            val j = JSONObject(returned)
            if (state.isNotEmpty() && j.optString("state") != state) null else j.optString("code").ifEmpty { null }
        } else {
            val u = Uri.parse(returned)
            if (state.isNotEmpty() && u.getQueryParameter("state") != state) null else u.getQueryParameter("code")
        }
    } catch (_: Exception) {
        null
    }

    /** The page ended in the redirect (or the message) that holds the code. */
    private fun captured(returned: String) {
        if (done) return
        done = true
        web?.stopLoading()
        MozillaSignInResult.status = "ok"
        MozillaSignInResult.url = returned
        val code = codeOf(returned)
        if (code != null && exchangeUrl.isNotEmpty() && exchangeBody.isNotEmpty()) {
            startExchange(code)
        } else {
            finishWith()
        }
    }

    /**
     * Gives the code for the tokens from inside the page (the call is made by the browser engine, from the page's own origin, as
     * the account server's own page makes its calls); the app's own client is the way when this does not finish.
     */
    private fun startExchange(code: String) {
        val view = web
        if (view == null) {
            finishWith()
            return
        }
        exchanging = true
        val body = try {
            JSONObject(exchangeBody).put("code", code).toString()
        } catch (_: Exception) {
            finishWith()
            return
        }
        val script = "(function(u,b){fetch(u,{method:'POST',credentials:'omit',headers:{'Content-Type':'application/json'," +
            "'Accept':'application/json'},body:b}).then(function(r){return r.text().then(function(t){KumoSignIn.exchanged(r.status,t);});})" +
            ".catch(function(e){KumoSignIn.exchanged(0,'');});})(" + JSONObject.quote(exchangeUrl) + "," + JSONObject.quote(body) + ");"
        view.evaluateJavascript(script, null)
        handler.postDelayed({ if (exchanging) exchangeDone(0, "") }, 25_000)
    }

    private fun exchangeDone(status: Int, body: String) {
        exchanging = false
        MozillaSignInResult.exchangeStatus = status
        MozillaSignInResult.exchangeBody = body
        finishWith()
    }

    private fun finishWith() {
        cleanup()
        setResult(RESULT_OK)
        finish()
    }

    private fun cancel() {
        if (done) return
        done = true
        MozillaSignInResult.status = "cancel"
        cleanup()
        setResult(RESULT_CANCELED)
        finish()
    }

    private fun fail(reason: String) {
        done = true
        MozillaSignInResult.status = "error"
        MozillaSignInResult.error = reason
        cleanup()
        setResult(RESULT_OK)
        finish()
    }

    private fun wipe() {
        try {
            CookieManager.getInstance().removeAllCookies(null)
            CookieManager.getInstance().flush()
            WebStorage.getInstance().deleteAllData()
        } catch (_: Exception) {
        }
    }

    /** Takes the page, its cookies and its storage away, and the proxy setting (it is the whole app's). */
    private fun cleanup() {
        if (cleaned) return
        cleaned = true
        handler.removeCallbacksAndMessages(null)
        try {
            web?.let { w ->
                w.stopLoading()
                w.clearCache(true)
                w.clearHistory()
                w.clearFormData()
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
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        val w = web
        if (w != null && w.canGoBack()) w.goBack() else cancel()
    }

    override fun onDestroy() {
        cleanup()
        super.onDestroy()
    }
}
