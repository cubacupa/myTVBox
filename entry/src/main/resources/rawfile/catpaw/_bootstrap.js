
(function() {
  function toArrayBuffer(v) {
    if (v instanceof ArrayBuffer) return v;
    if (ArrayBuffer.isView(v)) {
      if (v.byteOffset === 0 && v.byteLength === v.buffer.byteLength) return v.buffer;
      return v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength);
    }
    return Buffer.from(String(v)).buffer;
  }

  const nodeCrypto = {
    createHash(algo) {
      const chunks = [];
      return {
        update(data, encoding) {
          if (typeof data === 'string') chunks.push(Buffer.from(data, encoding || 'utf8'));
          else if (data instanceof Buffer) chunks.push(data);
          else if (ArrayBuffer.isView(data)) chunks.push(Buffer.from(data));
          else if (data instanceof ArrayBuffer) chunks.push(Buffer.from(data));
          else chunks.push(Buffer.from(String(data)));
          return this;
        },
        digest(encoding) {
          const all = chunks.length === 1 ? chunks[0] : Buffer.concat(chunks);
          const out = Buffer.from(__nativeHash(String(algo), toArrayBuffer(all)));
          return encoding ? out.toString(encoding) : out;
        },
      };
    },
  };

  const nodeZlib = {
    inflateRawSync(buf, opts) {
      const maxOut = (opts && typeof opts.maxOutputLength === 'number') ? opts.maxOutputLength : (8 * 1024 * 1024);
      const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf);
      const out = pako.inflate(b, { raw: true });
      if (out.length > maxOut) throw new Error('guard_artifact_invalid');
      return Buffer.from(out);
    },
  };

  const moduleCache = Object.create(null);
  function customRequire(spec) {
    if (spec === 'node:crypto' || spec === 'crypto') return nodeCrypto;
    if (spec === 'node:zlib' || spec === 'zlib') return nodeZlib;
    if (spec === 'buffer' || spec === 'node:buffer') return { Buffer, kMaxLength: 0x7fffffff };
    let name = String(spec);
    if (name.startsWith('./')) name = name.slice(2);
    if (Object.prototype.hasOwnProperty.call(moduleCache, name)) return moduleCache[name].exports;
    const source = __nativeReadAsset(name);
    const mod = { exports: {} };
    moduleCache[name] = mod;
    const fn = new Function('require', 'module', 'exports', source);
    fn(customRequire, mod, mod.exports);
    return mod.exports;
  }

  globalThis.__runGuardBootstrap = function(adapter, extension) {
    try {
      const data = Buffer.from(__nativeGetArtifact(), 'base64');
      const { extractKnownPlugin, MAX } = customRequire('./drpy-guard-extractor.cjs');
      if (!data.length || data.length > MAX) throw new Error('invalid_artifact');
      const { FTY_ADAPTERS, extractFty } = customRequire('./drpy-fty-extractor.cjs');
      const { WEX_ADAPTERS, VOD_WEX_ADAPTERS, extractWex } = customRequire('./drpy-wex-extractor.cjs');
      const VOD_FTY = new Set(['jpys-v1', 'jpj-v1', 'nmyswv-v1', 'hmys-v1', 'app99-v1', 'appsx-v1', 'newcz-v1', 'libvio-v1', 'ygp-v1', 'jumitv-v1']);
      const LIVE_FTY = new Set(['kanqiu-v1', 'doubao-v1', 'livegz-v1', 'alllive-v1', 'tingshu275-v1', 'yueting-v1']);
      const VOD_WEX = new Set(VOD_WEX_ADAPTERS);
      const isFty = FTY_ADAPTERS.includes(adapter);
      const isWex = WEX_ADAPTERS.includes(adapter);
      if (!isFty && !isWex && !['dm84-v1', 'auete-v1', 'bttwoo-v1', 'appgz-v1', 't4-v1', 'apptt-v1', 'fy-v1'].includes(adapter)) {
        throw new Error('invalid_artifact');
      }
      const extVal = extension === null ? undefined : extension;
      const config = isFty ? extractFty(data, adapter, extVal) :
        isWex ? extractWex(data, adapter, extVal) :
        adapter === 't4-v1' ? customRequire('./drpy-t4-extractor.cjs').extractT4(data, extVal) :
        adapter === 'apptt-v1' ? customRequire('./drpy-apptt-extractor.cjs').extractAppTT(data, extVal) :
        adapter === 'fy-v1' ? customRequire('./drpy-fy-extractor.cjs').extractFy(data) :
        extractKnownPlugin(data, adapter);
      const factory = isFty
        ? (VOD_FTY.has(adapter) ? './drpy-fty-vod-adapter.cjs' : LIVE_FTY.has(adapter) ? './drpy-fty-live-adapter.cjs' : './drpy-fty-pan-adapter.cjs')
        : isWex
          ? (VOD_WEX.has(adapter) ? './drpy-wex-vod-adapter.cjs' : './drpy-wex-pan-adapter.cjs')
          : {
              'dm84-v1': './drpy-dm84-adapter.cjs',
              'auete-v1': './drpy-auete-adapter.cjs',
              'bttwoo-v1': './drpy-bttwoo-adapter.cjs',
              'appgz-v1': './drpy-appgz-adapter.cjs',
              't4-v1': './drpy-t4-adapter.cjs',
              'apptt-v1': './drpy-apptt-adapter.cjs',
              'fy-v1': './drpy-fy-adapter.cjs',
            }[adapter];
      const rule = customRequire(factory)(config);
      return JSON.stringify({ version: 1, rule, origin: config.origin });
    } catch (error) {
      const msg = error && error.message ? String(error.message) : '';
      const code = (msg === 'guard_artifact_unsupported' || msg === 'guard_artifact_integrity')
        ? msg : 'guard_artifact_invalid';
      return JSON.stringify({ error: code });
    }
  };

  /**
   * pan 类站点直出规则。
   *
   * 这类站（csp_PanWebShare 那批）订阅里已经把镜像 host 写在 ext.site，
   * 不需要解任何插件 —— 直接把配置喂给 pan 适配器即可。cfg 由 ArkTS 侧拼好。
   */
  globalThis.__runPanRule = function(cfgJson) {
    try {
      const cfg = JSON.parse(String(cfgJson || ''));
      if (!cfg || !cfg.adapter || !/^https?:\/\//.test(String(cfg.origin || ''))) {
        throw new Error('pan_cfg_invalid');
      }
      const rule = customRequire('./drpy-wex-pan-adapter.cjs')(cfg);
      return JSON.stringify({ version: 1, rule, origin: cfg.origin });
    } catch (error) {
      const msg = error && error.message ? String(error.message) : '';
      return JSON.stringify({ error: msg ? ('pan_rule_failed:' + msg) : 'pan_rule_failed' });
    }
  };

  /**
   * App 类站点（csp_App99 / csp_AppSx / 双星这一批）直出规则。
   *
   * 这类站没有可解的插件：协议、密钥、版本号全在订阅的 ext 里
   * （host / appkey / ver / path …），规则由 fty 适配器的 app99-v1、appsx-v1
   * 分支按配置直接生成。和 pan 一样，不碰任何插件字节 —— 少一次下载和解包。
   */
  globalThis.__runAppRule = function(cfgJson) {
    try {
      const cfg = JSON.parse(String(cfgJson || ''));
      const adapters = ['app99-v1', 'appsx-v1'];
      if (!cfg || adapters.indexOf(String(cfg.adapter)) < 0) throw new Error('app_cfg_invalid');
      const ext = (cfg.ext && typeof cfg.ext === 'object') ? cfg.ext : {};
      const host = String(ext.host || ext.url || '').trim();
      const domain = String(ext.domain || '').trim();
      if (!host && !domain) throw new Error('app_host_missing');
      const rule = customRequire('./drpy-fty-vod-adapter.cjs')(cfg);
      if (!rule) throw new Error('app_rule_empty');
      return JSON.stringify({ version: 1, rule, origin: String(cfg.origin || host) });
    } catch (error) {
      const msg = error && error.message ? String(error.message) : '';
      return JSON.stringify({ error: msg ? ('app_rule_failed:' + msg) : 'app_rule_failed' });
    }
  };
})();
