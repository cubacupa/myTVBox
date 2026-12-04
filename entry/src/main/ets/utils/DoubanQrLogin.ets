import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { DoubanAuth } from './DoubanAuth';

/**
 * 豆瓣扫码登录（和网盘那套一样：出码 → 手机确认 → 落 Cookie）。
 *
 * 流程：
 *   1) GET /j/mobile/login/qrlogin_code → payload.code + payload.login_url
 *   2) 二维码内容就是 login_url，豆瓣 App 扫码后会打开它并弹「确认登录」
 *   3) 轮询 /j/mobile/login/qrlogin_status?code=... → payload.login_status
 *   4) 拿到 dbcl2 就存进 DoubanAuth
 *
 * 注意：豆瓣返回的 code 里有竖线（douban-qrlogin|xxx），拼进 query 必须
 * encodeURIComponent，原样拼会被服务端当成两个参数。
 */

const HOST: string = 'https://accounts.douban.com';
const REF: string = 'https://accounts.douban.com/passport/login';
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';
const TAG: string = 'TVBOX_PAN';

/** 二维码 */
export class DbQr {
  code: string = '';
  /** 给 QrView 画的内容 */
  url: string = '';
}

function asRec(o: Object | null | undefined): Record<string, Object> | null {
  if (o === null || o === undefined || typeof o !== 'object' || Array.isArray(o)) {
    return null;
  }
  return o as Record<string, Object>;
}

function strOf(o: Record<string, Object> | null, key: string): string {
  if (o === null) {
    return '';
  }
  const v: Object = o[key];
  return typeof v === 'string' ? v as string : '';
}

export class DoubanQrLogin {
  /** 会话代次：关闭弹层时 +1，正在轮询的那一轮自己退出 */
  private static gen: number = 0;
  /** 这一轮扫码的 Cookie（bid 之类，轮询与兑换都带上） */
  private static ck: string = '';

  static async generate(): Promise<DbQr> {
    const out = new DbQr();
    DoubanQrLogin.ck = '';
    try {
      const r: NetDiskResp = await NetDiskHttp.get(HOST + '/j/mobile/login/qrlogin_code', '',
        UA, REF);
      DoubanQrLogin.ck = r.cookies;
      hilog.info(0x0000, TAG, 'douban qr code %{public}d ck=%{public}d',
        r.code, r.cookies.length);
      if (r.code !== 200) {
        return out;
      }
      const root: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      const p: Record<string, Object> | null = root === null ? null : asRec(root['payload']);
      out.code = strOf(p, 'code');
      out.url = strOf(p, 'login_url');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'douban qr code fail: %{public}s', (e as Error).message);
    }
    return out;
  }

  static stop(): void {
    DoubanQrLogin.gen++;
  }

  /**
   * 轮询到登录完成。成功返回空串，失败/超时返回一句可显示的话。
   * onTick 只负责更新界面上的那行状态文字。
   */
  static async poll(ctx: common.Context, q: DbQr, onTick: (text: string) => void): Promise<string> {
    const my: number = DoubanQrLogin.gen;
    const deadline: number = Date.now() + 180000;
    onTick('用豆瓣 App 扫一扫');
    let last: string = '';
    while (Date.now() < deadline) {
      if (my !== DoubanQrLogin.gen) {
        return '已取消';
      }
      await DoubanQrLogin.sleep(2000);
      if (my !== DoubanQrLogin.gen) {
        return '已取消';
      }
      try {
        const u: string = HOST + '/j/mobile/login/qrlogin_status?code=' +
          encodeURIComponent(q.code);
        const r: NetDiskResp = await NetDiskHttp.get(u, DoubanQrLogin.ck, UA, REF);
        DoubanQrLogin.ck = NetDiskHttp.merge(DoubanQrLogin.ck, r.cookies);
        if (my !== DoubanQrLogin.gen) {
          return '已取消';
        }
        let st: string = '';
        let extra: string = '';
        if (r.code === 200) {
          const root: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
          const p: Record<string, Object> | null = root === null ? null : asRec(root['payload']);
          st = strOf(p, 'login_status');
          extra = r.body.slice(0, 120);
        }
        if (st !== last) {
          last = st;
          hilog.info(0x0000, TAG, 'douban qr status=%{public}s body=%{public}s',
            st, extra);
        }
        if (DoubanQrLogin.hasDbcl2(DoubanQrLogin.ck)) {
          return DoubanQrLogin.finish(ctx);
        }
        if (st === 'expired' || st === 'canceled') {
          return '二维码已失效，点「刷新二维码」再来一次';
        }
        if (st === 'scanned' || st === 'scaned') {
          onTick('已扫到，在手机上点「确认登录」');
          continue;
        }
        if (st === 'confirmed' || st === 'success' || st === 'logined' || st === 'logged_in') {
          // 确认了却还没下发 dbcl2：去首页与登录页各走一趟，让服务端把 Cookie 种下来
          onTick('正在写入登录状态');
          const got: string = await DoubanQrLogin.harvest();
          if (got.length > 0) {
            return DoubanQrLogin.finish(ctx);
          }
          return '手机上已确认，但没取到登录凭据，请再扫一次';
        }
      } catch (e) {
        hilog.warn(0x0000, TAG, 'douban qr poll: %{public}s', (e as Error).message);
      }
    }
    return '二维码超时，点「刷新二维码」再来一次';
  }

  /** 确认后豆瓣可能不直接在轮询响应里下发 dbcl2，去两个入口把 Cookie 收齐 */
  private static async harvest(): Promise<string> {
    const pages: string[] = ['https://www.douban.com/', 'https://accounts.douban.com/passport/login'];
    for (const u of pages) {
      try {
        const r: NetDiskResp = await NetDiskHttp.get(u, DoubanQrLogin.ck, UA, u);
        DoubanQrLogin.ck = NetDiskHttp.merge(DoubanQrLogin.ck, r.cookies);
        if (DoubanQrLogin.hasDbcl2(DoubanQrLogin.ck)) {
          return DoubanQrLogin.ck;
        }
      } catch (e) {
        // 换个入口继续
      }
    }
    return '';
  }

  private static hasDbcl2(ck: string): boolean {
    return ck.indexOf('dbcl2') >= 0;
  }

  private static finish(ctx: common.Context): string {
    const ok: boolean = DoubanAuth.setRaw(ctx, DoubanQrLogin.ck);
    hilog.info(0x0000, TAG, 'douban qr finish ok=%{public}s', ok ? '1' : '0');
    return ok ? '' : '取到了 Cookie，但里面没有登录态';
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}
