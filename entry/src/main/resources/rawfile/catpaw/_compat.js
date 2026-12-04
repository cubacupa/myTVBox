
globalThis.global = globalThis;
globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.navigator = { appName: 'Netscape' };
globalThis.console = { log(){}, info(){}, warn(){}, error(){}, debug(){} };
globalThis.print = globalThis.log = function(){};
globalThis.process = {
  env: {},
  versions: { node: '20.0.0' },
  nextTick(fn) { Promise.resolve().then(fn); },
};

(function() {
  const B64_ALPHA = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const B64_LOOKUP = new Int16Array(128).fill(-1);
  for (let i = 0; i < B64_ALPHA.length; i++) B64_LOOKUP[B64_ALPHA.charCodeAt(i)] = i;
  B64_LOOKUP['-'.charCodeAt(0)] = 62;
  B64_LOOKUP['_'.charCodeAt(0)] = 63;

  function encodeUtf8(str) {
    const out = [];
    for (let i = 0; i < str.length; i++) {
      let c = str.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < str.length) {
        const next = str.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          c = ((c - 0xd800) << 10) + (next - 0xdc00) + 0x10000;
          i++;
        }
      }
      if (c < 0x80) out.push(c);
      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 0x3f), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
    }
    return new Uint8Array(out);
  }

  function decodeUtf8(bytes, fatal) {
    const chunks = [];
    let part = '';
    const flush = () => { if (part.length >= 4096) { chunks.push(part); part = ''; } };
    for (let i = 0; i < bytes.length; ) {
      const b0 = bytes[i++];
      if (b0 < 0x80) {
        part += String.fromCharCode(b0);
      } else if ((b0 & 0xe0) === 0xc0) {
        if (i >= bytes.length) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; break; }
        const b1 = bytes[i++];
        if ((b1 & 0xc0) !== 0x80) { if (fatal) throw new TypeError('Invalid UTF-8'); i--; part += '\ufffd'; continue; }
        const cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f);
        if (cp < 0x80) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; }
        else part += String.fromCharCode(cp);
      } else if ((b0 & 0xf0) === 0xe0) {
        if (i + 1 >= bytes.length) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; break; }
        const b1 = bytes[i++], b2 = bytes[i++];
        if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80) { if (fatal) throw new TypeError('Invalid UTF-8'); i -= 2; part += '\ufffd'; continue; }
        const cp = ((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f);
        if (cp < 0x800 || (cp >= 0xd800 && cp <= 0xdfff)) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; }
        else part += String.fromCharCode(cp);
      } else if ((b0 & 0xf8) === 0xf0) {
        if (i + 2 >= bytes.length) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; break; }
        const b1 = bytes[i++], b2 = bytes[i++], b3 = bytes[i++];
        if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80 || (b3 & 0xc0) !== 0x80) { if (fatal) throw new TypeError('Invalid UTF-8'); i -= 3; part += '\ufffd'; continue; }
        const cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
        if (cp < 0x10000 || cp > 0x10ffff) { if (fatal) throw new TypeError('Invalid UTF-8'); part += '\ufffd'; }
        else {
          const v = cp - 0x10000;
          part += String.fromCharCode(0xd800 | (v >> 10), 0xdc00 | (v & 0x3ff));
        }
      } else {
        if (fatal) throw new TypeError('Invalid UTF-8');
        part += '\ufffd';
      }
      flush();
    }
    chunks.push(part);
    return chunks.join('');
  }

  function encodeBase64(bytes) {
    const chunks = [];
    let part = '';
    for (let i = 0; i < bytes.length; i += 3) {
      const a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
      part += B64_ALPHA[a >> 2] + B64_ALPHA[((a & 3) << 4) | (b >> 4)] +
        (i + 1 < bytes.length ? B64_ALPHA[((b & 15) << 2) | (c >> 6)] : '=') +
        (i + 2 < bytes.length ? B64_ALPHA[c & 63] : '=');
      if (part.length >= 4096) { chunks.push(part); part = ''; }
    }
    chunks.push(part);
    return chunks.join('');
  }

  function decodeBase64(str) {
    const clean = String(str).replace(/[^A-Za-z0-9+/=_-]/g, '');
    const out = [];
    let bits = 0, count = 0;
    for (let i = 0; i < clean.length; i++) {
      const ch = clean.charCodeAt(i);
      if (ch === 61) break; // '='
      const v = ch < 128 ? B64_LOOKUP[ch] : -1;
      if (v < 0) continue;
      bits = (bits << 6) | v;
      count += 6;
      if (count >= 8) {
        count -= 8;
        out.push((bits >> count) & 0xff);
      }
    }
    return new Uint8Array(out);
  }

  function encodeHex(bytes) {
    const HEX = '0123456789abcdef';
    const chunks = [];
    let part = '';
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      part += HEX[b >> 4] + HEX[b & 15];
      if (part.length >= 4096) { chunks.push(part); part = ''; }
    }
    chunks.push(part);
    return chunks.join('');
  }

  function decodeHex(str) {
    const s = String(str);
    const len = s.length >> 1;
    const out = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      const hi = parseInt(s[i * 2], 16);
      const lo = parseInt(s[i * 2 + 1], 16);
      if (Number.isNaN(hi) || Number.isNaN(lo)) return out.subarray(0, i);
      out[i] = (hi << 4) | lo;
    }
    return out;
  }

  function encodeString(str, encoding) {
    const enc = String(encoding || 'utf8').toLowerCase().replace('-', '');
    if (enc === 'utf8') return encodeUtf8(str);
    if (enc === 'latin1' || enc === 'binary' || enc === 'ascii') {
      const out = new Uint8Array(str.length);
      for (let i = 0; i < str.length; i++) out[i] = str.charCodeAt(i) & 0xff;
      return out;
    }
    if (enc === 'hex') return decodeHex(str);
    if (enc === 'base64' || enc === 'base64url') return decodeBase64(str);
    if (enc === 'utf16le' || enc === 'ucs2') {
      const out = new Uint8Array(str.length * 2);
      for (let i = 0; i < str.length; i++) {
        const c = str.charCodeAt(i);
        out[i * 2] = c & 0xff;
        out[i * 2 + 1] = c >> 8;
      }
      return out;
    }
    return encodeUtf8(str);
  }

  class Buffer extends Uint8Array {
    static isBuffer(v) { return v instanceof Buffer; }
    static alloc(size, fill, encoding) {
      const b = new Buffer(size >>> 0);
      if (fill !== undefined && fill !== 0) b.fill(fill, 0, b.length, encoding);
      return b;
    }
    static allocUnsafe(size) { return new Buffer(size >>> 0); }
    static allocUnsafeSlow(size) { return new Buffer(size >>> 0); }
    static byteLength(val, encoding) {
      if (typeof val === 'string') return encodeString(val, encoding).length;
      if (val && typeof val.byteLength === 'number') return val.byteLength;
      return 0;
    }
    static concat(list, totalLength) {
      if (!Array.isArray(list)) throw new TypeError('list must be an array');
      let len = totalLength;
      if (len === undefined) {
        len = 0;
        for (let i = 0; i < list.length; i++) len += list[i].length;
      }
      const out = new Buffer(len);
      let offset = 0;
      for (let i = 0; i < list.length && offset < len; i++) {
        const item = list[i];
        const copyLen = Math.min(item.length, len - offset);
        out.set(item.subarray ? item.subarray(0, copyLen) : item.slice(0, copyLen), offset);
        offset += copyLen;
      }
      return out;
    }
    static from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        const bytes = encodeString(value, encodingOrOffset);
        const b = new Buffer(bytes.length);
        b.set(bytes);
        return b;
      }
      if (value instanceof ArrayBuffer) {
        const off = encodingOrOffset || 0;
        const len = length !== undefined ? length : (value.byteLength - off);
        return new Buffer(value, off, len);
      }
      if (ArrayBuffer.isView(value)) {
        const view = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
        const b = new Buffer(view.length);
        b.set(view);
        return b;
      }
      if (Array.isArray(value) || (value && typeof value.length === 'number')) {
        const b = new Buffer(value.length);
        for (let i = 0; i < value.length; i++) b[i] = value[i] & 0xff;
        return b;
      }
      throw new TypeError('Unsupported Buffer.from input');
    }
    subarray(start, end) {
      const view = super.subarray(start, end);
      return new Buffer(view.buffer, view.byteOffset, view.byteLength);
    }
    slice(start, end) {
      return this.subarray(start, end);
    }
    toString(encoding, start, end) {
      const s = start || 0;
      const e = end !== undefined ? end : this.length;
      const view = (s === 0 && e === this.length) ? this : super.subarray(s, e);
      const enc = String(encoding || 'utf8').toLowerCase().replace('-', '');
      if (enc === 'utf8') return decodeUtf8(view, false);
      if (enc === 'latin1' || enc === 'binary' || enc === 'ascii') {
        const chunks = [];
        let part = '';
        for (let i = 0; i < view.length; i++) {
          part += String.fromCharCode(enc === 'ascii' ? (view[i] & 0x7f) : view[i]);
          if (part.length >= 4096) { chunks.push(part); part = ''; }
        }
        chunks.push(part);
        return chunks.join('');
      }
      if (enc === 'hex') return encodeHex(view);
      if (enc === 'base64') return encodeBase64(view);
      if (enc === 'base64url') return encodeBase64(view).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      if (enc === 'utf16le' || enc === 'ucs2') {
        const chunks = [];
        let part = '';
        for (let i = 0; i + 1 < view.length; i += 2) {
          part += String.fromCharCode(view[i] | (view[i + 1] << 8));
          if (part.length >= 4096) { chunks.push(part); part = ''; }
        }
        chunks.push(part);
        return chunks.join('');
      }
      return decodeUtf8(view, false);
    }
    equals(other) {
      if (!other || typeof other.length !== 'number' || this.length !== other.length) return false;
      for (let i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
      return true;
    }
    copy(target, targetStart = 0, sourceStart = 0, sourceEnd = this.length) {
      const src = super.subarray(sourceStart, sourceEnd);
      const len = Math.min(src.length, Math.max(0, target.length - targetStart));
      target.set(src.subarray(0, len), targetStart);
      return len;
    }
    write(str, offset = 0, length, encoding) {
      if (typeof offset === 'string') { encoding = offset; offset = 0; length = this.length; }
      else if (typeof length === 'string') { encoding = length; length = this.length - offset; }
      const bytes = encodeString(str, encoding);
      const maxLen = Math.min(bytes.length, length !== undefined ? length : this.length - offset, this.length - offset);
      this.set(bytes.subarray(0, maxLen), offset);
      return maxLen;
    }
    fill(value, offset = 0, end = this.length, encoding) {
      if (typeof value === 'string') {
        const bytes = encodeString(value, encoding);
        if (!bytes.length) return super.fill(0, offset, end);
        for (let i = offset; i < end; i++) this[i] = bytes[(i - offset) % bytes.length];
        return this;
      }
      if (value instanceof Uint8Array) {
        if (!value.length) return super.fill(0, offset, end);
        for (let i = offset; i < end; i++) this[i] = value[(i - offset) % value.length];
        return this;
      }
      return super.fill(value & 0xff, offset, end);
    }
    indexOf(val, byteOffset = 0, encoding) {
      let start = byteOffset < 0 ? Math.max(0, this.length + byteOffset) : byteOffset;
      if (typeof val === 'number') {
        const b = val & 0xff;
        for (let i = start; i < this.length; i++) if (this[i] === b) return i;
        return -1;
      }
      const needle = typeof val === 'string' ? encodeString(val, encoding) : val;
      if (!needle || needle.length === 0) return start <= this.length ? start : -1;
      const limit = this.length - needle.length;
      outer: for (let i = start; i <= limit; i++) {
        for (let j = 0; j < needle.length; j++) {
          if (this[i + j] !== needle[j]) continue outer;
        }
        return i;
      }
      return -1;
    }
    readUInt8(o = 0) { return this[o]; }
    readInt8(o = 0) { const v = this[o]; return v > 127 ? v - 256 : v; }
    readUInt16LE(o = 0) { return this[o] | (this[o + 1] << 8); }
    readUInt16BE(o = 0) { return (this[o] << 8) | this[o + 1]; }
    readInt16LE(o = 0) { const v = this.readUInt16LE(o); return v > 0x7fff ? v - 0x10000 : v; }
    readInt16BE(o = 0) { const v = this.readUInt16BE(o); return v > 0x7fff ? v - 0x10000 : v; }
    readUInt32LE(o = 0) { return ((this[o] | (this[o + 1] << 8) | (this[o + 2] << 16)) + this[o + 3] * 0x1000000); }
    readUInt32BE(o = 0) { return (this[o] * 0x1000000 + ((this[o + 1] << 16) | (this[o + 2] << 8) | this[o + 3])); }
    readInt32LE(o = 0) { return this[o] | (this[o + 1] << 8) | (this[o + 2] << 16) | (this[o + 3] << 24); }
    readInt32BE(o = 0) { return (this[o] << 24) | (this[o + 1] << 16) | (this[o + 2] << 8) | this[o + 3]; }
    writeUInt8(v, o = 0) { this[o] = v & 0xff; return o + 1; }
    writeUInt16LE(v, o = 0) { this[o] = v & 0xff; this[o + 1] = (v >>> 8) & 0xff; return o + 2; }
    writeUInt16BE(v, o = 0) { this[o] = (v >>> 8) & 0xff; this[o + 1] = v & 0xff; return o + 2; }
    writeUInt32LE(v, o = 0) { this[o] = v & 0xff; this[o + 1] = (v >>> 8) & 0xff; this[o + 2] = (v >>> 16) & 0xff; this[o + 3] = (v >>> 24) & 0xff; return o + 4; }
    writeUInt32BE(v, o = 0) { this[o] = (v >>> 24) & 0xff; this[o + 1] = (v >>> 16) & 0xff; this[o + 2] = (v >>> 8) & 0xff; this[o + 3] = v & 0xff; return o + 4; }
  }
  for (const staticName of ['from', 'alloc', 'allocUnsafe', 'allocUnsafeSlow', 'isBuffer', 'concat', 'byteLength']) {
    const desc = Object.getOwnPropertyDescriptor(Buffer, staticName);
    if (desc) Object.defineProperty(Buffer, staticName, { ...desc, enumerable: true });
  }
  globalThis.Buffer = Buffer;

  globalThis.TextEncoder = class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(str = '') { return encodeUtf8(String(str)); }
  };
  globalThis.TextDecoder = class TextDecoder {
    constructor(encoding = 'utf-8', options = {}) {
      this.encoding = String(encoding || 'utf-8').toLowerCase();
      this.fatal = Boolean(options && options.fatal);
    }
    decode(input) {
      if (!input) return '';
      const bytes = input instanceof ArrayBuffer
        ? new Uint8Array(input)
        : ArrayBuffer.isView(input)
          ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength)
          : new Uint8Array(input);
      const enc = this.encoding.replace(/[-_]/g, '');
      if (enc === 'utf8') return decodeUtf8(bytes, this.fatal);
      if (enc === 'latin1' || enc === 'iso88591' || enc === 'ascii' || enc === 'windows1252') {
        return Buffer.from(bytes).toString('latin1');
      }
      if (enc === 'utf16le' || enc === 'ucs2') return Buffer.from(bytes).toString('utf16le');
      return decodeUtf8(bytes, this.fatal);
    }
  };

  globalThis.btoa = function(str) {
    return Buffer.from(String(str), 'latin1').toString('base64');
  };
  globalThis.atob = function(str) {
    return Buffer.from(String(str), 'base64').toString('latin1');
  };

  class URLSearchParams {
    constructor(init) {
      this._entries = [];
      this._onChange = null;
      if (typeof init === 'string') {
        const q = init.startsWith('?') ? init.slice(1) : init;
        if (q) {
          for (const part of q.split('&')) {
            if (!part) continue;
            const eq = part.indexOf('=');
            const k = eq >= 0 ? part.slice(0, eq) : part;
            const v = eq >= 0 ? part.slice(eq + 1) : '';
            this._entries.push([
              decodeURIComponent(k.replace(/\+/g, ' ')),
              decodeURIComponent(v.replace(/\+/g, ' ')),
            ]);
          }
        }
      } else if (init && typeof init === 'object') {
        if (Array.isArray(init)) {
          for (const pair of init) this._entries.push([String(pair[0]), String(pair[1])]);
        } else {
          for (const k of Object.keys(init)) this._entries.push([k, String(init[k])]);
        }
      }
    }
    _notify() { if (this._onChange) this._onChange(); }
    append(name, value) { this._entries.push([String(name), String(value)]); this._notify(); }
    delete(name) { const n = String(name); this._entries = this._entries.filter(e => e[0] !== n); this._notify(); }
    get(name) { const n = String(name); const f = this._entries.find(e => e[0] === n); return f ? f[1] : null; }
    getAll(name) { const n = String(name); return this._entries.filter(e => e[0] === n).map(e => e[1]); }
    has(name) { const n = String(name); return this._entries.some(e => e[0] === n); }
    set(name, value) {
      const n = String(name), v = String(value);
      let found = false;
      const next = [];
      for (const e of this._entries) {
        if (e[0] === n) { if (!found) { next.push([n, v]); found = true; } }
        else next.push(e);
      }
      if (!found) next.push([n, v]);
      this._entries = next;
      this._notify();
    }
    entries() { return this._entries[Symbol.iterator](); }
    keys() { return this._entries.map(e => e[0])[Symbol.iterator](); }
    values() { return this._entries.map(e => e[1])[Symbol.iterator](); }
    forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this); }
    [Symbol.iterator]() { return this.entries(); }
    toString() {
      return this._entries.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&');
    }
  }
  globalThis.URLSearchParams = URLSearchParams;

  class URL {
    constructor(input, base) {
      const parsed = JSON.parse(__nativeParseUrl(String(input), base !== undefined ? String(base) : ''));
      if (parsed.error) throw new TypeError(parsed.error);
      this.protocol = parsed.protocol;
      this.username = parsed.username;
      this.password = parsed.password;
      this.hostname = parsed.hostname;
      this.port = parsed.port;
      this.pathname = parsed.pathname;
      this._search = parsed.search;
      this.hash = parsed.hash;
      this.searchParams = new URLSearchParams(this._search);
      this.searchParams._onChange = () => {
        const s = this.searchParams.toString();
        this._search = s ? '?' + s : '';
      };
    }
    get search() { return this._search; }
    set search(v) {
      const s = String(v || '');
      this._search = !s ? '' : (s.startsWith('?') ? s : '?' + s);
      this.searchParams = new URLSearchParams(this._search);
      this.searchParams._onChange = () => {
        const qs = this.searchParams.toString();
        this._search = qs ? '?' + qs : '';
      };
    }
    get host() { return this.port ? this.hostname + ':' + this.port : this.hostname; }
    get origin() {
      if (this.protocol === 'http:' || this.protocol === 'https:' || this.protocol === 'pkg:') {
        return this.protocol + '//' + this.host;
      }
      return 'null';
    }
    get href() {
      let auth = '';
      if (this.username || this.password) {
        auth = this.username + (this.password ? ':' + this.password : '') + '@';
      }
      return this.protocol + '//' + auth + this.host + this.pathname + this._search + this.hash;
    }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }
  globalThis.URL = URL;
})();
