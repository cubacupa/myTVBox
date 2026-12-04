import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 网盘接口专用 HTTP。
 *
 * 和项目里 HttpUtil 的区别只有一个：必须拿到响应里的 Set-Cookie。
 * 夸克 / UC / 百度的登录凭证全靠它下发，拿不到就等于没法登录。
 *
 * 鸿蒙 http 模块把同名 header 合并成一个字符串返回，Set-Cookie 又是少见的多值头，
 * 合并后形如 `a=1; Path=/, b=2; Path=/`，其中还夹着 `Expires=Wed, 21 Oct ...` 这种带逗号的日期。
 * 所以下面按「逗号切段 + 段内不像 cookie 就并回上一段」的方式还原，不能简单 split(',')。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

export interface NetDiskResp {
  code: number;
  body: string;
  /** 本次响应下发的 cookie，已合并成 `name=value; name=value` 形式 */
  cookies: string;
}

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

export class NetDiskHttp {
  static async get(url: string, cookie: string, ua: string, referer: string): Promise<NetDiskResp> {
    return NetDiskHttp.send(url, http.RequestMethod.GET, '', cookie, ua, referer, false);
  }

  /**
   * 长轮询用的 GET。
   *
   * 115 的扫码状态接口在「还没扫码」时不返回，服务端 hold 约 30 秒才吐一次 status=0。
   * 默认的 readTimeout 正好也是 30 秒，每次都抢在服务端返回之前 destroy，
   * 结果就是扫了码也读不到状态。所以这里单独给一个比 hold 时长更宽的读超时。
   */
  static async getLong(url: string, cookie: string, ua: string, referer: string,
    readMs: number): Promise<NetDiskResp> {
    return NetDiskHttp.send(url, http.RequestMethod.GET, '', cookie, ua, referer, false, undefined, readMs);
  }

  static async post(url: string, body: string, cookie: string, ua: string,
    referer: string): Promise<NetDiskResp> {
    return NetDiskHttp.send(url, http.RequestMethod.POST, body, cookie, ua, referer, true);
  }

  /** 表单提交，百度的接口全是 x-www-form-urlencoded */
  static async postForm(url: string, form: string, cookie: string, ua: string,
    referer: string): Promise<NetDiskResp> {
    return NetDiskHttp.send(url, http.RequestMethod.POST, form, cookie, ua, referer, false);
  }

  /**
   * JSON 提交 + 自定义头。
   * 阿里云盘每个接口都要带 `x-share-token` / `Authorization`，这两个既不是 cookie
   * 也不在固定头里，只能按调用点传进来。
   */
  static async postJson(url: string, body: string, cookie: string, ua: string, referer: string,
    extra: Record<string, string>): Promise<NetDiskResp> {
    return NetDiskHttp.send(url, http.RequestMethod.POST, body, cookie, ua, referer, true, extra);
  }

  private static async send(url: string, method: http.RequestMethod, body: string, cookie: string,
    ua: string, referer: string, json: boolean,
    extra?: Record<string, string>, readMs?: number): Promise<NetDiskResp> {
    const req = http.createHttp();
    const hdrs: Record<string, string> = {
      'User-Agent': ua,
      'Accept': 'application/json, text/plain, */*',
      'Accept-Language': 'zh-CN,zh;q=0.9'
    };
    if (cookie.length > 0) {
      hdrs['Cookie'] = cookie;
    }
    if (referer.length > 0) {
      hdrs['Referer'] = referer;
    }
    if (json) {
      hdrs['Content-Type'] = 'application/json;charset=UTF-8';
    } else if (body.length > 0) {
      hdrs['Content-Type'] = 'application/x-www-form-urlencoded';
    }
    if (extra !== undefined) {
      for (const k of Object.keys(extra)) {
        hdrs[k] = extra[k];
      }
    }
    const opts: http.HttpRequestOptions = {
      method: method,
      header: hdrs,
      extraData: body.length > 0 ? body : undefined,
      connectTimeout: 15000,
      readTimeout: readMs !== undefined && readMs > 0 ? readMs : 30000,
      expectDataType: http.HttpDataType.STRING
    };
    try {
      const resp: http.HttpResponse = await req.request(url, opts);
      const text: string = typeof resp.result === 'string' ? resp.result as string : '';
      const raw: string = NetDiskHttp.headerText(resp.header, 'set-cookie');
      const cookies: string = NetDiskHttp.parseSetCookie(raw);
      if (cookies.length > 0) {
        log('cookie <- ' + NetDiskHttp.maskCookies(cookies));
      }
      const out: NetDiskResp = { code: resp.responseCode, body: text, cookies: cookies };
      return out;
    } finally {
      req.destroy();
    }
  }

  /**
   * header 名大小写不定，遍历找一遍。
   *
   * 鸿蒙 http 的 header 值可能是 string，也可能是 string[] ：
   * 同一个头在响应里出现多次（Set-Cookie 就是典型）时给的是数组。
   * 早先只判 string，数组一律被当成空串，导致夸克登录明明成功却一条 cookie 都收不到。
   */
  private static headerText(hdrs: Object | undefined, want: string): string {
    if (hdrs === undefined || hdrs === null) {
      return '';
    }
    const rec = hdrs as Record<string, Object>;
    const keys: string[] = Object.keys(rec);
    for (const k of keys) {
      if (k.toLowerCase() !== want) {
        continue;
      }
      const v: Object = rec[k];
      if (typeof v === 'string') {
        return v as string;
      }
      if (Array.isArray(v)) {
        const parts: string[] = [];
        const arr = v as Object[];
        for (const it of arr) {
          if (typeof it === 'string') {
            parts.push(it as string);
          }
        }
        return parts.join(', ');
      }
      return '';
    }
    return '';
  }

  /**
   * 从合并后的 Set-Cookie 里还原出 `name=value` 列表。
   * 属性名（Path/Domain/Expires/Max-Age/Secure/HttpOnly/SameSite）一律丢掉，
   * 日期段（含 GMT）并回上一段，避免被逗号切断。
   */
  private static parseSetCookie(raw: string): string {
    if (raw.length === 0) {
      return '';
    }
    const segs: string[] = raw.split(',');
    const merged: string[] = [];
    for (const seg of segs) {
      const s: string = seg.trim();
      if (s.length === 0) {
        continue;
      }
      const looksCookie: boolean = s.indexOf('=') > 0 && s.indexOf('GMT') < 0 &&
        !/^\d/.test(s) && s.split(';')[0].indexOf(' ') < 0;
      if (looksCookie || merged.length === 0) {
        merged.push(s);
      } else {
        merged[merged.length - 1] = merged[merged.length - 1] + ',' + s;
      }
    }
    const pairs: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const seg of merged) {
      const first: string = seg.split(';')[0].trim();
      const at: number = first.indexOf('=');
      if (at <= 0) {
        continue;
      }
      const name: string = first.substring(0, at).trim();
      if (name.length === 0 || NetDiskHttp.isAttr(name)) {
        continue;
      }
      if (seen.has(name)) {
        continue;
      }
      seen.add(name);
      pairs.push(first);
    }
    log('set-cookie raw=' + raw.length + 'B -> ' + pairs.length + ' 项');
    return pairs.join('; ');
  }

  private static isAttr(name: string): boolean {
    const n: string = name.toLowerCase();
    return n === 'path' || n === 'domain' || n === 'expires' || n === 'max-age' ||
      n === 'secure' || n === 'httponly' || n === 'samesite' || n === 'priority';
  }

  /** 日志里别把凭证整条打出来 */
  private static maskCookies(ck: string): string {
    const out: string[] = [];
    for (const part of ck.split(';')) {
      const p: string = part.trim();
      const at: number = p.indexOf('=');
      if (at <= 0) {
        continue;
      }
      const v: string = p.substring(at + 1);
      out.push(p.substring(0, at) + '=' + (v.length > 8 ? v.substring(0, 4) + '…' : v));
    }
    return out.join('; ');
  }

  /** 把新下发的 cookie 合并进已有串：同名覆盖，其余保留 */
  static merge(oldCk: string, newCk: string): string {
    if (newCk.length === 0) {
      return oldCk;
    }
    const map: Map<string, string> = new Map<string, string>();
    const order: string[] = [];
    const put = (text: string): void => {
      for (const part of text.split(';')) {
        const p: string = part.trim();
        const at: number = p.indexOf('=');
        if (at <= 0) {
          continue;
        }
        const name: string = p.substring(0, at).trim();
        if (!map.has(name)) {
          order.push(name);
        }
        map.set(name, p);
      }
    };
    put(oldCk);
    put(newCk);
    const out: string[] = [];
    for (const n of order) {
      const v: string | undefined = map.get(n);
      if (v !== undefined) {
        out.push(v);
      }
    }
    return out.join('; ');
  }

  /** 从 cookie 串里取某个字段 */
  static cookieOf(ck: string, name: string): string {
    for (const part of ck.split(';')) {
      const p: string = part.trim();
      const at: number = p.indexOf('=');
      if (at > 0 && p.substring(0, at).trim() === name) {
        return p.substring(at + 1);
      }
    }
    return '';
  }
}
