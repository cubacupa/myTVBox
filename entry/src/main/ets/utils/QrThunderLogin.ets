import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 迅雷网盘扫码登录，走 OAuth device flow，纯 HTTP。
 *
 * 两步：
 *   1) POST https://xluser-ssl.xunlei.com/v1/auth/device/code
 *        body {"scope":"","client_id":"XW5SkOhLDjnOZP7J"}
 *        → device_code / user_code / interval / expires_in / short_uri_complete
 *   2) POST https://xluser-ssl.xunlei.com/v1/auth/token
 *        body {client_id, device_code, grant_type=urn:ietf:params:oauth:grant-type:device_code}
 *        未确认时返回 {"error":"authorization_pending","error_code":4050}
 *        确认后返回 access_token / refresh_token
 *
 * 坑：扫码必须用 XW5SkOhLDjnOZP7J（账号中心），另一个 client（Xqp0k）的
 * device 确认页已经下线，扫短链会落到 nginx 404。
 *
 * 二维码内容用 short_uri_complete，不要用 verification_uri_complete：
 * 后者带一长串 query，码点密度高，电视上不好扫。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';
const HOME: string = 'https://pan.xunlei.com/';
const CLIENT_ID: string = 'XW5SkOhLDjnOZP7J';
const AUTH_HOST: string = 'https://xluser-ssl.xunlei.com';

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

export class QrThunderGen {
  ok: boolean = false;
  /** 二维码内容：短链，扫完直接跳确认页 */
  text: string = '';
  deviceCode: string = '';
  interval: number = 2;
  expiresIn: number = 120;
  err: string = '';
}

export class QrThunderLogin {
  private static gen: number = 0;

  static stop(): void {
    QrThunderLogin.gen++;
  }

  static async generate(): Promise<QrThunderGen> {
    const out = new QrThunderGen();
    try {
      const body: string = JSON.stringify({ 'scope': '', 'client_id': CLIENT_ID });
      const r: NetDiskResp = await NetDiskHttp.postJson(
        AUTH_HOST + '/v1/auth/device/code', body, '', UA, HOME, {});
      const root: Record<string, Object> | null = recOf(r.body);
      out.deviceCode = strOf(root, 'device_code');
      // 优先短链；服务端哪天不给短链就退回完整确认地址
      out.text = strOf(root, 'short_uri_complete');
      if (out.text.length === 0) {
        out.text = strOf(root, 'verification_uri_complete');
      }
      const iv: number = numOf(root, 'interval');
      out.interval = iv > 0 ? iv : 2;
      const ex: number = numOf(root, 'expires_in');
      out.expiresIn = ex > 0 ? ex : 120;
      if (out.deviceCode.length === 0 || out.text.length === 0) {
        log('迅雷出码缺字段：' + r.body.slice(0, 200));
        out.err = '迅雷出码失败，稍后重试';
        return out;
      }
      QrThunderLogin.gen++;
      out.ok = true;
      log('迅雷出码 ok 有效期=' + out.expiresIn + 's');
      return out;
    } catch (e) {
      out.err = '二维码获取失败，检查网络后重试';
      log('迅雷 device/code 失败 ' + (e as Error).message);
      return out;
    }
  }

  /** 轮询到确认；返回空串表示成功 */
  static async poll(g: QrThunderGen, onTick: (t: string) => void): Promise<string> {
    const my: number = QrThunderLogin.gen;
    const body: string = JSON.stringify({
      'client_id': CLIENT_ID,
      'device_code': g.deviceCode,
      'grant_type': 'urn:ietf:params:oauth:grant-type:device_code'
    });
    const deadline: number = Date.now() + (g.expiresIn + 10) * 1000;
    let rounds: number = 0;
    while (Date.now() < deadline) {
      await sleep(Math.max(1, g.interval) * 1000);
      if (my !== QrThunderLogin.gen) {
        return '已取消';
      }
      rounds++;
      let text: string = '';
      try {
        const r: NetDiskResp = await NetDiskHttp.postJson(
          AUTH_HOST + '/v1/auth/token', body, '', UA, HOME, {});
        text = r.body;
      } catch (e) {
        log('迅雷 token err#' + rounds + ' ' + (e as Error).message);
        continue;
      }
      const root: Record<string, Object> | null = recOf(text);
      if (root === null) {
        log('迅雷 token 非 JSON#' + rounds + ' ' + text.slice(0, 100));
        continue;
      }
      const err: string = strOf(root, 'error');
      const at: string = strOf(root, 'access_token');
      log('迅雷 token#' + rounds + ' error=' + err + ' at=' + at.length);
      if (at.length > 0) {
        return QrThunderLogin.save(root);
      }
      if (err === 'authorization_pending') {
        // 手机扫了但还没点确认时，服务端仍回 pending，这里靠 user_code 已可见判断不了，
        // 所以只在第一次 pending 之后提示一次「扫到了就等确认」，不重复刷屏
        continue;
      }
      if (err === 'slow_down') {
        await sleep(2000);
        continue;
      }
      if (err === 'expired_token') {
        return '二维码已过期，重新获取';
      }
      if (err === 'access_denied') {
        return '已在手机端取消登录';
      }
      if (err.length > 0) {
        log('迅雷 token 未知错误 ' + text.slice(0, 200));
        return '登录失败：' + err;
      }
    }
    log('迅雷 token 超时 轮次=' + rounds);
    return '二维码超时，重新获取';
  }

  private static save(root: Record<string, Object>): string {
    const at: string = strOf(root, 'access_token');
    const rt: string = strOf(root, 'refresh_token');
    const exp: number = numOf(root, 'expires_in');
    const until: number = exp > 0 ? Date.now() + exp * 1000 : 0;
    // 迅雷没有 cookie，凭证就是这三个；统一塞进同一个 jar 里，播放侧按字段取
    const parts: string[] = ['access_token=' + at];
    if (rt.length > 0) {
      parts.push('refresh_token=' + rt);
    }
    parts.push('client_id=' + CLIENT_ID);
    if (until > 0) {
      parts.push('expires_at=' + until.toString());
    }
    NetDiskLogin.saveCookies('xunlei', parts.join('; '));
    log('迅雷登录成功 at=' + at.length + ' rt=' + rt.length + ' exp=' + exp);
    return '';
  }
}
