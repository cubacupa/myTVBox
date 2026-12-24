import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppState } from '../utils/AppState';
import { ConfigStore } from '../utils/ConfigStore';
import { SiteApi, VodListResult } from '../utils/SiteApi';
import { SiteCfg } from '../model/TvBoxModels';
import { VodItem } from '../model/VodItem';
import { BangumiApi, BgmDay, BgmItem } from '../utils/BangumiApi';
import { RuleCategory, categoriesFor } from '../utils/RuleCategories';
import { KazumiRule, KazumiRuleApi, KazumiListResult } from '../utils/KazumiRuleApi';
import { FileStore } from '../utils/FileStore';
import { SideNav } from '../components/SideNav';
import { PosterCard } from '../components/PosterCard';
import { PRESS_OPACITY } from '../utils/UiFx';

/**
 * 番剧页。
 *
 * 两个入口（顶栏标签切换，和直播页「收藏｜全部频道」同一套写法），
 * 共用同一份「番剧站」选择：
 *   1 日历追番 —— Bangumi 每日放送表。日历是全网统一的一份，和站点无关；
 *      站点只负责「按番剧名把片子找出来」。点海报先搜当前番剧站，没找到
 *      就按顺序换下一个站，第一个命中的站直接进详情页，全部落空才停。
 *      不往采集站兜底。右上角「刷新」重取放送表。
 *   2 番剧库 —— 当前番剧站的海报墙（浏览用），右上角「搜索」跳到搜索页，
 *      搜索页在番剧站之间聚合。只有 type=9 规则站出现在这里。
 *
 * 番剧站是独立链路：它不进点播页的站点列表，点播页也进不来这里。
 * 页面自己不存片源，收藏/记录仍由详情页统一写（provider 记为 site）。
 */

const C_BG: string = '#08090B';
const C_CARD: string = '#0F1015';
const C_LINE: string = '#1A1B22';
const C_ACCENT: string = '#FF8A3D';
const C_TEXT: string = '#E4E4EC';
const C_SUB: string = '#8E8E9A';
const C_DIM: string = '#6E6E7A';

/** 卡片尺寸：6 列正好铺满内容区（166×6 + 14×5 = 1066，可用 1112） */
const CARD_W: number = 166;
const CARD_H: number = 220;
const COL_GAP: number = 14;
const ROW_GAP: number = 16;

/** 进程内缓存：切到别的页再回来，10 分钟内不重复拉网络 */
const CACHE_TTL_MS: number = 10 * 60 * 1000;
/** 落盘缓存：进程重启后先在盘上找，冷启动也不用等镜像那几秒 */
const CACHE_FILE: string = 'bangumi_week.json';
const DISK_TTL_MS: number = 6 * 3600 * 1000;
let weekCache: BgmDay[] = [];
let weekAt: number = 0;
let weekSrc: string = '';

interface WeekCache {
  t: number;
  d: BgmDay[];
}

@Entry
@Component
struct Bangumi {
  // ---- 日历 ----
  @State days: BgmDay[] = [];
  @State sel: number = BangumiApi.todayWeekday();
  @State loading: boolean = false;
  @State err: string = '';
  /** 正在搜片的番剧名，空表示不在搜 */
  @State busyName: string = '';
  /** 跨站搜索的进度提示（第几个站 / 站名），显示在寻片遮罩上 */
  @State busyTip: string = '';
  /** 本轮跨站搜索里出现过「只有别的季」的站 */
  private pickSeasonMiss: boolean = false;
  /** 底部一次性提示（搜不到 / 没片源） */
  @State note: string = '';
  @State srcName: string = '';
  /** 焦点/悬停的卡片 id，用来做放大和描边 */
  @State focusId: string = '';
  @State hoverId: string = '';

  // ---- 番剧库 ----
  @State tab: number = 0;
  @State libItems: VodItem[] = [];
  @State libPage: number = 1;
  @State libPageCount: number = 1;
  @State libTotal: number = 0;
  @State libLoading: boolean = false;
  @State libErr: string = '';
  /** 当前列表属于哪个站，用于判断要不要重拉 */
  @State libSig: string = '';

  // ---- 番剧库分类（站点网页分类，见 utils/RuleCategories.ets） ----
  @State cats: RuleCategory[] = [];
  /** -1 = 「全部」（走全库浏览），其余是 cats 的下标 */
  @State catIdx: number = -1;
  private ruleObj: KazumiRule | null = null;
  /** 分类是为哪个站算的，用来判断站点是否真的换了 */
  private catsSite: string = '';

  // ---- 番剧站 ----
  @State bgm: SiteCfg[] = [];
  @State bgmKey: string = '';
  @State showSites: boolean = false;

  aboutToAppear(): void {
    this.refreshBgm();
    const fresh: boolean = weekCache.length > 0 && (Date.now() - weekAt) < CACHE_TTL_MS;
    if (fresh) {
      this.days = weekCache;
      this.srcName = weekSrc;
      this.ensureSel();
      return;
    }
    const disk: BgmDay[] = this.readCache(true);
    if (disk.length > 0) {
      weekCache = disk;
      // 标成「过期」：网络这轮若没拉到，下次进页面还会再试
      weekAt = Date.now() - CACHE_TTL_MS;
      this.days = disk;
      this.ensureSel();
      // 盘上有（哪怕过期）就先用，网络结果到了再替换；拉不到也不至于白屏
      this.load();
      return;
    }
    this.load();
  }

  onPageShow(): void {
    this.refreshBgm();
    if (this.tab === 1 && this.libSig.length === 0 && this.bgmKey.length > 0) {
      this.loadLib(1);
    }
    // 有数据且是刚拉到的就不重拉；旧数据（上次网络失败留下的）进页面时再试一次
    if (this.days.length > 0 && (Date.now() - weekAt) < CACHE_TTL_MS) {
      return;
    }
    this.load();
  }

  /** 从全局取一遍番剧站；配置可能在这期间换过 */
  private refreshBgm(): void {
    this.bgm = AppState.bgmSites();
    const cur: SiteCfg | null = AppState.bgmSite;
    this.bgmKey = cur === null ? (this.bgm.length > 0 ? this.bgm[0].key : '') : cur.key;
    if (cur === null && this.bgm.length > 0) {
      AppState.bgmSite = this.bgm[0];
    }
    this.recalcCats();
  }

  /**
   * 重算当前站的网页分类：只有登记过预设的站（7sefun / aafun / LMM）才有，
   * 其他站分类栏直接不出现，列表仍走全库浏览。
   * 从详情页返回时也会走一遍（onPageShow），所以站点没变就保留当前选中项，
   * 否则用户每次返回都被踢回「全部」。
   */
  private recalcCats(): void {
    const s: SiteCfg | null = this.siteNow();
    const rule: KazumiRule | null = s === null ? null : SiteApi.ruleFor(s);
    const key: string = s === null ? '' : s.key;
    const changed: boolean = key !== this.catsSite;
    this.ruleObj = rule;
    this.cats = rule === null ? [] : categoriesFor(rule.baseURL, rule.searchURL);
    this.catsSite = key;
    if (changed || this.catIdx >= this.cats.length) {
      this.catIdx = -1;
    }
  }

  /** 点分类 chip：换库必然重拉，页码回到第一页 */
  private switchCat(i: number): void {
    if (this.catIdx === i) {
      return;
    }
    this.catIdx = i;
    this.libItems = [];
    this.libPage = 1;
    this.libPageCount = 1;
    this.libTotal = 0;
    this.libSig = '';
    this.libErr = '';
    if (this.tab === 1) {
      this.loadLib(1);
    }
  }

  private siteNow(): SiteCfg | null {
    for (const s of this.bgm) {
      if (s.key === this.bgmKey) {
        return s;
      }
    }
    return this.bgm.length > 0 ? this.bgm[0] : null;
  }

  private siteName(): string {
    const s: SiteCfg | null = this.siteNow();
    return s === null ? '未选番剧站' : s.name;
  }

  private async switchBgm(s: SiteCfg): Promise<void> {
    this.showSites = false;
    if (s.key === this.bgmKey) {
      return;
    }
    this.bgmKey = s.key;
    this.recalcCats();
    const ctx = getContext(this) as common.Context;
    await ConfigStore.setBgmSite(ctx, s);
    // 库是「某站的内容」，换站必然换库
    this.libItems = [];
    this.libPage = 1;
    this.libPageCount = 1;
    this.libTotal = 0;
    this.libSig = '';
    this.libErr = '';
    if (this.tab === 1) {
      this.loadLib(1);
    }
  }

  // ---------- 日历数据 ----------

  /** 读盘上的周历缓存；allowStale 为真时过期也认（网络拉不到时拿来保底） */
  private readCache(allowStale: boolean): BgmDay[] {
    try {
      const ctx = getContext(this) as common.Context;
      const text: string = FileStore.readText(ctx, CACHE_FILE);
      if (!text || text.length === 0) {
        return [];
      }
      const c: WeekCache = JSON.parse(text) as WeekCache;
      if (c === null || c.d === undefined || c.d.length === 0) {
        return [];
      }
      if (!allowStale && Date.now() - c.t > DISK_TTL_MS) {
        return [];
      }
      this.srcName = '共 ' + this.countOf(c.d).toString() + ' 部';
      weekSrc = this.srcName;
      return c.d;
    } catch (e) {
      return [];
    }
  }

  private writeCache(days: BgmDay[]): void {
    try {
      const ctx = getContext(this) as common.Context;
      const c: WeekCache = { t: Date.now(), d: days };
      FileStore.writeText(ctx, CACHE_FILE, JSON.stringify(c));
    } catch (e) {
      hilog.error(0x0000, 'TVBOX_BGM', 'cache write failed');
    }
  }

  private countOf(days: BgmDay[]): number {
    let n: number = 0;
    for (const d of days) {
      n += d.items.length;
    }
    return n;
  }

  /** 今天那天没片时退到最近一个有片的一天，别让首屏空着 */
  private ensureSel(): void {
    const cur: BgmDay | null = this.dayOf(this.sel);
    if (cur !== null && cur.items.length > 0) {
      return;
    }
    for (const d of this.days) {
      if (d.items.length > 0) {
        this.sel = d.weekday;
        return;
      }
    }
  }

  private dayOf(w: number): BgmDay | null {
    for (const d of this.days) {
      if (d.weekday === w) {
        return d;
      }
    }
    return null;
  }

  private async load(): Promise<void> {
    if (this.loading) {
      return;
    }
    this.loading = true;
    this.err = '';
    try {
      const days: BgmDay[] = await BangumiApi.getWeek();
      weekCache = days;
      weekAt = Date.now();
      this.days = days;
      this.ensureSel();
      this.writeCache(days);
      const total: number = this.countOf(days);
      this.srcName = '共 ' + total.toString() + ' 部';
      weekSrc = this.srcName;
      hilog.info(0x0000, 'TVBOX_BGM', 'week loaded total=%{public}d', total);
    } catch (e) {
      const msg: string = (e as Error).message;
      hilog.error(0x0000, 'TVBOX_BGM', 'week failed: %{public}s', msg);
      // 手里已经有数据（刚在显示的旧缓存）就不换成错误卡，保留列表
      if (this.days.length === 0) {
        const stale: BgmDay[] = this.readCache(true);
        if (stale.length > 0) {
          weekCache = stale;
          weekAt = Date.now() - CACHE_TTL_MS;
          this.days = stale;
          this.ensureSel();
          hilog.info(0x0000, 'TVBOX_BGM', 'week fallback to stale cache total=%{public}d',
            this.countOf(stale));
        } else {
          this.err = msg;
        }
      }
    } finally {
      this.loading = false;
    }
  }

  private fmtDate(w: number): string {
    // 本周该天的日期：今天是周几就往回推几天，跨周围绕由 Date 自己处理
    const diff: number = w - BangumiApi.todayWeekday();
    const d: Date = new Date(Date.now() + diff * 86400000);
    return (d.getMonth() + 1).toString() + '.' + d.getDate().toString();
  }

  private noteOf(t: string): void {
    this.note = t;
  }

  /** 空态文案：日历 tab 与番剧库 tab 共用一个卡片，文案按当前状态实时算 */
  private emptyTitle(): string {
    if (this.bgm.length === 0) {
      return '还没有番剧站';
    }
    return this.tab === 0 ? '这天没有放送' : '这个站暂时没内容';
  }

  private emptySub(): string {
    if (this.bgm.length === 0) {
      return '到设置里换一份带规则站的接口';
    }
    return this.tab === 0 ? '换一天看看' : '点右上角搜索番剧名';
  }

  // ---------- 番剧库 ----------

  private async loadLib(page: number): Promise<void> {
    const site: SiteCfg | null = this.siteNow();
    if (site === null) {
      this.libErr = '';
      this.libItems = [];
      return;
    }
    if (this.libLoading) {
      return;
    }
    this.libLoading = true;
    this.libErr = '';
    const cat: number = this.catIdx;
    if (page === 1) {
      this.libSig = site.key + '#' + cat.toString();
    }
    const t0: number = Date.now();
    try {
      let add: VodItem[] = [];
      let pageCount: number = 1;
      let total: number = 0;
      if (cat >= 0 && this.ruleObj !== null && cat < this.cats.length) {
        // 分类浏览两条路：网页分类（抓站点列表页，如 7sefun/DM84）和
        // API 分类（换个请求参数，如 giriGiriLove 的 vod_class），由预设里的 apiParam 区分
        const rc: RuleCategory = this.cats[cat];
        const apiParam: string = rc.apiParam === undefined ? '' : rc.apiParam;
        const got: KazumiListResult = apiParam.length > 0
          ? await KazumiRuleApi.browseApiCategory(this.ruleObj, rc, page)
          : await KazumiRuleApi.browseCategory(this.ruleObj, rc, page);
        add = got.items;
        total = apiParam.length > 0 ? got.total : 0;
        // 网页分类没有总页数，这一页还有东西就认为能往下翻；
        // API 分类给得出总数，算到最后一页就停
        if (total > 0) {
          pageCount = page * add.length < total ? page + 1 : page;
        } else {
          pageCount = add.length > 0 ? page + 1 : page;
        }
      } else {
        const r: VodListResult = await SiteApi.getList(site, '', page, '');
        add = r.items;
        pageCount = r.pageCount;
        total = r.total;
      }
      this.libItems = page === 1 ? add : this.libItems.concat(add);
      this.libPage = page;
      this.libPageCount = pageCount;
      this.libTotal = total;
      hilog.info(0x0000, 'TVBOX_BGM', 'lib site=%{public}s cat=%{public}d p=%{public}d ret=%{public}d ms=%{public}d',
        site.name, cat, page, add.length, Date.now() - t0);
      if (add.length === 0) {
        if (page > 1) {
          // 翻到头了：别报「这个分类没内容」，那会把已经铺好的海报墙说成空的
          this.libPageCount = page - 1;
        } else {
          this.libErr = cat >= 0
            ? '这个分类没有返回内容，换个分类或改用搜索'
            : '这个站暂时没返回内容';
        }
      }
    } catch (e) {
      this.libErr = (e as Error).message;
      hilog.error(0x0000, 'TVBOX_BGM', 'lib failed: %{public}s', this.libErr);
    } finally {
      this.libLoading = false;
    }
  }

  /** 去搜索页：那边只在番剧站里搜（聚合也只用番剧站） */
  private goSearch(): void {
    if (this.bgm.length === 0) {
      this.noteOf('没有番剧站：去设置里换一份带规则站的接口');
      return;
    }
    router.pushUrl({ url: 'pages/Search', params: { bgm: true } }).catch(() => {});
  }

  private openLib(it: VodItem): void {
    if (this.libLoading) {
      return;
    }
    const id: string = it.vod_id === undefined ? '' : it.vod_id.toString();
    if (id.length === 0) {
      return;
    }
    const pic: string = it.vod_pic === undefined ? '' : it.vod_pic;
    router.pushUrl({
      url: 'pages/Detail',
      params: { key: this.bgmKey, vodId: id, name: it.vod_name, pic: pic, content: '', dbId: '' }
    }).catch(() => {});
  }

  // ---------- 日历 → 跨番剧站搜片 ----------

  /**
   * 搜索顺序：当前番剧站第一；其余站里先快后慢。
   * 网页（XPath）规则站搜一次要跑隐藏 WebView、好几秒，排在最后，
   * 免得「其实第 2 个站就有」的情况也要先等它 10 秒。
   */
  private searchOrder(): SiteCfg[] {
    const out: SiteCfg[] = [];
    const cur: SiteCfg | null = this.siteNow();
    if (cur !== null) {
      out.push(cur);
    }
    const slow: SiteCfg[] = [];
    for (const s of this.bgm) {
      if (cur !== null && s.key === cur.key) {
        continue;
      }
      if (SiteApi.isWebRule(s)) {
        slow.push(s);
      } else {
        out.push(s);
      }
    }
    return out.concat(slow);
  }

  /**
   * 在一个站里按降级链搜一次，命中就返回条目。
   * 番剧名经常是一整句（「你好，我是受心上人所托来做恋爱药的魔女。」），
   * 站点按整串搜必然 0 结果，逐级降级：主名 → 前 6 字 → 全名。
   */
  private async findOn(site: SiteCfg, it: BgmItem): Promise<VodItem | null> {
    for (const q of this.queries(it)) {
      const t0: number = Date.now();
      const r: VodListResult = await SiteApi.search(site, q, 1);
      const ms: number = Date.now() - t0;
      // 打分一律拿 Bangumi 的全名：搜索词可能只是「你好」这种 2 字主名，
      // 用它打分会把一堆不相干的片子都算前缀命中
      const hit: VodItem | null = r.items.length === 0 ? null : this.bestMatch(r.items, it.name);
      hilog.info(0x0000, 'TVBOX_BGM', 'search site=%{public}s q=%{public}s ret=%{public}d hit=%{public}s ms=%{public}d',
        site.name, q, r.items.length, hit === null ? 'none' : hit.vod_name, ms);
      if (hit === null) {
        continue;
      }
      if (!this.seasonOk(it.name, hit.vod_name)) {
        this.pickSeasonMiss = true;
        continue;
      }
      return hit;
    }
    return null;
  }

  /**
   * 点日历海报：按 searchOrder 逐个番剧站找，找到第一个就进详情页。
   *
   * 番剧的正确归属是番剧站——那里按番剧建条目，集数、季数都对得上；
   * 综合采集站经常只上第一季，所以这里只在番剧站之间找，不去采集站兜底。
   * 命中站会顺手切成的当前番剧站，下次点同一部、以及「番剧库」都对得上。
   */
  private async pick(it: BgmItem): Promise<void> {
    if (this.busyName.length > 0) {
      return;
    }
    if (this.bgm.length === 0) {
      this.noteOf('还没选番剧站，去设置里加一份带规则站的接口');
      return;
    }
    const order: SiteCfg[] = this.searchOrder();
    this.busyName = it.name;
    this.busyTip = '';
    this.note = '';
    this.pickSeasonMiss = false;
    let idx: number = 0;
    let bad: number = 0;
    hilog.info(0x0000, 'TVBOX_BGM', 'pick id=%{public}d name=%{public}s sites=%{public}d',
      it.id, it.name, order.length);
    try {
      for (const site of order) {
        idx++;
        this.busyTip = '找片 ' + idx.toString() + '/' + order.length.toString()
          + ' · ' + site.name;
        let hit: VodItem | null = null;
        try {
          hit = await this.findOn(site, it);
        } catch (e) {
          bad++;
          hilog.error(0x0000, 'TVBOX_BGM', 'search failed site=%{public}s: %{public}s',
            site.name, (e as Error).message);
          continue;
        }
        if (hit === null) {
          continue;
        }
        const id: string = hit.vod_id === undefined ? '' : hit.vod_id.toString();
        const pic: string = (hit.vod_pic === undefined ? '' : hit.vod_pic).length > 0
          ? (hit.vod_pic as string) : it.cover;
        if (site.key !== this.bgmKey) {
          try {
            await this.switchBgm(site);
          } catch (e) {
            // 写盘失败不影响这次跳转，下次点同一部再找一遍
            hilog.error(0x0000, 'TVBOX_BGM', 'switch bgm failed: %{public}s',
              (e as Error).message);
          }
        }
        hilog.info(0x0000, 'TVBOX_BGM', 'pick hit site=%{public}s vod=%{public}s',
          site.name, hit.vod_name);
        router.pushUrl({
          url: 'pages/Detail',
          params: {
            key: site.key,
            vodId: id,
            name: hit.vod_name,
            pic: pic,
            content: it.summary,
            dbId: ''
          }
        }).catch(() => {});
        return;
      }
      let msg: string = this.pickSeasonMiss
        ? '找遍 ' + order.length.toString() + ' 个番剧站，只有别的季'
        : '找遍 ' + order.length.toString() + ' 个番剧站，没有《' + it.name + '》';
      if (bad > 0) {
        msg = msg + '（' + bad.toString() + ' 个站搜索失败）';
      }
      this.noteOf(msg);
      hilog.info(0x0000, 'TVBOX_BGM', 'pick miss tried=%{public}d bad=%{public}d', idx, bad);
    } finally {
      this.busyName = '';
      this.busyTip = '';
    }
  }

  /**
   * 季数校验。Bangumi 和站点对「第几季」的写法不一样，但数字一般都在：
   * 番剧名里出现「2 / 第二季 / Season 2」时，站点名里也得有同一个数字，
   * 否则《×× 第2季》会被错配成《××》第一季（实测就撞过）。
   */
  private seasonOk(want: string, got: string): boolean {
    const n: number = this.seasonOf(want);
    if (n <= 1) {
      return true;
    }
    return this.seasonOf(got) === n || got.indexOf(n.toString()) >= 0;
  }

  private seasonOf(name: string): number {
    const cn: string[] = ['一', '二', '三', '四', '五', '六'];
    const m: RegExpMatchArray | null = name.match(/第\s*([0-9]+|[一二三四五六])\s*[季部]|(?:season|s)\s*([0-9]+)/i);
    if (m === null) {
      // 结尾的数字也算季数：「赛博朋克：边缘行者 2」
      const tail: RegExpMatchArray | null = name.match(/\s([0-9])$/);
      return tail === null ? 1 : Number(tail[1]);
    }
    const raw: string = (m[1] !== undefined ? m[1] : m[2]).trim();
    const i: number = cn.indexOf(raw);
    if (i >= 0) {
      return i + 1;
    }
    const v: number = Number(raw);
    return isNaN(v) ? 1 : v;
  }

  /**
   * 搜索词逐级降级：主名 → 前 6 字 → 全名，命中一个就停。
   * Bangumi 的中文名经常带一长串副标题，整串搜常用 0 结果。
   */
  private queries(it: BgmItem): string[] {
    const out: string[] = [];
    const push = (v: string): void => {
      const t: string = v.trim();
      if (t.length >= 2 && out.indexOf(t) < 0) {
        out.push(t);
      }
    };
    // 1 主名（第一个副标题段，可能只有 2 个字，如「你好」）
    push(this.coreName(it.name));
    // 2 去掉标点的前 6 个字：站点搜索不吃逗号，整串「你好，我是受…」搜不到
    const bare: string = this.normTitle(it.name);
    if (bare.length >= 4 && bare !== it.name) {
      push(bare.substring(0, Math.min(6, bare.length)));
    }
    // 3 全名兜底
    push(it.name);
    return out;
  }

  /** 去掉括号内容、按副标题分隔符切出主名（站点上通常只登主名） */
  private coreName(name: string): string {
    const noParen: string = name
      .replace(/[（(【\[][^）)】\]]*[）)】\]]/g, '')
      .trim();
    // 中文逗号/顿号/句号也要切：番剧名常是「你好，我是受心上人所托…」这种整句
    const parts: string[] = noParen.split(/[：:，,、。！？!?·‧・~～—－|｜\/／\s]+/);
    let first: string = '';
    for (const p of parts) {
      if (p.trim().length > 0) {
        first = p.trim();
        break;
      }
    }
    if (first.length >= 2) {
      return first;
    }
    return noParen.length > 0 ? noParen : name;
  }

  /** 与首页一致：只认全等 / 前缀 / 长片名的中间包含，避免撞到不相干的片子 */
  private bestMatch(items: VodItem[], name: string): VodItem | null {
    if (items.length === 0) {
      return null;
    }
    const want: string = this.normTitle(name);
    if (want.length === 0) {
      return items[0];
    }
    let best: VodItem | null = null;
    let bestScore: number = 0;
    for (const it of items) {
      const raw: string = it.vod_name === undefined ? '' : it.vod_name;
      const t: string = this.normTitle(raw);
      let s: number = 0;
      if (t === want) {
        s = 100;
      } else if (t.length >= 2 && (t.startsWith(want) || want.startsWith(t))) {
        s = 75;
      } else if (want.length >= 4 && t.indexOf(want) >= 0) {
        s = 55;
      }
      if (s > 0 && /解说|预告|花絮|片花|混剪|盘点/.test(raw)) {
        s -= 40;
      }
      if (s > bestScore) {
        bestScore = s;
        best = it;
      }
    }
    return bestScore >= 55 ? best : null;
  }

  private normTitle(s: string): string {
    return s.replace(/[\s·:：\-—_()（）\[\]【】，,。！？!?、]/g, '').toLowerCase();
  }

  // ---------- UI ----------

  /**
   * 视图标签：和直播页「收藏｜全部频道」完全一致（文字 + 选中下划线）。
   * 标签挪进顶栏，把原来那一整行 tabBar 省下来给海报墙。
   *
   * 垂直居中要按下划线**以外**的内容算：文字占 30、下划线占 2，若直接
   * 顶对齐会整体高 8px（顶栏 56 高，这一格 46）。给容器加同样的 2px
   * 顶部内边距，32 的内容在 44 的区域里居中，文字中心正好落在 23。
   */
  @Builder
  viewTab(label: string, mode: number, key: string, onTap: () => void) {
    Column() {
      Text(label)
        .fontSize(15)
        .fontWeight(this.tab === mode ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.tab === mode ? '#FFB37A'
          : (this.hoverId === key ? '#FFFFFF' : '#9A9AA6'))
        .height(30)
        .maxLines(1)
      Row()
        .width(this.tab === mode ? 28 : 0)
        .height(2)
        .borderRadius(1)
        .backgroundColor('#FF8A3D')
    }
    .height(46)
    .justifyContent(FlexAlign.Center)
    .padding({ left: 14, right: 14, top: 2 })
    .borderRadius(8)
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.hoverId = key; })
    .onBlur(() => {
      if (this.hoverId === key) {
        this.hoverId = '';
      }
    })
    .onHover((isHover: boolean) => {
      this.hoverId = isHover ? key : '';
    })
    .onClick(onTap)
  }

  /** 顶栏右侧计数：日历看放送表总量，番剧库看当前站总量 */
  private countText(): string {
    if (this.tab === 0) {
      return this.srcName.length > 0 ? this.srcName : (this.loading ? '正在取放送表…' : '');
    }
    // 网页分类不给总数，宁可不显示也不报个假数字；API 分类（giri）报得出真数，照常显示
    if (this.catIdx >= 0 && this.libTotal === 0) {
      return '';
    }
    return this.libTotal > 0 ? '共 ' + this.libTotal.toString() + ' 部' : '';
  }

  /**
   * 番剧库的分类栏：站点自己的分类，靠 utils/RuleCategories.ets 的预设接回来。
   * 两种来源：网页分类（7sefun 番剧·热血、DM84 国漫/日漫、aafun、LMM）抓站点列表页；
   * API 分类（giriGiriLove 的题材）换一个请求参数。没登记预设的站不出现这一行。
   */
  @Builder
  catBar() {
    Flex({ wrap: FlexWrap.Wrap }) {
      this.catChip('全部', -1)
      ForEach(this.cats, (c: RuleCategory, idx: number) => {
        this.catChip(c.name, idx)
      }, (c: RuleCategory, idx: number) => 'cat' + idx.toString() + '|' + c.name)
    }
    .width('100%')
    .padding({ left: 44, right: 36, top: 2, bottom: 2 })
  }

  @Builder
  catChip(label: string, idx: number) {
    Row() {
      Text(label)
        .fontSize(13)
        .fontColor(this.catIdx === idx ? '#FFB37A' : '#9C9CA8')
        .maxLines(1)
    }
    .height(31)
    .padding({ left: 13, right: 13 })
    .borderRadius(10)
    .backgroundColor(this.catIdx === idx ? '#22FF8A3D'
      : (this.hoverId === 'k' + idx ? '#1AFFFFFF' : '#0DFFFFFF'))
    .border({
      width: 1,
      color: this.catIdx === idx ? '#73FF8A3D'
        : (this.hoverId === 'k' + idx ? '#2EFFFFFF' : Color.Transparent)
    })
    .margin({ right: 8, bottom: 7 })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onHover((isHover: boolean) => {
      this.hoverId = isHover ? 'k' + idx : '';
    })
    .onClick(() => { this.switchCat(idx); })
  }

  @Builder
  pageHeader() {
    Row({ space: 12 }) {
      Text('番剧')
        .fontSize(30)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')

      Row({ space: 4 }) {
        this.viewTab('日历追番', 0, 'view-cal', () => {
          if (this.tab !== 0) {
            this.tab = 0;
            this.note = '';
            this.showSites = false;
          }
        })
        this.viewTab('番剧库', 1, 'view-lib', () => {
          if (this.tab === 1) {
            return;
          }
          this.tab = 1;
          this.note = '';
          this.showSites = false;
          if (this.libSig.length === 0) {
            this.loadLib(1);
          }
        })
      }
      .margin({ left: 22 })

      Text(this.countText())
        .fontSize(12.5)
        .fontColor(C_SUB)
      Blank()

      // 番剧站只在「番剧库」出现：日历点了海报是跨站自动找片，
      // 没有「当前站」这回事；这个 chip 现在只决定墙上摆哪个站的内容。
      if (this.tab === 1) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.play_square_stack_fill'))
            .fontSize(13)
            .fontColor(['#FFB37A'])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text(this.siteName())
            .fontSize(13)
            .fontColor(this.bgm.length > 0 ? '#FFB37A' : '#FF9A9A')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.bgm.length > 1 ? '▾' : '')
            .fontSize(11)
            .fontColor('#8E8E9A')
        }
        .height(34)
        .constraintSize({ maxWidth: 240 })
        .padding({ left: 13, right: 13 })
        .borderRadius(11)
        .backgroundColor(this.hoverId === 'st' ? '#2EFF8A3D' : '#1AFF8A3D')
        .border({ width: 1, color: '#73FF8A3D' })
        .margin({ right: 6 })
        .focusable(true)
        .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
        .onHover((isHover: boolean) => {
          this.hoverId = isHover ? 'st' : '';
        })
        .onClick(() => {
          if (this.bgm.length === 0) {
            this.noteOf('没有番剧站：去设置里换一份带规则站的接口');
            return;
          }
          this.showSites = !this.showSites;
        })
      }

      // 右侧动作分两种：日历经看放送表，给「刷新」；番剧库是浏览墙，给「搜索」
      if (this.tab === 0) {
        Text(this.loading ? '加载中' : '刷新')
          .fontSize(13)
          .fontColor(this.loading ? C_DIM : '#C9C9D4')
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(10)
          .backgroundColor('#14FFFFFF')
          .border({ width: 1, color: '#22FFFFFF' })
          .focusable(!this.loading)
          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
          .onClick(() => {
            if (this.loading) {
              return;
            }
            weekAt = 0;
            this.load();
          })
      } else {
        Row({ space: 7 }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(13)
            .fontColor(['#150A04'])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text('搜索')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor('#150A04')
        }
        .padding({ left: 16, right: 16, top: 7, bottom: 7 })
        .borderRadius(10)
        .backgroundColor('#FF8A3D')
        .focusable(true)
        .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
        .onClick(() => { this.goSearch(); })
      }
    }
    .width('100%')
    .height(56)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 44, right: 36 })
    .margin({ top: 20 })
  }

  /** 星期选择：7 个 chip，选中是橙色，今天多一个小圆点 */
  @Builder
  weekChip(i: number) {
    Column({ space: 3 }) {
      Text(BangumiApi.labelOf(i))
        .fontSize(13)
        .fontWeight(this.sel === i ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.sel === i ? '#150A04' : '#D5D5DE')
      Text(this.fmtDate(i))
        .fontSize(10.5)
        .fontColor(this.sel === i ? '#4A2A12' : '#7E7E8A')
    }
    .width(96)
    .height(46)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(12)
    .backgroundColor(this.sel === i ? '#FF8A3D'
      : (this.hoverId === 'w' + i ? '#1FFFFFFF' : '#12131A'))
    .border({ width: 1, color: this.sel === i ? '#FFB37A' : C_LINE })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onHover((isHover: boolean) => {
      this.hoverId = isHover ? 'w' + i : '';
    })
    .onClick(() => {
      this.sel = i;
    })
  }

  @Builder
  weekBar() {
    Row({ space: 8 }) {
      ForEach([1, 2, 3, 4, 5, 6, 7], (i: number) => {
        this.weekChip(i)
      }, (i: number) => 'wk' + i)
    }
    .width('100%')
    .padding({ left: 44, right: 36 })
    .margin({ top: 6, bottom: 14 })
  }

  /** 单张番剧卡：封面 + 评分角标 + 名称（最多两行） */
  @Builder
  card(it: BgmItem) {
    Column({ space: 7 }) {
      Stack({ alignContent: Alignment.BottomStart }) {
        // 占位：图挂了也能看出是哪一格
        Column() {
          Text(it.name.length > 0 ? it.name.substring(0, 1) : '')
            .fontSize(44)
            .fontColor('#2A2B36')
        }
        .width('100%')
        .height(CARD_H)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .borderRadius(12)
        .backgroundColor('#171821')
        if (it.cover.length > 0) {
          Image(it.cover)
            .width('100%')
            .height(CARD_H)
            .borderRadius(12)
            .objectFit(ImageFit.Cover)
            .draggable(false)
        }
        if (it.score > 0) {
          Text(it.score.toFixed(1))
            .fontSize(11)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFD08A')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(7)
            .backgroundColor('#B3000000')
            .margin({ left: 8, bottom: 8 })
        }
        if (this.busyName === it.name) {
          Column({ space: 4 }) {
            Text(this.busyTip.length > 0 ? this.busyTip : '找片…')
              .fontSize(11.5)
              .fontColor('#FFFFFF')
              .maxLines(2)
              .textAlign(TextAlign.Center)
              .padding({ left: 8, right: 8 })
          }
          .width('100%')
          .height(CARD_H)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .borderRadius(12)
          .backgroundColor('#CC000000')
        }
      }
      .width('100%')
      .height(CARD_H)

      Text(it.name)
        .fontSize(12.5)
        .fontColor(this.focusId === 'c' + it.id || this.hoverId === 'c' + it.id ? '#FFFFFF' : '#C9C9D4')
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .lineHeight(16)
    }
    .width(CARD_W)
    .padding(6)
    .borderRadius(16)
    .backgroundColor(this.focusId === 'c' + it.id || this.hoverId === 'c' + it.id
      ? '#1A1B24' : Color.Transparent)
    .border({ width: 1, color: this.focusId === 'c' + it.id ? '#66FF8A3D'
      : (this.hoverId === 'c' + it.id ? '#33FFFFFF' : Color.Transparent) })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.focusId = 'c' + it.id; })
    .onBlur(() => { if (this.focusId === 'c' + it.id) { this.focusId = ''; } })
    .onHover((isHover: boolean) => {
      this.hoverId = isHover ? 'c' + it.id : '';
    })
    .onClick(() => { this.pick(it); })
  }

  @Builder
  loadingCard() {
    Column({ space: 10 }) {
      Text(this.tab === 0 ? '正在取放送表…' : '正在取列表…')
        .fontSize(15)
        .fontColor('#C9C9D4')
      Text('第一次可能要等几秒')
        .fontSize(12.5)
        .fontColor(C_DIM)
    }
    .width('100%')
    .height(240)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(18)
    .backgroundColor(C_CARD)
    .border({ width: 1, color: C_LINE })
  }

  /** 空态卡：文案在 Builder 里读 this，参数按值传递不会随状态刷新 */
  @Builder
  emptyCard() {
    Column({ space: 10 }) {
      Text(this.emptyTitle())
        .fontSize(15)
        .fontColor('#C9C9D4')
      Text(this.emptySub())
        .fontSize(12.5)
        .fontColor(C_DIM)
    }
    .width('100%')
    .height(240)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(18)
    .backgroundColor(C_CARD)
    .border({ width: 1, color: C_LINE })
  }

  @Builder
  errCard() {
    Column({ space: 12 }) {
      Text('放送表没加载出来')
        .fontSize(15)
        .fontColor('#FFFFFF')
      Text(this.err)
        .fontSize(12.5)
        .fontColor(C_SUB)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
      Text('重试')
        .fontSize(13)
        .fontColor('#150A04')
        .padding({ left: 20, right: 20, top: 8, bottom: 8 })
        .borderRadius(10)
        .backgroundColor(C_ACCENT)
        .focusable(true)
        .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
        .onClick(() => { this.load(); })
    }
    .width('100%')
    .height(240)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(18)
    .backgroundColor(C_CARD)
    .border({ width: 1, color: C_LINE })
  }

  /** 日历 tab 的内容 */
  @Builder
  calendarBody() {
    Column() {
      this.weekBar()
      Scroll() {
        Column({ space: ROW_GAP }) {
          if (this.days.length === 0 && this.loading) {
            this.loadingCard()
          } else if (this.dayOf(this.sel) === null
            || (this.dayOf(this.sel) as BgmDay).items.length === 0) {
            this.emptyCard()
          } else {
            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
              ForEach((this.dayOf(this.sel) as BgmDay).items, (it: BgmItem) => {
                Column() {
                  this.card(it)
                }
                .margin({ right: COL_GAP, bottom: ROW_GAP })
              }, (it: BgmItem) => 'bg' + it.id)
            }
            .width('100%')
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 44, right: 36 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.TopStart)
    }
    .layoutWeight(1)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 番剧库 tab 的内容：选中站的列表 / 搜索结果 */
  @Builder
  libBody() {
    Column() {
      Scroll() {
        Column({ space: ROW_GAP }) {
          if (this.bgm.length === 0) {
            this.emptyCard()
          } else if (this.libItems.length === 0 && this.libLoading) {
            this.loadingCard()
          } else if (this.libItems.length === 0) {
            this.emptyCard()
          } else {
            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
              ForEach(this.libItems, (it: VodItem) => {
                Column() {
                  PosterCard({
                    item: it,
                    cardW: CARD_W,
                    cardH: CARD_H,
                    onSelect: () => { this.openLib(it); }
                  })
                }
                .margin({ right: COL_GAP, bottom: ROW_GAP })
              }, (it: VodItem) => this.libSig + '|' + (it.vod_id === undefined ? '' : it.vod_id.toString()))
            }
            .width('100%')

            if (this.libErr.length > 0) {
              Text(this.libErr)
                .fontSize(12.5)
                .fontColor(C_SUB)
                .width('100%')
                .margin({ top: 2 })
            }
            if (this.libPage < this.libPageCount) {
              Row() {
                Text(this.libLoading ? '加载中…' : '加载更多')
                  .fontSize(13.5)
                  .fontColor(this.libLoading ? C_DIM : '#FFB37A')
                  .padding({ left: 26, right: 26, top: 11, bottom: 11 })
                  .borderRadius(12)
                  .backgroundColor('#1AFF8A3D')
                  .border({ width: 1, color: '#4DFF8A3D' })
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .focusable(!this.libLoading)
              .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
              .onClick(() => {
                if (!this.libLoading) {
                  this.loadLib(this.libPage + 1);
                }
              })
            }
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 44, right: 36, top: 10, bottom: 20 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.TopStart)
    }
    .layoutWeight(1)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [['#1F1A1208', 0.0], ['#0C08090B', 0.45], ['#08090B', 1.0]]
        })

      Row() {
        SideNav({ active: 8 })
        Column() {
          this.pageHeader()

          if (this.tab === 0 && this.err.length > 0) {
            Column() {
              this.errCard()
            }
            .width('100%')
            .padding({ left: 44, right: 36 })
          } else if (this.tab === 0) {
            this.calendarBody()
          } else {
            if (this.cats.length > 0) {
              this.catBar()
            }
            this.libBody()
          }

          if (this.note.length > 0) {
            Text(this.note)
              .fontSize(12.5)
              .fontColor('#FFD5B0')
              .padding({ left: 16, right: 16, top: 9, bottom: 9 })
              .borderRadius(10)
              .backgroundColor('#26FF8A3D')
              .border({ width: 1, color: '#4DFF8A3D' })
              .margin({ left: 44, bottom: 16 })
          }
        }
        .layoutWeight(1)
        .height('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')

      // ---------- 番剧站下拉：贴着顶部按钮正下方展开 ----------
      if (this.showSites) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#01000000')
          .onClick(() => { this.showSites = false; })

        Column() {
          Text('番剧站')
            .fontSize(12)
            .fontColor('#7E7E8A')
            .width('100%')
            .padding({ left: 4 })
            .margin({ bottom: 9 })

          List({ space: 6 }) {
            ForEach(this.bgm, (s: SiteCfg) => {
              ListItem() {
                Text(s.name)
                  .fontSize(15)
                  .fontColor(s.key === this.bgmKey ? '#FFB37A' : '#DDDDE6')
                  .width('100%')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .padding({ left: 14, right: 12, top: 11, bottom: 11 })
                  .backgroundColor(s.key === this.bgmKey ? '#22FF8A3D' : Color.Transparent)
                  .borderRadius(11)
                  .border({
                    width: 1,
                    color: s.key === this.bgmKey ? '#73FF8A3D' : Color.Transparent
                  })
                  .focusable(true)
                  .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                  .onHover((isHover: boolean) => {
                    this.hoverId = isHover ? 'si' + s.key : '';
                  })
                  .onClick(() => { this.switchBgm(s); })
              }
            }, (s: SiteCfg) => 'sx' + s.key)
          }
          .width('100%')
          .constraintSize({ maxHeight: 320 })
          .scrollBar(BarState.Off)

          Text('只有规则站（type 9）在这里')
            .fontSize(10.5)
            .fontColor('#5F5F6B')
            .width('100%')
            .padding({ left: 4 })
            .margin({ top: 10 })
        }
        .width(300)
        .padding(16)
        .backgroundColor('#14151C')
        .border({ width: 1, color: '#1AFFFFFF' })
        .borderRadius(18)
        .shadow({ radius: 44, color: '#B3000000', offsetX: 0, offsetY: 18 })
        .position({ x: 944, y: 88 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
