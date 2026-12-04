import { common } from '@kit.AbilityKit';
import { FileStore } from './FileStore';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 网盘登录态与 cookie jar。
 *
 * Android 版靠 WebView 的进程级 CookieManager 存凭证，鸿蒙没有这个东西，
 * 所以这里自己维护一份：每个盘一条 cookie 串，落在沙箱文件里，重启不丢。
 *
 * 判定登录态看两样：cookie 里的关键字段（百度 BDUSS、夸克 __pus…），
 * 以及扫码成功后落的标记位。标记位只决定「要不要拦用户去登录」，
 * 真正调接口时用的还是 cookie 串，别把它当凭证。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_PAN';
/** 登录态与 cookie 一起存，省一次文件读写 */
const F_STATE: string = 'tvbox_netdisk.json';

function log(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

export class NetDiskDisk {
  key: string;
  name: string;
  /** 官网首页，登录页回跳和 cookie 作用域都按它算 */
  home: string;
  /** cookie 里出现任意一个就算已登录 */
  markers: string[];

  constructor(key: string, name: string, home: string, markers: string[]) {
    this.key = key;
    this.name = name;
    this.home = home;
    this.markers = markers;
  }
}

export class NetDiskLogin {
  private static ctx: common.Context | null = null;
  private static loaded: boolean = false;
  private static logged: Map<string, boolean> = new Map<string, boolean>();
  private static jars: Map<string, string> = new Map<string, string>();

  static readonly DISKS: NetDiskDisk[] = [
    new NetDiskDisk('quark', '夸克网盘', 'https://pan.quark.cn/', ['__puus', '__pus']),
    new NetDiskDisk('uc', 'UC 网盘', 'https://drive.uc.cn/', ['__puus', '__pus']),
    new NetDiskDisk('ali', '阿里云盘', 'https://www.alipan.com/', ['access_token', 'refresh_token']),
    new NetDiskDisk('baidu', '百度网盘', 'https://pan.baidu.com/', ['BDUSS']),
    new NetDiskDisk('115', '115 网盘', 'https://115.com/', ['SEID', 'KID']),
    new NetDiskDisk('xunlei', '迅雷网盘', 'https://pan.xunlei.com/', ['refresh_token'])
  ];

  static init(ctx: common.Context): void {
    if (NetDiskLogin.loaded) {
      return;
    }
    NetDiskLogin.ctx = ctx;
    NetDiskLogin.load();
    NetDiskLogin.loaded = true;
  }

  private static load(): void {
    const ctx: common.Context | null = NetDiskLogin.ctx;
    if (ctx === null) {
      return;
    }
    const text: string = FileStore.readText(ctx, F_STATE);
    if (text.length === 0) {
      return;
    }
    try {
      const root = JSON.parse(text) as Record<string, Object>;
      const lg = root['logged'];
      if (lg !== undefined && lg !== null) {
        const m = lg as Record<string, boolean>;
        for (const k of Object.keys(m)) {
          NetDiskLogin.logged.set(k, m[k] === true);
        }
      }
      const ck = root['cookies'];
      if (ck !== undefined && ck !== null) {
        const m = ck as Record<string, string>;
        for (const k of Object.keys(m)) {
          const v: string = m[k];
          if (typeof v === 'string' && v.length > 0) {
            NetDiskLogin.jars.set(k, v);
          }
        }
      }
      log('登录态载入：' + NetDiskLogin.jars.size + ' 个盘有凭证');
    } catch (e) {
      log('登录态文件损坏，忽略');
    }
  }

  private static save(): void {
    const ctx: common.Context | null = NetDiskLogin.ctx;
    if (ctx === null) {
      return;
    }
    const loggedObj: Record<string, boolean> = {};
    NetDiskLogin.logged.forEach((v: boolean, k: string) => {
      loggedObj[k] = v;
    });
    const jarObj: Record<string, string> = {};
    NetDiskLogin.jars.forEach((v: string, k: string) => {
      jarObj[k] = v;
    });
    const root: Record<string, Object> = {
      'logged': loggedObj as Object,
      'cookies': jarObj as Object
    };
    FileStore.writeText(ctx, F_STATE, JSON.stringify(root));
  }

  static diskOf(key: string): NetDiskDisk | null {
    for (const d of NetDiskLogin.DISKS) {
      if (d.key === key) {
        return d;
      }
    }
    return null;
  }

  static matches(disk: NetDiskDisk, blob: string): boolean {
    for (const m of disk.markers) {
      if (blob.indexOf(m) >= 0) {
        return true;
      }
    }
    return false;
  }

  static isLoggedIn(key: string): boolean {
    if (NetDiskLogin.logged.get(key) === true) {
      return true;
    }
    const disk: NetDiskDisk | null = NetDiskLogin.diskOf(key);
    if (disk === null) {
      return false;
    }
    const jar: string = NetDiskLogin.jars.get(key) ?? '';
    return jar.length > 0 && NetDiskLogin.matches(disk, jar);
  }

  static cookieOf(key: string): string {
    return NetDiskLogin.jars.get(key) ?? '';
  }

  /** 扫码成功后把凭证并进 jar 并落盘 */
  static saveCookies(key: string, ck: string): void {
    if (ck.length === 0) {
      return;
    }
    const old: string = NetDiskLogin.jars.get(key) ?? '';
    NetDiskLogin.jars.set(key, NetDiskLogin.mergeCookies(old, ck));
    NetDiskLogin.logged.set(key, true);
    NetDiskLogin.save();
    log(key + ' 已登录');
  }

  /** 同名覆盖，其余保留 */
  private static mergeCookies(oldCk: string, newCk: string): string {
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

  static markLoggedIn(key: string): void {
    NetDiskLogin.logged.set(key, true);
    NetDiskLogin.save();
  }

  /** 退出登录：凭证与标记位一起清掉 */
  static clear(key: string): void {
    NetDiskLogin.jars.delete(key);
    NetDiskLogin.logged.set(key, false);
    NetDiskLogin.save();
    log(key + ' 已退出');
  }

  static loggedCount(): number {
    let n = 0;
    for (const d of NetDiskLogin.DISKS) {
      if (NetDiskLogin.isLoggedIn(d.key)) {
        n++;
      }
    }
    return n;
  }

  /** 分享链属于哪家盘，返回 key；认不出返回空串 */
  static keyOfShare(url: string): string {
    const u: string = url.toLowerCase();
    if (u.indexOf('pan.quark.cn/s/') >= 0) {
      return 'quark';
    }
    if (u.indexOf('drive.uc.cn/s/') >= 0) {
      return 'uc';
    }
    if (u.indexOf('pan.baidu.com/s/') >= 0 || u.indexOf('pan.baidu.com/share/init') >= 0 ||
      u.indexOf('pan.baidu.com/wap/init') >= 0) {
      return 'baidu';
    }
    if (u.indexOf('pan.xunlei.com/s/') >= 0) {
      return 'xunlei';
    }
    if (u.indexOf('alipan.com/s/') >= 0 || u.indexOf('aliyundrive.com/s/') >= 0) {
      return 'ali';
    }
    if (/(?:^|\/\/)(?:115cdn\.com|115\.com)\/s\//.test(u)) {
      return '115';
    }
    return '';
  }
}
