import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** 站点验证相关排查：hdc shell hilog | grep TVBOX_GATE */
function logGate(msg: string): void {
  hilog.info(0x0000, 'TVBOX_GATE', '%{public}s', msg);
}

/** 站点页面上找到的一条网盘资源 */
export class GateLink {
  platform: string = '';
  url: string = '';
  pwd: string = '';
}

/** 代过验证的结果 */
export class GateResult {
  ok: boolean = false;
  links: GateLink[] = [];
  why: string = '';
  /** 页面已经通过验证（gate 记住了这台客户端） */
  verified: boolean = false;
  /** 页面正在等用户点 Turnstile：宿主得把 WebView 露出来 */
  needHuman: boolean = false;
}

/**
 * 站点网页人机验证代过。
 *
 * 有一类盘站（盘库 4k.pianku.online 就是）详情接口把播放地址藏在一道
 * Cloudflare Turnstile 后面：
 *
 *   GET  /openapi/resources/turnstile_gate.php   → {verified:false, sitekey}
 *   前端渲染 Turnstile 控件 → 用户点一下 → POST token 到同一个 gate
 *   之后 GET /openapi/resources/fetch.php?vod_id=N 才会吐 SSE 资源列表
 *
 * token 一次性、绑 IP + UA，HTTP 侧伪造不出来 —— 只能开一个真浏览器。
 * ArkWeb 是 Chromium，无感人机验证通常自己就过了；真要弹挑战，
 * 就把这个 WebView 露出来让用户点一下，点完页面自己会继续。
 *
 * 和 WebSniffer 的区别：那边是「捞出视频流地址」，这边是「拿到网盘分享链接」，
 * 靠的是劫持页面自己那次 fetch.php 的响应体（SSE），解析里面的 link 字段。
 * 不点 DOM 里的资源行 —— 那一行点了会再触发一次 90 秒的二次检测，没必要。
 */
class GateWebImpl {
  private ctl: webview.WebviewController | null = null;
  private attached: boolean = false;
  private busy: boolean = false;
  /** 需要用户点验证时通知界面把 WebView 露出来 */
  private showHook: (v: boolean) => void = (v: boolean) => {
  };
  private cancelled: boolean = false;

  /** 用户在浮层上点了取消 */
  cancel(): void {
    this.cancelled = true;
    this.showHook(false);
  }

  mount(c: webview.WebviewController): void {
    this.ctl = c;
  }

  markAttached(c: webview.WebviewController): void {
    if (this.ctl === c) {
      this.attached = true;
    }
  }

  unmountIf(c: webview.WebviewController): void {
    if (this.ctl === c) {
      this.ctl = null;
      this.attached = false;
    }
  }

  /** 详情页把「显示 / 收起验证浮层」的开关交给这里 */
  setShowHook(fn: (v: boolean) => void): void {
    this.showHook = fn;
  }

  private async waitReady(maxMs: number): Promise<webview.WebviewController | null> {
    let waited: number = 0;
    while (waited < maxMs) {
      if (this.ctl !== null && this.attached) {
        return this.ctl;
      }
      await GateWebImpl.sleep(150);
      waited += 150;
    }
    return this.ctl !== null && this.attached ? this.ctl : null;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  /**
   * 打开站点详情页，替用户走完「点获取资源 → 人机验证 → 拿资源列表」。
   *
   * @param origin 站点主域，如 https://4k.pianku.online
   * @param vodId  站点的影片 id（插件给的 ids，可能是纯数字或带路径）
   * @param timeoutMs 总预算
   */
  async fetch(origin: string, vodId: string, timeoutMs: number): Promise<GateResult> {
    const out: GateResult = new GateResult();
    if (origin.length === 0) {
      out.why = '不知道站点域名';
      return out;
    }
    if (this.busy) {
      out.why = '正在处理另一个验证';
      return out;
    }
    this.busy = true;
    this.cancelled = false;
    let c: webview.WebviewController | null = null;
    let shown: boolean = false;
    try {
      c = await this.waitReady(5000);
      if (c === null) {
        out.why = '页面还没准备好';
        return out;
      }
      const url: string = await this.detailUrl(c, origin, vodId);
      if (url.length === 0) {
        out.why = '站点上找不到这个影片的详情页';
        logGate('detail url not found origin=' + origin + ' id=' + vodId);
        return out;
      }
      logGate('open ' + url);
      // 探测时那个页面已经加载好了，别再白等一次
      let same: boolean = false;
      try {
        same = c.getUrl() === url;
      } catch (e) {
        same = false;
      }
      if (!same) {
        await c.loadUrl(url);
      }
      await GateWebImpl.install(c);
      let deadline: number = Date.now() + timeoutMs;
      // 点「获取网盘资源」：页面自己会先问 gate，未验证就渲染 Turnstile
      let clicked: boolean = false;
      let humanSince: number = 0;
      while (Date.now() < deadline) {
        await GateWebImpl.sleep(600);
        if (this.cancelled) {
          out.why = '已取消';
          return out;
        }
        if (!clicked) {
          const r: string = await GateWebImpl.run(c, GateWebImpl.CLICK_JS);
          if (r.indexOf('1') >= 0) {
            clicked = true;
            logGate('clicked fetch button');
          }
          continue;
        }
        const got: GateResult = await GateWebImpl.readResult(c);
        if (got.links.length > 0) {
          out.links = got.links;
          out.ok = true;
          out.verified = true;
          logGate('got ' + got.links.length + ' link(s)');
          return out;
        }
        // 页面在等用户点 Turnstile：把窗口露出来，人点完它自己会继续
        if (got.needHuman && !shown) {
          if (humanSince === 0) {
            humanSince = Date.now();
          } else if (Date.now() - humanSince > 3000) {
            shown = true;
            logGate('need human verification, showing webview');
            this.showHook(true);
            // 自动阶段的预算（20 秒）只用来等无感验证；
            // 一旦需要人动手，重新给足 45 秒，别让用户在窗口刚出来时就超时
            deadline = Date.now() + 45000;
          }
        }
      }
      out.why = shown ? '验证没有完成' : '站点没有返回资源';
      return out;
    } catch (e) {
      out.why = '打开站点页面失败：' + (e as Error).message;
      logGate('failed: ' + (e as Error).message);
      return out;
    } finally {
      this.busy = false;
      this.showHook(false);
      if (c !== null) {
        try {
          await c.loadUrl('about:blank');
        } catch (e) {
          // 页面已销毁
        }
      }
    }
  }

  /**
   * 站点的详情页地址。插件的 ids 有的给纯数字（盘库），有的给整条路径，
   * 所以先按候选模板试，命中标准是有那个「获取网盘资源」按钮。
   */
  private async detailUrl(c: webview.WebviewController, origin: string, vodId: string): Promise<string> {
    const raw: string = (vodId ?? '').trim();
    if (raw.length === 0) {
      return '';
    }
    const base: string = origin.replace(/\/+$/, '');
    // 已经是完整地址 / 站内路径：直接用
    if (/^https?:\/\//i.test(raw)) {
      return raw;
    }
    if (raw.charAt(0) === '/') {
      return base + raw;
    }
    const num: RegExpExecArray | null = /(\d{3,})/.exec(raw);
    if (num === null) {
      return '';
    }
    const id: string = num[1];
    const cands: string[] = [
      base + '/voddetail/' + id + '.html',
      base + '/detail/' + id + '.html',
      base + '/index.php/vod/detail/id/' + id + '.html',
      base + '/vod/' + id + '.html',
      base + '/voddetail/' + id
    ];
    for (let i = 0; i < cands.length; i++) {
      try {
        await c.loadUrl(cands[i]);
      } catch (e) {
        continue;
      }
      // 页面是 SPA 与否都能用同一个判据：资源区按钮 / 容器在就从这里下手。
      // 第一个候选给足时间（正常就是它），后面的没人会用到，给短一点免得白等。
      const budget: number = i === 0 ? 8000 : 3500;
      const deadline: number = Date.now() + budget;
      while (Date.now() < deadline) {
        await GateWebImpl.sleep(400);
        const hit: string = await GateWebImpl.run(c,
          '(function(){try{return (document.getElementById("btnFetchRes")||' +
          'document.getElementById("resContainer"))?"1":"0"}catch(e){return "0"}})()');
        if (hit.indexOf('1') >= 0) {
          return cands[i];
        }
      }
    }
    return '';
  }

  /** 安装 SSE 钩子：把页面自己那次 fetch.php 的响应体留一份 */
  private static async install(c: webview.WebviewController): Promise<void> {
    await GateWebImpl.run(c, GateWebImpl.HOOK_JS);
  }

  private static async run(c: webview.WebviewController, js: string): Promise<string> {
    try {
      const v: string = await c.runJavaScript(js);
      return GateWebImpl.unwrap(v ?? '');
    } catch (e) {
      return '';
    }
  }

  private static unwrap(txt: string): string {
    if (txt.length === 0) {
      return '';
    }
    let s: string = txt.trim();
    if (s.startsWith('"') && s.endsWith('"') && s.length > 1) {
      s = s.substring(1, s.length - 1).split('\\"').join('"').split('\\\\').join('\\');
    }
    return s;
  }

  /** 从页面里读已捕获的资源：优先解析 DOM（页面自己渲染出来的行），再用 SSE 兜底 */
  private static async readResult(c: webview.WebviewController): Promise<GateResult> {
    const out: GateResult = new GateResult();
    const txt: string = await GateWebImpl.run(c, GateWebImpl.READ_JS);
    if (txt.length === 0) {
      return out;
    }
    let bag: GateSseBag | null = null;
    try {
      bag = JSON.parse(txt) as GateSseBag;
    } catch (e) {
      return out;
    }
    if (bag === null) {
      return out;
    }
    const domRows: GateDomRow[] = bag.rows ?? [];
    for (const r of domRows) {
      const fixed: GateLink = GateWebImpl.normalize(r.u ?? '', r.pwd ?? '', GateWebImpl.platName(r.p ?? ''));
      if (fixed.url.length === 0) {
        continue;
      }
      out.links.push(fixed);
    }
    if (out.links.length === 0) {
      out.links = GateWebImpl.parseSse(bag.sse ?? []);
    }
    // 页面在等验证：Turnstile 控件已显示，或者提示文案就是这么写的
    const hint: string = bag.hint ?? '';
    if ((bag.wait ?? 0) === 1 || hint.indexOf('验证') >= 0) {
      out.needHuman = out.links.length === 0;
      if (out.needHuman) {
        out.why = hint;
      }
    }
    return out;
  }

  /** 站点的平台 key → 线路名 */
  private static platName(key: string): string {
    const k: string = key.trim().toLowerCase();
    if (k === 'quark') {
      return '夸克网盘';
    }
    if (k === 'baidu') {
      return '百度网盘';
    }
    if (k === 'ali' || k === 'alipan') {
      return '阿里云盘';
    }
    if (k === 'uc') {
      return 'UC网盘';
    }
    if (k === 'xunlei') {
      return '迅雷云盘';
    }
    if (k === 'guangya') {
      return '光鸭网盘';
    }
    if (k === 'magnet') {
      return '磁力';
    }
    return '网盘';
  }

  /**
   * 解析 fetch.php 的 SSE 响应。
   *
   * 每行形如 `data: {"item":{"link":"https://pan.quark.cn/s/xxx","title":"…"}}`，
   * 出错行是 `{"type":"error","message":"请先完成人机验证"}`，跳过即可。
   * 有的站给的是站内跳转地址（/openapi/resources/open.php?url=<编码后的网盘链>），
   * 能直接解出目标就解，解不出也先收着，交给播放环节判断。
   */
  private static parseSse(chunks: string[]): GateLink[] {
    const out: GateLink[] = [];
    const seen: Set<string> = new Set<string>();
    for (const chunk of chunks) {
      const lines: string[] = chunk.split('\n');
      for (const ln of lines) {
        const t: string = ln.trim();
        if (t.indexOf('data:') !== 0) {
          continue;
        }
        let obj: Record<string, Object> | null = null;
        try {
          obj = JSON.parse(t.substring(5).trim()) as Record<string, Object>;
        } catch (e) {
          continue;
        }
        if (obj === null) {
          continue;
        }
        const item: Record<string, Object> | null = GateWebImpl.sub(obj, 'item');
        const src: Record<string, Object> = item === null ? obj : item;
        let link: string = GateWebImpl.str(src, 'link');
        if (link.length === 0) {
          link = GateWebImpl.str(src, 'url');
        }
        if (link.length === 0) {
          continue;
        }
        const pwd: string = GateWebImpl.str(src, 'password');
        const platform: string = GateWebImpl.str(src, 'platform');
        const fixed: GateLink = GateWebImpl.normalize(link, pwd, platform);
        if (fixed.url.length === 0) {
          continue;
        }
        if (seen.has(fixed.url)) {
          continue;
        }
        seen.add(fixed.url);
        out.push(fixed);
      }
    }
    return out;
  }

  /** 站内 open.php?url=xxx 转成真正的网盘地址 */
  private static normalize(link: string, pwd: string, platform: string): GateLink {
    const g: GateLink = new GateLink();
    g.pwd = pwd;
    g.platform = platform;
    let u: string = link.trim();
    const m: RegExpExecArray | null = /[?&]url=([^&]+)/.exec(u);
    if (m !== null && /(open|jump|redirect|go)\.php|openapi\/resources\/open/i.test(u)) {
      try {
        u = decodeURIComponent(m[1]);
      } catch (e) {
        // 编码坏了就用原串
      }
    }
    g.url = u;
    return g;
  }

  private static sub(o: Record<string, Object>, key: string): Record<string, Object> | null {
    const v: Object | undefined = o[key];
    if (v === undefined || v === null) {
      return null;
    }
    const rec = v as Record<string, Object>;
    return typeof rec === 'object' ? rec : null;
  }

  private static str(o: Record<string, Object>, key: string): string {
    const v: Object | undefined = o[key];
    if (v === undefined || v === null) {
      return '';
    }
    return typeof v === 'string' ? (v as string) : String(v);
  }

  /** 点一次「获取网盘资源」；按钮被禁用（正在验证）时不重复点 */
  private static readonly CLICK_JS: string =
    '(function(){try{' +
    'var b=document.getElementById("btnFetchRes");' +
    'if(!b)return "0";' +
    'if(b.disabled)return "1";' +
    'if(b.getAttribute("data-pk-clicked")==="1")return "1";' +
    'b.setAttribute("data-pk-clicked","1");' +
    'b.click();return "1";' +
    '}catch(e){return "0"}})()';

  /** 劫持 fetch / EventSource，留下 fetch.php 的响应（SSE），同时兜一份 DOM 之外的原文 */
  private static readonly HOOK_JS: string =
    '(function(){try{' +
    'if(window.__pkOn)return "1";window.__pkOn=1;window.__pkSse=window.__pkSse||[];' +
    'var f=window.fetch;' +
    'if(f){window.fetch=function(){var a=arguments;var u="";' +
    'try{u=(typeof a[0]==="string")?a[0]:((a[0]&&a[0].url)||"");}catch(e){}' +
    'var pr=f.apply(this,a);' +
    'if(u.indexOf("fetch.php")>=0||u.indexOf("resources/fetch")>=0){' +
    'try{pr.then(function(r){try{var c2=r.clone();' +
    'c2.text().then(function(t){try{window.__pkSse.push(String(t));}catch(e){}},' +
    'function(){});}catch(e){}},function(){});}catch(e){}' +
    '}' +
    'return pr;};}' +
    // 页面用的是 EventSource 读 SSE（不是 fetch），构造函数也得套一层
    'var E=window.EventSource;' +
    'if(E){var W=function(u,c){var es=new E(u,c);try{' +
    'if(String(u).indexOf("fetch.php")>=0||String(u).indexOf("resources/fetch")>=0){' +
    'es.addEventListener("message",function(e){try{window.__pkSse.push(String(e.data));}catch(x){}});' +
    '}}catch(x){}return es;};' +
    'W.prototype=E.prototype;W.CONNECTING=0;W.OPEN=1;W.CLOSED=2;window.EventSource=W;}' +
    'return "1";}catch(e){return "0"}})()';

  /** 读页面当前状态：资源行 + SSE 原文 + 是否在等验证 */
  private static readonly READ_JS: string =
    '(function(){try{' +
    'var o={rows:[],sse:window.__pkSse||[],wait:0,hint:""};' +
    'var box=document.getElementById("resContainer");' +
    'if(box){var as=box.querySelectorAll("a.res-title");' +
    'for(var i=0;i<as.length;i++){var a=as[i];var u=a.getAttribute("href")||"";' +
    'if(!u)continue;var pwd="";var row=a.parentNode;' +
    'if(row){var pw=row.querySelector(".res-pwd");if(pw)pwd=pw.getAttribute("data-pwd")||"";}' +
    'o.rows.push({p:a.getAttribute("data-pkres-platform")||"",u:u,pwd:pwd});}}' +
    'var w=document.getElementById("pkresTurnstileWrap");' +
    'if(w&&String(w.className).indexOf("show")>=0)o.wait=1;' +
    'var h=document.getElementById("resHint");' +
    'if(h)o.hint=String(h.textContent||"").trim();' +
    'return JSON.stringify(o);}catch(e){return ""}})()';
}

/** 页面里一行资源 */
interface GateDomRow {
  p?: string;
  u?: string;
  pwd?: string;
}

interface GateSseBag {
  rows?: GateDomRow[];
  sse?: string[];
  wait?: number;
  hint?: string;
}

export const gateWeb: GateWebImpl = new GateWebImpl();
