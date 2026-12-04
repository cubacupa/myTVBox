import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 百度网盘扫码登录（纯 HTTP，不用内嵌网页）。
 *
 * 官方 SDK 的做法是把三步塞进 passport.baidu.com 的 WebView 里跑，原因是
 * getqrcode → unicast → qrbdusslogin 必须共享同一个 BAIDUID，否则最后一步
 * 会返回 310005「验证信息已过期」。但「必须 WebView」其实只是「必须共享 cookie」：
 * 自己攒 cookie 串，三步都用它，纯 HTTP 一样成立，还能省掉一个 Web 容器。
 *
 * 三步：
 *   1) getqrcode     拿 sign + imgurl，响应里种下 BAIDUID
 *   2) channel/unicast 轮询，扫码后 channel_v 里带一张一次性票据
 *   3) qrbdusslogin  用票据换 bduss / ptoken / stoken，同时下发登录 cookie
 *
 * 二维码是服务端生成好的图片，不是文本，所以这家的码没法用本地编码器画。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

const HOST: string = 'https://passport.baidu.com';
const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

/** 出码结果；ok 时 imgUrl 是二维码图片地址，jar 留给 poll */
export class BdQrGen {
  ok: boolean = false;
  sign: string = '';
  gid: string = '';
  imgUrl: string = '';
  /** 此刻已累积的 cookie（主要是 BAIDUID），轮询必须带同一个 */
  jar: string = '';
  err: string = '';
}

export class BaiduQrLogin {
  /** 代次号：用户刷新二维码后，旧轮询要靠它自己退出 */
  private static gen: number = 0;

  static async generate(): Promise<BdQrGen> {
    const out = new BdQrGen();
    BaiduQrLogin.gen++;
    const ms: number = Date.now();
    const sec: number = Math.floor(ms / 1000);
    out.gid = BaiduQrLogin.uuid();
    const logPage: string = encodeURIComponent('traceId:pc_loginv5_' + sec + ',logPage:loginv5');
    const url: string = HOST + '/v2/api/getqrcode?lp=pc&qrloginfrom=pc&gid=' +
      encodeURIComponent(out.gid) + '&apiver=v3&tt=' + ms + '&tpl=netdisk&logPage=' +
      logPage + '&_=' + ms + '&callback=cb';
    try {
      const r: NetDiskResp = await NetDiskHttp.get(url, '', UA, 'https://pan.baidu.com/');
      const j = BaiduQrLogin.jsonp(r.body);
      const sign: string = j === null ? '' : BaiduQrLogin.str(j, 'sign');
      let img: string = j === null ? '' : BaiduQrLogin.str(j, 'imgurl');
      if (sign.length === 0 || img.length === 0) {
        out.err = '获取二维码失败，稍后重试';
        log('百度 getqrcode 异常：' + r.body.substring(0, 160));
        return out;
      }
      if (img.indexOf('http') !== 0) {
        img = 'https://' + img;
      }
      out.ok = true;
      out.sign = sign;
      out.imgUrl = img;
      out.jar = r.cookies;
      log('百度二维码就绪，BAIDUID=' +
        (r.cookies.indexOf('BAIDUID') >= 0 ? '有' : '无'));
      return out;
    } catch (e) {
      out.err = '获取二维码失败：网络错误';
      log('百度 getqrcode 抛出 ' + (e as Error).message);
      return out;
    }
  }

  /**
   * 轮询。成功返回空串并把凭证写进 jar；失败返回一句可显示的话。
   */
  static async poll(g: BdQrGen, onTick: (text: string) => void): Promise<string> {
    const my: number = BaiduQrLogin.gen;
    const deadline: number = Date.now() + 180000;
    let jar: string = g.jar;
    onTick('等待手机扫码');
    while (Date.now() < deadline) {
      if (my !== BaiduQrLogin.gen) {
        return '已取消';
      }
      const ms: number = Date.now();
      const url: string = HOST + '/channel/unicast?channel_id=' + encodeURIComponent(g.sign) +
        '&gid=' + encodeURIComponent(g.gid) +
        '&tpl=netdisk&_sdkFrom=1&apiver=v3&tt=' + ms + '&_=' + ms + '&callback=cb';
      let body: string = '';
      try {
        const r: NetDiskResp = await NetDiskHttp.get(url, jar, UA, 'https://pan.baidu.com/');
        body = r.body;
        jar = NetDiskHttp.merge(jar, r.cookies);
      } catch (e) {
        await BaiduQrLogin.sleep(2000);
        continue;
      }
      const o = BaiduQrLogin.jsonp(body);
      const cv: string = o === null ? '' : BaiduQrLogin.str(o, 'channel_v');
      if (cv.length > 0 && cv !== 'null') {
        // channel_v 里没票据时只代表「已扫、还没点确认」，不能当失败
        const inner = BaiduQrLogin.jsonp(cv);
        const v: string = inner === null ? '' : BaiduQrLogin.str(inner, 'v');
        if (v.length > 0) {
          log('百度扫码已确认');
          onTick('扫码成功，正在登录');
          const got: string = await BaiduQrLogin.exchange(cv, jar, onTick);
          if (got.length === 0) {
            return '';
          }
          // 换票失败通常是这张码已被消费，让用户刷新
          return got;
        }
        onTick('已扫到，请在手机上点「确认登录」');
      }
      // 未扫码 / 待确认都是正常态，安静等
      await BaiduQrLogin.sleep(1500);
    }
    return '二维码已过期，点「刷新二维码」重来';
  }

  /** 用 channel_v 里的一次性票据换登录凭证；成功返回空串 */
  private static async exchange(channelV: string, jar: string,
    onTick: (text: string) => void): Promise<string> {
    const cv = BaiduQrLogin.jsonp(channelV);
    const v: string = cv === null ? '' : BaiduQrLogin.str(cv, 'v');
    if (v.length === 0) {
      log('百度 channel_v 里没有 v');
      return '登录失败，刷新二维码重试';
    }
    // v 里形如 "bduss=xxx"；个别情况下直接就是票据本身
    const m: RegExpMatchArray | null = v.match(/bduss=([^;\s]+)/);
    const seed: string = m === null ? v : m[1];
    const now: number = Date.now();
    const sec: number = Math.floor(now / 1000);
    const back: string = encodeURIComponent('https://pan.baidu.com/disk/main#/index?category=all');
    const qs: string = '&bduss=' + encodeURIComponent(seed) + '&u=' + back +
      '&loginVersion=v5&qrcode=1&tpl=netdisk&maskId=&fileId=&apiver=v3&tt=' + now +
      '&traceid=&time=' + sec + '&alg=v3&elapsed=1';
    let r: NetDiskResp | null = null;
    try {
      r = await NetDiskHttp.get(HOST + '/v3/login/main/qrbdusslogin?v=' + now + qs,
        jar, UA, 'https://pan.baidu.com/');
    } catch (e) {
      log('百度 qrbdusslogin 抛出 ' + (e as Error).message);
      return '登录失败：网络错误';
    }
    const bduss: string = BaiduQrLogin.grab(r.body, 'bduss');
    const stoken: string = BaiduQrLogin.grab(r.body, 'stoken');
    const ptoken: string = BaiduQrLogin.grab(r.body, 'ptoken');
    log('百度换票 bduss=' + bduss.length + ' stoken=' + stoken.length +
      ' cookie=' + r.cookies.length);
    // 凭证两处都要：响应体里的 bduss，和 Set-Cookie 下发的 BDUSS/STOKEN/PToken
    let ck: string = NetDiskHttp.merge(jar, r.cookies);
    if (bduss.length > 0) {
      ck = NetDiskHttp.merge(ck, 'BDUSS=' + bduss);
    }
    if (stoken.length > 0) {
      ck = NetDiskHttp.merge(ck, 'STOKEN=' + stoken);
    }
    if (ptoken.length > 0) {
      ck = NetDiskHttp.merge(ck, 'PToken=' + ptoken);
    }
    if (ck.indexOf('BDUSS') < 0) {
      onTick('');
      log('百度换票未拿到 BDUSS');
      return '登录失败，刷新二维码重试';
    }
    NetDiskLogin.saveCookies('baidu', ck);
    log('百度已登录');
    return '';
  }

  static stop(): void {
    BaiduQrLogin.gen++;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  /** 百度这几个接口返回的是 JSONP：cb({...})，两头截掉再解析 */
  private static jsonp(text: string): Record<string, Object> | null {
    const i: number = text.indexOf('{');
    const j: number = text.lastIndexOf('}');
    if (i < 0 || j < i) {
      return null;
    }
    try {
      const o: Object = JSON.parse(text.substring(i, j + 1)) as Object;
      if (o === null || typeof o !== 'object' || Array.isArray(o)) {
        return null;
      }
      return o as Record<string, Object>;
    } catch (e) {
      return null;
    }
  }

  private static str(o: Record<string, Object>, key: string): string {
    const v: Object = o[key];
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

  /** 响应里 `"name":"value"` 形式的字段，登录接口返回的是一段 JS 不是 JSON */
  private static grab(text: string, name: string): string {
    const re: RegExp = new RegExp('"' + name + '"\\s*:\\s*"([^"]+)"');
    const m: RegExpMatchArray | null = text.match(re);
    return m === null ? '' : m[1];
  }

  private static uuid(): string {
    const hex: string = '0123456789abcdef';
    let out: string = '';
    for (let i = 0; i < 36; i++) {
      if (i === 8 || i === 13 || i === 18 || i === 23) {
        out += '-';
      } else if (i === 14) {
        out += '4';
      } else if (i === 19) {
        out += hex.charAt(8 + Math.floor(Math.random() * 4));
      } else {
        out += hex.charAt(Math.floor(Math.random() * 16));
      }
    }
    return out;
  }
}
