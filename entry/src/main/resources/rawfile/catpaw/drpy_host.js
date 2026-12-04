/* DRPY host bootstrap for the embedded QuickJS engine.
 * Injected after _pre.js / pako / _compat.js, before drpy-dependencies.js and
 * drpy-core.js. Replaces MarcoMovie's Dart-bound natives with the synchronous
 * loopback bridge (__httpSync) implemented in guard_vm.cpp.
 */
(function () {
  'use strict';

  function str(v) {
    return v === undefined || v === null ? '' : String(v);
  }

  // ── HTTP：同步回环桥 ──────────────────────────────────────
  globalThis.req = function (url, options) {
    var opts = options || {};
    var raw = __httpSync(String(url), JSON.stringify(opts));
    var out;
    try { out = JSON.parse(raw); } catch (e) { return { code: 0, content: '' }; }
    if (out && typeof out === 'object' && !out.error) {
      if (typeof out.content === 'string') {
        return {
          code: Number(out.code) || 200,
          content: out.content,
          headers: out.headers || {},
          url: out.url || String(url)
        };
      }
    }
    return { code: 0, content: '', error: out && out.error };
  };
  globalThis.fetch = globalThis.req;

  // ── URL 拼接 ─────────────────────────────────────────────
  globalThis.joinUrl = function (base, part) {
    var b = str(base), p = str(part);
    if (!p) return b;
    if (/^(https?:)?\/\//i.test(p) || /^data:/i.test(p)) return p;
    if (!b) return p;
    if (p.charAt(0) === '?') return b.replace(/[?#].*$/, '') + p;
    if (p.charAt(0) === '#') return b.replace(/#.*$/, '') + p;
    if (p.charAt(0) === '/') {
      var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/]+)/.exec(b);
      return m ? m[1] + p : p;
    }
    var cut = b.split('#')[0].split('?')[0].replace(/\/[^/]*$/, '');
    return cut + '/' + p;
  };

  // ── 内存 KV（替代 MarcoMovie 的 local 持久化）─────────────
  var localStore = Object.create(null);
  globalThis.local = {
    get: function (ns, key) { var m = localStore[str(ns)]; return m ? m[str(key)] : undefined; },
    set: function (ns, key, value) {
      var n = str(ns);
      if (!localStore[n]) localStore[n] = Object.create(null);
      localStore[n][str(key)] = value;
      return value;
    },
    delete: function (ns, key) {
      var m = localStore[str(ns)];
      if (m) delete m[str(key)];
    }
  };

  globalThis.getProxy = function () { return ''; };
  globalThis.__drpyOrigin = '';
  globalThis.__drpyProxy = '';
  globalThis.__drpyUnsupported = null;
  globalThis.unsupportedFeature = function (code) {
    globalThis.__drpyUnsupported = String(code || 'drpy_unsupported');
    throw new Error(String(code || 'drpy_unsupported'));
  };

  // ── 选择器：cheerio 由 DRPYDeps 提供 ───────────────────────
  function selectHtml(html, parts) {
    var $ = DRPYDeps.cheerio.load(String(html));
    var selected = $.root();
    for (var i = 0; i < parts.length; i++) {
      var step = parts[i];
      if (!step) continue;
      var cuts = step.split('--');
      var selector = cuts.shift().trim();
      if (selector && selector !== '*') selected = selected.find(selector);
      if (cuts.length) {
        selected = selected.clone();
        for (var j = 0; j < cuts.length; j++) selected.find(cuts[j]).remove();
      }
    }
    return { $: $, selected: selected };
  }
  globalThis.pdfa = function (html, expression) {
    var s = selectHtml(html, String(expression).split('&&'));
    return s.selected.toArray().map(function (node) { return s.$.html(node); });
  };
  globalThis.pdfl = globalThis.pdfa;
  globalThis.pdfh = function (html, expression) {
    var parts = String(expression).split('&&');
    var field = parts.pop();
    var s = selectHtml(html, parts);
    var first = s.selected.first();
    if (field === 'Text') return first.text().trim();
    if (field === 'Html') return first.html() || '';
    return first.attr(field) || '';
  };
  globalThis.pd = function (html, expression, base) {
    var v = globalThis.pdfh(html, expression);
    return v ? globalThis.joinUrl(base, v) : '';
  };

  // ── 加密桥（wex 站点用 AES / RSA）────────────────────────
  // 由 _compat.js 的 nodeCrypto 覆盖；这里补 crypto.subtle 风格的 getRandomValues
  if (!globalThis.crypto) globalThis.crypto = {};
  if (!globalThis.crypto.getRandomValues) {
    globalThis.crypto.getRandomValues = function (arr) {
      for (var i = 0; i < arr.length; i++) arr[i] = (Math.random() * 256) | 0;
      return arr;
    };
  }
  if (!globalThis.rsaPublicEncrypt) {
    globalThis.rsaPublicEncrypt = function () { return ''; };
  }
  if (!globalThis.zlibInflate) {
    globalThis.zlibInflate = function (mode, b64) {
      try {
        var buf = Buffer.from(String(b64), 'base64');
        var out = pako.inflate(buf, { raw: mode !== 'gzip' });
        return typeof out === 'string' ? out : Buffer.from(out).toString('base64');
      } catch (e) { return ''; }
    };
  }

  // nodeCipher：wex 站点用 AES-CBC 解密远端配置。用 DRPYDeps 自带的 CryptoJS。
  globalThis.nodeCipher = function (op, algo, keyB64, ivB64, dataB64, tagB64) {
    try {
      var C = DRPYDeps.CryptoJS;
      var key = C.enc.Base64.parse(String(keyB64));
      var iv = String(ivB64) ? C.enc.Base64.parse(String(ivB64)) : undefined;
      var mode = /cbc/i.test(String(algo)) ? C.mode.CBC : C.mode.ECB;
      var cfg = { mode: mode, padding: C.pad.Pkcs7 };
      if (iv) cfg.iv = iv;
      if (String(op).toLowerCase() === 'decrypt') {
        var dec = C.AES.decrypt(String(dataB64), key, cfg);
        var hex = dec.toString(C.enc.Hex);
        return { data: C.enc.Base64.stringify(C.enc.Hex.parse(hex)), ok: hex.length > 0 };
      }
      var enc = C.AES.encrypt(C.enc.Base64.parse(String(dataB64)), key, cfg);
      return { data: C.enc.Base64.stringify(enc.ciphertext), ok: true };
    } catch (e) {
      return { data: '', ok: false, error: String(e && e.message ? e.message : e) };
    }
  };
})();
