import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 阿里云盘扫码登录（纯 HTTP，本地画码，不加载登录网页）。
 *
 * generate.do → codeContent + ck + t + XSRF-TOKEN(cookie)
 * query.do（POST 表单，带 t/ck/hsiz=ck/_csrf_token）轮询：
 *   NEW 未扫 / SCANED 已扫待确认 / CONFIRMED 成功
 *
 * 【关键】hsiz 必须等于 ck，_csrf_token 必须取自 generate 那次种下的 XSRF-TOKEN，
 * 否则 query.do 会一直返回 EXPIRED，看起来像「码坏了」，其实是参数不对。
 *
 * CONFIRMED 之后返回的不是 token 本体，凭据可能藏在 obj / 字符串 / base64 过的 JSON 里，
 * 所以要逐层挖。字段名有驼峰（accessToken）也有下划线（access_token），两种都认。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

const REFERRER: string =
  'https://passport.aliyundrive.com/mini_login.htm?lang=zh_cn&appName=aliyun_drive&appEntrance=web_default';
const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';
const HOST: string = 'https://passport.aliyundrive.com';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

/** 出码结果；ok 时 text 是二维码内容，session 留给 poll */
export class AliQrGen {
  ok: boolean = false;
  text: string = '';
  ck: string = '';
  t: string = '';
  csrf: string = '';
  cookie: string = '';
  err: string = '';
}

/** 扫码拿到的凭据 */
export class AliTokenInfo {
  ok: boolean = false;
  cookie: string = '';
  err: string = '';
}

export class AliQrLogin {
  private static gen: number = 0;

  static async generate(): Promise<AliQrGen> {
    const out = new AliQrGen();
    AliQrLogin.gen++;
    const url: string = HOST + '/newlogin/qrcode/generate.do?appName=aliyun_drive' +
      '&fromSite=52&appEntrance=web_default&isMobile=false&lang=zh_CN';
    try {
      const r: NetDiskResp = await NetDiskHttp.get(url, '', UA, REFERRER);
      const root = JSON.parse(r.body) as Record<string, Object>;
      const content = root['content'];
      if (content === undefined || content === null) {
        out.err = '获取二维码失败：返回格式不对';
        return out;
      }
      const data = (content as Record<string, Object>)['data'];
      if (data === undefined || data === null) {
        out.err = '获取二维码失败：没有二维码内容';
        return out;
      }
      const d = data as Record<string, Object>;
      const code: string = AliQrLogin.str(d, 'codeContent');
      const ck: string = AliQrLogin.str(d, 'ck');
      let t: string = AliQrLogin.str(d, 't');
      if (t.length === 0) {
        t = Date.now().toString();
      }
      if (code.length === 0 || ck.length === 0) {
        out.err = '获取二维码失败：缺少参数';
        return out;
      }
      out.ok = true;
      out.text = code;
      out.ck = ck;
      out.t = t;
      out.csrf = NetDiskHttp.cookieOf(r.cookies, 'XSRF-TOKEN');
      out.cookie = r.cookies;
      log('阿里二维码就绪，内容 ' + code.length + ' 字符，csrf=' + (out.csrf.length > 0 ? '有' : '无'));
      return out;
    } catch (e) {
      out.err = '获取二维码失败：网络错误';
      log('阿里 generate 异常 ' + (e as Error).message);
      return out;
    }
  }

  private static str(o: Record<string, Object>, key: string): string {
    const v = o[key];
    if (v === undefined || v === null) {
      return '';
    }
    if (typeof v === 'string') {
      return v as string;
    }
    if (typeof v === 'number') {
      return (v as number).toString();
    }
    return '';
  }

  /**
   * 轮询。成功返回空串并把凭据写进 jar；失败返回可显示的一句话。
   */
  static async poll(g: AliQrGen, onTick: (text: string) => void): Promise<string> {
    const my: number = AliQrLogin.gen;
    const deadline: number = Date.now() + 180000;
    onTick('等待手机扫码');
    while (Date.now() < deadline) {
      if (my !== AliQrLogin.gen) {
        return '已取消';
      }
      await AliQrLogin.sleep(2000);
      if (my !== AliQrLogin.gen) {
        return '已取消';
      }
      try {
        let body: string = 't=' + encodeURIComponent(g.t) + '&ck=' + encodeURIComponent(g.ck) +
          '&hsiz=' + encodeURIComponent(g.ck) +
          '&appName=aliyun_drive&appEntrance=web_default&fromSite=52';
        if (g.csrf.length > 0) {
          body += '&_csrf_token=' + encodeURIComponent(g.csrf);
        }
        body += '&_bx-v=2.2.5';
        const url: string = HOST + '/newlogin/qrcode/query.do?appName=aliyun_drive&fromSite=52';
        const r: NetDiskResp = await NetDiskHttp.postForm(url, body, g.cookie, UA, REFERRER);
        let data: Record<string, Object> | null = null;
        try {
          const root = JSON.parse(r.body) as Record<string, Object>;
          const c = root['content'];
          if (c !== undefined && c !== null) {
            const dd = (c as Record<string, Object>)['data'];
            if (dd !== undefined && dd !== null) {
              data = dd as Record<string, Object>;
            }
          }
        } catch (e) {
          // 返回可能不是 JSON，交给下面兜底
        }
        if (data === null) {
          continue;
        }
        const st: string = AliQrLogin.str(data, 'qrCodeStatus');
        log('阿里 poll status=' + st);
        if (st === 'EXPIRED' || st === 'CANCELED') {
          return '二维码已过期，请刷新';
        }
        if (st === 'ERROR') {
          return '登录失败：' + AliQrLogin.str(data, 'titleMsg');
        }
        if (st === 'SCANED') {
          onTick('二维码已扫，等待手机确认');
          continue;
        }
        if (st !== 'CONFIRMED') {
          continue;
        }
        onTick('正在写入登录状态');
        const ck: string = AliQrLogin.extract(r.body);
        if (ck.length === 0) {
          log('阿里确认成功但没挖到凭据');
          return '登录成功但没取到凭据，请刷新重试';
        }
        NetDiskLogin.saveCookies('ali', ck);
        return '';
      } catch (e) {
        log('阿里 poll 异常 ' + (e as Error).message);
      }
    }
    return '二维码超时，请刷新重试';
  }

  static stop(): void {
    AliQrLogin.gen++;
  }

  /**
   * 从 CONFIRMED 响应里挖 token，三级：
   *   结构化递归 → 原文正则 → 解 base64 后再来一遍
   */
  private static extract(body: string): string {
    const byObj: string = AliQrLogin.digText(body, 0);
    if (byObj.length > 0) {
      return byObj;
    }
    const byRe: string = AliQrLogin.normalizeText(body);
    if (byRe.length > 0) {
      return byRe;
    }
    const decoded: string = AliQrLogin.decodeRuns(body);
    if (decoded.length > 0) {
      const d1: string = AliQrLogin.normalizeText(decoded);
      if (d1.length > 0) {
        return d1;
      }
      const d2: string = AliQrLogin.digText(decoded, 0);
      if (d2.length > 0) {
        return d2;
      }
    }
    return '';
  }

  /** 递归找带 token 的那一层；字符串值再试着当 JSON / base64 解开 */
  private static digText(text: string, depth: number): string {
    if (depth > 4 || text.length === 0) {
      return '';
    }
    let node: Object | null = null;
    try {
      node = JSON.parse(text) as Object;
    } catch (e) {
      node = null;
    }
    if (node === null) {
      return '';
    }
    return AliQrLogin.digNode(node, depth);
  }

  private static digNode(node: Object, depth: number): string {
    if (depth > 4) {
      return '';
    }
    if (typeof node === 'string') {
      const s: string = (node as string).trim();
      if (s.length < 8 || s.length > 20000) {
        return '';
      }
      const asJson: string = AliQrLogin.digText(s, depth + 1);
      if (asJson.length > 0) {
        return asJson;
      }
      const dec: string = AliQrLogin.decodeB64(s);
      if (dec.length > 0) {
        const byJson: string = AliQrLogin.digText(dec, depth + 1);
        if (byJson.length > 0) {
          return byJson;
        }
      }
      return '';
    }
    if (Array.isArray(node)) {
      const arr = node as Object[];
      for (const it of arr) {
        const got: string = AliQrLogin.digNode(it, depth + 1);
        if (got.length > 0) {
          return got;
        }
      }
      return '';
    }
    if (typeof node === 'object') {
      const rec = node as Record<string, Object>;
      const at: string = AliQrLogin.pick(rec, ['access_token', 'accessToken']);
      const rt: string = AliQrLogin.pick(rec, ['refresh_token', 'refreshToken']);
      if (at.length > 0 || rt.length > 0) {
        return AliQrLogin.pack(rec, at, rt);
      }
      for (const k of Object.keys(rec)) {
        const got: string = AliQrLogin.digNode(rec[k], depth + 1);
        if (got.length > 0) {
          return got;
        }
      }
    }
    return '';
  }

  private static pick(rec: Record<string, Object>, keys: string[]): string {
    for (const k of keys) {
      const v = rec[k];
      if (typeof v === 'string') {
        const s: string = v as string;
        if (s.length > 0 && s !== 'null') {
          return s;
        }
      }
    }
    return '';
  }

  private static pack(rec: Record<string, Object>, at: string, rt: string): string {
    let exp: string = AliQrLogin.pick(rec, ['expires_in', 'expiresIn']);
    if (exp.length === 0) {
      exp = '7200';
    }
    const parts: string[] = [];
    if (at.length > 0) {
      parts.push('access_token=' + at);
    }
    if (rt.length > 0) {
      parts.push('refresh_token=' + rt);
    }
    parts.push('expires_in=' + exp);
    const uid: string = AliQrLogin.pick(rec, ['user_id', 'userId']);
    if (uid.length > 0) {
      parts.push('user_id=' + uid);
    }
    const did: string = AliQrLogin.pick(rec, ['default_drive_id', 'defaultDriveId']);
    if (did.length > 0) {
      parts.push('default_drive_id=' + did);
    }
    return parts.join('; ');
  }

  private static normalizeText(s: string): string {
    let at: string = AliQrLogin.firstMatch(s, '"access_?[tT]oken"\\s*:\\s*"([^"]{16,})"');
    let rt: string = AliQrLogin.firstMatch(s, '"refresh_?[tT]oken"\\s*:\\s*"([^"]{16,})"');
    if (at.length === 0) {
      at = AliQrLogin.firstMatch(s, 'access_?[tT]oken=([A-Za-z0-9._\\-]{16,})');
    }
    if (rt.length === 0) {
      rt = AliQrLogin.firstMatch(s, 'refresh_?[tT]oken=([A-Za-z0-9._\\-]{16,})');
    }
    if (at.length === 0 && rt.length === 0) {
      return '';
    }
    const exp: string = AliQrLogin.firstMatch(s, '"expires_?[iI]n"\\s*:\\s*(\\d+)');
    const parts: string[] = [];
    if (at.length > 0) {
      parts.push('access_token=' + at);
    }
    if (rt.length > 0) {
      parts.push('refresh_token=' + rt);
    }
    parts.push('expires_in=' + (exp.length > 0 ? exp : '7200'));
    return parts.join('; ');
  }

  private static firstMatch(s: string, pattern: string): string {
    const m: RegExpMatchArray | null = s.match(new RegExp(pattern));
    if (m === null || m.length < 2) {
      return '';
    }
    return m[1];
  }

  /** 把文本里像 base64 的长片段解开，拼起来看（bizExt 就长这样） */
  private static decodeRuns(s: string): string {
    const re: RegExp = new RegExp('[A-Za-z0-9+/=_-]{40,}', 'g');
    const found: RegExpMatchArray | null = s.match(re);
    if (found === null) {
      return '';
    }
    const out: string[] = [];
    let n: number = 0;
    for (const run of found) {
      if (n >= 6) {
        break;
      }
      n++;
      const dec: string = AliQrLogin.decodeB64(run);
      if (dec.length > 0 && dec.indexOf('{') >= 0) {
        out.push(dec);
      }
    }
    return out.join('\n');
  }

  /** base64（含 url-safe）→ 文本；解不出返回空串 */
  private static decodeB64(s: string): string {
    const t: string = s.trim();
    if (t.length < 8) {
      return '';
    }
    const norm: string = t.replace(/-/g, '+').replace(/_/g, '/');
    const pad: number = (4 - norm.length % 4) % 4;
    let src: string = norm;
    for (let i = 0; i < pad; i++) {
      src += '=';
    }
    try {
      const bytes: Uint8Array = new util.Base64Helper().decodeSync(src);
      const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes);
      return text.indexOf('{') >= 0 ? text : '';
    } catch (e) {
      return '';
    }
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}
