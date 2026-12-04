import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 夸克 / UC 扫码登录，纯 HTTP，不加载网页。
 *
 * 四步：
 *   1) getTokenForQrcodeLogin        → token
 *   2) token 拼成二维码链接          → 本地画码
 *   3) getServiceTicketByQrcodeToken → service_ticket
 *   4) account/info?st=<ticket>      → 下发 __puus / __pus
 *
 * 两个坑写在这里免得重踩：
 *  - 50004002/3/4 是**中间态**（UC 扫码确认后会短暂出现），一遇到就报过期，
 *    会把「已经扫码成功」误判成「二维码失效」。连续 12 次才算真过期。
 *  - account/info 吐出 __puus/__pus 就是登录成功，后面那个 file/sort 校验接口
 *    在 UC 上根本不回 cookie，不能拿它当成功前提。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/72.0.3626.81 Safari/537.36 SE 2.X MetaSr 1.0';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

class Cfg {
  cid: string;
  uop: string;
  info: string;
  verify: string;
  home: string;
  qrPrefix: string;
  biz: string;

  constructor(cid: string, uop: string, info: string, verify: string, home: string,
    qrPrefix: string, biz: string) {
    this.cid = cid;
    this.uop = uop;
    this.info = info;
    this.verify = verify;
    this.home = home;
    this.qrPrefix = qrPrefix;
    this.biz = biz;
  }
}

/** 出码结果：ok 时用 text 画码，token/rid 交给 poll */
export class QrGen {
  ok: boolean = false;
  text: string = '';
  token: string = '';
  rid: string = '';
  err: string = '';
}

export class CloudQrLogin {
  /** 每次重新出码就 +1，旧的轮询循环看到代次变了自行退出 */
  private static gen: number = 0;

  private static cfg(key: string): Cfg {
    if (key === 'quark') {
      return new Cfg('532', 'https://uop.quark.cn', 'https://pan.quark.cn/account/info',
        'https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&uc_param_str=' +
          '&pdir_fid=0&_page=1&_size=1&_fetch_total=0',
        'https://pan.quark.cn/', 'https://su.quark.cn/4_eMHBJ?',
        'S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0');
    }
    return new Cfg('381', 'https://api.open.uc.cn', 'https://drive.uc.cn/account/info',
      'https://pc-api.uc.cn/1/clouddrive/file/sort?pr=UCBrowser&fr=pc&pdir_fid=0' +
        '&_page=1&_size=1&_t=' + Date.now(),
      'https://drive.uc.cn/', 'https://su.uc.cn/1_n0ZCv?', 'S:custom|C:titlebar_fix');
  }

  private static statusOf(json: string): number {
    try {
      const o = JSON.parse(json) as Record<string, Object>;
      const s = o['status'];
      if (s === undefined || s === null) {
        return -1;
      }
      if (typeof s === 'number') {
        return s as number;
      }
      const n: number = parseInt(String(s), 10);
      return isNaN(n) ? -1 : n;
    } catch (e) {
      return -1;
    }
  }

  private static membersOf(json: string): Record<string, Object> | null {
    try {
      const o = JSON.parse(json) as Record<string, Object>;
      const d = o['data'];
      if (d === undefined || d === null) {
        return null;
      }
      const m = (d as Record<string, Object>)['members'];
      if (m === undefined || m === null) {
        return null;
      }
      return m as Record<string, Object>;
    } catch (e) {
      return null;
    }
  }

  private static strOf(o: Record<string, Object> | null, key: string): string {
    if (o === null) {
      return '';
    }
    const v = o[key];
    return typeof v === 'string' ? v as string : '';
  }

  /** 出码。成功返回二维码内容，失败在 err 里给一句能直接显示的话 */
  static async generate(key: string): Promise<QrGen> {
    const out = new QrGen();
    CloudQrLogin.gen++;
    const c: Cfg = CloudQrLogin.cfg(key);
    const rid: string = key === 'quark' ? util.generateRandomUUID(true) : Date.now().toString();
    const url: string = c.uop + '/cas/ajax/getTokenForQrcodeLogin?client_id=' + c.cid +
      '&v=1.2&request_id=' + rid;
    try {
      const r: NetDiskResp = await NetDiskHttp.get(url, '', UA, c.home);
      const st: number = CloudQrLogin.statusOf(r.body);
      if (st !== 2000000) {
        out.err = '获取二维码失败（' + st + '）';
        log(key + ' generate status=' + st);
        return out;
      }
      const token: string = CloudQrLogin.strOf(CloudQrLogin.membersOf(r.body), 'token');
      if (token.length === 0) {
        out.err = '获取二维码失败：没有 token';
        return out;
      }
      const qrText: string = c.qrPrefix + (key === 'quark'
        ? 'token=' + encodeURIComponent(token) + '&client_id=' + c.cid +
          '&ssb=weblogin&uc_param_str=&uc_biz_str=' + encodeURIComponent(c.biz)
        : 'uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmt' +
          '&token=' + encodeURIComponent(token) + '&client_id=' + c.cid +
          '&uc_biz_str=' + encodeURIComponent(c.biz));
      out.ok = true;
      out.text = qrText;
      out.token = token;
      out.rid = rid;
      log(key + ' 二维码就绪，内容 ' + qrText.length + ' 字符');
      return out;
    } catch (e) {
      out.err = '获取二维码失败：网络错误';
      log(key + ' generate 异常 ' + (e as Error).message);
      return out;
    }
  }

  /**
   * 轮询扫码结果。成功返回空串；失败返回可显示的一句话。
   * onTick 在状态变化时回调，用来把「等待扫码 / 已扫码」反映到界面上。
   */
  static async poll(key: string, token: string, rid: string,
    onTick: (text: string) => void): Promise<string> {
    if (token.length === 0) {
      return '二维码无效，请刷新';
    }
    const my: number = CloudQrLogin.gen;
    const c: Cfg = CloudQrLogin.cfg(key);
    const deadline: number = Date.now() + 180000;
    let expiredStreak: number = 0;
    onTick('等待手机扫码');
    while (Date.now() < deadline) {
      if (my !== CloudQrLogin.gen) {
        return '已取消';
      }
      await CloudQrLogin.sleep(2500);
      if (my !== CloudQrLogin.gen) {
        return '已取消';
      }
      try {
        let ticketUrl: string = c.uop + '/cas/ajax/getServiceTicketByQrcodeToken?client_id=' +
          c.cid + '&v=1.2&token=' + encodeURIComponent(token) + '&request_id=' + rid;
        if (key !== 'quark') {
          ticketUrl += '&__t=' + Date.now();
        }
        const tr: NetDiskResp = await NetDiskHttp.get(ticketUrl, '', UA, c.home);
        const st: number = CloudQrLogin.statusOf(tr.body);
        log(key + ' poll status=' + st);
        if (st === 50004002 || st === 50004003 || st === 50004004) {
          expiredStreak++;
          if (expiredStreak >= 12) {
            return '二维码已过期，请刷新';
          }
          onTick('二维码已扫，等待手机确认');
          continue;
        }
        expiredStreak = 0;
        const ticket: string = CloudQrLogin.strOf(CloudQrLogin.membersOf(tr.body),
          'service_ticket');
        if (ticket.length === 0) {
          onTick('等待手机扫码');
          continue;
        }
        onTick('正在写入登录状态');
        const ir: NetDiskResp = await NetDiskHttp.get(c.info + '?st=' +
          encodeURIComponent(ticket) + '&fr=pc&platform=pc', '', UA, c.home);
        let cookies: string = ir.cookies;
        log(key + ' info code=' + ir.code + ' cookie=' + cookies.length);
        if (cookies.indexOf('__puus') < 0 && cookies.indexOf('__pus') < 0) {
          log(key + ' info 未拿到凭证');
          continue;
        }
        // 校验接口只做补充：能多拿几个 cookie 就并进去，失败也不影响已到手的凭证
        try {
          const vr: NetDiskResp = await NetDiskHttp.get(c.verify, '', UA, c.home);
          if (vr.cookies.length > 0) {
            cookies = cookies + '; ' + vr.cookies;
          }
        } catch (e) {
          log(key + ' verify 跳过');
        }
        NetDiskLogin.saveCookies(key, cookies);
        return '';
      } catch (e) {
        log(key + ' poll 异常 ' + (e as Error).message);
      }
    }
    return '二维码超时，请刷新重试';
  }

  /** 立刻终止当前轮询（离开页面时调） */
  static stop(): void {
    CloudQrLogin.gen++;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}
