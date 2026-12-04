import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 115 网盘扫码登录，纯 HTTP。
 *
 * 三步：
 *   1) GET  qrcodeapi.115.com/api/1.0/web/1.0/token      → uid / time / sign / qrcode
 *   2) GET  qrcodeapi.115.com/get/status/?uid&time&sign  → status 0 待扫 / 1 已扫 / 2 确认
 *   3) POST passportapi.115.com/app/1.0/web/1.0/login/qrcode/
 *           account=<uid>&app=web&ckey=<确认时下发的 ckey>  → 下发 UID/CID/SEID/KID
 *
 * 坑：二维码内容不是自己拼的链接，必须用 token 接口给的 qrcode 字段
 * （形如 https://115.com/scan/dg-<uid>），自己拼出来的码扫了不认。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';
const HOME: string = 'https://115.com/';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

function recOf(text: string): Record<string, Object> | null {
  try {
    const o = JSON.parse(text) as Object;
    if (o === null || typeof o !== 'object' || Array.isArray(o)) {
      return null;
    }
    return o as Record<string, Object>;
  } catch (e) {
    return null;
  }
}

function subOf(o: Record<string, Object> | null, key: string): Record<string, Object> | null {
  if (o === null) {
    return null;
  }
  const v: Object | undefined = o[key];
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

function strOf(o: Record<string, Object> | null, key: string): string {
  if (o === null) {
    return '';
  }
  const v: Object | undefined = o[key];
  return typeof v === 'string' ? v as string : '';
}

function numOf(o: Record<string, Object> | null, key: string): number {
  if (o === null) {
    return -1;
  }
  const v: Object | undefined = o[key];
  if (typeof v === 'number') {
    return v as number;
  }
  if (typeof v === 'string') {
    const n: number = parseInt(v as string, 10);
    return isNaN(n) ? -1 : n;
  }
  return -1;
}

/** 出码结果 */
export class Qr115Gen {
  ok: boolean = false;
  /** 二维码内容（token 接口给的 qrcode 字段） */
  text: string = '';
  uid: string = '';
  time: string = '';
  sign: string = '';
  err: string = '';
}

export class Qr115Login {
  /** 每次重新出码就 +1，旧轮询看到代次变了自行退出 */
  private static gen: number = 0;

  static stop(): void {
    Qr115Login.gen++;
  }

  static async generate(): Promise<Qr115Gen> {
    const out = new Qr115Gen();
    try {
      const r: NetDiskResp = await NetDiskHttp.get(
        'https://qrcodeapi.115.com/api/1.0/web/1.0/token', '', UA, HOME);
      const root: Record<string, Object> | null = recOf(r.body);
      const data: Record<string, Object> | null = subOf(root, 'data');
      out.uid = strOf(data, 'uid');
      out.text = strOf(data, 'qrcode');
      const t: Object | undefined = data === null ? undefined : data['time'];
      out.time = typeof t === 'number' ? Math.floor(t as number).toString()
        : (typeof t === 'string' ? t as string : '');
      out.sign = strOf(data, 'sign');
      if (out.uid.length === 0 || out.text.length === 0 || out.time.length === 0
        || out.sign.length === 0) {
        out.err = '115 出码失败，稍后重试';
        return out;
      }
      Qr115Login.gen++;
      out.ok = true;
      log('115 qr ok');
      return out;
    } catch (e) {
      out.err = '二维码获取失败，检查网络后重试';
      log('115 token 失败 ' + (e as Error).message);
      return out;
    }
  }

  /** 轮询到确认并换到 cookie；返回空串表示成功，否则是给用户看的一句话 */
  static async poll(g: Qr115Gen, onTick: (t: string) => void): Promise<string> {
    const my: number = Qr115Login.gen;
    const url: string = 'https://qrcodeapi.115.com/get/status/?uid=' +
      encodeURIComponent(g.uid) + '&time=' + encodeURIComponent(g.time) +
      '&sign=' + encodeURIComponent(g.sign);
    let scanned: boolean = false;
    // 这个接口是长轮询：没扫码时服务端 hold 三十秒左右才吐一次 status=0。
    // 所以读超时必须比 hold 更宽，也不能再额外 sleep，否则一轮就拖到一分钟。
    const deadline: number = Date.now() + 6 * 60 * 1000;
    let rounds: number = 0;
    let jar: string = '';
    while (Date.now() < deadline) {
      if (my !== Qr115Login.gen) {
        return '已取消';
      }
      rounds++;
      let body: string = '';
      try {
        const r: NetDiskResp = await NetDiskHttp.getLong(url, jar, UA, HOME, 45000);
        body = r.body;
        if (r.cookies.length > 0) {
          jar = NetDiskHttp.merge(jar, r.cookies);
        }
      } catch (e) {
        log('115 status err#' + rounds + ' ' + (e as Error).message);
        await sleep(800);
        continue;
      }
      const root: Record<string, Object> | null = recOf(body);
      if (root === null) {
        log('115 status 非 JSON#' + rounds + ' ' + body.slice(0, 100));
        await sleep(800);
        continue;
      }
      const data: Record<string, Object> | null = subOf(root, 'data');
      const st: number = numOf(data, 'status');
      const code: number = numOf(root, 'code');
      log('115 status#' + rounds + ' code=' + code + ' st=' + st +
        ' len=' + body.length);
      if (code === 40199002 || st === -1) {
        return '二维码已过期，重新获取';
      }
      if (st === -2) {
        return '已在手机端取消登录';
      }
      if (st === 1) {
        if (!scanned) {
          scanned = true;
          onTick('已扫码，请在手机上确认');
        }
        continue;
      }
      if (st !== 2) {
        continue;
      }
      onTick('正在登录…');
      // status=2 只是「手机已确认」，凭证要另外调换票接口去拿，
      // 且这个接口不需要 ckey（早先按 ckey 传，空值反而让服务端不认）。
      return await Qr115Login.login(g.uid, jar);
    }
    log('115 status 超时 轮次=' + rounds + ' 已扫=' + scanned);
    return '二维码超时，重新获取';
  }

  /**
   * 拿 uid 换 cookie。
   *
   * 坑：115 把凭证放在响应 body 的 data.cookie 字典里（UID/CID/SEID/KID），
   * 不是在 Set-Cookie 里。只读 Set-Cookie 会得到「扫码成功但没有凭证」。
   */
  private static async login(uid: string, jar: string): Promise<string> {
    const form: string = 'app=web&account=' + encodeURIComponent(uid);
    try {
      const r: NetDiskResp = await NetDiskHttp.postForm(
        'https://passportapi.115.com/app/1.0/web/1.0/login/qrcode/', form, jar, UA, HOME);
      const root: Record<string, Object> | null = recOf(r.body);
      const data: Record<string, Object> | null = subOf(root, 'data');
      const ckRec: Record<string, Object> | null = subOf(data, 'cookie');
      const pairs: string[] = [];
      if (ckRec !== null) {
        for (const k of Object.keys(ckRec)) {
          const v: Object = ckRec[k];
          if (typeof v === 'string' && (v as string).length > 0) {
            pairs.push(k + '=' + (v as string));
          }
        }
      }
      let ck: string = NetDiskHttp.merge(r.cookies, pairs.join('; '));
      log('115 login code=' + numOf(root, 'code') + ' bodyCookie=' + pairs.length +
        ' setck=' + r.cookies.length + ' total=' + ck.length);
      if (ck.length === 0) {
        log('115 login 无凭证：' + r.body.slice(0, 240));
        return '登录失败：没拿到凭证，重试一次';
      }
      NetDiskLogin.saveCookies('115', ck);
      log('115 登录成功 ck=' + ck.length);
      return '';
    } catch (e) {
      log('115 login 失败 ' + (e as Error).message);
      return '登录请求失败，检查网络后重试';
    }
  }
}
