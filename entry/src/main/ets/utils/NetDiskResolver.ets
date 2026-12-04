import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetDiskHttp, NetDiskResp } from './NetDiskHttp';
import { NetDiskLogin } from './NetDiskLogin';

/**
 * 网盘分享链 → 可播放直链。
 *
 * 站点（尤其网盘类 guard 站）给的播放地址常常是
 *   mmshare://https://pan.quark.cn/s/e67342965a8a
 * 播放器认不了，要先转存进自己的网盘，再换转码地址。
 *
 * 夸克 / UC 的接口同构，只有域名、pr 参数、UA 不同，所以下面用 CloudCfg 区分：
 *   1) 补 __puus（扫码只种了 __pus，缺这个取直链会 403）
 *   2) 取 stoken
 *   3) 读分享目录（根只有一个文件夹就再进一层）
 *   4) 按文件名找已有副本，有就跳过转存（否则每点一次就塞一份几个 G 进网盘）
 *   5) 转存 → task_id → 新 fid（转存是异步的，目录可能还是空的，要轮询）
 *   6) file/v2/play → 转码 m3u8（原文件下载链被限速，播久了必断流）
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

/** 清晰度从高到低，取第一个可用的 */
const PLAY_RES: string = '4k,2k,super,high,normal,low';
const VID_RE: RegExp =
  /\.(mp4|mkv|iso|m2ts|mts|m3u8|ts|avi|mov|flv|wmv|rmvb|rm|mpg|vob|m4v)$/i;

const QUARK_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'quark-cloud-drive/2.5.56 Chrome/100.0.4896.160 Electron/18.3.5.12 Safari/537.36 ' +
  'Channel/pckk_other_ch';
const UC_UA: string =
  'Mozilla/5.0 (Linux; Android 13; PHB110 Build/TP1A.220905.001) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Version/4.0 Chrome/122.0.0.0 Mobile Safari/537.36 ' +
  'UCBrowser/18.7.0.2911';

/** 夸克 / UC 的一套接口参数 */
class CloudCfg {
  /** 网盘标识：quark / uc */
  key: string;
  /** API 根：https://drive-pc.quark.cn/1/clouddrive */
  host: string;
  /** 产品标识，拼在每个 query 里 */
  pr: string;
  /** 网页首页，当 Referer 用 */
  home: string;
  ua: string;

  constructor(key: string, host: string, pr: string, home: string, ua: string) {
    this.key = key;
    this.host = host;
    this.pr = pr;
    this.home = home;
    this.ua = ua;
  }
}

const QUARK_CFG: CloudCfg = new CloudCfg('quark', 'https://drive-pc.quark.cn/1/clouddrive',
  'ucpro', 'https://pan.quark.cn/', QUARK_UA);
const UC_CFG: CloudCfg = new CloudCfg('uc', 'https://pc-api.uc.cn/1/clouddrive',
  'UCBrowser', 'https://drive.uc.cn/', UC_UA);

/** 百度这一套是网页版 pan.baidu.com 的接口，跟夸克不同构，单独放常量 */
const BD_HOST: string = 'https://pan.baidu.com';
/** 必须用这个 UA：换成浏览器 UA，dlink 直接 403 */
const BD_UA: string = 'netdisk;pan.baidu.com';
/** 转存落地目录，自己网盘里的 /BaiduTemp */
const BD_DIR: string = '/BaiduTemp';

// ---------- 115 网盘 ----------
const P115_HOST: string = 'https://webapi.115.com';
const P115_HOME: string = 'https://115.com/';
const P115_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';
/** 转存落地目录：根目录下固定这个名字，跟用户自己的文件夹分开 */
const P115_DIR: string = 'TVBoxCache';
/** 目录里最多留几个副本，超了从最早转存的开始删 */
const P115_MAX: number = 4;
/** 刚转存的不删：可能正在播 */
const P115_KEEP_MS: number = 60 * 60 * 1000;
/** 账号空间被冻结（网盘超额）时，所有取链接口都回这个 errno */
const P115_FROZEN: number = 990043;

// ---------- 阿里云盘 ----------
/**
 * 阿里没有 cookie 会话，全靠两样东西：
 *   Authorization: Bearer <access_token>   —— 账号级，2 小时过期，可 refresh 续
 *   x-share-token                          —— 分享级，get_share_token 换来的
 * 接口路径和旧文档差别很大：分享 token 是 /v2/share_link/get_share_token（没有 /adrive 前缀），
 * 列目录是 /adrive/v2/file/list，转存是 /adrive/v2/batch + /file/copy。
 */
const ALI_HOST: string = 'https://api.alipan.com';
const ALI_HOME: string = 'https://www.alipan.com/';
const ALI_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';

/**
 * 转存下来的副本统一放这个目录，不放根目录。
 *
 * 放根目录有两个问题：一是会跟用户自己的文件混在一起（他的根目录里就有个同名风格的
 * `myTVBox` 文件夹装着自己 40G 的片子，绝不能碰）；二是没法按目录算总量来清理。
 * 目录名带 Cache 是明示这份东西随时可删。
 */
const ALI_DIR_NAME: string = 'TVBoxCache';
/** 目录占用上限：超过就从最早转存的开始删（20GB，约 4 部 1080p） */
const ALI_CAP: number = 20 * 1024 * 1024 * 1024;
/** 条目数上限：小文件多时靠它兜底 */
const ALI_MAX_FILES: number = 8;
/** 刚转存的不删：可能正在播，删了分片会 404 */
const ALI_KEEP_MS: number = 60 * 60 * 1000;

// ---------- JSON 取值（ArkTS 不允许 any，逐层断言） ----------

function asRec(o: Object | null | undefined): Record<string, Object> | null {
  if (o === null || o === undefined || typeof o !== 'object' || Array.isArray(o)) {
    return null;
  }
  return o as Record<string, Object>;
}

function objOf(o: Record<string, Object> | null, key: string): Record<string, Object> | null {
  return o === null ? null : asRec(o[key]);
}

function arrOf(o: Record<string, Object> | null, key: string): Object[] {
  if (o === null) {
    return [];
  }
  const v: Object = o[key];
  if (v === null || v === undefined || !Array.isArray(v)) {
    return [];
  }
  return v as Object[];
}

function strOf(o: Record<string, Object> | null, key: string): string {
  if (o === null) {
    return '';
  }
  const v: Object = o[key];
  return typeof v === 'string' ? v as string : '';
}

/**
 * 同 strOf，但数字也当文本取。
 * 百度 wxlist 同一个接口两层返回的类型不一样：根目录 `shareid`/`uk`/`isdir` 是字符串，
 * 钻进子目录后 `isdir`/`fs_id`/`size` 全是数字。只认字符串会静默拿到空串——
 * 表现是 uk 丢了（transfer 报 errno=2 参数错误）、文件被当成目录跳过（提示没找到视频）。
 */
function textOf(o: Record<string, Object> | null, key: string): string {
  if (o === null) {
    return '';
  }
  const v: Object = o[key];
  if (typeof v === 'string') {
    return v as string;
  }
  if (typeof v === 'number') {
    return String(v as number);
  }
  if (typeof v === 'boolean') {
    return (v as boolean) ? '1' : '0';
  }
  return '';
}

/** isdir 同样会以 '1' 或 1 两种形态出现 */
function isDirOf(o: Record<string, Object> | null): boolean {
  return textOf(o, 'isdir') === '1';
}

function numOf(o: Record<string, Object> | null, key: string, def: number): number {
  if (o === null) {
    return def;
  }
  const v: Object = o[key];
  if (typeof v === 'number') {
    return v as number;
  }
  if (typeof v === 'string') {
    const n: number = parseInt(v as string, 10);
    return isNaN(n) ? def : n;
  }
  return def;
}

/** 布尔字段：115 的 state 有时是 true，有时是 1 / "1" */
function boolOf(o: Record<string, Object> | null, key: string): boolean {
  if (o === null) {
    return false;
  }
  const v: Object = o[key];
  if (typeof v === 'boolean') {
    return v as boolean;
  }
  if (typeof v === 'number') {
    return (v as number) === 1;
  }
  if (typeof v === 'string') {
    const s: string = v as string;
    return s === '1' || s === 'true';
  }
  return false;
}

/** 解析结果：url 为空时看 err */
export class NetDiskPlay {
  url: string = '';
  headers: Record<string, string> = {};
  /**
   * 分片流（网盘转码 m3u8）。
   * 这类地址没有 .m3u8 后缀、又不是整文件，交给本地预取只会白下几十 MB 还起不来，
   * 播放器直接联网按需取分片才是对的。
   */
  stream: boolean = false;
  /** 起播时提示一句话（画质受会员限制等），为空不提示 */
  note: string = '';
  /** 给用户看的一句话 */
  err: string = '';
}

/** 转码地址 + 请求过程中刷新的 cookie（UC 会下发 Video-Auth） */
class PlayGot {
  url: string = '';
  ck: string = '';
}

/** 分享目录展开结果：ok=false 表示没读成功（网络/风控），别据此删线路 */
export class ShareList {
  ok: boolean = false;
  names: string[] = [];
  /** 服务端明确说这条分享没了（失效 / 取消 / 违规）→ 线路本身是废的，可以删 */
  dead: boolean = false;
  /** 失败原因（服务器原话），排查用 */
  why: string = '';
}

export class NetDiskResolver {
  /**
   * 适配器对「暂不支持」的网盘（迅雷 / 123 / 天翼 / 移动）给的地址前缀。
   * 这种线路只在详情页灰显一条，不解析、不可点。
   */
  static readonly unsupportedMark: string = 'mmshare+unsupported://';

  /** 这条地址是不是被标为暂不支持的网盘 */
  static isUnsupported(u: string): boolean {
    return (u ?? '').trim().toLowerCase().indexOf(NetDiskResolver.unsupportedMark) === 0;
  }

  /**
   * 站点直接给出来的地址，是不是我们暂不支持的网盘（迅雷 / 123 / 天翼 / 移动）。
   * 网页验证捞回来的分享链走这里判一次，标成暂不支持而不是做成点了报错的假线路。
   */
  static isUnsupportedCloud(u: string): boolean {
    return /^https?:\/\/(?:(?:www\.)?(?:123pan\.com|123pan\.cn|123684\.com|123865\.com|123912\.com)|cloud\.189\.cn|caiyun\.139\.com|pan\.xunlei\.com)\//i
      .test((u ?? '').trim());
  }

  /** 这条地址是不是网盘分享链 */
  static isShare(u: string): boolean {
    if (NetDiskResolver.isUnsupported(u)) {
      return false;
    }
    const s: string = NetDiskResolver.unwrap(u).toLowerCase();
    return NetDiskLogin.keyOfShare(s).length > 0;
  }

  /** 入口：分享链 → 直链 */
  static async play(pageUrl: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const u: string = NetDiskResolver.unwrap(pageUrl);
    const disk: string = NetDiskLogin.keyOfShare(u);
    log('resolve ' + disk + ' ' + u);
    if (disk === 'quark') {
      return NetDiskResolver.cloud(u, QUARK_CFG, 'quark');
    }
    if (disk === 'uc') {
      return NetDiskResolver.cloud(u, UC_CFG, 'uc');
    }
    if (disk === 'baidu') {
      return NetDiskResolver.baidu(u);
    }
    if (disk === 'ali') {
      return NetDiskResolver.ali(u);
    }
    if (disk === '115') {
      return NetDiskResolver.p115(u);
    }
    out.err = '暂不支持' + (disk.length > 0 ? '该网盘' : '该地址') + '，换条线路试试';
    return out;
  }

  /**
   * 展开分享里的视频文件名（按名称排序），用来把「一条分享」摊成分集。
   * 只读目录、不转存，夸克 / UC 的分享目录匿名也能读。
   */
  static async expand(pageUrl: string): Promise<string[]> {
    const got: ShareList = await NetDiskResolver.expandInfo(pageUrl);
    return got.names;
  }

  /**
   * 同 expand，但多带一个「目录读成功了吗」。
   *
   * 站点会给一些废线路（分享已被清空、链接失效），它们的目录能打开但里面
   * 一个文件都没有，跟网络失败的返回都是空数组。调用方需要区分：
   * 读成功且为空 = 这条线路没内容，直接不列；读失败 = 留着让用户重试。
   */
  static async expandInfo(pageUrl: string): Promise<ShareList> {
    const out = new ShareList();
    const u: string = NetDiskResolver.unwrap(pageUrl);
    const disk: string = NetDiskLogin.keyOfShare(u);
    if (disk === 'quark' || disk === 'uc') {
      const c: CloudCfg = disk === 'quark' ? QUARK_CFG : UC_CFG;
      const pwdId: string = NetDiskResolver.pwdId(u, c);
      if (pwdId.length === 0) {
        return out;
      }
      // stoken 拿不到才叫失败；拿到了、目录是空的，说明分享本身没东西
      NetDiskResolver.lastShareErr = '';
      const stoken: string = await NetDiskResolver.stoken(pwdId, c, '');
      if (stoken.length === 0) {
        out.why = NetDiskResolver.lastShareErr;
        out.dead = NetDiskResolver.isDeadShare(out.why);
        log('展开失败[' + disk + '] ' + out.why + ' ' + u.slice(0, 90));
        return out;
      }
      const files: CloudFile[] = [];
      await NetDiskResolver.collectShare(pwdId, stoken, '0', c, '', 0, files);
      out.ok = true;
      const cleans: CloudFile[] = NetDiskResolver.cleanVideos(files);
      const vnames: string[] = [];
      for (const f of cleans) {
        out.names.push(f.name);
        vnames.push(f.name);
      }
      NetDiskResolver.logExpand(disk, u, vnames);
      return out;
    }
    if (disk === 'baidu') {
      try {
        const names: string[] = await NetDiskResolver.baiduVideos(u);
        out.names = names;
        out.ok = names.length > 0;
        NetDiskResolver.logExpand(disk, u, names);
      } catch (e) {
        out.why = (e as Error).message;
        out.dead = NetDiskResolver.isDeadShare(out.why);
        log('展开失败[' + disk + '] ' + out.why + ' ' + u.slice(0, 90));
      }
      return out;
    }
    if (disk === 'ali') {
      try {
        const names: string[] = await NetDiskResolver.aliVideos(u);
        out.names = names;
        out.ok = names.length > 0;
        NetDiskResolver.logExpand(disk, u, names);
      } catch (e) {
        out.why = (e as Error).message;
        out.dead = NetDiskResolver.isDeadShare(out.why);
        log('展开失败[' + disk + '] ' + out.why + ' ' + u.slice(0, 90));
      }
      return out;
    }
    if (disk === '115') {
      try {
        const names: string[] = await NetDiskResolver.p115Videos(u);
        out.names = names;
        out.ok = names.length > 0;
        NetDiskResolver.logExpand(disk, u, names);
      } catch (e) {
        out.why = (e as Error).message;
        out.dead = NetDiskResolver.isDeadShare(out.why);
        log('展开失败[' + disk + '] ' + out.why + ' ' + u.slice(0, 90));
      }
      return out;
    }
    return out;
  }

  /** stoken 最近一次失败时服务器给的原话（status!==200 时记下，用来判「分享已死」） */
  private static lastShareErr: string = '';

  /**
   * 这条错误是不是「分享本身没了」。
   * 夸克：code 41011 / message「分享地址已失效」；百度：分享的文件已经被取消 / 删除；
   * 阿里：分享不存在。这类线路留着也永远打不开，直接从列表里去掉。
   * 网络错误、风控、超时一律不算 —— 那是临时的，保留线路让用户重试。
   */
  private static isDeadShare(msg: string): boolean {
    if (msg.length === 0) {
      return false;
    }
    return /41011|41008|41010|失效|过期|取消|不存在|违规|封禁|已删除/.test(msg);
  }

  /** 展开结果打一条日志：哪条盘、几个文件、前几个叫什么，排查线路结构用 */
  private static logExpand(disk: string, u: string, names: string[]): void {
    const head: string[] = [];
    for (let i = 0; i < names.length && i < 6; i++) {
      head.push(names[i]);
    }
    log('展开[' + disk + '] ' + names.length + ' 项 ' + u.slice(0, 90) +
      ' :: ' + head.join(' | '));
  }

  /**
   * 站点会在前面套一层协议标记：`mmshare://https://pan.quark.cn/s/xxx`。
   * 从第一个 http 开始截断，前面的壳不要。
   */
  private static unwrap(u: string): string {
    const s: string = (u ?? '').trim();
    const at: number = s.indexOf('http');
    return at > 0 ? s.substring(at) : s;
  }

  private static pwdId(u: string, c: CloudCfg): string {
    const re: RegExp = c.key === 'quark'
      ? /pan\.quark\.cn\/s\/([^/?#]+)/i
      : /drive\.uc\.cn\/s\/([0-9a-zA-Z]+)/i;
    const m: RegExpMatchArray | null = u.match(re);
    return m === null ? '' : m[1];
  }

  /**
   * 给分享链打上「取第几个文件」的标记。
   *
   * 不能拼成 `#tvbox_fi=0`：站点协议里 `#` 是分集分隔符、`$` 是集名分隔符，
   * 展开时用 `#` 拼出来会被 parseEpisodes 当成一集，界面上就多出
   * 「tvbox_fi=0 / tvbox_fi=1」这种假分集，而且真地址上的标记也被切掉，
   * 结果每一集都播第一个文件（表现为「线路2不对」）。
   * 所以改成 query 参数，拼之前先扔掉原有的 fragment。
   */
  static markIndex(u: string, i: number): string {
    const s: string = (u ?? '').trim();
    const hash: number = s.indexOf('#');
    const base: string = hash >= 0 ? s.substring(0, hash) : s;
    const sep: string = base.indexOf('?') >= 0 ? '&' : '?';
    return base + sep + 'tvbox_fi=' + i;
  }

  /** 展开出来的地址带「第几个文件」标记（兼容旧的 #tvbox_fi=） */
  private static pickIndex(u: string): number {
    const m: RegExpMatchArray | null = u.match(/[?&#]tvbox_fi=(\d+)/);
    return m === null ? 0 : parseInt(m[1], 10);
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  // ---------- HTTP ----------

  /** 上一次请求刷新的 cookie（UC 的 file/v2/play 会下发 Video-Auth，直链要靠它） */
  private static lastCk: string = '';

  private static async cGet(url: string, c: CloudCfg,
    ck: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.get(url, ck, c.ua, c.home);
      NetDiskResolver.lastCk = r.cookies;
      return asRec(JSON.parse(r.body) as Object);
    } catch (e) {
      log('GET 失败 ' + (e as Error).message);
      return null;
    }
  }

  private static async cPost(url: string, body: string, c: CloudCfg,
    ck: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.post(url, body, ck, c.ua, c.home);
      NetDiskResolver.lastCk = r.cookies;
      return asRec(JSON.parse(r.body) as Object);
    } catch (e) {
      log('POST 失败 ' + (e as Error).message);
      return null;
    }
  }

  /**
   * UC 账号档位：NORMAL / VIP / SUPER_VIP / MINI_VIP。
   * 非会员只有 low（480 宽）可播，会员才有 high / 4k，必须按它挑清晰度，
   * 否则要么白等一个永远拿不到的 4K，要么明明有会员还在看流畅档。
   */
  private static ucMember: string = '';

  /**
   * 补 __puus。
   *
   * 扫码登录只下发 __pus，缺 __puus 时列表能读、直链 403。
   * member 接口会顺带吐一个新的 __puus，取到就替换，取不到沿用原 cookie。
   * 顺带记下会员档位（UC），挑清晰度时用。
   */
  private static async withPuus(ck: string, c: CloudCfg): Promise<string> {
    const url: string = c.host + '/member?pr=' + c.pr + '&fr=pc&uc_param_str=';
    const r: NetDiskResp = await NetDiskHttp.get(url, ck, c.ua, c.home);
    NetDiskResolver.readMember(c, r.body);
    const want: string = '__puus=';
    for (const part of r.cookies.split(';')) {
      const p: string = part.trim();
      if (!p.startsWith(want)) {
        continue;
      }
      const val: string = p.substring(want.length);
      if (val.length === 0) {
        continue;
      }
      const kept: string[] = [];
      for (const old of ck.split(';')) {
        const o: string = old.trim();
        if (o.length > 0 && !o.startsWith(want)) {
          kept.push(o);
        }
      }
      kept.push(want + val);
      log('补 __puus 成功(' + val.length + ' 字节)');
      return kept.join('; ');
    }
    log('member 没给 __puus，沿用原 cookie');
    return ck;
  }

  /** 从 member 响应里读会员档位（UC 才用） */
  private static readMember(c: CloudCfg, body: string): void {
    if (c.key !== 'uc' || body.length === 0) {
      return;
    }
    try {
      const data: Record<string, Object> | null = objOf(asRec(JSON.parse(body) as Object), 'data');
      const mt: string = strOf(data, 'member_type').toUpperCase();
      if (mt.length === 0) {
        return;
      }
      if (mt !== NetDiskResolver.ucMember) {
        log('UC 账号档位 ' + mt);
      }
      NetDiskResolver.ucMember = mt;
    } catch (e) {
      // 响应不是 JSON 就当没读到，按未知档位处理
    }
  }

  /**
   * 按账号档位挑清晰度顺序。
   *
   * 实测（2026-12-03）：非会员请求 4k/super/high 全部 `right=svip, accessable=false`，
   * 只有 low 能用；档位未知时按最高要一遍，反正拿不到的会被 `accessable` 过滤掉。
   */
  private static resOrder(c: CloudCfg): string {
    if (c.key !== 'uc') {
      return PLAY_RES;
    }
    const mt: string = NetDiskResolver.ucMember;
    if (mt === 'NORMAL') {
      return 'low';
    }
    if (mt === 'VIP' || mt === 'MINI_VIP') {
      return 'high,normal,low';
    }
    return PLAY_RES;
  }

  // ---------- 主链 ----------

  private static async cloud(pageUrl: string, c: CloudCfg, key: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const pwdId: string = NetDiskResolver.pwdId(pageUrl, c);
    if (pwdId.length === 0) {
      out.err = '不是有效的分享链接';
      return out;
    }
    let ck: string = NetDiskLogin.cookieOf(key);
    if (ck.indexOf('__pus') < 0 && ck.indexOf('__puus') < 0) {
      out.err = (key === 'quark' ? '夸克' : 'UC') + '网盘未登录，先到「账号登录」里扫码';
      return out;
    }
    ck = await NetDiskResolver.withPuus(ck, c);

    const files: CloudFile[] = await NetDiskResolver.openShare(pwdId, c, ck);
    if (files.length === 0) {
      out.err = '这条分享打不开，可能已失效';
      return out;
    }
    const vids: CloudFile[] = [];
    for (const f of files) {
      if (f.video) {
        vids.push(f);
      }
    }
    if (vids.length === 0) {
      // 报「没找到视频」时最需要知道的是实际列到了什么，否则只能猜
      let dump: string = '';
      for (const f of files) {
        dump += (f.video ? '[v]' : '[x]') + f.name + ' ';
      }
      log('分享目录 ' + files.length + ' 项：' + dump.slice(0, 400));
      out.err = '分享里没找到视频文件';
      return out;
    }
    // 与 expand 同一套排序去重，否则「第几集」和列表对不上
    const cleaned: CloudFile[] = NetDiskResolver.cleanVideos(vids);
    const pick: number = NetDiskResolver.pickIndex(pageUrl);
    const idx: number = pick < cleaned.length ? pick : 0;
    const chosen: CloudFile = cleaned[idx];
    log(key + ' 取第 ' + (idx + 1) + '/' + cleaned.length + ' 个：' + chosen.name);

    const toFid: string = await NetDiskResolver.importFid(c, ck);
    let fid: string = await NetDiskResolver.findExisting(toFid, chosen.name, c, ck);
    if (fid.length === 0) {
      fid = await NetDiskResolver.searchFile(chosen.name, c, ck);
    }
    if (fid.length > 0) {
      log(key + ' 已有副本，跳过转存');
    } else {
      fid = await NetDiskResolver.save(chosen, pwdId, toFid, c, ck);
    }
    if (fid.length === 0) {
      if (NetDiskResolver.failWhy.length > 0) {
        out.err = NetDiskResolver.failWhy;
      } else if (out.err.length === 0) {
        out.err = '转存后找不到文件，稍后重试';
      }
      return out;
    }

    const got: PlayGot = await NetDiskResolver.playUrl(fid, c, ck);
    if (got.url.length === 0) {
      out.err = '网盘地址过期，重新点一次试试';
      return out;
    }
    // file/v2/play 会下发 Video-Auth：直链少了它 403，必须合并进请求头和本地凭证
    if (got.ck.length > 0 && got.ck !== ck) {
      ck = got.ck;
      NetDiskLogin.saveCookies(key, ck);
    }
    const hdr: Record<string, string> = {};
    hdr['User-Agent'] = c.ua;
    hdr['Cookie'] = ck;
    hdr['Referer'] = c.home;
    out.url = got.url;
    out.headers = hdr;
    out.stream = true;
    // 非会员只能看 low：起播时明说一句，省得以为网盘线路画质差
    if (key === 'uc' && NetDiskResolver.ucMember === 'NORMAL') {
      out.note = 'UC 非会员：流畅画质 · 会员可看高清';
    }
    log(key + ' 直链就绪：' + chosen.name);
    return out;
  }

  /** 只读分享目录，把文件摊平（根只有一个文件夹就进一层） */
  private static async openShare(pwdId: string, c: CloudCfg, ck: string): Promise<CloudFile[]> {
    const stoken: string = await NetDiskResolver.stoken(pwdId, c, ck);
    if (stoken.length === 0) {
      return [];
    }
    const out: CloudFile[] = [];
    await NetDiskResolver.collectShare(pwdId, stoken, '0', c, ck, 0, out);
    return out;
  }

  /**
   * 递归读分享目录，把里面的视频文件收集起来。
   *
   * 分享的结构有好几种：直接放剧集文件、套一层片名文件夹、片名文件夹里再分
   * 季文件夹。只下钻一层的话后两种都会报「没找到视频文件」，所以这里往下走，
   * 但**只有当前层没有视频时才钻**，且子文件夹数量过多（短剧合集那种一屏十几个
   * 不同剧的）就不钻了 —— 否则会把一整季几十部短剧摊成几百集。
   */
  private static async collectShare(pwdId: string, stoken: string, pdir: string,
    c: CloudCfg, ck: string, depth: number, out: CloudFile[]): Promise<void> {
    if (depth > 3 || out.length >= 400) {
      return;
    }
    const raw: Object[] = await NetDiskResolver.shareDetail(pwdId, stoken, pdir, c, ck);
    const dirs: CloudFile[] = [];
    let vids: number = 0;
    for (const it of raw) {
      const o = asRec(it);
      if (o === null) {
        continue;
      }
      const f = new CloudFile();
      f.fid = strOf(o, 'fid');
      f.name = strOf(o, 'file_name');
      f.token = strOf(o, 'share_fid_token');
      f.video = NetDiskResolver.isVideo(o);
      f.pdir = pdir;
      f.stoken = stoken;
      if (f.video) {
        out.push(f);
        vids++;
      } else if (f.fid.length > 0) {
        dirs.push(f);
      }
    }
    // 这一层已经有视频就到此为止；没有才往子目录里找
    if (vids > 0 || dirs.length === 0 || dirs.length > 6) {
      return;
    }
    for (const d of dirs) {
      await NetDiskResolver.collectShare(pwdId, stoken, d.fid, c, ck, depth + 1, out);
    }
  }

  private static async listVideos(pageUrl: string, c: CloudCfg): Promise<string[]> {
    const pwdId: string = NetDiskResolver.pwdId(pageUrl, c);
    if (pwdId.length === 0) {
      return [];
    }
    const files: CloudFile[] = await NetDiskResolver.openShare(pwdId, c, '');
    const cleaned: CloudFile[] = NetDiskResolver.cleanVideos(files);
    const names: string[] = [];
    for (const f of cleaned) {
      names.push(f.name);
    }
    return names;
  }

  /**
   * 分享里常混着重复副本：`22 4K.mkv` / `22.mp4` / `22(1).mp4` 是同一集，
   * 统统一股脑列出来会出现「共 33 集」但正片只有 26 集，选集里还夹着
   * 名字一模一样的项，点哪个都不知道对应哪一集。
   *
   * 规则：按名字排序后，从名字里认出集号（`01 ...` / `第3集` / `S01EP22`），
   * 同一集号只留排序最靠前的一个；`xxx(1).mp4` 这种带序号后缀的副本，
   * 只要原文件名还在就直接丢掉。认不出集号的名字原样保留，别误删花絮。
   */
  private static cleanVideos(files: CloudFile[]): CloudFile[] {
    const vids: CloudFile[] = [];
    for (const f of files) {
      if (f.video) {
        vids.push(f);
      }
    }
    vids.sort((a: CloudFile, b: CloudFile) => {
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
    const all: Set<string> = new Set<string>();
    for (const f of vids) {
      all.add(f.name);
    }
    const seen: Set<number> = new Set<number>();
    const out: CloudFile[] = [];
    for (const f of vids) {
      const dup: RegExpMatchArray | null = f.name.match(/^(.*)\(\d+\)(\.[^.]+)$/);
      if (dup !== null && all.has(dup[1] + dup[2])) {
        continue;
      }
      const no: number = NetDiskResolver.epNo(f.name);
      if (no > 0) {
        if (seen.has(no)) {
          continue;
        }
        seen.add(no);
      }
      out.push(f);
    }
    return out;
  }

  /** 从文件名里认集号；认不出返回 -1 */
  private static epNo(name: string): number {
    const base: string = name.replace(/\.[^.]+$/, '');
    let m: RegExpMatchArray | null = base.match(/^(\d{1,4})(?!\d)/);
    if (m === null) {
      m = base.match(/(?:EP|E|第)\s*(\d{1,4})(?!\d)/i);
    }
    if (m === null) {
      return -1;
    }
    const n: number = parseInt(m[1], 10);
    return isNaN(n) ? -1 : n;
  }

  private static isVideo(o: Record<string, Object> | null): boolean {
    if (o === null) {
      return false;
    }
    if (numOf(o, 'category', -1) === 1) {
      return true;
    }
    return VID_RE.test(strOf(o, 'file_name'));
  }

  /** 取 stoken：夸克走 sharepage/token，UC 走 sharepage/v2/detail */
  private static async stoken(pwdId: string, c: CloudCfg, ck: string): Promise<string> {
    const body: string = '{"passcode":"","pwd_id":"' + pwdId + '"}';
    const url: string = c.host + (c.key === 'quark'
      ? '/share/sharepage/token?pr=' + c.pr + '&fr=pc&uc_param_str='
      : '/share/sharepage/v2/detail?pr=' + c.pr + '&fr=pc');
    const r: Record<string, Object> | null = await NetDiskResolver.cPost(url, body, c, ck);
    if (r === null || numOf(r, 'status', -1) !== 200) {
      const code: number = numOf(r, 'code', -1);
      const msg: string = strOf(r, 'message');
      NetDiskResolver.lastShareErr = msg + (code > 0 ? ' / code=' + code : '');
      log('stoken 失败：' + NetDiskResolver.lastShareErr);
      return '';
    }
    NetDiskResolver.lastShareErr = '';
    const data = objOf(r, 'data');
    const src = data === null ? r : data;
    let s: string = strOf(src, 'stoken');
    if (s.length === 0) {
      // UC 把它藏在 token_info 里
      s = strOf(objOf(src, 'token_info'), 'stoken');
    }
    return s.split(' ').join('+');
  }

  private static async shareDetail(pwdId: string, stoken: string, pdir: string, c: CloudCfg,
    ck: string): Promise<Object[]> {
    const url: string = c.host + '/share/sharepage/detail?pr=' + c.pr + '&fr=pc' +
      '&pwd_id=' + pwdId + '&stoken=' + encodeURIComponent(stoken) +
      '&pdir_fid=' + pdir + '&force=0&_page=1&_size=100' +
      '&_fetch_banner=1&_fetch_share=1&_fetch_total=1' +
      '&_sort=file_type%3Aasc%2Cupdated_at%3Adesc';
    const r: Record<string, Object> | null = await NetDiskResolver.cGet(url, c, ck);
    return arrOf(objOf(r, 'data'), 'list');
  }

  private static async importFid(c: CloudCfg, ck: string): Promise<string> {
    const list: Object[] = await NetDiskResolver.dirList('0', c, ck);
    for (const it of list) {
      const o = asRec(it);
      if (strOf(o, 'file_name') === 'TVBoxImport') {
        return strOf(o, 'fid');
      }
    }
    const body: string = '{"pdir_fid":"0","file_name":"TVBoxImport","file_type":0}';
    const r: Record<string, Object> | null = await NetDiskResolver.cPost(
      c.host + '/file?pr=' + c.pr + '&fr=pc&uc_param_str=', body, c, ck);
    const fid: string = strOf(objOf(r, 'data'), 'fid');
    log('建导入目录 fid=' + fid);
    return fid.length > 0 ? fid : '0';
  }

  private static async dirList(dirFid: string, c: CloudCfg, ck: string): Promise<Object[]> {
    const url: string = c.host + '/file/sort?pr=' + c.pr + '&fr=pc&uc_param_str=' +
      '&pdir_fid=' + dirFid + '&_page=1&_size=200&_fetch_total=1';
    const r: Record<string, Object> | null = await NetDiskResolver.cGet(url, c, ck);
    return arrOf(objOf(r, 'data'), 'list');
  }

  /** 导入目录里找同名视频（转存进来的是文件夹，文件夹名会被改成 xxx(1)，所以进去看） */
  private static async findExisting(dirFid: string, name: string, c: CloudCfg,
    ck: string): Promise<string> {
    if (dirFid.length === 0 || name.length === 0) {
      return '';
    }
    const list: Object[] = await NetDiskResolver.dirList(dirFid, c, ck);
    const same = (o: Record<string, Object> | null): boolean =>
      strOf(o, 'file_name').toLowerCase() === name.toLowerCase();
    for (const it of list) {
      const o = asRec(it);
      if (numOf(o, 'file_type', 0) !== 0 && same(o)) {
        return strOf(o, 'fid');
      }
    }
    for (const it of list) {
      const o = asRec(it);
      if (numOf(o, 'file_type', 0) !== 0) {
        continue;
      }
      const sub: Object[] = await NetDiskResolver.dirList(strOf(o, 'fid'), c, ck);
      for (const s of sub) {
        const so = asRec(s);
        if (numOf(so, 'file_type', 0) !== 0 && same(so)) {
          return strOf(so, 'fid');
        }
      }
    }
    return '';
  }

  /** 全盘按文件名搜（片子可能早就被转到别的目录了） */
  private static async searchFile(name: string, c: CloudCfg, ck: string): Promise<string> {
    if (name.length === 0) {
      return '';
    }
    const dot: number = name.lastIndexOf('.');
    const base: string = dot > 0 ? name.substring(0, dot) : name;
    const keys: string[] = [];
    const parts: string[] = base.split('.');
    keys.push(parts.length > 1 ? parts[0] + '.' + parts[1] : parts[0]);
    keys.push(base.substring(0, Math.min(12, base.length)));
    keys.push(base.substring(0, Math.min(30, base.length)));
    for (const k of keys) {
      if (k.length === 0) {
        continue;
      }
      const url: string = c.host + '/file/search?pr=' + c.pr + '&fr=pc&q=' +
        encodeURIComponent(k) + '&_page=1&_size=50';
      const list: Object[] = arrOf(objOf(await NetDiskResolver.cGet(url, c, ck), 'data'), 'list');
      for (const it of list) {
        const o = asRec(it);
        if (strOf(o, 'file_name').toLowerCase() === name.toLowerCase() &&
          numOf(o, 'file_type', 1) !== 0) {
          log('全盘搜索命中（q=' + k + '）');
          return strOf(o, 'fid');
        }
      }
    }
    return '';
  }

  /** 转存一集，返回新 fid */
  private static async save(picked: CloudFile, pwdId: string, toFid: string, c: CloudCfg,
    ck: string): Promise<string> {
    NetDiskResolver.failWhy = '';
    // share_fid_token 一次性，save 前必须重新取详情
    const fresh: Object[] = await NetDiskResolver.shareDetail(pwdId, picked.stoken, picked.pdir, c, ck);
    let fid: string = '';
    let tok: string = '';
    for (const it of fresh) {
      const o = asRec(it);
      if (strOf(o, 'file_name') === picked.name) {
        fid = strOf(o, 'fid');
        tok = strOf(o, 'share_fid_token');
        break;
      }
    }
    if (fid.length === 0) {
      log('详情里没找到目标文件');
      return '';
    }
    // 空间不够是转存最常见的失败原因，先把导入目录里的旧片清掉
    await NetDiskResolver.recycle(toFid, picked.name, c, ck);

    const body: string = '{"fid_list":["' + fid + '"],"fid_token_list":["' + tok + '"],' +
      '"to_pdir_fid":"' + toFid + '","pwd_id":"' + pwdId + '","stoken":"' +
      picked.stoken.split('"').join('\\"') + '","pdir_fid":"' + picked.pdir + '","scene":"link"}';
    const r: Record<string, Object> | null = await NetDiskResolver.cPost(
      c.host + '/share/sharepage/save?pr=' + c.pr + '&fr=pc&uc_param_str=&entry=update_share',
      body, c, ck);
    if (r === null) {
      log('转存响应无法解析');
      return '';
    }
    const st: number = numOf(r, 'status', -1);
    if (st !== 200) {
      log('转存失败：' + st + ' ' + strOf(r, 'message'));
      return '';
    }
    // 外层恒 200，真结果在 task_resp：空间不足时那里是 status=400
    const tr = objOf(objOf(r, 'data'), 'task_resp');
    if (tr !== null && numOf(tr, 'status', 200) !== 200) {
      const why: string = strOf(tr, 'message');
      log('转存被拒：' + why);
      const sz: string = NetDiskResolver.sizeText(picked.size);
      NetDiskResolver.failWhy = /capacity|quota|空间|limit/i.test(why)
        ? ('网盘空间不足' + (sz.length > 0 ? '，放不下这个 ' + sz + ' 的文件' : '，放不下这个文件'))
        : ('转存被拒：' + why);
      return '';
    }
    const taskId: string = strOf(objOf(r, 'data'), 'task_id');
    const fids: string[] = await NetDiskResolver.taskFids(taskId, c, ck);
    let newFid: string = fids.length > 0 ? fids[0] : '';
    log('转存完成 task=' + taskId + ' fid=' + newFid);
    if (newFid.length === 0) {
      newFid = await NetDiskResolver.firstVideo(toFid, c, ck, 0);
    }
    if (newFid.length === 0) {
      return '';
    }
    // 转存的是文件夹时给的是文件夹 fid，要进去找视频；
    // 分享里直接是单集文件（这站是 .flv）时，转存回来的 fid 就是文件本身，
    // 拿它当目录去列会是空列表 —— 之前这里直接返回空，报「转存后找不到文件」。
    const inner: Object[] = await NetDiskResolver.dirList(newFid, c, ck);
    if (inner.length === 0) {
      log('转存结果是单个文件 fid=' + newFid);
      return newFid;
    }
    for (const it of inner) {
      const o = asRec(it);
      if (NetDiskResolver.isVideo(o)) {
        return strOf(o, 'fid');
      }
    }
    return await NetDiskResolver.firstVideo(newFid, c, ck, 0);
  }

  private static async taskFids(taskId: string, c: CloudCfg, ck: string): Promise<string[]> {
    const out: string[] = [];
    if (taskId.length === 0) {
      return out;
    }
    for (let i = 0; i < 12; i++) {
      const url: string = c.host + '/task?pr=' + c.pr + '&fr=pc&task_id=' + taskId;
      const ids: Object[] = arrOf(objOf(objOf(await NetDiskResolver.cGet(url, c, ck), 'data'),
        'save_as'), 'save_as_top_fids');
      if (ids.length > 0) {
        for (const id of ids) {
          if (typeof id === 'string') {
            out.push(id as string);
          }
        }
        return out;
      }
      await NetDiskResolver.sleep(500);
    }
    return out;
  }

  /** 刚转存时目录可能还是空的（服务端异步落盘），轮询几次 */
  private static async firstVideo(dirFid: string, c: CloudCfg, ck: string,
    depth: number): Promise<string> {
    if (dirFid.length === 0 || depth > 2) {
      return '';
    }
    for (let attempt = 0; attempt < 4; attempt++) {
      const list: Object[] = await NetDiskResolver.dirList(dirFid, c, ck);
      let subDir: string = '';
      for (const it of list) {
        const o = asRec(it);
        if (numOf(o, 'file_type', 0) === 0) {
          if (subDir.length === 0) {
            subDir = strOf(o, 'fid');
          }
        } else if (NetDiskResolver.isVideo(o)) {
          return strOf(o, 'fid');
        }
      }
      if (subDir.length > 0) {
        const got: string = await NetDiskResolver.firstVideo(subDir, c, ck, depth + 1);
        if (got.length > 0) {
          return got;
        }
      }
      await NetDiskResolver.sleep(700);
    }
    return '';
  }

  /**
   * 清掉导入目录里的旧片（保留当前这一集）。
   * 只删进回收站不释放容量，必须再 remove 一次。
   */
  private static async recycle(dirFid: string, keep: string, c: CloudCfg, ck: string): Promise<void> {
    if (dirFid.length === 0 || dirFid === '0') {
      return;
    }
    const list: Object[] = await NetDiskResolver.dirList(dirFid, c, ck);
    const victims: string[] = [];
    for (const it of list) {
      const o = asRec(it);
      if (strOf(o, 'file_name') === keep) {
        continue;
      }
      const fid: string = strOf(o, 'fid');
      if (fid.length > 0) {
        victims.push(fid);
      }
    }
    if (victims.length === 0) {
      return;
    }
    const arr: string = '["' + victims.join('","') + '"]';
    await NetDiskResolver.cPost(c.host + '/file/delete?pr=' + c.pr + '&fr=pc&uc_param_str=',
      '{"filelist":' + arr + ',"action_type":2}', c, ck);
    await NetDiskResolver.cPost(c.host + '/file/recycle/remove?pr=' + c.pr + '&fr=pc&uc_param_str=',
      '{"fids":' + arr + ',"select_mode":1}', c, ck);
    log('清理旧副本 ' + victims.length + ' 个');
  }

  /**
   * 转码播放地址。
   *
   * 原文件下载链（file/download）会被限速：先给几十 MB 全速，之后掉到百来 KB，
   * 4K 片源播十几秒就断流。网页播放器走的是转码流，这才是能稳定播的那条。
   */
  private static async playUrl(fid: string, c: CloudCfg, ck: string): Promise<PlayGot> {
    const got = new PlayGot();
    got.ck = ck;
    const order: string = NetDiskResolver.resOrder(c);
    const body: string = '{"fid":"' + fid + '","resolutions":"' + order +
      '","supports":"fmp4,m3u8"}';
    // 会员高档片源偶尔还在转码（trans_status=waiting、url 为空），等两秒再问一次，
    // 别一上来就退到 low，否则有会员也永远看着流畅档。
    for (let i = 0; i < 3; i++) {
      const r: Record<string, Object> | null = await NetDiskResolver.cPost(
        c.host + '/file/v2/play?pr=' + c.pr + '&fr=pc&uc_param_str=', body, c, ck);
      if (NetDiskResolver.lastCk.length > 0) {
        got.ck = NetDiskHttp.merge(got.ck, NetDiskResolver.lastCk);
      }
      const list: Object[] = arrOf(objOf(r, 'data'), 'video_list');
      const pick: string = NetDiskResolver.bestUrl(list, order);
      if (pick.length > 0) {
        got.url = pick;
        return got;
      }
      if (!NetDiskResolver.transcoding(list, order)) {
        break;
      }
      await NetDiskResolver.sleep(1000);
    }
    log('转码地址没拿到，退回原文件直链');
    const dl: Record<string, Object> | null = await NetDiskResolver.cPost(
      c.host + '/file/download?pr=' + c.pr + '&fr=pc', '{"fids":["' + fid + '"]}', c, ck);
    if (NetDiskResolver.lastCk.length > 0) {
      got.ck = NetDiskHttp.merge(got.ck, NetDiskResolver.lastCk);
    }
    const arr: Object[] = arrOf(dl, 'data');
    if (arr.length > 0) {
      const u: string = strOf(asRec(arr[0]), 'download_url');
      if (u.length > 0) {
        got.url = u;
        return got;
      }
    }
    const urls: Object[] = arrOf(objOf(dl, 'data'), 'download_urls');
    if (urls.length > 0) {
      got.url = strOf(asRec(urls[0]), 'download_url');
    }
    return got;
  }

  /** 目标档位里有「可访问但还没转好」的吗（url 为空） */
  private static transcoding(list: Object[], order: string): boolean {
    const wants: string[] = order.split(',');
    for (const it of list) {
      const o = asRec(it);
      const res: string = strOf(o, 'resolution').toLowerCase();
      if (wants.indexOf(res) < 0 || !NetDiskResolver.accessible(o)) {
        continue;
      }
      if (strOf(objOf(o, 'video_info'), 'url').length === 0) {
        return true;
      }
    }
    return false;
  }

  private static accessible(o: Record<string, Object> | null): boolean {
    if (o === null) {
      return false;
    }
    const acc: Object | undefined = o['accessable'];
    return !(typeof acc === 'boolean' && !(acc as boolean));
  }

  /** 按清晰度优先级挑一档；地址在 video_info.url，不在外层 */
  private static bestUrl(list: Object[], order: string): string {
    const wants: string[] = order.split(',');
    for (const want of wants) {
      for (const it of list) {
        const o = asRec(it);
        if (strOf(o, 'resolution').toLowerCase() !== want) {
          continue;
        }
        // 非会员 / 低等级会员的档位会标 accessable=false，请求它只会白等
        if (!NetDiskResolver.accessible(o)) {
          continue;
        }
        const st: string = strOf(o, 'trans_status');
        if (st.length > 0 && st !== 'success' && st !== 'raw') {
          continue;
        }
        const u: string = strOf(objOf(o, 'video_info'), 'url');
        if (u.indexOf('http') === 0) {
          // 打一行日志，免得「为什么这么糊 / 为什么只有 1080」又要从头查
          log('转码档 ' + want + (NetDiskResolver.ucMember.length > 0
            ? '（账号 ' + NetDiskResolver.ucMember + '）' : ''));
          return u;
        }
      }
    }
    for (const it of list) {
      const o = asRec(it);
      if (!NetDiskResolver.accessible(o)) {
        continue;
      }
      const u: string = strOf(objOf(o, 'video_info'), 'url');
      if (u.indexOf('http') === 0) {
        return u;
      }
    }
    return '';
  }

  // ---------- 阿里云盘 ----------
  //
  // 全链路：refresh token → 分享 token → 列目录 → 查重/转存 → 转码 m3u8。
  // 两个和别家最不一样的地方：
  //   1) 直链接口 /v2/file/get_download_url 对个人号返回空 url（要会员或客户端），
  //      能播的是「预览转码」get_video_preview_play_info，给 HD/FHD 的 m3u8；
  //   2) 别人的分享文件不能直接转码，必须先 copy 到自己网盘，所以**必须先转存**。
  //      auto_rename=true 每次都会多一份几 G 的副本，所以转存前按「同名 + 同大小」查重。

  /** access_token 内存缓存（2 小时有效，留 2 分钟余量） */
  private static aliAt: string = '';
  private static aliAtExp: number = 0;
  /** 自己的 drive_id，刷新 token 时一并下发 */
  private static aliDrive: string = '';
  /** 转存目录的 file_id，进程内记住，省掉每次重解析 */
  private static aliDirId: string = '';
  /** 清理只在有新增时跑，避免每次播放都列一遍目录 */
  private static aliPruneAt: number = 0;
  /** 刷新只能有一个在飞：并发刷新会拿旧 refresh_token 把新的顶掉 */
  private static aliPending: Promise<string> | null = null;
  /**
   * 最近一次转存被拒的真实原因。
   *
   * 网盘把「空间不足」这类错误藏在 200 响应体的嵌套结构里（阿里 responses[0].body.status，
   * UC data.task_resp.status），转存函数只能返回空 fid。没有这个字段，上层就只能报
   * 「转存失败，换个线路试试」—— 用户永远不知道是网盘满了。
   */
  private static failWhy: string = '';

  /** 最近一次展开失败的给人看的原因；空串表示这次没失败或失败原因不明 */
  static why(): string {
    return NetDiskResolver.failWhy;
  }

  /** 每次解析新片之前清掉，避免把上一部片的失败原因显示出来 */
  static resetWhy(): void {
    NetDiskResolver.failWhy = '';
  }

  /** 体积写成人话，用在「空间不足」这类提示里 */
  private static sizeText(n: number): string {
    if (n <= 0) {
      return '';
    }
    const gb: number = n / 1073741824;
    if (gb >= 1) {
      return gb.toFixed(1) + 'GB';
    }
    return Math.round(n / 1048576).toString() + 'MB';
  }

  private static aliShareId(u: string): string {
    const m: RegExpMatchArray | null =
      u.match(/(?:alipan|aliyundrive)\.com\/s\/([A-Za-z0-9]+)/i);
    return m === null ? '' : m[1];
  }

  /** 分享密码：链接形如 .../s/xxx?pwd=abcd */
  private static aliPwd(u: string): string {
    const m: RegExpMatchArray | null = u.match(/[?&]pwd=([A-Za-z0-9]+)/);
    return m === null ? '' : m[1];
  }

  private static aliJsonHdr(): Record<string, string> {
    const h: Record<string, string> = {};
    return h;
  }

  private static aliAuthHdr(at: string): Record<string, string> {
    const h: Record<string, string> = {};
    h['Authorization'] = 'Bearer ' + at;
    return h;
  }

  private static aliShareHdr(at: string, st: string): Record<string, string> {
    const h: Record<string, string> = {};
    h['Authorization'] = 'Bearer ' + at;
    h['x-share-token'] = st;
    return h;
  }

  private static async aliAuth(force: boolean): Promise<string> {
    const now: number = Date.now();
    if (!force && NetDiskResolver.aliAt.length > 0 && now < NetDiskResolver.aliAtExp) {
      return NetDiskResolver.aliAt;
    }
    if (NetDiskResolver.aliPending !== null) {
      return NetDiskResolver.aliPending;
    }
    const p: Promise<string> = NetDiskResolver.aliRefresh();
    NetDiskResolver.aliPending = p;
    try {
      return await p;
    } finally {
      NetDiskResolver.aliPending = null;
    }
  }

  private static async aliRefresh(): Promise<string> {
    const rt: string = NetDiskHttp.cookieOf(NetDiskLogin.cookieOf('ali'), 'refresh_token');
    if (rt.length === 0) {
      log('阿里没有 refresh_token，按未登录处理');
      return '';
    }
    const body: string = '{"grant_type":"refresh_token","refresh_token":"' + rt + '"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/v2/account/token', body,
        '', ALI_UA, ALI_HOME, NetDiskResolver.aliJsonHdr());
      if (r.code !== 200) {
        log('阿里刷新 token 失败 ' + r.code.toString() + ' ' + r.body.slice(0, 140));
        return '';
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      if (d === null) {
        return '';
      }
      const at: string = strOf(d, 'access_token');
      const rt2: string = strOf(d, 'refresh_token');
      const drive: string = strOf(d, 'default_drive_id');
      const exp: number = numOf(d, 'expires_in', 7200);
      if (at.length === 0) {
        return '';
      }
      NetDiskResolver.aliAt = at;
      NetDiskResolver.aliAtExp = Date.now() + Math.max(300, exp - 120) * 1000;
      if (drive.length > 0) {
        NetDiskResolver.aliDrive = drive;
      }
      // 每刷新一次就换新的 refresh_token，旧的立刻作废，必须写回 jar
      let ck: string = 'access_token=' + at;
      if (rt2.length > 0) {
        ck += '; refresh_token=' + rt2;
      }
      ck += '; expires_in=' + exp.toString();
      NetDiskLogin.saveCookies('ali', ck);
      log('阿里 token 就绪 drive=' + NetDiskResolver.aliDrive);
      return at;
    } catch (e) {
      log('阿里刷新 token 异常 ' + (e as Error).message);
      return '';
    }
  }

  private static async aliShareToken(shareId: string, at: string, pwd: string): Promise<string> {
    const body: string = '{"share_id":"' + shareId + '","share_pwd":"' + pwd + '"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/v2/share_link/get_share_token',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      if (r.code !== 200) {
        log('阿里 share_token ' + r.code.toString() + ' ' + r.body.slice(0, 140));
        return '';
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      return d === null ? '' : strOf(d, 'share_token');
    } catch (e) {
      log('阿里 share_token 异常 ' + (e as Error).message);
      return '';
    }
  }

  private static async aliList(shareId: string, parent: string, st: string,
    at: string): Promise<Object[]> {
    const body: string = '{"share_id":"' + shareId + '","parent_file_id":"' + parent +
      '","limit":100,"order_by":"name","order_direction":"ASC","fields":"*"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/list',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliShareHdr(at, st));
      if (r.code !== 200) {
        log('阿里列目录 ' + r.code.toString() + ' ' + r.body.slice(0, 140));
        return [];
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      return arrOf(d, 'items');
    } catch (e) {
      log('阿里列目录异常 ' + (e as Error).message);
      return [];
    }
  }

  /** 读分享目录；根目录只有一个文件夹时进一层（和夸克一样，别信 file_type） */
  private static async aliOpen(shareId: string, st: string, at: string): Promise<CloudFile[]> {
    let parent: string = 'root';
    let items: Object[] = [];
    for (let depth = 0; depth < 3; depth++) {
      items = await NetDiskResolver.aliList(shareId, parent, st, at);
      if (items.length !== 1) {
        break;
      }
      const only: Record<string, Object> | null = asRec(items[0]);
      if (only === null || strOf(only, 'type') !== 'folder') {
        break;
      }
      const next: string = strOf(only, 'file_id');
      if (next.length === 0) {
        break;
      }
      parent = next;
    }
    const out: CloudFile[] = [];
    for (const it of items) {
      const o: Record<string, Object> | null = asRec(it);
      if (o === null) {
        continue;
      }
      const name: string = strOf(o, 'name');
      const f = new CloudFile();
      f.fid = strOf(o, 'file_id');
      f.name = name;
      f.drive = strOf(o, 'drive_id');
      f.size = numOf(o, 'size', 0);
      f.video = strOf(o, 'type') === 'file' && VID_RE.test(name);
      out.push(f);
    }
    return out;
  }

  /** 比对用的基名：小写、去扩展名、去末尾的 (1)、去空格与连字符 */
  private static aliBaseName(n: string): string {
    let s: string = n.toLowerCase();
    const dot: number = s.lastIndexOf('.');
    if (dot > 0) {
      s = s.substring(0, dot);
    }
    s = s.replace(/\s*\(\d+\)$/, '');
    s = s.replace(/[\s\-_]+/g, '');
    return s;
  }

  /** 自己网盘里按名字查同名文件：转存前用它避免每次播放都多一份几 G 的副本 */
  private static async aliFindMine(name: string, size: number, at: string): Promise<string> {
    if (NetDiskResolver.aliDrive.length === 0) {
      await NetDiskResolver.aliAuth(true);
    }
    if (NetDiskResolver.aliDrive.length === 0 || name.length === 0) {
      return '';
    }
    // query 本身是 `name = "xxx"`，整串还要再 stringify 一次才是一个合法的 JSON 字符串值
    const q: string = 'name = ' + JSON.stringify(name);
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","query":' +
      JSON.stringify(q) + ',"limit":100}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/search',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      if (r.code !== 200) {
        log('阿里查重 ' + r.code.toString() + ' ' + r.body.slice(0, 140));
      } else {
        const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
        const items: Object[] = arrOf(d, 'items');
        for (const it of items) {
          const o: Record<string, Object> | null = asRec(it);
          if (o === null || strOf(o, 'type') !== 'file') {
            continue;
          }
          // 同名不同片很常见，大小也得对得上（差 1KB 内算同一份）
          const sz: number = numOf(o, 'size', 0);
          if (size > 0 && Math.abs(sz - size) > 1024) {
            continue;
          }
          const fid: string = strOf(o, 'file_id');
          if (fid.length > 0) {
            log('阿里已有副本，跳过转存：' + name);
            return fid;
          }
        }
      }
    } catch (e) {
      log('阿里查重异常 ' + (e as Error).message);
    }
    // auto_rename 会把副本改名成「xxx(1).ts」，而 search 只认精确名，搜不到它。
    // 所以再列一次根目录，按「基名 + 大小」认：多一次请求，换「绝不重复转存」。
    return await NetDiskResolver.aliFindInRoot(name, size, at);
  }

  /** 根目录和转存目录都要看：副本可能被 auto_rename 改过名，search 认不出 */
  private static async aliFindInRoot(name: string, size: number, at: string): Promise<string> {
    const inRoot: string = await NetDiskResolver.aliFindInDir('root', name, size, at);
    if (inRoot.length > 0) {
      return inRoot;
    }
    const dir: string = await NetDiskResolver.aliDir(at);
    if (dir.length === 0) {
      return '';
    }
    return await NetDiskResolver.aliFindInDir(dir, name, size, at);
  }

  private static async aliFindInDir(parent: string, name: string, size: number,
    at: string): Promise<string> {
    const want: string = NetDiskResolver.aliBaseName(name);
    if (want.length === 0) {
      return '';
    }
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","parent_file_id":"' + parent +
      '","limit":100,"order_by":"created_at","order_direction":"DESC","fields":"*"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/list',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      if (r.code !== 200) {
        return '';
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      const items: Object[] = arrOf(d, 'items');
      for (const it of items) {
        const o: Record<string, Object> | null = asRec(it);
        if (o === null || strOf(o, 'type') !== 'file') {
          continue;
        }
        if (NetDiskResolver.aliBaseName(strOf(o, 'name')) !== want) {
          continue;
        }
        const sz: number = numOf(o, 'size', 0);
        if (size > 0 && Math.abs(sz - size) > 1024) {
          continue;
        }
        const fid: string = strOf(o, 'file_id');
        if (fid.length > 0) {
          log('阿里已有副本（改名过），跳过转存：' + strOf(o, 'name'));
          return fid;
        }
      }
      return '';
    } catch (e) {
      log('阿里列根目录异常 ' + (e as Error).message);
      return '';
    }
  }

  private static async aliCopy(f: CloudFile, shareId: string, st: string,
    at: string): Promise<string> {
    NetDiskResolver.failWhy = '';
    const dir: string = await NetDiskResolver.aliDir(at);
    const parent: string = dir.length > 0 ? dir : 'root';
    const body: string = '{"requests":[{"body":{"drive_id":"' + f.drive + '","file_id":"' + f.fid +
      '","to_drive_id":"' + NetDiskResolver.aliDrive + '","to_parent_file_id":"' + parent + '"' +
      ',"auto_rename":true,"share_id":"' + shareId + '"},' +
      '"headers":{"Content-Type":"application/json"},"id":"1","method":"POST","url":"/file/copy"}]' +
      ',"resource":"file"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/batch', body,
        '', ALI_UA, ALI_HOME, NetDiskResolver.aliShareHdr(at, st));
      if (r.code !== 200) {
        log('阿里转存 ' + r.code.toString() + ' ' + r.body.slice(0, 200));
        return '';
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      const resp: Object[] = arrOf(d, 'responses');
      if (resp.length === 0) {
        return '';
      }
      const first: Record<string, Object> | null = asRec(resp[0]);
      const b: Record<string, Object> | null = objOf(first, 'body');
      const fid: string = strOf(b, 'file_id');
      if (fid.length === 0) {
        // 阿里把失败原因塞在 200 响应的 responses[0].body 里，外层 code 仍是 200。
        // 不拆这层就只看到「转存 ok -> 空」，用户只能收到一句「换个线路试试」。
        const code: string = strOf(b, 'code');
        const msg: string = strOf(b, 'message');
        log('阿里转存失败 ' + numOf(b, 'status', 0).toString() + ' ' + code + ' ' + msg);
        const sz: string = NetDiskResolver.sizeText(f.size);
        NetDiskResolver.failWhy = /quotaexhausted|capacity|quota|空间/i.test(code + msg)
          ? ('网盘空间不足' + (sz.length > 0 ? '，放不下这个 ' + sz + ' 的文件' : '，放不下这个文件'))
          : ('阿里转存失败：' + (code.length > 0 ? code : msg));
        return '';
      }
      log('阿里转存 ok -> ' + fid);
      return fid;
    } catch (e) {
      log('阿里转存异常 ' + (e as Error).message);
      return '';
    }
  }

  /** 转存落地目录：找得到就复用，找不到就建一个 */
  private static async aliDir(at: string): Promise<string> {
    if (NetDiskResolver.aliDirId.length > 0) {
      return NetDiskResolver.aliDirId;
    }
    if (NetDiskResolver.aliDrive.length === 0) {
      await NetDiskResolver.aliAuth(true);
    }
    if (NetDiskResolver.aliDrive.length === 0) {
      return '';
    }
    const found: string = await NetDiskResolver.aliDirFind(at);
    if (found.length > 0) {
      NetDiskResolver.aliDirId = found;
      return found;
    }
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","parent_file_id":"root"' +
      ',"name":"' + ALI_DIR_NAME + '","type":"folder","check_name_mode":"refuse"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/create',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      // 新建成功是 201 不是 200
      if (r.code === 200 || r.code === 201) {
        const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
        const fid: string = strOf(d, 'file_id');
        if (fid.length > 0) {
          NetDiskResolver.aliDirId = fid;
          return fid;
        }
      } else {
        // 重名被拒（上次建好了只是没记住）：再找一次
        log('阿里建目录 ' + r.code.toString() + ' ' + r.body.slice(0, 140));
        const again: string = await NetDiskResolver.aliDirFind(at);
        NetDiskResolver.aliDirId = again;
        return again;
      }
    } catch (e) {
      log('阿里建目录异常 ' + (e as Error).message);
    }
    return '';
  }

  private static async aliDirFind(at: string): Promise<string> {
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","parent_file_id":"root"' +
      ',"limit":100,"order_by":"name","order_direction":"ASC","fields":"*"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/list',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      if (r.code !== 200) {
        return '';
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      for (const it of arrOf(d, 'items')) {
        const o: Record<string, Object> | null = asRec(it);
        if (o === null || strOf(o, 'type') !== 'folder' || strOf(o, 'name') !== ALI_DIR_NAME) {
          continue;
        }
        const fid: string = strOf(o, 'file_id');
        if (fid.length > 0) {
          return fid;
        }
      }
    } catch (e) {
      log('阿里找目录异常 ' + (e as Error).message);
    }
    return '';
  }

  /**
   * 转存目录的容量守护：超上限就删最早转存的（进回收站，能找回）。
   *
   * 不清理的话每播一部片就多一份几 G 的副本，迟早占满。
   * 规则：总大小 > 20GB 或条目 > 8 个，从最旧的开始删到回落为止。
   * 正在播的那份和 1 小时内刚转存的都跳过 —— 播到一半删了分片会 404。
   * 清理是附加动作，任何一步失败都直接返回，不挡播放。
   */
  private static async aliPrune(at: string, keep: string): Promise<void> {
    const now: number = Date.now();
    // 10 分钟内只跑一次：播放页频繁进出时不必每次列目录
    if (now - NetDiskResolver.aliPruneAt < 10 * 60 * 1000) {
      return;
    }
    NetDiskResolver.aliPruneAt = now;
    const dir: string = await NetDiskResolver.aliDir(at);
    if (dir.length === 0) {
      return;
    }
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","parent_file_id":"' + dir +
      '","limit":100,"order_by":"created_at","order_direction":"ASC","fields":"*"}';
    const fids: string[] = [];
    const names: string[] = [];
    const sizes: number[] = [];
    const born: number[] = [];
    let total: number = 0;
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/adrive/v2/file/list',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      if (r.code !== 200) {
        return;
      }
      const d: Record<string, Object> | null = asRec(JSON.parse(r.body) as Object);
      for (const it of arrOf(d, 'items')) {
        const o: Record<string, Object> | null = asRec(it);
        if (o === null || strOf(o, 'type') !== 'file') {
          continue;
        }
        const sz: number = numOf(o, 'size', 0);
        total += sz;
        fids.push(strOf(o, 'file_id'));
        names.push(strOf(o, 'name'));
        sizes.push(sz);
        born.push(Date.parse(strOf(o, 'created_at')));
      }
    } catch (e) {
      log('阿里清理列目录异常 ' + (e as Error).message);
      return;
    }
    let count: number = fids.length;
    if (total <= ALI_CAP && count <= ALI_MAX_FILES) {
      return;
    }
    let removed: number = 0;
    for (let i = 0; i < fids.length; i++) {
      if (total <= ALI_CAP && count <= ALI_MAX_FILES) {
        break;
      }
      const t: number = isNaN(born[i]) ? now : born[i];
      if (fids[i] === keep || now - t < ALI_KEEP_MS) {
        continue;
      }
      if (await NetDiskResolver.aliTrash(fids[i], at)) {
        total -= sizes[i];
        count--;
        removed++;
        log('阿里清理 ' + names[i]);
      }
    }
    if (removed > 0) {
      log('阿里清理完成 ' + removed.toString() + ' 个，目录剩 '
        + (total / 1048576).toFixed(0) + 'MB');
    }
  }

  private static async aliTrash(fid: string, at: string): Promise<boolean> {
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","file_id":"' + fid + '"}';
    try {
      const r: NetDiskResp = await NetDiskHttp.postJson(ALI_HOST + '/v2/recyclebin/trash',
        body, '', ALI_UA, ALI_HOME, NetDiskResolver.aliAuthHdr(at));
      return r.code === 200 || r.code === 202 || r.code === 204;
    } catch (e) {
      return false;
    }
  }

  /** 转码地址：FHD / HD / SD，取第一个已经转好的 */
  private static bestTranscode(body: string): string {
    const d: Record<string, Object> | null = asRec(JSON.parse(body) as Object);
    const info: Record<string, Object> | null = objOf(d, 'video_preview_play_info');
    const list: Object[] = arrOf(info, 'live_transcoding_task_list');
    const got: Map<string, string> = new Map<string, string>();
    for (const it of list) {
      const o: Record<string, Object> | null = asRec(it);
      if (o === null) {
        continue;
      }
      const u: string = strOf(o, 'url');
      if (u.length > 0) {
        got.set(strOf(o, 'template_id'), u);
      }
    }
    const want: string[] = ['FHD', 'HD', 'SD'];
    for (const w of want) {
      const u: string | undefined = got.get(w);
      if (u !== undefined && u.length > 0) {
        return u;
      }
    }
    return '';
  }

  /** 取转码 m3u8。刚转存的文件可能还在转，轮询几次 */
  private static async aliPlayUrl(fid: string, at: string): Promise<string> {
    if (NetDiskResolver.aliDrive.length === 0) {
      await NetDiskResolver.aliAuth(true);
    }
    if (NetDiskResolver.aliDrive.length === 0) {
      return '';
    }
    const body: string = '{"drive_id":"' + NetDiskResolver.aliDrive + '","file_id":"' + fid +
      '","category":"live_transcoding","template_id":"","url_expire_sec":14400}';
    for (let i = 0; i < 3; i++) {
      try {
        const r: NetDiskResp = await NetDiskHttp.postJson(
          ALI_HOST + '/v2/file/get_video_preview_play_info', body, '', ALI_UA, ALI_HOME,
          NetDiskResolver.aliAuthHdr(at));
        if (r.code !== 200) {
          log('阿里取播放地址 ' + r.code.toString() + ' ' + r.body.slice(0, 160));
        } else {
          const url: string = NetDiskResolver.bestTranscode(r.body);
          if (url.length > 0) {
            return url;
          }
        }
      } catch (e) {
        log('阿里取播放地址异常 ' + (e as Error).message);
      }
      await NetDiskResolver.sleep(1500);
    }
    return '';
  }

  private static async ali(pageUrl: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const shareId: string = NetDiskResolver.aliShareId(pageUrl);
    if (shareId.length === 0) {
      out.err = '不是有效的阿里云盘分享链接';
      return out;
    }
    const pwd: string = NetDiskResolver.aliPwd(pageUrl);
    let at: string = await NetDiskResolver.aliAuth(false);
    if (at.length === 0) {
      out.err = '阿里云盘未登录，先在设置里扫码登录';
      return out;
    }
    let st: string = await NetDiskResolver.aliShareToken(shareId, at, pwd);
    if (st.length === 0) {
      // access_token 过期时服务端只说 not login：刷新后重试一次
      at = await NetDiskResolver.aliAuth(true);
      if (at.length === 0) {
        out.err = '阿里云盘登录已失效，去设置里重新扫码';
        return out;
      }
      st = await NetDiskResolver.aliShareToken(shareId, at, pwd);
    }
    if (st.length === 0) {
      out.err = '这条分享打不开，可能已失效';
      return out;
    }
    const files: CloudFile[] = await NetDiskResolver.aliOpen(shareId, st, at);
    if (files.length === 0) {
      out.err = '这条分享打不开，可能已失效';
      return out;
    }
    const vids: CloudFile[] = [];
    for (const f of files) {
      if (f.video) {
        vids.push(f);
      }
    }
    if (vids.length === 0) {
      let dump: string = '';
      for (const f of files) {
        dump += f.name + ' ';
      }
      log('阿里分享目录 ' + files.length.toString() + ' 项：' + dump.slice(0, 300));
      out.err = '分享里没找到视频文件';
      return out;
    }
    // 与 expand 同序：文件名排序后取第 pick 个
    vids.sort((a: CloudFile, b: CloudFile) => {
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
    const pick: number = NetDiskResolver.pickIndex(pageUrl);
    const chosen: CloudFile = vids[pick < vids.length ? pick : 0];
    log('阿里取 ' + chosen.name + ' (' + chosen.size.toString() + 'B)');

    let fid: string = await NetDiskResolver.aliFindMine(chosen.name, chosen.size, at);
    if (fid.length === 0) {
      fid = await NetDiskResolver.aliCopy(chosen, shareId, st, at);
    }
    if (fid.length === 0) {
      out.err = NetDiskResolver.failWhy.length > 0
        ? NetDiskResolver.failWhy : '转存失败，换个线路试试';
      return out;
    }
    const url: string = await NetDiskResolver.aliPlayUrl(fid, at);
    if (url.length === 0) {
      out.err = '这个文件阿里还不能转码，换个线路试试';
      return out;
    }
    // 转码 CDN 不校验 Referer / Cookie，交给播放器直连就行
    out.url = url;
    // 目录容量守护：不 await，播放不等它
    NetDiskResolver.aliPrune(at, fid).catch(() => {});
    log('阿里直链就绪：' + chosen.name);
    return out;
  }

  private static async aliVideos(pageUrl: string): Promise<string[]> {
    const shareId: string = NetDiskResolver.aliShareId(pageUrl);
    if (shareId.length === 0) {
      return [];
    }
    const at: string = await NetDiskResolver.aliAuth(false);
    if (at.length === 0) {
      return [];
    }
    const st: string = await NetDiskResolver.aliShareToken(shareId, at, NetDiskResolver.aliPwd(pageUrl));
    if (st.length === 0) {
      return [];
    }
    const files: CloudFile[] = await NetDiskResolver.aliOpen(shareId, st, at);
    const names: string[] = [];
    for (const f of files) {
      if (f.video) {
        names.push(f.name);
      }
    }
    names.sort();
    return names;
  }

  // ---------- 百度网盘 ----------
  //
  // 和夸克完全不同构，接口是「网页版 pan.baidu.com」那一套：
  //   share/wxlist 列分享目录 → share/transfer 转存 → api/filemetas 取 dlink。
  // 两个必须照做的细节：
  //   1) 所有请求的 UA 必须是 `netdisk;pan.baidu.com`，换浏览器 UA 会 403；
  //   2) seckey 是 URL-safe base64，要先把 -_~ 换回 +/= 再用，直接原样传会签名错。

  /** 分享目录里的一项 */
  private static async bdGet(url: string, ck: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.get(url, ck, BD_UA, BD_HOST + '/');
      return asRec(JSON.parse(r.body) as Object);
    } catch (e) {
      return null;
    }
  }

  private static async bdPost(url: string, form: string, ck: string,
    referer: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.postForm(url, form, ck, BD_UA, referer);
      return asRec(JSON.parse(r.body) as Object);
    } catch (e) {
      return null;
    }
  }

  /** bdstoken 从登录态接口取；页面上那个会过期 */
  private static async bdToken(ck: string): Promise<string> {
    const r: Record<string, Object> | null = await NetDiskResolver.bdGet(
      BD_HOST + '/api/loginStatus?clienttype=0&app_id=250528&web=1', ck);
    if (r === null || numOf(r, 'errno', -1) !== 0) {
      return '';
    }
    return strOf(objOf(r, 'login_info'), 'bdstoken');
  }

  private static bdSurl(u: string): string {
    const m: RegExpMatchArray | null = u.match(/[?&]surl=([A-Za-z0-9_\-]+)/);
    if (m !== null) {
      return m[1];
    }
    const m2: RegExpMatchArray | null = u.match(/pan\.baidu\.com\/s\/1([A-Za-z0-9_\-]+)/);
    return m2 === null ? '' : m2[1];
  }

  private static bdPwd(u: string): string {
    const m: RegExpMatchArray | null = u.match(/[?&]pwd=([A-Za-z0-9]{4})/);
    return m === null ? '' : m[1];
  }

  /** 自己网盘某个目录的文件列表 */
  private static async bdDir(dir: string, ck: string, token: string): Promise<Object[]> {
    const r: Record<string, Object> | null = await NetDiskResolver.bdGet(
      BD_HOST + '/api/list?dir=' + encodeURIComponent(dir) +
      '&order=time&desc=1&web=1&app_id=250528&bdstoken=' + token +
      '&channel=chunlei&clienttype=0&page=1&num=100', ck);
    return arrOf(r, 'list');
  }

  /** 按名字在导入目录里找已有副本 */
  private static async bdFindCopy(name: string, ck: string, token: string): Promise<string> {
    const list: Object[] = await NetDiskResolver.bdDir(BD_DIR, ck, token);
    for (const it of list) {
      const o = asRec(it);
      if (textOf(o, 'server_filename') === name) {
        return textOf(o, 'path');
      }
    }
    return '';
  }

  /** 冲掉导入目录里的旧片（保留当前片），删进回收站即释放容量 */
  private static async bdRecycle(keep: string, ck: string, token: string): Promise<void> {
    const list: Object[] = await NetDiskResolver.bdDir(BD_DIR, ck, token);
    const victims: string[] = [];
    for (const it of list) {
      const o = asRec(it);
      const name: string = textOf(o, 'server_filename');
      const p: string = textOf(o, 'path');
      if (name === keep || p.length === 0) {
        continue;
      }
      victims.push(p);
    }
    if (victims.length === 0) {
      return;
    }
    const body: string = '["' + victims.join('","') + '"]';
    const r: Record<string, Object> | null = await NetDiskResolver.bdPost(
      BD_HOST + '/api/filemanager/operate?opera=delete&channel=chunlei&web=1&app_id=250528' +
      '&clienttype=0&bdstoken=' + token,
      'filelist=' + encodeURIComponent(body), ck, BD_HOST + '/disk/main');
    if (r !== null && numOf(r, 'errno', -1) === 0) {
      log('百度已清理 ' + victims.length + ' 个旧副本');
      await NetDiskResolver.sleep(600);
    }
  }

  /** 分享链 → 直链 */
  private static async baidu(pageUrl: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const surl: string = NetDiskResolver.bdSurl(pageUrl);
    if (surl.length === 0) {
      out.err = '不是有效的分享链接';
      return out;
    }
    const pwd: string = NetDiskResolver.bdPwd(pageUrl);
    const ck: string = NetDiskLogin.cookieOf('baidu');
    if (ck.indexOf('BDUSS') < 0) {
      out.err = '百度网盘未登录，先在设置里扫码登录';
      return out;
    }
    const token: string = await NetDiskResolver.bdToken(ck);
    if (token.length === 0) {
      out.err = '百度登录已失效，重新扫码登录';
      return out;
    }

    // 1) 分享目录。分集地址带 tvbox_dir 时直接读那一层，
    //    否则根目录只有一个文件夹就进一层（分享方习惯把整部剧套在一个文件夹里）
    const data: Record<string, Object> | null = await NetDiskResolver.bdWxData(surl, pwd, '', ck);
    if (data === null) {
      out.err = '这条分享打不开，可能已失效';
      return out;
    }
    // shareid / seckey / uk 是转存必填，就在这份响应里，顺手留下，别为了它们再查一次。
    // uk 少传的直接后果是 errno=2「参数错误」，看着像接口变了，其实只是少了 from。
    const shareid: string = textOf(data, 'shareid');
    const uk: string = textOf(data, 'uk');
    // URL-safe base64 换回标准 base64，签名才算得对
    const seckey: string = textOf(data, 'seckey').split('-').join('+')
      .split('~').join('=').split('_').join('/');
    let list: Object[] = arrOf(data, 'list');
    const dirM: RegExpMatchArray | null = pageUrl.match(/#tvbox_dir=([^&\s]+)/);
    if (dirM !== null) {
      const dir: string = decodeURIComponent(dirM[1]);
      const sub: Record<string, Object> | null = await NetDiskResolver.bdWxData(surl, pwd, dir, ck);
      if (sub === null) {
        out.err = '百度分享目录读取失败';
        return out;
      }
      list = arrOf(sub, 'list');
    } else if (list.length === 1) {
      const only = asRec(list[0]);
      if (isDirOf(only)) {
        const path: string = textOf(only, 'path');
        const sub: Record<string, Object> | null = await NetDiskResolver.bdWxData(surl, pwd, path, ck);
        if (sub !== null) {
          log('百度分享是文件夹，进一层：' + path);
          list = arrOf(sub, 'list');
        }
      }
    }

    // 2) 挑视频：与 expand 同序（按文件名排序后取第 N 个）
    const vids: Record<string, Object>[] = [];
    for (const it of list) {
      const o = asRec(it);
      if (o === null || isDirOf(o)) {
        continue;
      }
      if (!VID_RE.test(textOf(o, 'server_filename'))) {
        continue;
      }
      vids.push(o);
    }
    if (vids.length === 0) {
      out.err = '分享里没找到视频文件';
      return out;
    }
    vids.sort((a: Record<string, Object>, b: Record<string, Object>) => {
      const na: string = textOf(a, 'server_filename');
      const nb: string = textOf(b, 'server_filename');
      return na < nb ? -1 : (na > nb ? 1 : 0);
    });
    const wantFid: RegExpMatchArray | null = pageUrl.match(/#tvbox_fid=([0-9A-Za-z]+)/);
    let picked: Record<string, Object> = vids[0];
    if (wantFid !== null) {
      for (const v of vids) {
        if (textOf(v, 'fs_id') === wantFid[1]) {
          picked = v;
          break;
        }
      }
    } else {
      const idx: number = NetDiskResolver.pickIndex(pageUrl);
      picked = idx < vids.length ? vids[idx] : vids[0];
    }
    const fsid: string = textOf(picked, 'fs_id');
    const name: string = textOf(picked, 'server_filename');
    log('百度取：' + name);
    if (fsid.length === 0) {
      out.err = '分享里没找到视频文件';
      return out;
    }

    // 3) 已有副本直接复用，省一次几个 G 的转存
    let toPath: string = await NetDiskResolver.bdFindCopy(name, ck, token);
    if (toPath.length > 0) {
      log('百度已有副本，跳过转存');
      return NetDiskResolver.bdPlay(toPath, name, ck);
    }

    // 4) 建目录 + 转存
    await NetDiskResolver.bdRecycle(name, ck, token);
    await NetDiskResolver.bdPost(
      BD_HOST + '/api/create?a=commit&channel=chunlei&web=1&app_id=250528&bdstoken=' + token +
      '&clienttype=0',
      'path=' + encodeURIComponent(BD_DIR) + '&isdir=1&block_list=[]', ck, BD_HOST + '/disk/home');
    const tr: Record<string, Object> | null = await NetDiskResolver.bdPost(
      BD_HOST + '/share/transfer?shareid=' + shareid + '&from=' + uk +
      '&ondup=overwrite&async=1&channel=chunlei&web=1&app_id=250528&bdstoken=' + token +
      '&clienttype=0&sekey=' + encodeURIComponent(seckey),
      'fsidlist=' + encodeURIComponent('[' + fsid + ']') +
      '&path=' + encodeURIComponent(BD_DIR), ck, BD_HOST + '/disk/home');
    if (tr === null || numOf(tr, 'errno', -1) !== 0) {
      const code: number = numOf(tr, 'errno', -1);
      out.err = code === 12 ? '百度网盘空间不足'
        : (code === -33 ? '百度网盘文件数超限' : '百度转存失败(' + code + ')');
      log('百度转存失败 code=' + code + ' ' + strOf(tr, 'show_msg'));
      return out;
    }
    toPath = textOf(asRec(arrOf(objOf(tr, 'extra'), 'list')[0]), 'to');
    if (toPath.length === 0) {
      toPath = textOf(asRec(arrOf(objOf(tr, 'duplicated'), 'list')[0]), 'path');
    }
    // 异步转存时落地路径可能还没返回，列目录兜一下
    for (let i = 0; i < 6 && toPath.length === 0; i++) {
      await NetDiskResolver.sleep(800);
      toPath = await NetDiskResolver.bdFindCopy(name, ck, token);
    }
    if (toPath.length === 0) {
      out.err = '百度转存后找不到文件，稍后重试';
      return out;
    }
    log('百度转存完成：' + toPath);
    return NetDiskResolver.bdPlay(toPath, name, ck);
  }

  /**
   * wxlist 的 data 段：list / shareid / seckey 都在里面。
   * 列目录也好、转存也好都走这一个入口，省得为取 shareid 再查一遍。
   */
  private static async bdWxData(surl: string, pwd: string, dir: string,
    ck: string): Promise<Record<string, Object> | null> {
    const form: string = 'shorturl=' + encodeURIComponent('1' + surl) +
      '&dir=' + encodeURIComponent(dir) +
      '&root=' + (dir.length === 0 ? '1' : '0') +
      '&pwd=' + encodeURIComponent(pwd) + '&page=1&num=100&order=time';
    const r: Record<string, Object> | null = await NetDiskResolver.bdPost(
      BD_HOST + '/share/wxlist?channel=weixin&version=2.2.2&clienttype=25&web=1',
      form, ck, BD_HOST + '/disk/home');
    if (r === null || numOf(r, 'errno', -1) !== 0) {
      if (r !== null) {
        const eno: number = numOf(r, 'errno', -1);
        log('百度 wxlist errno=' + eno + ' ' + strOf(r, 'show_msg'));
        // -130 是分享链接本身不存在（百度分享页直接回「链接不存在」），105 是链接错误。
        // 这两种留着也没救，翻成人话让上层判成死线路，别让用户白点一次「点击加载」。
        if (eno === -130 || eno === 105) {
          NetDiskResolver.lastShareErr = '分享链接已失效';
        }
      }
      return null;
    }
    return objOf(r, 'data');
  }

  private static async bdPlay(path: string, name: string, ck: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const target: string = encodeURIComponent('["' + path + '"]');
    const r: Record<string, Object> | null = await NetDiskResolver.bdGet(
      BD_HOST + '/api/filemetas?target=' + target + '&dlink=1&web=1&app_id=250528' +
      '&channel=chunlei&clienttype=0', ck);
    if (r === null || numOf(r, 'errno', -1) !== 0) {
      out.err = '百度取播放地址失败';
      log('百度 filemetas errno=' + numOf(r, 'errno', -1) + ' ' + strOf(r, 'errmsg'));
      return out;
    }
    let dlink: string = '';
    for (const it of arrOf(r, 'info')) {
      const u: string = textOf(asRec(it), 'dlink');
      if (u.length > 0) {
        dlink = u;
        break;
      }
    }
    if (dlink.length === 0) {
      out.err = '百度没返回播放地址';
      return out;
    }
    const hdr: Record<string, string> = {};
    hdr['User-Agent'] = BD_UA;
    hdr['Cookie'] = ck;
    hdr['Referer'] = BD_HOST + '/';
    out.url = dlink;
    out.headers = hdr;
    log('百度直链就绪：' + name);
    return out;
  }

  /** 摊开分享里的视频名（与 baidu() 同序），用于把一条分享拆成分集 */
  private static async baiduVideos(pageUrl: string): Promise<string[]> {
    const surl: string = NetDiskResolver.bdSurl(pageUrl);
    if (surl.length === 0) {
      return [];
    }
    const ck: string = NetDiskLogin.cookieOf('baidu');
    if (ck.indexOf('BDUSS') < 0) {
      return [];
    }
    const pwd: string = NetDiskResolver.bdPwd(pageUrl);
    NetDiskResolver.lastShareErr = '';
    const data: Record<string, Object> | null = await NetDiskResolver.bdWxData(surl, pwd, '', ck);
    if (data === null) {
      // 带原因抛出去，上层才能分辨「分享已死」和「网络抽风」：
      // 死线路直接从列表里去掉，网络失败保留成「点击加载」。
      if (NetDiskResolver.lastShareErr.length > 0) {
        throw new Error(NetDiskResolver.lastShareErr);
      }
      return [];
    }
    let list: Object[] = arrOf(data, 'list');
    if (list.length === 1) {
      const only = asRec(list[0]);
      if (isDirOf(only)) {
        const sub: Record<string, Object> | null = await NetDiskResolver.bdWxData(surl, pwd,
          textOf(only, 'path'), ck);
        if (sub !== null) {
          list = arrOf(sub, 'list');
        }
      }
    }
    const names: string[] = [];
    for (const it of list) {
      const o = asRec(it);
      if (o === null || isDirOf(o)) {
        continue;
      }
      const n: string = textOf(o, 'server_filename');
      if (VID_RE.test(n)) {
        names.push(n);
      }
    }
    names.sort();
    return names;
  }

  // ---------- 115 网盘 ----------

  /**
   * 115 的 id 是 19 位（3576362123158095708），超过 JS 安全整数范围，
   * JSON.parse 会把它变成 3576362123158096000 —— 尾数被抹掉，拿去请求就是
   * 「文件不存在」。所以解析前先把这些字段的大数字包成字符串。
   * 站点接口那边同一个坑（见 HttpUtil.guardBigIds）。
   */
  private static p115Json(body: string): Record<string, Object> | null {
    try {
      const safe: string = body.replace(/"(cid|fid|pid|rp)"\s*:\s*(\d{16,})/g, '"$1":"$2"');
      return asRec(JSON.parse(safe) as Object);
    } catch (e) {
      log('115 JSON 解析失败 ' + (e as Error).message);
      return null;
    }
  }

  private static async p115Get(path: string,
    ck: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.get(P115_HOST + path, ck, P115_UA, P115_HOME);
      return NetDiskResolver.p115Json(r.body);
    } catch (e) {
      log('115 GET 失败 ' + path.slice(0, 60) + ' ' + (e as Error).message);
      return null;
    }
  }

  private static async p115Post(path: string, form: string,
    ck: string): Promise<Record<string, Object> | null> {
    try {
      const r: NetDiskResp = await NetDiskHttp.postForm(P115_HOST + path, form, ck,
        P115_UA, P115_HOME);
      return NetDiskResolver.p115Json(r.body);
    } catch (e) {
      log('115 POST 失败 ' + path.slice(0, 60) + ' ' + (e as Error).message);
      return null;
    }
  }

  /** 把 115 的错误翻成给用户看的一句话；清空 failWhy 表示这次没错 */
  private static p115Why(r: Record<string, Object> | null, what: string): string {
    const errno: number = numOf(r, 'errno', -1);
    const msg: string = strOf(r, 'error');
    log('115 ' + what + ' 失败 errno=' + errno + ' ' + msg);
    if (errno === P115_FROZEN || msg.indexOf('冻结') >= 0) {
      return '115 网盘空间已满，先清理网盘文件或扩容';
    }
    if (/空间不足|容量不足/.test(msg)) {
      return '115 网盘放不下这个文件';
    }
    return msg.length > 0 ? '115 ' + msg : '';
  }

  private static p115Code(u: string): string {
    const m: RegExpMatchArray | null = u.match(/(?:115cdn\.com|115\.com)\/s\/([0-9a-zA-Z]+)/i);
    return m === null ? '' : m[1];
  }

  private static p115Pwd(u: string): string {
    const m: RegExpMatchArray | null = u.match(/[?&](?:password|pwd)=([0-9a-zA-Z]+)/i);
    return m === null ? '' : m[1];
  }

  /** 读一层分享目录（匿名也能读，snaplist 里目录只有 cid、文件才有 fid） */
  private static async p115Snap(code: string, pwd: string, cid: string,
    ck: string): Promise<Object[]> {
    const path: string = '/share/snap?share_code=' + encodeURIComponent(code) +
      '&receive_code=' + encodeURIComponent(pwd) + '&offset=0&limit=100' +
      (cid.length > 0 ? '&cid=' + cid : '');
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get(path, ck);
    if (r === null || !boolOf(r, 'state')) {
      NetDiskResolver.lastShareErr = NetDiskResolver.p115Why(r, '读分享');
      return [];
    }
    return arrOf(objOf(r, 'data'), 'list');
  }

  private static async p115Collect(code: string, pwd: string, cid: string, ck: string,
    depth: number, out: CloudFile[]): Promise<void> {
    if (depth > 3 || out.length >= 400) {
      return;
    }
    const list: Object[] = await NetDiskResolver.p115Snap(code, pwd, cid, ck);
    const dirs: string[] = [];
    let vids: number = 0;
    for (const it of list) {
      const o = asRec(it);
      if (o === null) {
        continue;
      }
      const fid: string = textOf(o, 'fid');
      if (fid.length === 0) {
        // 目录项：115 用 cid 标自己，没有 fid
        const sub: string = textOf(o, 'cid');
        if (sub.length > 0) {
          dirs.push(sub);
        }
        continue;
      }
      const name: string = textOf(o, 'n');
      if (!VID_RE.test(name)) {
        continue;
      }
      const f = new CloudFile();
      f.fid = fid;
      f.name = name;
      f.size = numOf(o, 's', 0);
      f.video = true;
      out.push(f);
      vids++;
    }
    // 与夸克一致：这一层已经有视频就到此为止，没有再下钻
    if (vids > 0 || dirs.length === 0 || dirs.length > 6) {
      return;
    }
    for (const d of dirs) {
      await NetDiskResolver.p115Collect(code, pwd, d, ck, depth + 1, out);
    }
  }

  private static async p115Root(ck: string): Promise<Object[]> {
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get(
      '/files?aid=1&cid=0&offset=0&show_dir=1&limit=200&format=json', ck);
    return arrOf(r, 'data');
  }

  /** 剩余空间（字节）；读不到返回 -1（按未知处理，不拦） */
  private static async p115Remain(ck: string): Promise<number> {
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get('/user/space', ck);
    const data: Record<string, Object> | null = objOf(r, 'data');
    const remain: Record<string, Object> | null = objOf(data, 'all_remain');
    if (remain === null) {
      return -1;
    }
    if (typeof remain['size'] !== 'number') {
      return -1;
    }
    return remain['size'] as number;
  }

  private static gb(bytes: number): string {
    return (bytes / 1073741824).toFixed(1) + 'GB';
  }

  /** 转存落地目录（固定名、根目录下），没有就建一个 */
  private static async p115Dir(ck: string): Promise<string> {
    const byName = (list: Object[]): string => {
      for (const it of list) {
        const o = asRec(it);
        if (strOf(o, 'n') === P115_DIR) {
          return textOf(o, 'cid');
        }
      }
      return '';
    };
    const hit: string = byName(await NetDiskResolver.p115Root(ck));
    if (hit.length > 0) {
      return hit;
    }
    const r: Record<string, Object> | null = await NetDiskResolver.p115Post('/files/add',
      'pid=0&cname=' + encodeURIComponent(P115_DIR), ck);
    const cid: string = textOf(r, 'cid');
    if (cid.length > 0) {
      log('115 建缓存目录 cid=' + cid);
      return cid;
    }
    // 「该目录名称已存在」多半是上一次建成功了但没读到，再列一次
    const again: string = byName(await NetDiskResolver.p115Root(ck));
    if (again.length > 0) {
      return again;
    }
    NetDiskResolver.p115Why(r, '建目录');
    return '';
  }

  /** 在缓存目录里找同一份文件（名字 + 大小都对上才算） */
  private static async p115Find(dir: string, name: string, size: number,
    ck: string): Promise<CloudFile | null> {
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get(
      '/files?aid=1&cid=' + dir + '&offset=0&show_dir=1&limit=200&format=json', ck);
    for (const it of arrOf(r, 'data')) {
      const o = asRec(it);
      if (strOf(o, 'n') !== name) {
        continue;
      }
      const pc: string = strOf(o, 'pc');
      if (pc.length === 0) {
        continue;
      }
      const sz: number = numOf(o, 's', 0);
      // 同名不同片很常见（不同压制组同名文件），大小对不上就不认
      if (size > 0 && sz > 0 && sz !== size) {
        continue;
      }
      const f = new CloudFile();
      f.fid = textOf(o, 'fid');
      f.name = name;
      f.size = sz;
      f.pc = pc;
      f.video = true;
      return f;
    }
    return null;
  }

  private static async p115Receive(code: string, pwd: string, dir: string, fid: string,
    ck: string): Promise<boolean> {
    const form: string = 'cid=' + dir + '&share_code=' + encodeURIComponent(code) +
      '&receive_code=' + encodeURIComponent(pwd) + '&file_id=' + fid;
    const r: Record<string, Object> | null = await NetDiskResolver.p115Post('/share/receive',
      form, ck);
    if (r === null) {
      return false;
    }
    if (boolOf(r, 'state')) {
      return true;
    }
    // 同一个分享反复收会返回这个，说明副本已经在目录里了，当成功处理
    if (numOf(r, 'errno', -1) === 4200045) {
      return true;
    }
    const why: string = NetDiskResolver.p115Why(r, '转存');
    NetDiskResolver.failWhy = why;
    return false;
  }

  /**
   * 取播放地址。
   *
   * 115 没有能直接播的原文件直链（官方那个要 RSA 加密请求体），但有一组转码 m3u8：
   * files/video 会返回各画质的 m3u8 地址（视频没转过码时它顺手就推一次），
   * m3u8 里的分片链锁 UA、可反复打开，正好交给播放器按需取。
   */
  private static async p115Play(f: CloudFile, ck: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get(
      '/files/video?pickcode=' + encodeURIComponent(f.pc) + '&local=0', ck);
    if (r === null || !boolOf(r, 'state')) {
      const why: string = NetDiskResolver.p115Why(r, '取播放地址');
      out.err = why.length > 0 ? why : '115 取播放地址失败';
      return out;
    }
    const data: Record<string, Object> | null = objOf(r, 'data');
    let best: string = '';
    let bestH: number = -1;
    for (const it of arrOf(data, 'video_url')) {
      const o = asRec(it);
      const url: string = strOf(o, 'url');
      const h: number = numOf(o, 'height', 0);
      if (url.length > 0 && h > bestH) {
        best = url;
        bestH = h;
      }
    }
    if (best.length === 0) {
      // 极少数情况只给源文件下载链（local=1 那条），有就用
      best = strOf(data, 'download_url');
    }
    if (best.length === 0) {
      out.err = '115 还在转码，等一会再点一次';
      log('115 video_url 为空：' + JSON.stringify(data).slice(0, 200));
      return out;
    }
    const hdr: Record<string, string> = {};
    hdr['User-Agent'] = P115_UA;
    hdr['Cookie'] = ck;
    hdr['Referer'] = P115_HOME;
    out.url = best;
    out.headers = hdr;
    out.stream = true;
    log('115 直链就绪 ' + bestH + 'p：' + f.name);
    return out;
  }

  /** 缓存目录只留最近几个副本，旧的删掉（账号空间紧张，别越攒越多） */
  private static async p115Prune(dir: string, keep: string, ck: string): Promise<void> {
    const r: Record<string, Object> | null = await NetDiskResolver.p115Get(
      '/files?aid=1&cid=' + dir + '&offset=0&show_dir=1&limit=200&format=json', ck);
    const items: Record<string, Object>[] = [];
    for (const it of arrOf(r, 'data')) {
      const o = asRec(it);
      if (o !== null) {
        items.push(o);
      }
    }
    if (items.length <= P115_MAX) {
      return;
    }
    items.sort((a: Record<string, Object>, b: Record<string, Object>) => {
      return numOf(a, 't', 0) - numOf(b, 't', 0);
    });
    const now: number = Date.now();
    const victims: string[] = [];
    for (const o of items) {
      if (items.length - victims.length <= P115_MAX) {
        break;
      }
      if (strOf(o, 'n') === keep) {
        continue;
      }
      const t: number = numOf(o, 't', 0) * 1000;
      if (t > 0 && now - t < P115_KEEP_MS) {
        continue;
      }
      const fid: string = textOf(o, 'fid');
      if (fid.length > 0) {
        victims.push(fid);
      }
    }
    if (victims.length === 0) {
      return;
    }
    const del: Record<string, Object> | null = await NetDiskResolver.p115Post('/rb/delete',
      'fid=' + victims.join(','), ck);
    log('115 清理 ' + victims.length + ' 个旧副本 state=' + boolOf(del, 'state'));
  }

  /** 分享链 → 转存 → pickcode → 转码 m3u8 */
  private static async p115(pageUrl: string): Promise<NetDiskPlay> {
    const out = new NetDiskPlay();
    const code: string = NetDiskResolver.p115Code(pageUrl);
    if (code.length === 0) {
      out.err = '不是有效的分享链接';
      return out;
    }
    const ck: string = NetDiskLogin.cookieOf('115');
    if (ck.indexOf('SEID=') < 0 && ck.indexOf('KID=') < 0) {
      out.err = '115 网盘未登录，先到「账号登录」里扫码';
      return out;
    }
    const pwd: string = NetDiskResolver.p115Pwd(pageUrl);
    NetDiskResolver.lastShareErr = '';
    NetDiskResolver.failWhy = '';
    const files: CloudFile[] = [];
    await NetDiskResolver.p115Collect(code, pwd, '', ck, 0, files);
    if (files.length === 0) {
      const why: string = NetDiskResolver.lastShareErr;
      out.err = why.length > 0 ? why : '这条分享打不开，可能已失效';
      return out;
    }
    const cleaned: CloudFile[] = NetDiskResolver.cleanVideos(files);
    const pick: number = NetDiskResolver.pickIndex(pageUrl);
    const idx: number = pick < cleaned.length ? pick : 0;
    const chosen: CloudFile = cleaned[idx];
    log('115 取第 ' + (idx + 1) + '/' + cleaned.length + ' 个：' + chosen.name);

    // 空间不够就别转了：115 转存能成功，但取播放地址会被拒
    // （账号超额时统一回 errno 990043「账号空间已冻结」），
    // 先自己算一遍，能给一句「放不下多大文件」比接口原话有用
    const remain: number = await NetDiskResolver.p115Remain(ck);
    if (remain >= 0 && chosen.size > 0 && chosen.size > remain) {
      out.err = '115 网盘只剩 ' + NetDiskResolver.gb(remain) + '，放不下 ' +
        NetDiskResolver.gb(chosen.size) + ' 的文件';
      return out;
    }

    const dir: string = await NetDiskResolver.p115Dir(ck);
    if (dir.length === 0) {
      out.err = NetDiskResolver.failWhy.length > 0 ? NetDiskResolver.failWhy
        : '115 建缓存目录失败';
      return out;
    }
    let hit: CloudFile | null = await NetDiskResolver.p115Find(dir, chosen.name, chosen.size, ck);
    if (hit !== null) {
      log('115 已有副本，跳过转存');
    } else {
      const ok: boolean = await NetDiskResolver.p115Receive(code, pwd, dir, chosen.fid, ck);
      if (!ok) {
        out.err = NetDiskResolver.failWhy.length > 0 ? NetDiskResolver.failWhy
          : '115 转存失败，稍后重试';
        return out;
      }
      // 转存是异步入库，目录要轮询一会才看得到
      for (let i = 0; i < 8 && hit === null; i++) {
        await NetDiskResolver.sleep(600);
        hit = await NetDiskResolver.p115Find(dir, chosen.name, chosen.size, ck);
      }
    }
    if (hit === null) {
      out.err = '115 转存后找不到文件，稍后重试';
      return out;
    }
    const got: NetDiskPlay = await NetDiskResolver.p115Play(hit, ck);
    if (got.url.length > 0) {
      NetDiskResolver.p115Prune(dir, hit.name, ck).catch(() => {
        // 清理是顺手做的，失败不影响播放
      });
    }
    return got;
  }

  /** 摊开分享里的视频名（与 p115 同序），把一条分享拆成分集 */
  private static async p115Videos(pageUrl: string): Promise<string[]> {
    const code: string = NetDiskResolver.p115Code(pageUrl);
    if (code.length === 0) {
      return [];
    }
    const ck: string = NetDiskLogin.cookieOf('115');
    const pwd: string = NetDiskResolver.p115Pwd(pageUrl);
    NetDiskResolver.lastShareErr = '';
    const files: CloudFile[] = [];
    await NetDiskResolver.p115Collect(code, pwd, '', ck, 0, files);
    if (files.length === 0) {
      if (NetDiskResolver.lastShareErr.length > 0) {
        throw new Error(NetDiskResolver.lastShareErr);
      }
      return [];
    }
    const names: string[] = [];
    for (const f of NetDiskResolver.cleanVideos(files)) {
      names.push(f.name);
    }
    return names;
  }
}

/** 分享目录里的一项 */
class CloudFile {
  fid: string = '';
  name: string = '';
  /** 115：取播放地址用的提取码（pickcode），转存后在目录列表里 */
  pc: string = '';
  /** 转存要用的 share_fid_token，一次性 */
  token: string = '';
  video: boolean = false;
  /** 所在目录，转存时一起带上 */
  pdir: string = '0';
  stoken: string = '';
  /** 阿里：文件在分享者网盘里的 drive_id，转存时 body.drive_id 必须填它 */
  drive: string = '';
  /** 字节数：查重时同名还不够，大小也要对得上（同名不同片的很常见） */
  size: number = 0;
}
