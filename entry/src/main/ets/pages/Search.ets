import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppState } from '../utils/AppState';
import { SniffWeb } from '../components/SniffWeb';
import { SiteApi } from '../utils/SiteApi';
import { VodItem } from '../model/VodItem';
import { SiteCfg } from '../model/TvBoxModels';
import { PosterCard } from '../components/PosterCard';
import { RatingStore } from '../utils/RatingStore';
import { SideNav } from '../components/SideNav';
import { FileStore } from '../utils/FileStore';
import { PinStore } from '../utils/PinStore';
import { QualityProbe } from '../utils/QualityProbe';
import { PRESS_OPACITY } from '../utils/UiFx';

const F_HIST: string = 'tvbox_search_history.json';
const F_HIST_BGM: string = 'tvbox_search_history_bgm.json';
const HIST_MAX: number = 20;
/** 聚合搜索同时最多跑几个站（盒子 4 核，8 条车道刚好铺满又不至于打爆站点） */
const AGG_CONCURRENCY: number = 8;
/**
 * 聚合预算：到点后不再派新站，但**已经派出去的站允许把结果收回来**。
 *
 * 以前到点直接收尾，正在跑的站回来时被 finalized 挡掉，结果白扔——规则站在
 * native 里串行，第一个站（常常是当前站）单站就要三十几秒，于是「单站搜得到、
 * 聚合一条没有」。现在预算只负责停止派发，不负责丢结果。
 */
const AGG_BUDGET_MS: number = 30000;
/** 宽限：预算到点后再给已派出的站这么久，还不回来才硬收（防 native 永久卡死） */
const AGG_GRACE_MS: number = 40000;
/**
 * 一次聚合最多搜几个站。
 *
 * 所有规则站在 native 里共用同一个 QuickJS 上下文，物理上串行（GuardNative
 * 的 enqueue 链），8 条车道并不能真并行。一次铺 44 个站的结果是 30 秒预算
 * 里只跑完两三个，界面看起来就是「搜了等于没搜」。改成一批 10 个：先出结果，
 * 剩下的一键接着搜。
 */
const AGG_BATCH: number = 10;

/**
 * 搜索页：当前站点搜索，或聚合配置里全部可用站点（边搜边出，进详情页即中止）。
 *
 * 番剧页的「搜索」按钮也跳到这里（router 参数 bgm=true）：同样的界面与聚合逻辑，
 * 只是站点范围换成番剧站（type=9 规则站），搜索历史也单独存一份。
 *
 * 视觉跟其它页面一致：全屏渐变底 + 左侧 88 导航栏 + 34px 标题栏。
 * 主体左右分栏：左边固定一列放搜索历史 chip（本机沙箱持久化，最近用过的在最前），
 * 右边是 4 列现代海报卡结果区。
 */
@Entry
@Component
struct SearchPage {
  @State wd: string = '';
  @State items: VodItem[] = [];
  /** site_key:vod_id → 实测档位。换一张卡就整份替换，让 @Builder 拿到新值重绘 */
  @State qualityMap: Map<string, string> = new Map<string, string>();
  @State loading: boolean = false;
  @State msg: string = '';
  @State agg: boolean = false;
  @State siteName: string = '';
  @State history: string[] = [];
  @State confirmClear: boolean = false;
  @State focusId: string = '';
  @State hoverId: string = '';
  /** 家长锁：设了 PIN 且没解锁时，搜索结果里敏感分类的片直接不出现 */
  @State pin: string = '';
  @State unlocked: boolean = false;
  /** 聚合进度：正在搜第几个站 / 已搜完几个 / 一共几个，左侧历史区上方的状态行读它 */
  @State scanAt: number = 0;
  @State scanTotal: number = 0;
  /** 本批第一个站在整条队列里的序号（1 起）。第一批是 1，第二批是 11… */
  @State scanFrom: number = 0;
  @State scanSite: string = '';
  /** 上一轮搜完的收尾文案（「已搜 10/44」），新一轮开始时清掉 */
  @State scanDone: string = '';
  /** 收尾时放右边那半句（「12 条 · 还有 34 站未搜」），左边只留进度 */
  @State scanMeta: string = '';
  /** 番剧模式：站点范围只含番剧站（type=9），当前站按番剧站算 */
  @State bgmMode: boolean = false;
  /** 搜索代次：进详情页、页面被盖住就 +1，正在跑的站点任务发现代次变了立刻收手 */
  private gen: number = 0;
  /** 搜索轮次：每点一次搜索 +1，用来把上一轮的收尾挡在新一轮之外 */
  private searchId: number = 0;
  /** 分批聚合：整条待搜队列、下一个待搜位置、本轮关键词、本批是否在跑 */
  private aggQueue: SiteCfg[] = [];
  private aggPos: number = 0;
  private aggWd: string = '';
  /** 队列里还没搜的站总数（收尾文案「还有 X 站未搜」用） */
  @State aggRest: number = 0;
  @State aggTotal: number = 0;
  @State aggBusy: boolean = false;

  aboutToAppear(): void {
    this.wd = '';
    const p = router.getParams() as Record<string, Object> | undefined;
    this.bgmMode = p !== undefined && p.bgm === true;
    const site: SiteCfg | null = this.bgmMode ? AppState.bgmSite : AppState.currentSite;
    if (site !== null) {
      this.siteName = site.name;
    }
    // 番剧站只有几个，聚合开着一把搜完更省事
    if (this.bgmMode) {
      this.agg = AppState.bgmSites().length > 1;
    }
    const ctx = getContext(this) as common.Context;
    this.history = this.readHistory(ctx);
    this.pin = PinStore.get(ctx);
    this.unlocked = PinStore.isVodUnlocked();
    // 从详情页「换个站点找」跳进来：带片名直接聚合搜一遍
    const kw: string = p !== undefined && typeof p.kw === 'string' ? p.kw as string : '';
    if (kw.length > 0) {
      this.agg = true;
      this.wd = kw;
      this.doSearch().catch(() => {});
    }
  }

  private histFile(): string {
    return this.bgmMode ? F_HIST_BGM : F_HIST;
  }

  /** 站点范围：番剧模式只认番剧站，点播模式只认采集站（type9 不进点播链路） */
  private scope(): SiteCfg[] {
    return this.bgmMode ? AppState.bgmSites() : AppState.vodSites();
  }

  private scopeCur(): SiteCfg | null {
    return this.bgmMode ? AppState.bgmSite : AppState.currentSite;
  }

  /**
   * 聚合结果卡片上的站点短名。配置里的名字带一堆 emoji 和「更新日期」尾巴，
   * 直接贴到卡上又长又花，这里只留中文/字母/数字，压成短标签。
   */
  private siteLabelOf(key: string): string {
    if (!this.agg || key.length === 0) {
      return '';
    }
    for (const s of this.scope()) {
      if (s.key === key) {
        const n: string = (s.name ?? '').replace(/[^\u4e00-\u9fa5a-zA-Z0-9]+/g, ' ').trim();
        return n.length > 12 ? n.substring(0, 12) : n;
      }
    }
    return key.length > 12 ? key.substring(0, 12) : key;
  }

  /**
   * 离开这一页就把正在跑的聚合搜索掐掉：用户已经在看别的片子了，
   * 后台还挨个站点拉就是白烧流量和线程。
   * aboutToDisappear 管页面销毁，onPageHide 管被详情页盖住（router 压栈不销毁本页）。
   */
  aboutToDisappear(): void {
    this.gen++;
  }

  onPageHide(): void {
    this.gen++;
  }

  /** 家长锁：搜索结果按分类名过滤（分类名缺失时按片名兜底，跟历史页一个口径） */
  private allowed(it: VodItem): boolean {
    if (this.pin.length === 0 || this.unlocked) {
      return true;
    }
    const tn: string = it.type_name ?? '';
    return tn.length > 0
      ? !PinStore.shouldHide(tn, this.pin, this.unlocked)
      : !PinStore.shouldHide(it.vod_name ?? '', this.pin, this.unlocked);
  }

  // ---------------- 搜索历史：本机文件，最近优先、去重、最多 20 条 ----------------

  private readHistory(ctx: common.Context): string[] {
    const txt: string = FileStore.readText(ctx, this.histFile());
    if (txt.length === 0) {
      return [];
    }
    try {
      const arr = JSON.parse(txt) as string[];
      if (!Array.isArray(arr)) {
        return [];
      }
      const out: string[] = [];
      for (const w of arr) {
        if (typeof w === 'string' && w.trim().length > 0 && out.indexOf(w) < 0) {
          out.push(w);
        }
        if (out.length >= HIST_MAX) {
          break;
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  private addHistory(ctx: common.Context, word: string): string[] {
    const w: string = word.trim();
    if (w.length === 0) {
      return this.readHistory(ctx);
    }
    const next: string[] = [w];
    for (const old of this.readHistory(ctx)) {
      if (old !== w && next.length < HIST_MAX) {
        next.push(old);
      }
    }
    FileStore.writeText(ctx, this.histFile(), JSON.stringify(next));
    return next;
  }

  private hot(id: string): boolean {
    return this.focusId === id || this.hoverId === id;
  }

  private clearHot(id: string): void {
    if (this.focusId === id) {
      this.focusId = '';
    }
    if (this.hoverId === id) {
      this.hoverId = '';
    }
  }

  // ---------------- 搜索 ----------------

  /**
   * 这一批结果是不是「站点根本没搜、把最新更新当结果丢回来」。
   *
   * 判据是**整批零命中**：一条片名里都不含关键词。这种情况基本只有一个原因——
   * 该站不认 `wd` 参数（醉影4K 就是这样：搜三体/花朵盛开/阿凡达返回的是同一批
   * 最新 20 条）。单站只返回几条、其中一部分命中时不算，避免把别名/外文名的
   * 正常结果误杀。
   */
  private irrelevant(items: VodItem[], wd: string): boolean {
    if (items.length === 0) {
      return false;
    }
    const w: string = wd.replace(/\s/g, '').toLowerCase();
    if (w.length === 0) {
      return false;
    }
    for (const it of items) {
      const n: string = (it.vod_name ?? '').replace(/\s/g, '').toLowerCase();
      if (n.indexOf(w) >= 0) {
        return false;
      }
    }
    return true;
  }

  /**
   * 「直达」：分享类站点的搜索索引常常不全——详情页能打开，搜索接口里根本没这条。
   * 这种情况下唯一的办法是手里有 id。所以搜索框额外认三种写法：
   *   1. 详情页链接   http://xxx/index.php/vod/detail/id/492597.html
   *   2. 站点#id     快影#492597
   *   3. 纯数字 id   492597（用当前站）
   * 认出来就直接跳详情，不走搜索。
   */
  private tryDirect(w: string): boolean {
    let id: string = '';
    let site: SiteCfg | null = null;
    const all: SiteCfg[] = this.scope();
    const mUrl: RegExpExecArray | null = /\/vod\/detail\/id\/(\d+)/i.exec(w);
    const mTag: RegExpExecArray | null = /^(.{1,20}?)\s*[#＃]\s*(\d{3,})$/.exec(w);
    // 纯数字门槛放到 5 位：1917 / 2012 这类数字片名不会被误判成 id
    const mNum: RegExpExecArray | null = /^(\d{5,})$/.exec(w);
    if (mUrl !== null) {
      id = mUrl[1];
      const mHost: RegExpExecArray | null = /^https?:\/\/([^\/]+)/i.exec(w);
      if (mHost !== null) {
        const host: string = mHost[1].toLowerCase();
        for (const s of all) {
          if (s.api.toLowerCase().indexOf(host) >= 0) {
            site = s;
            break;
          }
        }
      }
    } else if (mTag !== null) {
      id = mTag[2];
      const nm: string = mTag[1].trim();
      for (const s of all) {
        if (s.name === nm || s.name.indexOf(nm) >= 0) {
          site = s;
          break;
        }
      }
      if (site === null) {
        this.msg = '没有叫「' + nm + '」的站点';
        return false;
      }
    } else if (mNum !== null) {
      id = mNum[1];
    } else {
      return false;
    }
    if (site === null) {
      site = this.scopeCur();
    }
    if (site === null) {
      this.msg = this.bgmMode ? '没有可用的番剧站' : '没有可用的资源站';
      return false;
    }
    // 跳走就等于这一轮搜索结束
    this.gen++;
    this.wd = '';
    router.pushUrl({
      url: 'pages/Detail',
      params: { key: site.key, vodId: id, name: '', pic: '' }
    }).catch(() => {});
    return true;
  }

  private async doSearch(): Promise<void> {
    const w = this.wd.trim();
    if (!w) {
      this.msg = '请输入关键词';
      return;
    }
    if (this.tryDirect(w)) {
      return;
    }
    const ctx = getContext(this) as common.Context;
    this.history = this.addHistory(ctx, w);
    // 搜索一开始就清空输入框：关键词已经进了历史 chip，框里不用再留一份
    this.wd = '';
    this.confirmClear = false;
    this.loading = true;
    this.msg = '';
    this.items = [];
    this.qualityMap = new Map<string, string>();
    this.scanDone = '';
    this.scanMeta = '';
    this.scanAt = 0;
    this.scanTotal = 0;
    this.scanFrom = 0;
    this.scanSite = '';
    // 新一轮搜索：分批队列整个作废，别把上一轮的站带进来
    this.aggQueue = [];
    this.aggPos = 0;
    this.aggRest = 0;
    this.aggTotal = 0;
    this.aggBusy = false;
    // 两个号各管一件事，别混：
    //   searchId —— 每轮搜索 +1。旧一轮的收尾不许动新一轮的界面（换关键词时最容易撞）；
    //   gen      —— 取消信号。进详情页 / 页面被盖住 / 退后台时 +1，在跑的站点任务看到就收手。
    this.searchId++;
    const myId: number = this.searchId;
    this.gen++;
    const gen: number = this.gen;
    const onQuality = (key: string, label: string): void => {
      const m: Map<string, string> = new Map<string, string>(this.qualityMap);
      m.set(key, label);
      this.qualityMap = m;
    };
    let hidden: number = 0;
    try {
      if (this.agg) {
        // 网页模式规则要在隐藏 WebView 里真跑页面，一个站就能拖十几秒，
        // 聚合时跳过；关掉聚合单独搜这个站才有结果
        const all: SiteCfg[] = this.scope();
        const cur: SiteCfg | null = this.scopeCur();
        const targets: SiteCfg[] = [];
        const slow: SiteCfg[] = [];
        // 当前站排最前：用户多半是在这个站的片单里点到搜索的，它最可能有片
        if (cur !== null) {
          if (this.bgmMode || !SiteApi.isWebRule(cur)) {
            targets.push(cur);
          }
        }
        for (const s of all) {
          if (cur !== null && s.key === cur.key) {
            continue;
          }
          if (SiteApi.isWebRule(s)) {
            // 番剧模式下网页规则站不能丢（用户就是限定在番剧站里搜），
            // 挪到队尾：它们要在 WebView 里跑十几秒，别挡住快的
            if (this.bgmMode) {
              slow.push(s);
            }
            continue;
          }
          targets.push(s);
        }
        for (const s of slow) {
          targets.push(s);
        }
        if (targets.length === 0) {
          this.msg = this.bgmMode ? '没有可用的番剧站' : '没有可用的资源站';
          this.loading = false;
          return;
        }
        // 站多就分批：规则站在 native 里共用同一个 JS 上下文，物理串行，
        // 一次铺 44 个站的结果是 30 秒只跑完两三个。先搜前 10 个把结果顶上屏，
        // 剩下的留给「继续搜索」接着来。
        this.aggWd = w;
        this.aggQueue = targets;
        const first: SiteCfg[] = targets.slice(0, AGG_BATCH);
        this.aggPos = first.length;
        this.aggRest = targets.length - first.length;
        this.aggTotal = targets.length;
        this.runAggBatch(w, first, all);
        return;
      }
      const site: SiteCfg | null = this.scopeCur();
      if (site === null) {
        this.msg = this.bgmMode ? '没有可用的番剧站' : '没有可用的资源站';
        this.loading = false;
        return;
      }
      this.scanTotal = 1;
      this.scanAt = 1;
      this.scanSite = site.name;
      const r = await SiteApi.search(site, w, 1);
      if (this.gen !== gen) {
        this.loading = false;
        return;
      }
      if (this.irrelevant(r.items, w)) {
        this.msg = '「' + site.name + '」搜不到关键词 · 打开聚合或换站';
        this.scanDone = '已搜 1 个站点';
        this.loading = false;
        return;
      }
      const got: VodItem[] = [];
      for (const it of r.items) {
        it.site_key = site.key;
        if (this.allowed(it)) {
          got.push(it);
        } else {
          hidden++;
        }
      }
      this.items = got;
      if (got.length > 0 && !this.bgmMode) {
        RatingStore.warm(got);
        QualityProbe.enqueueGroups(this.scope(), got, onQuality);
      }
      this.scanDone = '已搜 1 个站点';
      this.loading = false;
    } catch (e) {
      this.msg = '搜索失败：' + (e as Error).message;
      this.loading = false;
    }
  }

  /**
   * 跑一批聚合：8 条车道 + 总预算 + 收尾。
   *
   * 批与批之间不清 items，结果只往后累加；每批独立算预算和计数，
   * 「继续搜索」就是拿队列里下一批再调一次。
   */
  private runAggBatch(w: string, batch: SiteCfg[], all: SiteCfg[]): void {
    const myId: number = this.searchId;
    const gen: number = this.gen;
    const onQuality = (key: string, label: string): void => {
      const m: Map<string, string> = new Map<string, string>(this.qualityMap);
      m.set(key, label);
      this.qualityMap = m;
    };
    let hidden: number = 0;
    let failed: number = 0;
    let done: number = 0;
    let finalized: boolean = false;
    let budgetHit: boolean = false;
    let softStop: boolean = false;
    let timer: number = -1;
    let graceTimer: number = -1;
    const skipped: string[] = [];
    this.scanTotal = batch.length;
    this.scanAt = 0;
    this.scanFrom = this.aggPos - batch.length + 1;
    this.aggBusy = true;

    /** 收尾只做一次：本批搜完、或是到点收网，都从这里出去 */
    const finish = (): void => {
      if (finalized) {
        return;
      }
      finalized = true;
      if (timer >= 0) {
        clearTimeout(timer);
      }
      if (graceTimer >= 0) {
        clearTimeout(graceTimer);
      }
      this.aggBusy = false;
      if (this.searchId !== myId) {
        return;
      }
      this.loading = false;
      if (this.gen !== gen) {
        this.scanDone = '已停止 · 本批已搜 ' + done + ' 个站点';
        return;
      }
      if (skipped.length > 0) {
        this.msg = '已跳过不支持搜索：' + skipped.join('、');
      }
      if (this.items.length === 0) {
        // 全部站点都被判成「不认关键词」时，那条 skipped 提示比
        // 「没有搜到结果」更有用（用户得知道为什么），别让它被覆盖
        this.msg = this.msg.length > 0
          ? this.msg + ' · 没搜到相关结果'
          : (hidden > 0 ? '结果已按家长锁隐藏，解锁后可见'
            : '没有搜到结果 · 可粘贴详情页链接或「站点#id」直达');
      }
      // 左栏顶条只报进度，条数与剩余挪到海报墙那条的右半
      const at: number = this.scanFrom + (done > 0 ? done : 1) - 1;
      this.scanDone = '已搜 ' + String(at) + '/' + String(this.aggTotal) + ' 站';
      const bits: string[] = [];
      if (budgetHit) {
        bits.push('超时收网');
      }
      if (failed > 0) {
        bits.push(String(failed) + ' 站失败');
      }
      if (this.aggRest > 0) {
        bits.push('尚余 ' + String(this.aggRest) + ' 站未搜');
      }
      this.scanMeta = bits.join(' · ');
    };

    let next: number = 0;
    const lane = async (): Promise<void> => {
      while (true) {
        if (this.gen !== gen || finalized) {
          return;
        }
        // 预算到点只停止派新站，不等同于丢结果
        if (softStop) {
          return;
        }
        const i: number = next;
        if (i >= batch.length) {
          return;
        }
        next = i + 1;
        const s: SiteCfg = batch[i];
        try {
          const r = await SiteApi.search(s, w, 1);
          if (this.gen !== gen || finalized) {
            return;
          }
          // 不认关键词的站点直接跳过，别把最新更新混进搜索结果
          if (this.irrelevant(r.items, w)) {
            skipped.push(s.name);
          } else {
            const got: VodItem[] = [];
            for (const it of r.items) {
              it.site_key = s.key;
              if (this.allowed(it)) {
                got.push(it);
              } else {
                hidden++;
              }
            }
            if (got.length > 0) {
              // 一个站搜完就并一批进列表：先出来的先能点，不用等整批搜完
              this.items = this.items.concat(got);
              if (!this.bgmMode) {
                RatingStore.warm(got);
                QualityProbe.enqueueGroups(all, got, onQuality);
              }
            }
          }
        } catch (e) {
          failed++;
          hilog.warn(0x0000, 'TVBOX_SEARCH', '%{public}s',
            '聚合失败 ' + s.key + '：' + (e as Error).message);
        }
        if (this.gen !== gen || finalized) {
          return;
        }
        done++;
        this.scanAt = done;
      }
    };
    timer = setTimeout(() => {
      if (this.gen !== gen || finalized) {
        return;
      }
      budgetHit = true;
      // 只停止派发，不丢结果：已经发出去的站还在跑（规则站串行，当前站常常
      // 三十几秒），它回来时照样能上屏。宽限到点还没收工才硬收。
      softStop = true;
      graceTimer = setTimeout(() => {
        finish();
      }, AGG_GRACE_MS);
    }, AGG_BUDGET_MS);
    const lanes: Promise<void>[] = [];
    const width: number = batch.length < AGG_CONCURRENCY ? batch.length : AGG_CONCURRENCY;
    for (let k = 0; k < width; k++) {
      lanes.push(lane());
    }
    // 收尾交给 finish：不能在这里 await，不然预算到点也醒不过来
    Promise.all(lanes).then(() => finish()).catch(() => finish());
  }

  /** 「继续搜索」：从队列里取下一批接着搜，已有结果保留 */
  private searchMore(): void {
    if (this.aggBusy || this.loading) {
      return;
    }
    const from: number = this.aggPos;
    if (from >= this.aggQueue.length) {
      return;
    }
    const to: number = from + AGG_BATCH < this.aggQueue.length
      ? from + AGG_BATCH : this.aggQueue.length;
    const batch: SiteCfg[] = this.aggQueue.slice(from, to);
    this.aggPos = to;
    this.aggRest = this.aggQueue.length - to;
    this.loading = true;
    this.msg = '';
    this.scanDone = '';
    this.scanMeta = '';
    this.runAggBatch(this.aggWd, batch, this.scope());
  }

  private goDetail(item: VodItem): void {
    // 进详情页就等于「这一轮搜索到此为止」，剩下的站点不搜了
    this.gen++;
    const site: SiteCfg | null = this.scopeCur();
    let key: string = item.site_key ? item.site_key : '';
    if (!key && site !== null) {
      key = site.key;
    }
    router.pushUrl({
      url: 'pages/Detail',
      params: { key: key, vodId: String(item.vod_id), name: item.vod_name, pic: item.vod_pic }
    }).catch(() => {});
  }

  // ---------------- UI ----------------

  /**
   * 胶囊的文案和强调态必须在 Builder 内部读状态：
   * @Builder 的参数是**按值传递**的，外面算好传进来，状态变了里面不会刷新
   * （表现就是「聚合：关」永远不变成「聚合：开」，橙色底也不亮）。
   */
  private pillLabel(id: string): string {
    return id === 'agg' ? (this.agg ? '聚合：开' : '聚合：关') : '返回';
  }

  private pillAccent(id: string): boolean {
    return id === 'agg' && this.agg;
  }

  /** 顶栏右侧胶囊，跟记录/设置页同一套 */
  @Builder
  topPill(id: string) {
    Row() {
      Text(this.pillLabel(id))
        .fontSize(13.5)
        .fontWeight(this.pillAccent(id) ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.pillAccent(id) ? '#150A04' : (this.hot(id) ? '#FFD9BC' : '#C9C9D4'))
    }
    .height(40)
    .padding({ left: 18, right: 18 })
    .borderRadius(20)
    .backgroundColor(this.pillAccent(id) ? '#FF8A3D'
      : (this.hot(id) ? '#1C1D25' : '#12FFFFFF'))
    .border({
      width: 1,
      color: this.pillAccent(id) ? Color.Transparent : (this.hot(id) ? '#FFD9BC' : '#22FFFFFF')
    })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.focusId = id; })
    .onBlur(() => { this.clearHot(id); })
    .onHover((isHover: boolean) => { this.hoverId = isHover ? id : ''; })
    .onClick(() => {
      if (id === 'agg') {
        this.agg = !this.agg;
      } else if (id === 'back') {
        router.back();
      }
    })
  }

  /** 历史词 chip：点一下就按这个词搜 */
  @Builder
  historyChip(word: string, idx: number) {
    Row() {
      Text(word)
        .fontSize(13)
        .fontColor(this.hot('h' + idx) ? '#150A04' : '#C9C9D4')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 168 })
    }
    .height(36)
    .padding({ left: 14, right: 14 })
    .borderRadius(18)
    .backgroundColor(this.hot('h' + idx) ? '#FF8A3D' : '#12FFFFFF')
    .border({
      width: 1,
      color: this.hot('h' + idx) ? Color.Transparent : '#22FFFFFF'
    })
    .margin({ right: 8, bottom: 10 })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.focusId = 'h' + idx; })
    .onBlur(() => { this.clearHot('h' + idx); })
    .onHover((isHover: boolean) => { this.hoverId = isHover ? 'h' + idx : ''; })
    .onClick(() => {
      this.wd = word;
      this.doSearch();
    })
  }

  /** 清空历史：两次点击，防遥控误触 */
  @Builder
  clearPill() {
    Row() {
      Text(this.confirmClear ? '确认清空' : '清空历史')
        .fontSize(12.5)
        .fontColor(this.confirmClear ? '#FF8A6B' : '#7E7E8A')
    }
    .height(34)
    .padding({ left: 12, right: 12 })
    .borderRadius(10)
    .backgroundColor(this.confirmClear ? '#22FF8A3D' : Color.Transparent)
    .margin({ top: 6 })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onClick(() => {
      if (!this.confirmClear) {
        this.confirmClear = true;
        return;
      }
      const ctx = getContext(this) as common.Context;
      FileStore.remove(ctx, this.histFile());
      this.history = [];
      this.confirmClear = false;
    })
  }

  /** 左侧：搜索历史列表空间 */
  @Builder
  historyPane() {
    Column() {
      // 顶条左半：即时进度 + 继续搜索。和海报墙上方那条在同一水平线上，
      // 左半说「搜到第几个站」，右半说「出来几条、还剩多少」。
      if (this.scanTotal > 0) {
        Row({ space: 8 }) {
          if (this.loading) {
            LoadingProgress()
              .width(13)
              .height(13)
              .color('#FF8A3D')
          }
          Text(this.loading
            ? (this.agg
              ? ('搜索中 ' + String(Math.min(this.scanFrom + this.scanAt, this.aggTotal)) + '/' +
                String(this.aggTotal) + ' 站')
              : ('搜索中 · ' + this.scanSite))
            : this.scanDone)
            .fontSize(12.5)
            .fontColor(this.loading ? '#FFB58A' : '#8E8E9A')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (!this.loading && this.aggRest > 0) {
            // 规则站串行，一次搜不完全部；剩下的在这里一键接着搜
            Text('继续搜索')
              .fontSize(12)
              .fontColor('#150A04')
              .backgroundColor('#FFB37A')
              .borderRadius(9)
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              .onClick(() => {
                this.searchMore();
              })
          }
        }
        .width('100%')
        .height(30)
        .margin({ top: 10, bottom: 8 })
        .alignItems(VerticalAlign.Center)
      }

      Row() {
        Text('搜索历史')
          .fontSize(13)
          .fontColor('#8E8E9A')
      }
      .width('100%')
      // 有顶条时不占位；没搜索时留出与搜索框的间距
      .margin({ top: this.scanTotal > 0 ? 4 : 14 })

      if (this.history.length === 0) {
        Text('搜过的关键词会留在这里')
          .fontSize(12.5)
          .fontColor('#5C5C68')
          .width('100%')
          .margin({ top: 16 })
        Blank()
      } else {
        Scroll() {
          Column() {
            Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Start, alignContent: FlexAlign.Start }) {
              ForEach(this.history, (w: string, idx: number) => {
                this.historyChip(w, idx)
              }, (w: string) => w)
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .justifyContent(FlexAlign.Start)
        }
        .scrollBar(BarState.Off)
        .layoutWeight(1)
        // 关键：ArkUI 通用 .align() 默认是 Alignment.Center。Scroll 的内容比视口矮时，
        // 整块 chip 流会被摆在垂直正中，光改 Flex 的 alignItems / alignContent 没用。
        .align(Alignment.TopStart)
        .margin({ top: 16 })

        this.clearPill()
      }
    }
    .width(224)
    .height('100%')
    .justifyContent(FlexAlign.Start)
    .padding({ right: 16, top: 0, bottom: 16 })
    .margin({ left: 44 })
  }

  /** 右侧：结果区 */
  /**
   * 海报墙顶条：左边放提示（跳过不支持的站等），右边放结果摘要。
   * 进度和「继续搜索」在左栏顶条，两半共用一条水平线。
   */
  @Builder
  headStrip() {
    Row({ space: 6 }) {
      if (this.msg.length > 0) {
        Text(this.msg)
          .fontSize(13)
          .fontColor('#FF8A6B')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      } else {
        Blank()
      }
      if (this.items.length > 0) {
        Text(String(this.items.length) + ' 条' + (this.scanMeta.length > 0 ? '｜' : ''))
          .fontSize(12.5)
          .fontColor('#FFB37A')
          .maxLines(1)
      }
      if (this.scanMeta.length > 0) {
        Text(this.scanMeta)
          .fontSize(12.5)
          .fontColor('#FFB37A')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .width('100%')
    .height(30)
    .padding({ left: 24, right: 36 })
    .margin({ top: 10, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  resultPane() {
    Column() {
      // 有搜索在跑、或刚跑完，顶上就挂这条进度；没搜过不占位
      if (this.scanTotal > 0) {
        this.headStrip()
      }

      // 提示平时在顶条左边；没搜索在跑（顶条不占位）时单独顶一行，别让错误信息丢掉
      if (this.scanTotal === 0 && this.msg.length > 0) {
        Text(this.msg)
          .fontSize(13)
          .fontColor('#FF8A6B')
          .width('100%')
          .margin({ top: 2, bottom: 8, left: 24 })
      }

      // 只有「还一条结果都没有」时才整块转圈；已经有结果就一边搜一边继续长新的，
      // 半路把网格换成 loading 等于把用户刚看到的卡片擦掉
      if (this.loading && this.items.length === 0) {
        Column() {
          LoadingProgress().width(44).height(44)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.items.length === 0) {
        Column({ space: 12 }) {
          Text(this.bgmMode ? '输入番剧名开始搜索' : '输入片名开始搜索')
            .fontSize(20)
            .fontColor('#DDDDE6')
          Text('也可以点左边的历史关键词')
            .fontSize(13)
            .fontColor('#7E7E8A')
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        Grid() {
          ForEach(this.items, (item: VodItem) => {
            GridItem() {
              PosterCard({
                item: item,
                cardW: 0,
                cardH: 264,
                quality: this.qualityMap.get(QualityProbe.keyOf(
                  item.site_key ? item.site_key : '', String(item.vod_id))) ?? '',
                siteLabel: this.siteLabelOf(item.site_key ? item.site_key : ''),
                onSelect: () => this.goDetail(item)
              })
            }
          }, (item: VodItem) => String(item.site_key ? item.site_key : '') + '_' + String(item.vod_id))
        }
        .columnsTemplate('1fr 1fr 1fr 1fr')
        .columnsGap(16)
        .rowsGap(20)
        .padding({ left: 24, right: 36, top: 2, bottom: 26 })
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .cachedCount(4)
      }
    }
    .layoutWeight(1)
    .height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // ---------- 背景：与其它页面同一套暗底 + 顶部琥珀暖光 ----------
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [['#1F1A1208', 0.0], ['#0C08090B', 0.45], ['#08090B', 1.0]]
        })

      Row() {
        SideNav({ active: this.bgmMode ? 8 : 1 })
        // layoutWeight(1)：写 width('100%') 会把左侧 88 的导航栏顶出屏幕
        Column() {
          // ---------- 顶栏 ----------
          Row() {
            Row({ space: 12 }) {
              Text(this.bgmMode ? '番剧搜索' : '搜索')
                .fontSize(34)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFFFFF')
              Text(this.agg
                ? (this.bgmMode ? '聚合全部番剧站' : '聚合全部可用站点')
                : this.siteName)
                .fontSize(12.5)
                .fontColor('#8E8E9A')
                .padding({ left: 9, right: 9, top: 3, bottom: 3 })
                .borderRadius(7)
                .backgroundColor('#12FFFFFF')
            }
            .alignItems(VerticalAlign.Center)

            Blank()

            Row({ space: 10 }) {
              this.topPill('agg')
              this.topPill('back')
            }
          }
          .width('100%')
          .height(56)
          .padding({ left: 44, right: 36 })
          .margin({ top: 26 })

          // ---------- 搜索输入行 ----------
          Row({ space: 12 }) {
            TextInput({ text: this.wd, placeholder: this.bgmMode ? '输入番剧名，OK 键搜索' : '输入片名，OK 键搜索' })
              .layoutWeight(1)
              .height(48)
              .fontSize(16)
              .fontColor('#FFFFFF')
              // placeholder 字号要单独用 placeholderFont 设，fontSize 管不到它
              .placeholderFont({ size: 13 })
              .placeholderColor('#777780')
              .backgroundColor('#12FFFFFF')
              .borderRadius(14)
              .border({ width: 1, color: '#22FFFFFF' })
              .padding({ left: 18, right: 18 })
              .onChange((v: string) => { this.wd = v; })
              .onSubmit(() => { this.doSearch(); })
            Button('搜索')
              .height(48)
              .fontSize(14)
              .fontColor('#150A04')
              .backgroundColor('#FF8A3D')
              .borderRadius(14)
              .padding({ left: 24, right: 24 })
              .onClick(() => { this.doSearch(); })
          }
          .width('100%')
          .padding({ left: 44, right: 36 })
          .margin({ top: 6 })

          // ---------- 左：历史 chip / 右：结果 ----------
          Row() {
            this.historyPane()
            this.resultPane()
          }
          .width('100%')
          .layoutWeight(1)
          // 默认 Center 对齐：左栏 height 100% 再带外边距时会整体上浮，
          // 顶条就跟海报墙那条错开几 vp。两端都从顶部起排才对齐。
          .alignItems(VerticalAlign.Top)
        }
        .layoutWeight(1)
        .height('100%')
      }
      .width('100%')
      .height('100%')

      // 网页模式（XPath）规则的搜索要在真页面里跑，这里挂一个隐藏 WebView
      SniffWeb()
    }
    .width('100%')
    .height('100%')
  }
}
