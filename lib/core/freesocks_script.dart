/// The script that drives freesocks.org in a WebView (the one of Android and the one of Windows run this same text, so the two
/// cannot drift apart). It does the next step of the sign-up or of the sign-in every 0.6 seconds, finding each part by what is on
/// the page (the ids the page gives its own parts, never the words, which change with the language). The Cap PoW CAPTCHA is
/// solved by clicking its trigger through the open shadow DOM; if the trigger is not found, the user is asked to tick it.
///
/// It reports to `window.KumoFreeSocks` with `status(code)`, `account(number)`, `found(url)` and `switched(method)`; the host
/// makes that object ([freeSocksShim] on Windows, a JavaScript interface on Android). `__CFG__` is replaced by [freeSocksConfig].
const freeSocksScript = r'''
(function() {
    if (window.__kumofs) return;
    window.__kumofs = true;
    var C = __CFG__;
    var K = window.KumoFreeSocks;
    var done = {};
    function once(key, fn) {
        if (done[key]) return false;
        done[key] = true;
        try { fn(); } catch (e) {}
        return true;
    }
    // The page saves the account number as a file it makes itself; there is nowhere to save it here, and the app keeps it.
    var originalClick = HTMLAnchorElement.prototype.click;
    HTMLAnchorElement.prototype.click = function() {
        if (this.hasAttribute('download') && /^blob:/.test(this.href || '')) return;
        return originalClick.apply(this, arguments);
    };
    function q(s, r) { return (r || document).querySelector(s); }
    function qa(s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); }
    function vis(e) { return !!(e && (e.offsetParent !== null || e.getClientRects().length)); }
    function setVal(el, v) {
        var proto = el.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
        Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, v);
        el.dispatchEvent(new Event('input', {bubbles: true}));
        el.dispatchEvent(new Event('change', {bubbles: true}));
    }
    // The two buttons that choose the mode (Freedom, Privacy): the smallest part of the page that holds exactly two buttons
    // with a pressed state (other pressed buttons, such as the ones of the payment, are many).
    function modePair(main) {
        var pressed = qa('button[aria-pressed]', main).filter(vis);
        for (var i = 0; i < pressed.length; i++) {
            var a = pressed[i].parentElement;
            while (a && a !== main) {
                var c = qa('button[aria-pressed]', a).filter(vis);
                if (c.length >= 2) {
                    if (c.length === 2) return c;
                    break;
                }
                a = a.parentElement;
            }
        }
        return null;
    }
    var NAMES = {websocket: /web\s*-?\s*socket/i, reality: /reality/i, xhttp: /xhttp/i};
    function status(s) { if (K && K.status) K.status(s); }
    function findSub() {
        var parts = [document.body ? document.body.innerText : ''];
        qa('input,textarea').forEach(function(e) { parts.push(e.value || ''); });
        qa('a[href]').forEach(function(a) { parts.push(a.getAttribute('href') || ''); });
        var m = /freesocks\.org(?:\/|%2F)api(?:\/|%2F)v1(?:\/|%2F)sub(?:\/|%2F)([0-9a-fA-F]{20,64})/i.exec(parts.join(' '));
        return m ? 'https://freesocks.org/api/v1/sub/' + m[1] : null;
    }
    // Cap PoW CAPTCHA: the shadow DOM is open, so the trigger can be clicked directly; the browser runs the PoW itself.
    // Returns true when the widget is present (either already done or just triggered), false when it cannot be found.
    function tryCapAuto() {
        var cap = document.querySelector('cap-widget');
        if (!cap || !cap.shadowRoot) return false;
        var capDiv = cap.shadowRoot.querySelector('.captcha');
        if (capDiv && capDiv.getAttribute('data-state') === 'done') return true;
        var trigger = cap.shadowRoot.querySelector('.captcha-trigger');
        if (!trigger) return false;
        once('cap', function() { trigger.click(); });
        return true;
    }
    // The number of the account, shown once in a window: kept, downloaded (the page asks for that), and typed back.
    function stepNumber() {
        var acc = q('[data-testid=account-number]');
        if (!acc) return false;
        var num = (acc.textContent || '').replace(/\D/g, '');
        if (num.length >= 20) {
            C.account = num;
            once('acc', function() { K.account(num); });
        }
        var dlg = acc.closest('[role=alertdialog],[role=dialog]') || document;
        var bs = qa('button', dlg);
        status('working');
        if (bs.length >= 3) {
            if (once('dl', function() { bs[1].click(); })) return true;
            var next = bs[bs.length - 1];
            if (!next.disabled) once('cont', function() { next.click(); });
        }
        return true;
    }
    function stepVerify() {
        var v = q('[data-testid=reveal-verify-input]');
        if (!v) return false;
        status('working');
        if (C.account) once('verify', function() { setVal(v, C.account); });
        var d = q('[data-testid=reveal-done]');
        if (d && !d.disabled && C.account) once('done', function() { d.click(); });
        return true;
    }
    function stepCreate(main) {
        var ref = q('input[placeholder^="FSR"]', main);
        if (!ref) return false;
        var b = qa('button', main)[0];
        if (!b) return true;
        if (b.disabled) {
            if (tryCapAuto()) { status('working'); } else { status('human'); }
        } else {
            status('working');
            once('create', function() { b.click(); });
        }
        return true;
    }
    // The offer of a passkey: not now.
    function stepPasskey(main) {
        if (!/get-account/.test(location.pathname)) return false;
        if (q('input[placeholder^="FSR"]', main) || q('#get-account-country')) return false;
        var inputs = qa('input', main);
        var bs = qa('button', main);
        if (inputs.length === 1 && bs.length === 2 && inputs[0].type === 'text') {
            status('working');
            once('passkey', function() { bs[1].click(); });
            return true;
        }
        return false;
    }
    // The place, the mode and the way of connecting, then the button that makes the key.
    function stepKey(main) {
        var sel = q('#get-account-country', main);
        if (!sel) return false;
        status('working');
        var want = C.country;
        var known = qa('option', sel).some(function(o) { return o.value === want; });
        if (!known) want = 'ZZ';
        if (sel.value !== want) { setVal(sel, want); return true; }
        var modes = modePair(main);
        if (!modes) return true;
        var privacy = C.method === 'privacy';
        var target = modes[privacy ? 1 : 0];
        if (target.getAttribute('aria-pressed') !== 'true') {
            once('mode', function() { target.click(); });
            return true;
        }
        if (!privacy) {
            var radios = qa('[role=radio]', main).filter(vis);
            var r = radios.filter(function(e) { return NAMES[C.method].test(e.textContent || ''); })[0];
            if (!r) return true;
            // Which one is first changes with the place, so it is found by its name, and clicked until it is the chosen one.
            if (r.getAttribute('aria-checked') !== 'true') { r.click(); return true; }
        }
        var all = qa('button', main);
        var key = all[all.indexOf(modes[1]) + 2];
        if (key && !key.disabled) once('key', function() { key.click(); });
        return true;
    }
    function stepFound() {
        if (!/get-account/.test(location.pathname) || q('[role=alertdialog]')) return;
        var u = findSub();
        if (u) once('found', function() { status('done'); K.found(u); });
    }
    function stepLogin(main) {
        var pw = q('input[type=password]', main);
        if (!pw) return;
        var digits = (C.account || '').replace(/\D/g, '');
        if (digits && pw.value.replace(/\D/g, '') !== digits) once('fill', function() { setVal(pw, digits); });
        var signin = qa('button', main)[1];
        if (!signin) return;
        if (signin.disabled) {
            if (tryCapAuto()) { status('working'); } else { status('human'); }
        } else {
            status('working');
            once('signin', function() { signin.click(); });
        }
    }
    // The page of the account: the chosen way is picked, and the window that asks to confirm is answered.
    function stepAccountPage(main) {
        status('working');
        var privacy = C.method === 'privacy';
        var target, current;
        if (privacy) {
            var pair = modePair(main);
            target = pair && pair[1];
            current = target && target.getAttribute('aria-pressed') === 'true';
        } else {
            target = qa('[role=radio]', main).filter(vis).filter(function(e) { return NAMES[C.method].test(e.textContent || ''); })[0];
            current = target && target.getAttribute('aria-checked') === 'true';
        }
        var dlg = q('[role=alertdialog],[role=dialog]');
        if (q('[data-sonner-toast][data-type=error]')) { once('err', function() { status('error'); }); return; }
        if (dlg && C.clicked) {
            var bs = qa('button', dlg);
            if (bs.length >= 3 && once('confirm', function() { bs[1].click(); })) C.confirmedAt = Date.now();
            return;
        }
        if (C.confirmedAt) {
            if (!dlg && Date.now() - C.confirmedAt > 2500) once('switched', function() { status('done'); K.switched(C.method); });
            return;
        }
        if (!target) return;
        if (current) { once('switched', function() { status('done'); K.switched(C.method); }); return; }
        C.clicked = true;
        once('pick', function() { target.click(); });
    }
    function tick() {
        try {
            var main = q('main');
            if (!main) return;
            var path = location.pathname;
            if (C.mode === 'login' && !/^\/(login|account|get-account)/.test(path)) {
                once('goacc', function() { location.href = '/account'; });
                return;
            }
            if (stepNumber()) return;
            if (stepVerify()) return;
            if (/^\/login/.test(path)) { stepLogin(main); return; }
            if (/^\/account/.test(path)) { stepAccountPage(main); return; }
            if (stepCreate(main)) return;
            if (stepPasskey(main)) return;
            if (stepKey(main)) return;
            stepFound();
        } catch (e) {}
    }
    setInterval(tick, 600);
    tick();
})();
''';

/// Makes `window.KumoFreeSocks` where the page is not given one by the host (Windows: the messages go to the app through
/// `window.chrome.webview.postMessage`, each one an object with `t` the kind and `v` the value).
const freeSocksShim = r'''
(function() {
    if (window.KumoFreeSocks) return;
    function send(t, v) { window.chrome.webview.postMessage({t: t, v: String(v)}); }
    window.KumoFreeSocks = {
        status: function(v) { send('status', v); },
        account: function(v) { send('account', v); },
        found: function(v) { send('found', v); },
        switched: function(v) { send('switched', v); }
    };
})();
''';

/// The script with its settings: [mode] `create` or `login`, [method] `websocket`, `reality`, `xhttp` or `privacy`, [country]
/// (two letters, as the site lists them) and, for `login`, the 32-digit [account] number.
String freeSocksScriptFor({
  required String mode,
  required String method,
  required String country,
  required String account,
}) {
  String q(String s) => "'${s.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";
  final config = '{mode: ${q(mode)}, method: ${q(method)}, country: ${q(country.isEmpty ? 'ZZ' : country)}, account: ${q(account)}}';
  return freeSocksScript.replaceFirst('__CFG__', config);
}
