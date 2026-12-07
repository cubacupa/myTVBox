import { TvBoxConfig, SiteCfg, RepoCfg, LiveCfg } from '../model/TvBoxModels';
import { GuardSite, SiteDrop } from './GuardSite';

/**
 * 全局运行态。
 *
 * 点播与直播是**两份可以来自不同配置地址**的源：
 *   - 点播：configUrl / configName / cfg（sites + parses）
 *   - 直播：liveUrl / liveName / lives
 * 直播源默认「跟点播源同一份配置」（liveUrl 为空时 lives 取 cfg.lives）；
 * 用户在设置里单独载入过直播地址，就用自己那份。这样某个接口点播废了、
 * 但里面的直播能用（或者反过来）时，两边各自换，不会互相拖累。
 */
export class AppState {
  static configUrl: string = '';
  // 当前接口的自定义名字（用户自己起，或从域名推出来），用于区分多份配置
  static configName: string = '';
  static repoName: string = '';
  static cfg: TvBoxConfig = new TvBoxConfig();
  // 多仓的仓库列表：解析结果直接放内存，页面不再经过"落盘 → 读回 → 再解析"，
  // 少两道可能静默失败的环节（文件写入失败时列表会空白）。
  static repos: RepoCfg[] = [];
  static currentSite: SiteCfg | null = null;
  /**
   * 番剧站（type=9 Kazumi 规则站）当前选中的那一个。
   *
   * 番剧是独立链路：站点集合和点播完全不同（规则站按番剧建条目），
   * 所以当前站也单独记一份，不能和 currentSite 混用——否则在番剧页切站
   * 会把点播页的站点也换掉，或者反过来点播页回落到一个没有分类的规则站。
   */
  static bgmSite: SiteCfg | null = null;
  /**
   * 番剧站池：从任何一次载入过的配置里吸出来的 type=9 站点，单独落盘
   * （tvbox_bgm_sites.json，见 BgmSiteStore）。
   *
   * 番剧站不能只从「当前点播配置」里取——换点播源、或者把带规则站的配置
   * 设成直播源，都会让番剧站凭空消失。两条链路各管各的。
   */
  static bgmPool: SiteCfg[] = [];
  /**
   * 被用户删掉的番剧站 id（BgmSiteStore.idOf 的结果）。
   * 池子是按「载入配置就吸收」维护的，光从池里删一次，下次载入同一份配置又会长回来；
   * 记一份墓碑，absorb 和下面 bgmSites() 的兜底都跳过它们，删才是真删。
   */
  static bgmGone: string[] = [];
  static loaded: boolean = false;
  static err: string = '';

  // ---- 直播源（可与点播源不同地址） ----
  static liveUrl: string = '';
  static liveName: string = '';
  static lives: LiveCfg[] = [];

  /**
   * 可直接请求的采集站（type 0 / 1，api 是 http）。
   *
   * type 3 / 4 一律排除，且**不做放宽兜底**：老版本在"一个可用站点都没有"时
   * 会把所有 http 站点都放出来，结果设置页里列一堆类型 3 的站点、点哪一个都报
   * spider 不可用。现在只列真能跑的，过滤掉多少由设置页明确告知。
   */
  static usableSites(): SiteCfg[] {
    const out: SiteCfg[] = [];
    for (const s of AppState.cfg.sites) {
      if (AppState.isUsable(s)) {
        out.push(s);
      }
    }
    return out;
  }

  /**
   * 点播站：可用的采集站（type 0/1 + 已适配的 guard 站），**不含番剧站**。
   *
   * type=9 规则站只有「按关键词搜索 / 按 id 取详情」，没有苹果CMS 的分类树，
   * 塞进点播页会多出一个只有「最新更新」一类的站，纯属干扰。
   * 点播页、资源站列表、资源站体检都用这个。
   */
  static vodSites(): SiteCfg[] {
    const out: SiteCfg[] = [];
    for (const s of AppState.usableSites()) {
      if (s.type !== 9) {
        out.push(s);
      }
    }
    return out;
  }

  /** 番剧站：只有 type=9 的 Kazumi 规则站（番剧页、番剧站列表用这个） */
  static bgmSites(): SiteCfg[] {
    const out: SiteCfg[] = [];
    for (const s of AppState.bgmPool) {
      if (s.type === 9 && AppState.isUsable(s)) {
        out.push(s);
      }
    }
    if (out.length > 0) {
      return out;
    }
    // 池子还空着（老版本升级上来第一次启动，盘上还没这个文件）→
    // 先用当前配置里的规则站兜一次，applyText 会顺手把它们吸进池子。
    // 被用户删过的（墓碑里有）不能再从这里冒出来。
    for (const s of AppState.usableSites()) {
      if (s.type === 9 && !AppState.isBgmGone(s)) {
        out.push(s);
      }
    }
    return out;
  }

  /**
   * 番剧站的身份：api 归一化，没有 api 时退回 key。
   * BgmSiteStore.idOf 与此一致——墓碑是按这个 id 记的，两边算法必须相同。
   */
  static bgmIdOf(s: SiteCfg): string {
    let api: string = (s.api ?? '').trim().toLowerCase();
    while (api.length > 0 && api.charAt(api.length - 1) === '/') {
      api = api.substring(0, api.length - 1);
    }
    if (api.length > 0) {
      return api;
    }
    return (s.key ?? '').trim();
  }

  /** 这个番剧站是不是被用户删过 */
  static isBgmGone(s: SiteCfg): boolean {
    const id: string = AppState.bgmIdOf(s);
    return id.length > 0 && AppState.bgmGone.indexOf(id) >= 0;
  }

  /** 被过滤掉的站点数（type 3/4 或 api 指向脚本），设置页用来给个交代 */
  static droppedSites(): number {
    let n: number = 0;
    for (const s of AppState.cfg.sites) {
      if (!AppState.isUsable(s)) {
        n++;
      }
    }
    return n;
  }

  /**
   * 被过滤的 spider 站（type=3）与原因。
   *
   * 多仓订阅里这类站占绝大多数，「为什么少了这么多站」不该只能靠翻日志回答。
   */
  static droppedGuardList(): SiteDrop[] {
    const out: SiteDrop[] = [];
    for (const s of AppState.cfg.sites) {
      if (s.type !== 3 || AppState.isUsable(s)) {
        continue;
      }
      const d = new SiteDrop();
      d.name = s.name;
      d.api = s.api ?? '';
      d.why = GuardSite.reasonOf(s);
      out.push(d);
    }
    return out;
  }

  /** api 是否是可直接请求的接口（http 接口，或 kazumi 规则站） */
  static isHttpApi(s: SiteCfg): boolean {
    const low = (s.api ?? '').trim().toLowerCase();
    // type=9 是 Kazumi API 规则站：规则 JSON 放在 ext 里，api 只是 kazumi:// 伪协议，
    // 不走 http，SiteApi 会分流到 KazumiRuleApi。别被下面的 http 校验挡掉。
    if (s.type === 9 && low.startsWith('kazumi://')) {
      return true;
    }
    if (!low.startsWith('http')) {
      // csp_xxx 这类是 spider 类名，必须 jar 才能跑
      return false;
    }
    if (low.endsWith('.js') || low.endsWith('.jar') || low.endsWith('.py')) {
      return false;
    }
    return true;
  }

  static isUsable(s: SiteCfg): boolean {
    // type 3 的 guard 类站点（csp_xxx + 加壳插件）跑在 native QuickJS 上，
    // 白名单命中才算可用；其余 type 3 仍然没有运行时，照旧过滤。
    if (s.type === 3) {
      return GuardSite.isGuard(s);
    }
    if (!AppState.isHttpApi(s)) {
      return false;
    }
    // type 0 = XML、1 = JSON 采集接口、9 = Kazumi API 规则站；
    // 4 需要别的 spider 运行时，一律过滤、不展示。
    return s.type === 0 || s.type === 1 || s.type === 9;
  }

  static findSite(key: string): SiteCfg | null {
    for (const s of AppState.cfg.sites) {
      if (s.key === key && !(s.type === 9 && AppState.isBgmGone(s))) {
        return s;
      }
    }
    // 番剧站可能只活在池子里（当前点播配置里没有它），详情页按 key 找站要能找到
    for (const s of AppState.bgmPool) {
      if (s.key === key) {
        return s;
      }
    }
    return null;
  }

  /** 直播源是否用了独立地址（而不是跟点播源同一份配置） */
  static hasOwnLive(): boolean {
    const u: string = (AppState.liveUrl ?? '').trim();
    return u.length > 0 && u !== AppState.configUrl;
  }

  static reset(): void {
    AppState.configUrl = '';
    AppState.configName = '';
    AppState.repoName = '';
    AppState.cfg = new TvBoxConfig();
    AppState.repos = [];
    AppState.currentSite = null;
    AppState.bgmSite = null;
    AppState.liveUrl = '';
    AppState.liveName = '';
    AppState.lives = [];
    AppState.loaded = false;
    AppState.err = '';
  }
}
