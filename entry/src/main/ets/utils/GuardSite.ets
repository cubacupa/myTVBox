import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { SiteCfg } from '../model/TvBoxModels';
import { guardNative, GuardBootResult } from './GuardNative';
import { guardWarn } from './GuardLog';
import { FileStore } from './FileStore';

/** 解出来的站点规则：rule 是可直接喂给 __drpy.init 的代码 */
export interface GuardRule {
  origin: string;
  rule: string;
}

/** 被过滤的站点 + 原因（设置页「站点诊断」） */
export class SiteDrop {
  name: string = '';
  api: string = '';
  why: string = '';
}

/** 规则落盘缓存的信封 */
interface RuleCacheFile {
  o: string;
  r: string;
}

/** pan 类站点的配置（喂给 drpy-wex-pan-adapter.cjs） */
interface PanExtJson {
  site: string[];
}

interface PanCfgJson {
  adapter: string;
  origin: string;
  defaultHost: string;
  siteKey: string;
  ext: PanExtJson;
  userAgent: string;
}

/** App 类站点（app99 / appsx）喂给 fty 适配器的配置，ext 原样透传 */
interface AppCfgJson {
  adapter: string;
  origin: string;
  defaultHost: string;
  siteKey: string;
  ext: Object;
  userAgent: string;
}

/**
 * Guard 类站点识别与规则缓存。
 *
 * 站点在订阅里的形状是 type=3、api=csp_xxx、jar/spider 指向加壳插件地址。
 * 这类站过去在 AppState.isUsable 里被一刀切过滤（没有 JVM），现在改为：
 * 白名单命中且有插件地址 → 放行，运行时由 GuardNative（native QuickJS）静态解出 DRPY 规则。
 * 白名单外的一律保持原样过滤，绝不加载任何 so。
 */
export class GuardSite {
  /** 解包器版本：改了 catpaw 下的提取器脚本就加一版，让旧的规则缓存自动失效 */
  private static readonly RULE_VER: string = '1';
  /**
   * 网盘类（pan）适配器版本：pan 规则是把 drpy-wex-pan-adapter.cjs 整段塞进缓存文件的，
   * 改那个文件必须加这一版，否则设备上一直命中旧规则（改了像没改）。
   * 单独一档，不去动 RULE_VER —— 那个一加，所有 wex 站点的规则缓存都要重新解包。
   */
  private static readonly PAN_VER: string = '2';
  private static readonly ADAPTERS: Record<string, string> = {
    'csp_dm84guard': 'dm84-v1',
    'csp_dm84': 'dm84-v1',
    'csp_aueteguard': 'auete-v1',
    'csp_auete': 'auete-v1',
    'csp_bttwooguard': 'bttwoo-v1',
    'csp_bttwoo': 'bttwoo-v1',
    'csp_appgzguard': 'appgz-v1',
    'csp_appgz': 'appgz-v1',
    'csp_t4guard': 't4-v1',
    'csp_t4': 't4-v1',
    'csp_appttguard': 'apptt-v1',
    'csp_apptt': 'apptt-v1',
    'csp_fyguard': 'fy-v1',
    'csp_fy': 'fy-v1',
    'csp_jpysguard': 'jpys-v1',
    'csp_jpys': 'jpys-v1',
    'csp_jpjguard': 'jpj-v1',
    'csp_jpj': 'jpj-v1',
    'csp_nmyswvguard': 'nmyswv-v1',
    'csp_nmyswv': 'nmyswv-v1',
    'csp_hmysguard': 'hmys-v1',
    'csp_hmys': 'hmys-v1',
    'csp_app99guard': 'app99-v1',
    'csp_app99': 'app99-v1',
    'csp_appsxguard': 'appsx-v1',
    'csp_appsx': 'appsx-v1',
    'csp_newczguard': 'newcz-v1',
    'csp_newcz': 'newcz-v1',
    'csp_libvioguard': 'libvio-v1',
    'csp_libvio': 'libvio-v1',
    'csp_ygpguard': 'ygp-v1',
    'csp_ygp': 'ygp-v1',
    'csp_kanqiuguard': 'kanqiu-v1',
    'csp_kanqiu': 'kanqiu-v1',
    'csp_doubaoguard': 'doubao-v1',
    'csp_doubao': 'doubao-v1',
    'csp_livegzguard': 'livegz-v1',
    'csp_livegz': 'livegz-v1',
    'csp_allliveguard': 'alllive-v1',
    'csp_alllive': 'alllive-v1',
    'csp_tingshu275guard': 'tingshu275-v1',
    'csp_tingshu275': 'tingshu275-v1',
    'csp_yuetingguard': 'yueting-v1',
    'csp_yueting': 'yueting-v1',
    'csp_seedhubguard': 'seedhub-v1',
    'csp_seedhub': 'seedhub-v1',
    'csp_s_zpsguard': 'szps-v1',
    'csp_s_zps': 'szps-v1',
    'csp_ypansoguard': 'ypanso-v1',
    'csp_ypanso': 'ypanso-v1',
    'csp_bpansoguard': 'bpanso-v1',
    'csp_bpanso': 'bpanso-v1',
    'csp_kkssguard': 'kkss-v1',
    'csp_kkss': 'kkss-v1',
    'csp_uussguard': 'uuss-v1',
    'csp_uuss': 'uuss-v1',
    'csp_wexappv7guard': 'wexappv7-v1',
    'csp_wexappv7': 'wexappv7-v1',
    'csp_wexaiguaziguard': 'wexguazi-v1',
    'csp_wexaiguazi': 'wexguazi-v1',
    'csp_wexaidubokuguard': 'wexduboku-v1',
    'csp_wexaiduboku': 'wexduboku-v1',
    'csp_wexaiwencaiguard': 'wexwencai-v1',
    'csp_wexaiwencai': 'wexwencai-v1',
    'csp_wexfengye4kguard': 'wexfengye-v1',
    'csp_wexfengye4k': 'wexfengye-v1',
    'csp_wexaifengyeguard': 'wexfengye-v1',
    'csp_wexaifengye': 'wexfengye-v1',
    'csp_wexaijianpianguard': 'wexjianpian-v1',
    'csp_wexaijianpian': 'wexjianpian-v1',
    'csp_wexaijuxiafanguard': 'wexjuxiafan-v1',
    'csp_wexaijuxiafan': 'wexjuxiafan-v1',
    'csp_wexaireboguard': 'wexrebo-v1',
    'csp_wexairebo': 'wexrebo-v1',
    'csp_wexaiboboguard': 'wexbobo-v1',
    'csp_wexaibobo': 'wexbobo-v1',
    'csp_wexaiikanbotguard': 'wexikanbot-v1',
    'csp_wexaiikanbot': 'wexikanbot-v1',
    'csp_ainewikanbotguard': 'wexikanbot-v1',
    'csp_ainewikanbot': 'wexikanbot-v1',
    'csp_wexaiyiysguard': 'wexyiys-v1',
    'csp_wexaiyiys': 'wexyiys-v1',
    'csp_ainewyiysguard': 'wexyiys-v1',
    'csp_ainewyiys': 'wexyiys-v1',
    'csp_wexaihanxiaoquanguard': 'wexhanxiaoquan-v1',
    'csp_wexaihanxiaoquan': 'wexhanxiaoquan-v1',
    'csp_ainewduoduoguard': 'wexduoduo-v1',
    'csp_ainewduoduo': 'wexduoduo-v1',
    'csp_ainewhubanguard': 'wexhuban-v1',
    'csp_ainewhuban': 'wexhuban-v1',
    'csp_ainewkuaiyingguard': 'wexkuaiying-v1',
    'csp_ainewkuaiying': 'wexkuaiying-v1',
    'csp_ainewlabiguard': 'wexlabi-v1',
    'csp_ainewlabi': 'wexlabi-v1',
    'csp_ainewmuouguard': 'wexmuou-v1',
    'csp_ainewmuou': 'wexmuou-v1',
    'csp_ainewshandianguard': 'wexshandian-v1',
    'csp_ainewshandian': 'wexshandian-v1',
    'csp_ainewxiaopanguard': 'wexxiaopan-v1',
    'csp_ainewxiaopan': 'wexxiaopan-v1',
    'csp_ainewzhizhenguard': 'wexzhizhen-v1',
    'csp_ainewzhizhen': 'wexzhizhen-v1',
    'csp_ainewwoggguard': 'wexwogg-v1',
    'csp_ainewwogg': 'wexwogg-v1',
    'csp_ainewhuajuanguard': 'wexhuajuan-v1',
    'csp_ainewhuajuan': 'wexhuajuan-v1',
    'csp_ainewjutouguard': 'wexjutou-v1',
    'csp_ainewjutou': 'wexjutou-v1',
    'csp_ainewzhinan4kguard': 'wexzhinan-v1',
    'csp_ainewzhinan4k': 'wexzhinan-v1',
    'csp_ainewwoniu4kguard': 'wexwoniu-v1',
    'csp_ainewwoniu4k': 'wexwoniu-v1',
    'csp_ainewpiankuguard': 'wexpianku-v1',
    'csp_ainewpianku': 'wexpianku-v1',
    'csp_aiqwmkvguard': 'wexqiwei-v1',
    'csp_aiqwmkv': 'wexqiwei-v1',
    'csp_ainewyidong4kguard': 'wexyidong-v1',
    'csp_ainewyidong4k': 'wexyidong-v1',
    'csp_soaiaipansoguard': 'wexaipanso-v1',
    'csp_soaiaipanso': 'wexaipanso-v1',
    'csp_soaihaiyinguard': 'wexhaiyin-v1',
    'csp_soaihaiyin': 'wexhaiyin-v1',
    'csp_soaiquanpanguard': 'wexquanpan-v1',
    'csp_soaiquanpan': 'wexquanpan-v1',
    'csp_sokakaguard': 'wexkaka-v1',
    'csp_sokaka': 'wexkaka-v1',
    'csp_jumitvguard': 'jumitv-v1',
    'csp_jumitv': 'jumitv-v1',
    'csp_animeaimoduguard': 'wexmodu-v1',
    'csp_animeaimodu': 'wexmodu-v1',
    'csp_duanjuaihaokanguard': 'wexhaokan-v1',
    'csp_duanjuaihaokan': 'wexhaokan-v1',
    'csp_duanjuaiqimiaoguard': 'wexqimiao-v1',
    'csp_duanjuaiqimiao': 'wexqimiao-v1',
    'csp_musicaikuwoaguard': 'wexkuwoa-v1',
    'csp_musicaikuwoa': 'wexkuwoa-v1',
    'csp_musicaiqingtingguard': 'wexqingting-v1',
    'csp_musicaiqingting': 'wexqingting-v1',
    'csp_sportaiguaziguard': 'wexsportguazi-v1',
    'csp_sportaiguazi': 'wexsportguazi-v1',
    'csp_sportaikafeiguard': 'wexkafei-v1',
    'csp_sportaikafei': 'wexkafei-v1',
    'csp_sportaikanqiutongguard': 'wexkanqiutong-v1',
    'csp_sportaikanqiutong': 'wexkanqiutong-v1',
    'csp_sportaikanqiuguard': 'wexkanqiu-v1',
    'csp_sportaikanqiu': 'wexkanqiu-v1',
    'csp_sportaiwweguard': 'wexwwe-v1',
    'csp_sportaiwwe': 'wexwwe-v1',
  };

  static adapterOf(api: string): string | null {
    const key: string = (api ?? '').trim().toLowerCase();
    const v: string | undefined = GuardSite.ADAPTERS[key];
    return v !== undefined ? v : null;
  }

  /**
   * 配置中心类（父类型）站点。
   *
   * `csp_PanWebShare` 不是一个站点，而是「一组镜像 host + 一个网盘分享类适配器」，
   * 订阅里一个 key 一个（至臻 / 木偶 / 多多 / 快映 / 虎斑），host 全在 `ext.site`。
   * 早先按 api 查适配器表查不到就整条过滤，等于把配置源当片源 —— 拿不到不是没有运行时。
   */
  private static readonly PAN_PARENT_APIS: string[] = ['csp_panwebshare'];

  /** 父类型里的 key → pan 适配器（这些站在 wex 的 20 个 PAN 项里，不是 VOD） */
  private static readonly PAN_KEY_ADAPTERS: Record<string, string> = {
    '至臻': 'wexzhizhen-v1',
    '木偶': 'wexmuou-v1',
    '多多': 'wexduoduo-v1',
    '快映': 'wexkuaiying-v1',
    '虎斑': 'wexhuban-v1',
    '拉比': 'wexlabi-v1'
  };
  private static readonly PAN_KEYS: string[] = ['至臻', '木偶', '多多', '快映', '虎斑', '拉比'];

  private static readonly PAN_UA: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
    'Chrome/140.0.0.0 Safari/537.36';

  /** 拼好的 pan 配置缓存（isGuard 会被列表反复调用，别每次都解析 ext） */
  private static panCache: Map<string, string> = new Map<string, string>();

  private static panAdapterOf(site: SiteCfg): string {
    const api: string = (site.api ?? '').trim().toLowerCase();
    if (!GuardSite.PAN_PARENT_APIS.includes(api)) {
      return '';
    }
    const keys: string[] = GuardSite.PAN_KEYS;
    for (const k of keys) {
      if (site.key === k || (site.name ?? '').indexOf(k) >= 0) {
        return GuardSite.PAN_KEY_ADAPTERS[k];
      }
    }
    return '';
  }

  /** 从 ext.site 取镜像地址；ext 是对象被我们序列化成字符串的，也可能本来就是数组 */
  private static panHosts(site: SiteCfg): string[] {
    const out: string[] = [];
    const txt: string = (site.ext ?? '').trim();
    if (txt.length === 0) {
      return out;
    }
    let obj: Record<string, Object> | null = null;
    try {
      obj = JSON.parse(txt) as Record<string, Object>;
    } catch (e) {
      return out;
    }
    if (obj === null) {
      return out;
    }
    const v: Object | undefined = obj['site'];
    const put = (raw: string): void => {
      const s: string = raw.trim().replace(/\/+$/, '');
      if ((s.startsWith('http://') || s.startsWith('https://')) && !out.includes(s)) {
        out.push(s);
      }
    };
    if (typeof v === 'string') {
      put(v as string);
    } else if (Array.isArray(v)) {
      const arr = v as Object[];
      for (const it of arr) {
        if (typeof it === 'string') {
          put(it as string);
        }
      }
    }
    return out;
  }

  /** pan 类站点的规则配置（JSON）；不是这类站点返回空串 */
  static panCfg(site: SiteCfg): string {
    if (site === null || site.type !== 3) {
      return '';
    }
    const ck: string = site.key + '|' + site.api + '|' + (site.ext ?? '');
    const hit: string | undefined = GuardSite.panCache.get(ck);
    if (hit !== undefined) {
      return hit;
    }
    let out: string = '';
    const adapter: string = GuardSite.panAdapterOf(site);
    const hosts: string[] = adapter.length > 0 ? GuardSite.panHosts(site) : [];
    if (adapter.length > 0 && hosts.length > 0) {
      const box: PanCfgJson = {
        adapter: adapter,
        origin: hosts[0],
        defaultHost: hosts[0],
        siteKey: site.key,
        ext: { site: hosts },
        userAgent: GuardSite.PAN_UA
      };
      out = JSON.stringify(box);
    }
    GuardSite.panCache.set(ck, out);
    return out;
  }

  /**
   * App 类站点：规则完全从订阅的 ext 长出来，不需要插件。
   *
   * 这批 api（csp_App99 / csp_AppSx / csp_ShuangXing）在手里这份订阅里既没有可解的
   * wex/fty 插件、也没有站点自己的 jar —— 但它们的协议参数（host / appkey / ver /
   * path / domain）都写在 ext 里，MarcoMovie 侧对应的是 fty 的 app99-v1 / appsx-v1
   * 两个分支。所以这里不去解包，直接把 ext 拼成适配器配置。
   *
   * 双星（csp_ShuangXing）不是 AppSx，是它自己的类
   * （jar 里 Lcom/github/catvod/spider/ShuangXing;），但用的协议同族：
   * /api.php/getappapi.index/* 与 /api.php/qijiappapi.index/*，头部
   * app-api-verify-time / app-api-verify-sign 一致，所以走 appsx-v1。
   * 这份订阅的「双星」没有 ext，host 只能靠站点的 DNS TXT 发现
   * （swrdsfeiujo25sw.cc → 一串域名），当前那一串都没有 A 记录，因此暂时进不来；
   * 订阅哪天补上 ext.host / ext.domain，这里自动就通了。
   */
  private static readonly DIRECT_APIS: Record<string, string> = {
    'csp_app99': 'app99-v1',
    'csp_app99guard': 'app99-v1',
    'csp_appsx': 'appsx-v1',
    'csp_appsxguard': 'appsx-v1',
    'csp_shuangxing': 'appsx-v1',
    'csp_shuangxingguard': 'appsx-v1'
  };

  /** 明确不做、且原因已确认的 api —— 只为了别再重复研究同一个问题 */
  private static readonly UNSUPPORTED: Record<string, string> = {
    'csp_woshinidie': '橘汁：上游无 woshinidie 适配器，插件是纯 java dex（无 wex/fty 壳）',
    'csp_appdrama': 'AppDrama：/api/proto/v5/drama/* 是 protobuf + RSA/AES，规则引擎没移植',
    'csp_apprj': 'AppRJ：ext 只有 base url，协议未确认',
    'csp_config': '配置中心：不是片源'
  };

  private static warned: Set<string> = new Set<string>();

  private static warnOnce(tag: string, msg: string): void {
    if (GuardSite.warned.has(tag)) {
      return;
    }
    GuardSite.warned.add(tag);
    guardWarn(msg);
  }

  /**
   * App 类站点为什么跑不了（可用返回空串）。
   * appCfg 与「站点诊断」共用这一份判断，避免两边口径不一致。
   */
  static appReason(site: SiteCfg): string {
    const api: string = (site.api ?? '').trim().toLowerCase();
    const adapter: string | undefined = GuardSite.DIRECT_APIS[api];
    if (adapter === undefined) {
      return '';
    }
    const txt: string = (site.ext ?? '').trim();
    if (txt.length === 0) {
      return '没有 ext（这类站要 ext 里的 host 等参数；双星那类还得靠站点自己发现域名）';
    }
    let ext: Object | null = null;
    try {
      ext = JSON.parse(txt) as Object;
    } catch (e) {
      return 'ext 不是合法 JSON';
    }
    if (ext === null || typeof ext !== 'object') {
      return 'ext 不是对象';
    }
    const rec = ext as Record<string, Object>;
    const host: string = String(rec['host'] ?? rec['url'] ?? '').trim();
    const domain: string = String(rec['domain'] ?? '').trim();
    if (host.length === 0 && domain.length === 0) {
      return '缺 host（需要 ext.host 或 ext.domain）';
    }
    if (adapter === 'app99-v1') {
      const k: string = String(rec['key'] ?? rec['aesKey'] ?? '').trim();
      if (k.length === 0) {
        return '响应体是 AES 密文，订阅没给 ext.key';
      }
    }
    return '';
  }

  /** App 类站点的适配器配置（JSON）；不是这类站点、或不满足条件返回空串 */
  static appCfg(site: SiteCfg): string {
    if (site === null || site.type !== 3) {
      return '';
    }
    const api: string = (site.api ?? '').trim().toLowerCase();
    const adapter: string | undefined = GuardSite.DIRECT_APIS[api];
    if (adapter === undefined) {
      return '';
    }
    const why: string = GuardSite.appReason(site);
    if (why.length > 0) {
      GuardSite.warnOnce('app:' + site.key + api, 'app 站点跳过 ' + site.name + '：' + why);
      return '';
    }
    const ext = JSON.parse((site.ext ?? '').trim()) as Object;
    const rec = ext as Record<string, Object>;
    const host: string = String(rec['host'] ?? rec['url'] ?? '').trim().replace(/\/+$/, '');
    // ext 原样带过去：app99 要 appkey/version，appsx 要 ver/path/domain，别在这里挑字段
    const full: AppCfgJson = {
      adapter: adapter,
      origin: host,
      defaultHost: host,
      siteKey: site.key,
      ext: ext,
      userAgent: GuardSite.PAN_UA
    };
    return JSON.stringify(full);
  }

  /**
   * 订阅顶层的插件地址（`spider` 字段）。
   *
   * 多仓配置的站点普遍不写自己的 jar，插件统一在这一层：站点只有
   * `type=3 / api=csp_XXX`，没有 jar。早先只认站点自带的 jar，于是一整份
   * 订阅的站点全被判成「没法跑」而过滤掉。
   */
  private static pluginUrl: string = '';

  static setPluginUrl(u: string): void {
    GuardSite.pluginUrl = (u ?? '').trim();
    // 换订阅就换插件，旧规则不能再命中
    GuardSite.clearCache();
  }

  /** 插件来源：站点自己写的 jar 优先，没有就退回订阅顶层那份 */
  private static pluginOf(site: SiteCfg): string {
    const own: string = (site.jar ?? '').trim();
    return own.length > 0 ? own : GuardSite.pluginUrl;
  }

  /**
   * 订阅里的下载地址常带校验后缀：`xxx.jpg;md5;e6f918...`。
   * 真正能下的是分号前那一段，整串拿去请求会 404。
   */
  private static cleanUrl(u: string): string {
    const s: string = (u ?? '').trim();
    const at: number = s.indexOf(';md5;');
    return at > 0 ? s.substring(0, at) : s;
  }

  static isGuard(site: SiteCfg): boolean {
    if (site === null || site.type !== 3) {
      return false;
    }
    // 配置中心/pan 父类型：host 就在 ext 里，不需要插件
    if (GuardSite.panCfg(site).length > 0) {
      return true;
    }
    // App 类站（app99 / appsx / 双星）：同样只看 ext，够不上就不进列表，
    // 免得点进去才报错。这类站不要再回落到「等插件」那条路 —— 那份插件是 java dex，解不开。
    const api: string = (site.api ?? '').trim().toLowerCase();
    if (GuardSite.DIRECT_APIS[api] !== undefined) {
      return GuardSite.appCfg(site).length > 0;
    }
    if (GuardSite.pluginOf(site).length > 0 && GuardSite.adapterOf(site.api) !== null) {
      return true;
    }
    const why: string | undefined = GuardSite.UNSUPPORTED[api];
    if (why !== undefined) {
      GuardSite.warnOnce('unsupported:' + api, '站点不支持 ' + site.name + '：' + why);
    }
    return false;
  }

  private static cache: Map<string, GuardRule> = new Map<string, GuardRule>();
  private static pending: Map<string, Promise<GuardRule>> = new Map<string, Promise<GuardRule>>();

  private static keyOf(site: SiteCfg): string {
    return site.key + '|' + site.api + '|' + GuardSite.pluginOf(site) + '|' + (site.ext ?? '');
  }

  /** 整文件读取（同步，只在规则构建时调用一次） */
  private static readWhole(path: string): Uint8Array {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const size: number = fs.statSync(path).size;
      const buf: ArrayBuffer = new ArrayBuffer(size);
      let off: number = 0;
      while (off < size) {
        const n: number = fs.readSync(file.fd, buf, { offset: off, length: size - off });
        if (n <= 0) {
          break;
        }
        off += n;
      }
      return new Uint8Array(buf, 0, off);
    } finally {
      fs.closeSync(file);
    }
  }

  private static async fetchArtifact(url: string): Promise<Uint8Array> {
    const s: string = GuardSite.cleanUrl(url);
    // 内置插件：rawfile://xxx.jar
    if (s.startsWith('rawfile://')) {
      return getContext().resourceManager.getRawFileContentSync(s.substring(10));
    }
    // 插件既可能是下载地址，也可能是已经落在本机上的 jar/spider 文件
    const local: string = GuardSite.localPathOf(s);
    if (local.length > 0) {
      if (!fs.accessSync(local)) {
        throw new Error('guard_plugin_missing');
      }
      return GuardSite.readWhole(local);
    }
    const req = http.createHttp();
    const resp = await req.request(s, {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      connectTimeout: 10000,
      readTimeout: 25000
    });
    const code: number = resp.responseCode;
    if (code !== 200 || !(resp.result instanceof ArrayBuffer)) {
      throw new Error('guard_plugin_http_' + code);
    }
    return new Uint8Array(resp.result as ArrayBuffer);
  }

  /**
   * 把站点里写的插件位置解析成本机绝对路径；是网络地址则返回空串。
   * 支持 file://…、/绝对路径、以及相对沙箱的 entry/files/… 。
   */
  private static localPathOf(url: string): string {
    const s: string = url.trim();
    if (s.length === 0) {
      return '';
    }
    if (s.startsWith('http://') || s.startsWith('https://')) {
      return '';
    }
    if (s.startsWith('file://')) {
      return s.substring(7);
    }
    if (s.startsWith('/')) {
      return s;
    }
    return getContext().filesDir + '/' + s;
  }

  /**
   * 取站点的 DRPY 规则。失败返回 null，由调用方静默回落——
   * 不把异常抛到 UI，也不改变其它站点的行为。
   */
  static async ruleOf(site: SiteCfg): Promise<GuardRule | null> {
    if (!GuardSite.isGuard(site)) {
      return null;
    }
    const key: string = GuardSite.keyOf(site);
    const hit: GuardRule | undefined = GuardSite.cache.get(key);
    if (hit !== undefined) {
      return hit;
    }
    let task: Promise<GuardRule> | undefined = GuardSite.pending.get(key);
    if (task === undefined) {
      task = GuardSite.build(site);
      GuardSite.pending.set(key, task);
    }
    try {
      const rule: GuardRule = await task;
      GuardSite.cache.set(key, rule);
      // 规则里的 host/key 会随站点更新，5 分钟后重解一次
      setTimeout(() => { GuardSite.cache.delete(key); }, 5 * 60 * 1000);
      return rule;
    } catch (e) {
      guardWarn('rule build failed: ' + site.name + ' / ' + String((e as Error).message).slice(0, 400));
      return null;
    } finally {
      GuardSite.pending.delete(key);
    }
  }

  private static async build(site: SiteCfg): Promise<GuardRule> {
    const pan: string = GuardSite.panCfg(site);
    if (pan.length > 0) {
      return GuardSite.buildPan(site, pan);
    }
    const app: string = GuardSite.appCfg(site);
    if (app.length > 0) {
      return GuardSite.buildApp(site, app);
    }
    const adapter: string = GuardSite.adapterOf(site.api) ?? '';
    // 只有 t4 / apptt / app99 / appsx 需要订阅里的完整扩展配置
    const needExt: boolean = adapter === 't4-v1' || adapter === 'apptt-v1' ||
      adapter === 'app99-v1' || adapter === 'appsx-v1';
    const ext: string = needExt ? (site.ext ?? '') : '';
    const ctx: common.Context = getContext() as common.Context;
    const name: string = GuardSite.ruleCacheName(site);
    // 解包一次要几十秒（在 QuickJS 里跑 pako 解加壳插件），而规则只由插件文件和
    // 适配器决定，跟本次运行无关。按「插件 md5 + 适配器」落盘，冷启动直接读回来，
    // 省掉一次下载 + 一次解包。
    const cachedTxt: string = FileStore.readText(ctx, name);
    if (cachedTxt.length > 0) {
      try {
        const box = JSON.parse(cachedTxt) as RuleCacheFile;
        if (box !== null && box.r !== undefined && box.r.length > 0) {
          guardWarn('rule cache hit: ' + site.name + ' len=' + box.r.length);
          return { origin: box.o, rule: box.r };
        }
      } catch (e) {
        // 缓存坏了就当没有，下面重新解一次覆盖掉
      }
    }
    const artifact: Uint8Array = await GuardSite.fetchArtifact(GuardSite.pluginOf(site));
    const b64: string = new util.Base64Helper().encodeToStringSync(artifact);
    const t0: number = Date.now();
    const got: GuardBootResult | null = await guardNative.bootstrap(b64, adapter, ext);
    guardWarn('bootstrap ' + adapter + ' in ' + (Date.now() - t0) + 'ms b64=' + b64.length);
    if (got === null) {
      throw new Error('guard_bootstrap_failed');
    }
    if (got.origin === undefined || got.rule === undefined) {
      throw new Error('guard_bootstrap_incomplete');
    }
    const out: GuardRule = { origin: got.origin, rule: got.rule };
    const box: RuleCacheFile = { o: got.origin, r: got.rule };
    FileStore.writeText(ctx, name, JSON.stringify(box));
    return out;
  }

  /** pan 类站点：配置直出规则，不解插件 */
  private static async buildPan(site: SiteCfg, cfgJson: string): Promise<GuardRule> {
    const ctx: common.Context = getContext() as common.Context;
    const name: string = GuardSite.panCacheName(site);
    const cachedTxt: string = FileStore.readText(ctx, name);
    if (cachedTxt.length > 0) {
      try {
        const box = JSON.parse(cachedTxt) as RuleCacheFile;
        if (box !== null && box.r !== undefined && box.r.length > 0) {
          guardWarn('pan rule cache hit: ' + site.name);
          return { origin: box.o, rule: box.r };
        }
      } catch (e) {
        // 缓存坏了重新生成
      }
    }
    const t0: number = Date.now();
    const got: GuardBootResult | null = await guardNative.panRule(cfgJson);
    guardWarn('pan rule ' + site.key + ' in ' + (Date.now() - t0) + 'ms');
    if (got === null || got.origin === undefined || got.rule === undefined) {
      throw new Error('pan_rule_failed');
    }
    const out: GuardRule = { origin: got.origin, rule: got.rule };
    const box: RuleCacheFile = { o: got.origin, r: got.rule };
    FileStore.writeText(ctx, name, JSON.stringify(box));
    return out;
  }

  /** App 类站点：ext 直出规则，和解插件无关 */
  private static async buildApp(site: SiteCfg, cfgJson: string): Promise<GuardRule> {
    const ctx: common.Context = getContext() as common.Context;
    const name: string = GuardSite.appCacheName(site);
    const cachedTxt: string = FileStore.readText(ctx, name);
    if (cachedTxt.length > 0) {
      try {
        const box = JSON.parse(cachedTxt) as RuleCacheFile;
        if (box !== null && box.r !== undefined && box.r.length > 0) {
          guardWarn('app rule cache hit: ' + site.name);
          return { origin: box.o, rule: box.r };
        }
      } catch (e) {
        // 缓存坏了重新生成
      }
    }
    const t0: number = Date.now();
    const got: GuardBootResult | null = await guardNative.appRule(cfgJson);
    guardWarn('app rule ' + site.key + ' in ' + (Date.now() - t0) + 'ms');
    if (got === null || got.origin === undefined || got.rule === undefined) {
      throw new Error('app_rule_failed');
    }
    const out: GuardRule = { origin: got.origin, rule: got.rule };
    const box: RuleCacheFile = { o: got.origin, r: got.rule };
    FileStore.writeText(ctx, name, JSON.stringify(box));
    return out;
  }

  /** App 规则缓存名：站点 key + ext（host/密钥变了要重新生成） */
  private static appCacheName(site: SiteCfg): string {
    const shape: string = GuardSite.hashOf(site.key + '|' + site.api + '|' + (site.ext ?? ''));
    return 'guard_rule_' + GuardSite.RULE_VER + '_app_' + shape + '.json';
  }

  /** pan 规则缓存名：站点 key + ext（host 变了要重新生成）+ 适配器版本 */
  private static panCacheName(site: SiteCfg): string {
    const shape: string = GuardSite.hashOf(site.key + '|' + site.api + '|' + (site.ext ?? ''));
    return 'guard_rule_' + GuardSite.RULE_VER + '_pan' + GuardSite.PAN_VER + '_' + shape + '.json';
  }

  /** 规则缓存文件名：插件 md5（没有则退化成地址哈希）+ 适配器/扩展配置的哈希 */
  private static ruleCacheName(site: SiteCfg): string {
    const raw: string = GuardSite.pluginOf(site);
    let tag: string = '';
    const at: number = raw.indexOf(';md5;');
    if (at > 0) {
      const rest: string = raw.substring(at + 5).trim();
      const semi: number = rest.indexOf(';');
      tag = semi > 0 ? rest.substring(0, semi) : rest;
    }
    if (tag.length === 0) {
      tag = GuardSite.hashOf(GuardSite.cleanUrl(raw));
    }
    const shape: string = GuardSite.hashOf(site.api + '|' + (site.ext ?? ''));
    return 'guard_rule_' + GuardSite.RULE_VER + '_' + tag + '_' + shape + '.json';
  }

  private static hashOf(s: string): string {
    let h: number = 5381;
    for (let i = 0; i < s.length; i++) {
      h = ((h << 5) + h + s.charCodeAt(i)) | 0;
    }
    return (h >>> 0).toString(16);
  }

  /** 站点被过滤的原因（能用返回空串）。设置页的「站点诊断」用这一份。 */
  static reasonOf(site: SiteCfg): string {
    if (site === null) {
      return '';
    }
    if (site.type !== 3) {
      return 'type=' + site.type + '：不是 csp/spider 站';
    }
    if (GuardSite.panCfg(site).length > 0) {
      return '';
    }
    const api: string = (site.api ?? '').trim().toLowerCase();
    if (GuardSite.DIRECT_APIS[api] !== undefined) {
      return GuardSite.appReason(site);
    }
    if (GuardSite.pluginOf(site).length === 0) {
      return '没有插件地址（站点 jar 与订阅顶层 spider 都为空）';
    }
    if (GuardSite.adapterOf(site.api) === null) {
      const why: string | undefined = GuardSite.UNSUPPORTED[api];
      return why !== undefined ? why : ('没有对应适配器：' + (site.api ?? ''));
    }
    return '';
  }

  static clearCache(): void {
    GuardSite.cache.clear();
    GuardSite.pending.clear();
  }
}
