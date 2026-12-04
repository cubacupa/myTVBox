/* Guard bootstrap prelude — runs before _compat.js.
 * Provides the two synchronous natives the QuickJS build got from Dart:
 *   __nativeParseUrl  (WebView has a native URL implementation)
 *   __nativeHash      (pure JS SHA-256, no async crypto.subtle)
 * pako_inflate.min.js is loaded after this file to supply inflateRawSync.
 */
(function () {
  var NativeURL = globalThis.URL;

  /* QuickJS has no WHATWG URL. Provide a minimal one covering the fields the
   * extractors read (protocol/hostname/port/origin/pathname/search/hash and
   * relative resolution against a base). Node/WebView keep their native one. */
  if (typeof NativeURL !== 'function') {
    function JsURL(input, base) {
      var text = String(input == null ? '' : input).trim();
      var baseStr = base === undefined || base === null ? '' : String(base);
      if (baseStr && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text)) {
        var bm = /^([a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/.exec(baseStr);
        if (bm) {
          if (text.charAt(0) === '/') text = bm[1] + text;
          else {
            var dir = bm[2].replace(/\/[^/]*$/, '');
            text = bm[1] + dir + '/' + text;
          }
        }
      }
      var m = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/.exec(text);
      if (!m) throw new Error('Invalid URL');
      this.protocol = m[1].toLowerCase() + ':';
      var auth = m[2], hashAt = auth.indexOf('@');
      var hostpart = auth;
      if (hashAt >= 0) {
        var cred = auth.slice(0, hashAt); hostpart = auth.slice(hashAt + 1);
        var c = cred.indexOf(':');
        this.username = c < 0 ? cred : cred.slice(0, c);
        this.password = c < 0 ? '' : cred.slice(c + 1);
      } else { this.username = ''; this.password = ''; }
      var hp = /^([^:]*)(?::(\d*))?$/.exec(hostpart) || [hostpart, hostpart, ''];
      this.hostname = String(hp[1]).toLowerCase();
      var scheme = this.protocol;
      var explicitPort = hp[2] || '';
      var isDefault = (scheme === 'http:' && explicitPort === '80') ||
        (scheme === 'https:' && explicitPort === '443');
      this.port = (!explicitPort || isDefault) ? '' : explicitPort;
      this.host = this.hostname + (this.port ? ':' + this.port : '');
      this.pathname = m[3] || '/';
      this.search = m[4] || '';
      this.hash = m[5] || '';
      this.origin = (scheme === 'http:' || scheme === 'https:')
        ? scheme + '//' + this.host : 'null';
      this.href = text;
    }
    NativeURL = JsURL;
    globalThis.URL = JsURL;
  }

  /* Assets and the plugin bytes are pushed in from ArkTS as strings.
   * No JavaScript proxy is needed: the WebView only ever reads what is here. */
  globalThis.__assets = Object.create(null);
  globalThis.__artifact = '';
  globalThis.__nativeReadAsset = function (name) {
    var src = globalThis.__assets[String(name)];
    if (typeof src !== 'string') throw new Error('guard_artifact_invalid');
    return src;
  };
  globalThis.__nativeGetArtifact = function () { return globalThis.__artifact; };

  globalThis.__nativeParseUrl = function (input, base) {
    try {
      var u = base ? new NativeURL(input, base) : new NativeURL(input);
      return JSON.stringify({
        protocol: u.protocol,
        username: u.username,
        password: u.password,
        hostname: u.hostname,
        port: u.port,
        pathname: u.pathname,
        search: u.search,
        hash: u.hash
      });
    } catch (e) {
      return JSON.stringify({ error: String(e && e.message ? e.message : e) });
    }
  };

  var K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ];

  function rotr(x, n) { return (x >>> n) | (x << (32 - n)); }

  function sha256(bytes) {
    var h = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
             0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    var len = bytes.length;
    var bitLen = len * 8;
    var blocks = ((len + 9 + 63) >> 6) << 6;
    var msg = new Uint8Array(blocks);
    msg.set(bytes);
    msg[len] = 0x80;
    var dv = new DataView(msg.buffer);
    dv.setUint32(blocks - 8, Math.floor(bitLen / 0x100000000));
    dv.setUint32(blocks - 4, bitLen >>> 0);
    var w = new Int32Array(64);
    for (var off = 0; off < blocks; off += 64) {
      for (var i = 0; i < 16; i++) w[i] = dv.getInt32(off + i * 4);
      for (i = 16; i < 64; i++) {
        var s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        var s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0;
      }
      var a = h[0], b = h[1], c = h[2], d = h[3];
      var e = h[4], f = h[5], g = h[6], hh = h[7];
      for (i = 0; i < 64; i++) {
        var S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        var ch = (e & f) ^ (~e & g);
        var t1 = (hh + S1 + ch + K[i] + w[i]) | 0;
        var S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        var maj = (a & b) ^ (a & c) ^ (b & c);
        var t2 = (S0 + maj) | 0;
        hh = g; g = f; f = e; e = (d + t1) | 0;
        d = c; c = b; b = a; a = (t1 + t2) | 0;
      }
      h[0] = (h[0] + a) | 0; h[1] = (h[1] + b) | 0;
      h[2] = (h[2] + c) | 0; h[3] = (h[3] + d) | 0;
      h[4] = (h[4] + e) | 0; h[5] = (h[5] + f) | 0;
      h[6] = (h[6] + g) | 0; h[7] = (h[7] + hh) | 0;
    }
    var out = new Uint8Array(32);
    var odv = new DataView(out.buffer);
    for (i = 0; i < 8; i++) odv.setUint32(i * 4, h[i]);
    return out;
  }

  function rotl(x, n) { return ((x << n) | (x >>> (32 - n))) >>> 0; }

  function sha1(bytes) {
    var h = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0];
    var len = bytes.length;
    var blocks = ((len + 9 + 63) >> 6) << 6;
    var msg = new Uint8Array(blocks);
    msg.set(bytes);
    msg[len] = 0x80;
    var dv = new DataView(msg.buffer);
    var bitHi = Math.floor(len / 0x20000000);
    var bitLo = (len << 3) >>> 0;
    dv.setUint32(blocks - 8, bitHi);
    dv.setUint32(blocks - 4, bitLo);
    var w = new Int32Array(80);
    for (var off = 0; off < blocks; off += 64) {
      for (var i = 0; i < 16; i++) w[i] = dv.getInt32(off + i * 4);
      for (i = 16; i < 80; i++) w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
      for (i = 0; i < 80; i++) {
        var f, k;
        if (i < 20) { f = (b & c) | ((~b) & d); k = 0x5a827999; }
        else if (i < 40) { f = b ^ c ^ d; k = 0x6ed9eba1; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
        else { f = b ^ c ^ d; k = 0xca62c1d6; }
        var t = (rotl(a, 5) + f + e + k + w[i]) >>> 0;
        e = d; d = c; c = rotl(b, 30); b = a; a = t;
      }
      h[0] = (h[0] + a) >>> 0; h[1] = (h[1] + b) >>> 0;
      h[2] = (h[2] + c) >>> 0; h[3] = (h[3] + d) >>> 0; h[4] = (h[4] + e) >>> 0;
    }
    var out = new Uint8Array(20);
    var odv = new DataView(out.buffer);
    for (i = 0; i < 5; i++) odv.setUint32(i * 4, h[i]);
    return out;
  }

  globalThis.__nativeHash = function (algo, ab) {
    var name = String(algo || '').toLowerCase().replace(/-/g, '');
    var bytes = ab instanceof ArrayBuffer ? new Uint8Array(ab)
      : (ArrayBuffer.isView(ab) ? new Uint8Array(ab.buffer, ab.byteOffset, ab.byteLength)
        : new Uint8Array(0));
    if (name === 'sha256') return sha256(bytes).buffer;
    if (name === 'sha1') return sha1(bytes).buffer;
    return new ArrayBuffer(0);
  };
})();
