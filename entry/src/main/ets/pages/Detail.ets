import { router, LengthMetrics } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { AppState } from '../utils/AppState';
import { SniffWeb } from '../components/SniffWeb';
import { GateWebView } from '../components/GateWebView';
import { SiteApi, SharePick } from '../utils/SiteApi';
import { gateWeb, GateResult } from '../utils/GateWeb';
import { GuardApi } from '../utils/GuardApi';
import { GuardSite } from '../utils/GuardSite';
import { MarkStore, VodMark } from '../utils/MarkStore';
import { PlayUrlResolver } from '../utils/PlayUrlResolver';
import { NetDiskResolver } from '../utils/NetDiskResolver';
import { PlayLine } from '../model/TvBoxModels';
import { SiteCfg } from '../model/TvBoxModels';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VodDetail, VodEpisode, VodItem } from '../model/VodItem';
import { RatingStore } from '../utils/RatingStore';
import { PosterStore } from '../utils/PosterStore';
import { ImageCache } from '../utils/ImageCache';
import { PlayProgress } from '../utils/PlayProgress';
import { PRESS_OPACITY } from '../utils/UiFx';

interface DetailParams {
  key: string;
  /** 首页传的是 siteKey，两个都认，免得换页面进来站点丢了 */
  siteKey?: string;
  vodId: string;
  /** 列表页顺手把片名/海报带过来：网页规则站的详情页本身没有这两样，等它返回就是空的 */
  name?: string;
  pic?: string;
  /** 豆瓣简介：站点详情不给简介时用它兜底，别让右栏空成「暂无简介」 */
  content?: string;
  /** 首页的豆瓣卡片知道自己对应哪部豆瓣条目，直接带过来，省一次按名搜索 */
  dbId?: string;
}

/**
 * 详情页：海报 + 简介 + 多线路切换 + 选集 + 收藏。
 * 线路名（vod_play_from）同时也是播放时的 flag，用于匹配配置里的解析接口。
 */
@Entry
@Component
struct Detail {
  @State name: string = '';
  @State pic: string = '';
  @State remarks: string = '';
  @State typeName: string = '';
  @State year: string = '';
  /** 豆瓣元信息：类型标签 / 片长 / 地区。拿不到就用采集站的分类名兜底 */
  @State mGenre: string[] = [];
  @State mDuration: string[] = [];
  @State mCountry: string[] = [];
  @State content: string = '';
  @State actor: string = '';
  @State director: string = '';
  @State lines: PlayLine[] = [];
  @State lineIdx: number = 0;
  @State loading: boolean = true;
  @State err: string = '';
  /** 站点要人机验证时展开浏览器让用户点一下 */
  @State gateVisible: boolean = false;
  /** 验证过程的提示（加载中 / 需要点验证） */
  @State gateNote: string = '';
  private gateTried: boolean = false;
  @State fav: boolean = false;
  /** 刮削到的本地海报；空则用站点图 */
  @State poster: string = '';
  /** 站点图落到本地后的路径：豆瓣图直连 403，只能先下载再画 */
  @State picLocal: string = '';
  /** 看过的集名（跨线路按集名合并）：按钮压暗 */
  @State watchedEps: string[] = [];
  /** 最近起播的那一集：橙字 + 橙框，也就是「上次看到」 */
  @State lastEp: string = '';
  @StorageProp('posterTick') @Watch('onPosterTick') posterTick: number = 0;
  /** 评分后台补齐信号：读它可让角标重绘 */
  @StorageProp('ratingTick') ratingTick: number = 0;
  /** 遥控器焦点标记（自绘焦点，不用系统默认描边） */
  @State focusId: string = '';
  private doubanId: string = '';
  private siteKey: string = '';
  private vodId: string = '';
  /** 本次进入详情页是否真的点过播放：从播放页返回时才回写历史，避免点开看看就把记录顶到最前 */
  private playedInThisVisit: boolean = false;

  onPosterTick(): void {
    this.syncPoster();
  }

  /** 详情字段拼成一个列表项，交给刮削器复用同一套逻辑 */
  private asItem(): VodItem {
    const it: VodItem = {
      vod_id: this.vodId,
      vod_name: this.name,
      vod_pic: this.pic,
      vod_douban_id: this.doubanId,
      vod_year: this.year
    };
    return it;
  }

  /** 本地刮削图存在就用它，否则留空让站点图兜底 */
  private syncPoster(): void {
    this.poster = PosterStore.localOf(this.asItem());
  }

  aboutToAppear(): void {
    const raw = router.getParams();
    if (raw === null || raw === undefined) {
      this.err = '没有拿到影片信息';
      this.loading = false;
      return;
    }
    const p = raw as DetailParams;
    this.siteKey = p.key !== undefined && p.key.length > 0 ? p.key
      : (p.siteKey === undefined ? '' : p.siteKey);
    this.vodId = p.vodId ?? '';
    // 列表页带过来的片名/海报先顶上，详情接口回来再覆盖（网页规则站的详情页给不出这两样）
    if (p.name !== undefined && p.name.length > 0) {
      this.name = p.name;
    }
    if (p.pic !== undefined && p.pic.length > 0) {
      this.pic = p.pic;
      this.ensurePic();
    }
    // 豆瓣带过来的简介先顶上，详情接口有更长的就用接口的
    if (p.content !== undefined && p.content.length > 0) {
      this.content = p.content;
    }
    // 豆瓣条目 id 也带上：站点不给 vod_douban_id 时，简介/类型还能去豆瓣问一次
    if (p.dbId !== undefined && p.dbId.length > 0) {
      this.doubanId = p.dbId;
    }
    this.refreshWatched();
    this.load();
  }

  aboutToDisappear(): void {
    gateWeb.cancel();
  }

  /**
   * 站点把播放地址藏在网页人机验证后面时的兜底。
   *
   * 盘库这类站的详情接口只返回片名和海报，真正的网盘链接要过一道
   * Cloudflare Turnstile：插件在 QuickJS 里既渲染不了控件也伪造不出 token，
   * 所以只能开一个真浏览器把这道验证走完（无感模式多半自动过，
   * 过不去就把窗口露出来让用户点一下），再从页面自己的请求里把分享链捞出来。
   */
  private async gateFallback(site: SiteCfg, d: VodDetail): Promise<void> {
    if (this.gateTried || !GuardSite.isGuard(site)) {
      this.err = '这个片源没有返回播放地址';
      this.gateNote = '';
      return;
    }
    // 站点域名只存在于插件字节码里，只能靠它刚发出的请求反推（GuardApi 观测到的）
    const origin: string = GuardApi.lastOrigin;
    if (origin.length === 0) {
      this.err = '这个片源没有返回播放地址';
      this.gateNote = '';
      return;
    }
    this.gateTried = true;
    gateWeb.setShowHook((v: boolean) => {
      this.gateVisible = v;
    });
    this.gateNote = '正在校验站点访问权限…';
    this.err = '';
    hilog.info(0x0000, 'TVBOX_GATE', '%{public}s', 'gate fallback site=' + site.name +
      ' origin=' + origin + ' id=' + this.vodId);
    // 20 秒只够无感验证；真要用户动手时 GateWeb 会自己把等待延长到 45 秒
    const got: GateResult = await gateWeb.fetch(origin, this.vodId, 20000);
    this.gateVisible = false;
    this.gateNote = '';
    const picks: SharePick[] = [];
    for (const l of got.links) {
      const p: SharePick = new SharePick();
      p.platform = l.platform;
      p.url = l.url;
      picks.push(p);
    }
    let onlyUnsupported: string = '';
    if (picks.length > 0) {
      await SiteApi.applyShareLinks(d, picks);
      this.lines = SiteApi.parseLines(d);
      onlyUnsupported = this.dropUnsupportedOnly();
    }
    if (this.lines.length === 0) {
      if (onlyUnsupported.length > 0) {
        this.err = '这个片源只给了' + onlyUnsupported + '分享，暂不支持播放';
      } else {
        this.err = got.why.length > 0 ? ('这个片源需要网页验证：' + got.why) : '这个片源没有返回播放地址';
      }
    } else {
      this.lineIdx = this.pickDefaultLine();
    }
  }

  /** 从播放页返回时要重读：刚看完的那一集变成「上次看到」，历史里的集名也跟着改 */
  onPageShow(): void {
    this.refreshWatched();
    if (this.playedInThisVisit) {
      this.playedInThisVisit = false;
      this.syncHistoryEp();
    }
  }

  /**
   * 从按集观看记录里挑出本片的集。
   * progId 形如 <siteKey>_<vodId>_<线路名>_<集名>，线路可能换过，
   * 所以按集名合并、取同名的最大时间戳，跨线路也算看过。
   */
  /** progId = <siteKey>_<vodId>_<线路名>_<集名>，取最后一段集名 */
  private epNameOf(progId: string, prefix: string): string {
    if (progId.indexOf(prefix) !== 0) {
      return '';
    }
    const rest: string = progId.substring(prefix.length);
    const sep: number = rest.lastIndexOf('_');
    return sep >= 0 ? rest.substring(sep + 1) : rest;
  }

  private async refreshWatched(): Promise<void> {
    if (this.siteKey.length === 0 || this.vodId.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.Context;
    const all: Record<string, number> = await PlayProgress.watched(ctx);
    const oldIds: string[] = await PlayProgress.progressIds(ctx);
    const prefix: string = this.siteKey + '_' + this.vodId + '_';
    const byEp: Map<string, number> = new Map<string, number>();
    // 升级前的进度表：能证明「看过」，但没有时间，记 0
    for (const k of oldIds) {
      const nm: string = this.epNameOf(k, prefix);
      if (nm.length > 0 && !byEp.has(nm)) {
        byEp.set(nm, 0);
      }
    }
    // 新的按集记录：带时间戳，覆盖上面的 0
    for (const k of Object.keys(all)) {
      const nm: string = this.epNameOf(k, prefix);
      if (nm.length === 0) {
        continue;
      }
      const ts: number = all[k] ?? 0;
      if (ts > (byEp.get(nm) ?? 0)) {
        byEp.set(nm, ts);
      }
    }
    const eps: string[] = [];
    let latest: string = '';
    let latestTs: number = 0;
    byEp.forEach((ts: number, nm: string) => {
      eps.push(nm);
      if (ts > latestTs) {
        latestTs = ts;
        latest = nm;
      }
    });
    // 老数据连进度都没留下时，用播放历史兜出「上次看到」那一集。
    // 历史按影片去重，只有最近一条，remarks 格式是「集名 · 线路名」。
    if (latest.length === 0) {
      const his: VodMark[] = MarkStore.listHistory(ctx);
      for (const m of his) {
        if (m.siteKey === this.siteKey && m.vodId === this.vodId) {
          const dot: number = m.remarks.indexOf(' · ');
          const nm: string = dot >= 0 ? m.remarks.substring(0, dot) : m.remarks;
          if (nm.length > 0) {
            if (eps.indexOf(nm) < 0) {
              eps.push(nm);
            }
            latest = nm;
          }
          break;
        }
      }
    }
    this.watchedEps = eps;
    this.lastEp = latest;
  }

  /**
   * 把历史里「看到哪一集」改成实际最近起播的那一集。
   * 播放器用上/下集切集时只换 progId、不回写历史，所以从播放页返回时补写一次；
   * 顺便更新 time，让刚看过的片子回到历史最前。
   */
  private async syncHistoryEp(): Promise<void> {
    if (this.siteKey.length === 0 || this.vodId.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.Context;
    const all: Record<string, number> = await PlayProgress.watched(ctx);
    const prefix: string = this.siteKey + '_' + this.vodId + '_';
    let latestKey: string = '';
    let latestTs: number = 0;
    for (const k of Object.keys(all)) {
      if (k.indexOf(prefix) !== 0) {
        continue;
      }
      const ts: number = all[k] ?? 0;
      if (ts > latestTs) {
        latestTs = ts;
        latestKey = k;
      }
    }
    if (latestKey.length === 0) {
      return;   // 老数据只有进度表、没有按集记录：保留点播时写的那条
    }
    const rest: string = latestKey.substring(prefix.length);
    const sep: number = rest.lastIndexOf('_');
    const epName: string = sep >= 0 ? rest.substring(sep + 1) : rest;
    const lineName: string = sep >= 0 ? rest.substring(0, sep) : '';
    if (epName.length === 0) {
      return;
    }
    MarkStore.addHistory(ctx, this.makeMark(epName + (lineName.length > 0 ? ' · ' + lineName : '')));
  }

  private async load(): Promise<void> {
    let site = AppState.findSite(this.siteKey);
    if (site === null) {
      site = AppState.currentSite;
    }
    if (site === null) {
      this.err = '没有可用的资源站';
      this.loading = false;
      return;
    }
    const ctx = getContext(this) as common.Context;
    this.fav = MarkStore.isFav(ctx, site.key, this.vodId);
    try {
      const d = await SiteApi.getDetail(site, this.vodId);
      if (d === null) {
        this.err = '没有取到影片详情';
        this.loading = false;
        return;
      }
      // 网页模式（XPath）规则只给选集链接、没有影片元信息，别把列表带过来的片名清掉
      const dn: string = d.vod_name ?? '';
      if (dn.length > 0) {
        this.name = dn;
      }
      const dp: string = d.vod_pic ?? '';
      if (dp.length > 0) {
        this.pic = dp;
      }
      this.ensurePic();
      const did: string | number | undefined = d.vod_douban_id;
      const didText: string = typeof did === 'number' ? (did > 0 ? Math.floor(did).toString() : '')
        : (typeof did === 'string' ? did.trim() : '');
      // 站点没给就保留首页带过来的那个，别把它清成空
      if (didText.length > 0) {
        this.doubanId = didText;
      }
      this.remarks = d.vod_remarks ?? '';
      this.typeName = d.type_name ?? '';
      // 升级前的历史记录没有分类名，点开一次就补上（不改时间、不重排），
      // 历史页才能精确判断它属不属于敏感词分类
      MarkStore.patchHistoryType(ctx, this.siteKey, this.vodId, this.typeName);
      // 站点换图床后老记录里的海报地址会变成死链，用刚取到的新地址修正，
      // 历史 / 收藏页下次进来就能显示（不改时间、不重排）
      if (this.pic.length > 0) {
        MarkStore.patchPic(ctx, this.siteKey, this.vodId, this.pic);
      }
      this.year = d.vod_year ?? '';
      const siteContent: string = (d.vod_content ?? '').replace(/<[^>]+>/g, '').trim();
      // 站点不给简介时保留豆瓣那条（首页带过来的），别把已有的简介洗成空
      if (siteContent.length > 0) {
        this.content = siteContent;
      }
      // 演职员：苹果CMS 是逗号分隔串，偶尔夹 HTML 标签，清掉再显示
      this.actor = (d.vod_actor ?? '').replace(/<[^>]+>/g, '').trim();
      this.director = (d.vod_director ?? '').replace(/<[^>]+>/g, '').trim();
      this.lines = SiteApi.parseLines(d);
      const onlyUnsupported: string = this.dropUnsupportedOnly();
      // 豆瓣类型 / 片长 / 简介：缓存有就立刻上屏，缓存缺简介时 ensureMeta 会补一次
      if (this.doubanId.length > 0) {
        const cached = RatingStore.metaCached(this.doubanId);
        if (cached !== null) {
          this.mGenre = cached.genres;
          this.mDuration = cached.durations;
          this.mCountry = cached.countries;
          if (this.content.length === 0 && cached.intro.length > 0) {
            this.content = cached.intro;
          }
        }
        RatingStore.ensureMeta(this.doubanId).then((m) => {
          if (m === null) {
            return;
          }
          this.mGenre = m.genres;
          this.mDuration = m.durations;
          this.mCountry = m.countries;
          // 站点没给简介时用豆瓣的；站点给了就不覆盖（站点往往带本片专有信息）
          if (this.content.length === 0 && m.intro.length > 0) {
            this.content = m.intro;
          }
        }).catch(() => {});
      }
      // 两样都缺（网盘分享站的典型情况：详情只有片名 + 分享链）才反查豆瓣：
      // 站点没给简介、也没给 douban_id，右栏会一直空成「暂无简介」。
      if (this.content.length === 0 && this.doubanId.length === 0) {
        PosterStore.findId(this.name, this.year).then((id: string) => {
          if (id.length === 0 || this.content.length > 0) {
            return;
          }
          this.doubanId = id;
          RatingStore.ensureMeta(id).then((m) => {
            if (m === null) {
              return;
            }
            this.mGenre = m.genres;
            this.mDuration = m.durations;
            this.mCountry = m.countries;
            if (this.content.length === 0 && m.intro.length > 0) {
              this.content = m.intro;
            }
          }).catch(() => {});
        }).catch(() => {});
      }
      // 详情页也能补图：本地已有就立刻显示，没有就排进刮削队列
      this.syncPoster();
      RatingStore.warm([this.asItem()]);
      if (this.lines.length === 0) {
        if (onlyUnsupported.length > 0) {
          // 站点确实给了分享，只是都不在我们能播的网盘里：不用开浏览器也不用重试
          this.err = '这个片源只给了' + onlyUnsupported + '分享，暂不支持播放';
        } else if (d.playRawEmpty === true) {
          // 站点确实一个播放地址都没给：多半藏在站点网页的人机验证后面（盘库那种），
          // 开真浏览器把验证走完，把网盘分享链捞回来。
          await this.gateFallback(site, d);
        } else {
          // 站点给了地址，只是网盘分享全部失效（夸克封禁、文件不存在）。
          // 这种站的网页上没有验证，开浏览器只会白转几十秒，直接说清楚。
          const why: string = NetDiskResolver.why();
          this.err = why.length > 0 ? ('线路全部失效：' + why) : '这个片源的线路全部失效了';
          hilog.info(0x0000, 'TVBOX_PAN', '%{public}s',
            '线路全失效，不触发网页验证 why=' + why + ' site=' + site.name);
        }
      } else {
        // 默认选中第一条「直链」线路：同名的非直链线路是网页播放页，
        // 需要多走一次网页嗅探，能直连就优先直连
        this.lineIdx = this.pickDefaultLine();
      }
    } catch (e) {
      this.err = '详情加载失败：' + (e as Error).message;
    } finally {
      this.loading = false;
      // 定时器回调里的未捕获异常会被判 JsError 杀进程，焦点请求失败必须吞掉
      setTimeout(() => {
        try {
          this.getUIContext().getFocusController().requestFocus('detail-play');
        } catch (err) {
          // 焦点交给系统默认即可
        }
      }, 300);
    }
  }

  private makeMark(remark: string): VodMark {
    const m: VodMark = {
      siteKey: this.siteKey,
      vodId: this.vodId,
      name: this.name,
      pic: this.pic,
      remarks: remark,
      time: Date.now(),
      typeName: this.typeName
    };
    return m;
  }

  private toggleFav(): void {
    const ctx = getContext(this) as common.Context;
    this.fav = MarkStore.toggleFav(ctx, this.makeMark(this.remarks));
  }

  /**
   * 线路全落在暂不支持的网盘上（只有迅雷 / 123 / 天翼 / 移动）时：
   * 与其摆一排点不动的灰条，不如清空线路，让调用方给出「换个站点」的提示。
   * 返回清掉的盘名（顿号分隔）；只要还有一条可播线路就返回空串、什么都不动。
   */
  private dropUnsupportedOnly(): string {
    if (this.lines.length === 0) {
      return '';
    }
    let playable: number = 0;
    const names: string[] = [];
    for (const l of this.lines) {
      if (!l.unsupported) {
        playable++;
      } else if (names.indexOf(l.name) < 0) {
        names.push(l.name);
      }
    }
    if (playable > 0) {
      return '';
    }
    this.lines = [];
    return names.join('、');
  }

  private pickDefaultLine(): number {
    let firstPlayable: number = -1;
    for (let i = 0; i < this.lines.length; i++) {
      const l: PlayLine = this.lines[i];
      if (l.unsupported) {
        continue;   // 暂不支持的网盘不参与默认选线
      }
      if (firstPlayable < 0) {
        firstPlayable = i;
      }
      const eps = l.episodes;
      if (eps.length > 0 && PlayUrlResolver.isDirect(eps[0].url)) {
        return i;
      }
    }
    return firstPlayable;
  }

  private eps(): VodEpisode[] {
    if (this.lines.length === 0 || this.lineIdx < 0 || this.lineIdx >= this.lines.length) {
      return [];
    }
    if (this.lines[this.lineIdx].unsupported) {
      return [];
    }
    return this.lines[this.lineIdx].episodes;
  }

  /** 选集网格高度：10 集一行、格高 60、行距 12，最多两行（超出两行的靠 Grid 内部滚动） */
  private epsGridH(): number {
    const n: number = this.eps().length;
    if (n === 0) {
      return 0;
    }
    const rows: number = Math.min(2, Math.ceil(n / 10));
    return rows * 60 + (rows - 1) * 12;
  }

  private play(ep: VodEpisode): void {
    if (this.lines.length === 0) {
      return;
    }
    const line = this.lines[this.lineIdx];
    const ctx = getContext(this) as common.Context;
    MarkStore.addHistory(ctx, this.makeMark(ep.name + ' · ' + line.name));
    this.playedInThisVisit = true;   // 从播放页返回时按实际起播的集再校正一次
    // 多集剧集：把整条线路的地址一起带过去，播放页控制条才能切上/下集
    const list: VodEpisode[] = this.eps();
    const urls: string[] = [];
    const names: string[] = [];
    let at: number = -1;
    for (let i = 0; i < list.length; i++) {
      urls.push(list[i].url);
      names.push(list[i].name);
      if (at < 0 && list[i].url === ep.url && list[i].name === ep.name) {
        at = i;
      }
    }
    router.pushUrl({
      url: 'pages/Player',
      params: {
        url: ep.url,
        title: this.name + ' · ' + ep.name,
        flag: line.name,
        siteKey: this.siteKey,
        progId: this.siteKey + '_' + this.vodId + '_' + line.name + '_' + ep.name,
        isLive: false,
        eps: urls,
        epNames: names,
        epIdx: at,
        progBase: this.siteKey + '_' + this.vodId + '_' + line.name + '_',
        nameBase: this.name
      }
    });
  }

  // ---------------- 视觉（数据与交互沿用上面的方法） ----------------

  /** 顶部标签：优先豆瓣类型（悬疑 / 犯罪 / 剧情），没有才退回采集站的分类名 */
  private tags(): string[] {
    if (this.mGenre.length > 0) {
      return this.mGenre;
    }
    if (this.typeName.length > 0) {
      return [this.typeName];
    }
    return [];
  }

  /** 片长：豆瓣原样给「120分钟」；多集剧加个 /集，免得误以为是整部时长 */
  private durText(): string {
    if (this.mDuration.length === 0) {
      return '';
    }
    const d: string = this.mDuration[0];
    return this.eps().length > 1 ? d + '/集' : d;
  }

  /**
   * 元信息行：年份 · 地区 · 片长 · 更新状态 · 资源站。
   * 分类名不放在这里 —— 它已经在上面那排标签里了，重复一遍纯属占地方。
   */
  private metaLine(): string {
    const parts: string[] = [];
    if (this.year.length > 0) {
      parts.push(this.year);
    }
    if (this.mCountry.length > 0) {
      parts.push(this.mCountry[0]);
    }
    if (this.durText().length > 0) {
      parts.push(this.durText());
    }
    if (this.remarks.length > 0) {
      parts.push(this.remarks);
    }
    if (this.lines.length > 0) {
      parts.push(this.siteLabel());
    }
    return parts.join(' · ');
  }

  /**
   * 演职员行：「主演：A / B / C　导演：D」。
   * 站点给的是逗号分隔串，尾部常有空项；按名去重，避免「主演 / 导演」写同一个人两遍。
   */
  private castLine(): string {
    const clean = (raw: string): string[] => {
      const out: string[] = [];
      for (const part of raw.split(/[,，、\/]/)) {
        const v: string = part.trim();
        if (v.length > 0 && v.length <= 20 && out.indexOf(v) < 0) {
          out.push(v);
        }
      }
      return out;
    };
    const actors: string[] = clean(this.actor);
    const directors: string[] = clean(this.director);
    const parts: string[] = [];
    if (actors.length > 0) {
      parts.push('主演 ' + actors.slice(0, 6).join(' / '));
    }
    if (directors.length > 0) {
      // 导演和主演重复的人不再列一遍
      const only: string[] = directors.filter((d: string) => actors.indexOf(d) < 0);
      if (only.length > 0) {
        parts.push('导演 ' + only.slice(0, 3).join(' / '));
      }
    }
    return parts.join('　');
  }

  /** 豆瓣评分：站点自带或后台刮削来的缓存；没有就返回空串，那一整段不画 */
  private scoreText(): string {
    if (this.ratingTick < 0) {
      return '';
    }
    return RatingStore.label(this.asItem());
  }

  /** 资源站名（当前站点） */
  private siteLabel(): string {
    const site = AppState.findSite(this.siteKey);
    if (site !== null && site.name.length > 0) {
      return site.name;
    }
    const cur = AppState.currentSite;
    return cur !== null ? cur.name : '—';
  }

  /** 详情页可用的海报：优先豆瓣刮削图（本地），否则站点图 */
  private heroPicUrl(): string {
    if (this.poster.length > 0) {
      return this.poster;
    }
    return this.picLocal.length > 0 ? this.picLocal : this.pic;
  }

  /**
   * 站点海报外链在电视上会被图床挡（豆瓣 403），先下载到本地再画。
   * 已经落过盘的同步就能用：进程重启后 done 表是空的，但文件还在。
   */
  private ensurePic(): void {
    const u: string = (this.pic ?? '').trim();
    if (u.length === 0 || u.startsWith('file://') || u.startsWith('data:')) {
      return;
    }
    const hit: string = ImageCache.cached(u);
    if (hit.length > 0) {
      this.picLocal = hit;
      return;
    }
    ImageCache.local(u, '').then((p: string) => {
      if (p.length > 0) {
        this.picLocal = p;
      }
    }).catch(() => {});
  }

  /**
   * 集名的短版本。按钮、标题这类窄地方只放「第 N 集」这种有辨识度的部分。
   * 长文件名（Drishyam.The.Conclusion.2026.2160p.NF.WEB-DL…mkv）没有辨识价值，返回空串，
   * 由调用方决定是整段省掉还是退成「继续观看」。
   */
  private epShort(nm: string): string {
    const src: string = nm === undefined || nm === null ? '' : nm;
    if (src.length === 0) {
      return '';
    }
    const slash: number = Math.max(src.lastIndexOf('/'), src.lastIndexOf('\\'));
    const base: string = slash >= 0 ? src.substring(slash + 1) : src;
    // 第3集 / 第三集 / 第 12 话 / 第2期
    const cn: RegExpExecArray | null = /第\s*[\d一二三四五六七八九十百零〇]+\s*[集话期回部]/.exec(base);
    if (cn !== null) {
      return cn[0].replace(/\s+/g, '');
    }
    const se: RegExpExecArray | null = /[Ss]\d{1,2}\s*[Ee]\d{1,4}/.exec(base);
    if (se !== null) {
      return se[0].replace(/\s+/g, '').toUpperCase();
    }
    const dot: number = base.lastIndexOf('.');
    const hasExt: boolean = dot > 0 && base.length - dot <= 5;
    const stem: string = hasExt ? base.substring(0, dot) : base;
    if (/^\d{1,3}$/.test(stem)) {
      return '第' + parseInt(stem, 10).toString() + '集';
    }
    // 没有扩展名、又短又干净的名字留着（正片 / HD / 预告）
    if (!hasExt && stem.length <= 10) {
      return stem;
    }
    return '';
  }

  private playLabel(): string {
    if (this.lastEp.length === 0) {
      return '播放';
    }
    const s: string = this.epShort(this.lastEp);
    return s.length > 0 ? '继续观看 · ' + s : '继续观看';
  }

  /** 有历史就回到上次那集，找不到（换线路 / 集名变了）才退回第一集 */
  private resumeEp(): VodEpisode | null {
    const list: VodEpisode[] = this.eps();
    if (list.length === 0) {
      return null;
    }
    if (this.lastEp.length > 0) {
      for (const e of list) {
        if (e.name === this.lastEp) {
          return e;
        }
      }
      // 选集名改成「S01E01」这种短名后，旧历史里记的还是 S01E01.mkv：按短集号再对一次
      const want: string = this.epShort(this.lastEp);
      if (want.length > 0) {
        for (const e of list) {
          if (this.epShort(e.name) === want) {
            return e;
          }
        }
      }
    }
    return this.firstEp();
  }

  private firstEp(): VodEpisode | null {
    const list: VodEpisode[] = this.eps();
    if (list.length === 0) {
      return null;
    }
    // 画质分集：zuid 等站把 HD / 4K 当同一线路下的两集，第一条是 1080p。
    // 只有明确同时存在 HD(1080) 与 4K(2160) 两条时才默认选 4K，
    // 普通「第1集…第N集」不受影响，避免误跳集。
    let hasHD: boolean = false;
    let hd4k: VodEpisode | null = null;
    for (const e of list) {
      const n: string = (e.name ?? '').toLowerCase();
      if (n === 'hd' || n.indexOf('1080') >= 0) {
        hasHD = true;
      }
      if (hd4k === null && (n.indexOf('4k') >= 0 || n.indexOf('2160') >= 0)) {
        hd4k = e;
      }
    }
    return hasHD && hd4k !== null ? hd4k : list[0];
  }

  @Builder
  chip(text: string, accent: boolean, wide: boolean) {
    Row() {
      Text(text)
        .fontSize(13)
        .fontWeight(accent ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(accent ? '#FFB37A' : '#C9C9D4')
        .maxLines(1)
    }
    .height(30)
    .padding({ left: wide ? 16 : 13, right: wide ? 16 : 13 })
    .borderRadius(9)
    .backgroundColor(accent ? '#22FF8A3D' : '#14FFFFFF')
    .border({ width: 1, color: accent ? '#73FF8A3D' : '#28FFFFFF' })
    .margin({ right: 10 })
  }

  @Builder
  epCell(ep: VodEpisode, idx: number) {
    Column() {
      Text(ep.name)
        .fontSize(13)
        .fontWeight(this.lastEp === ep.name ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.lastEp === ep.name ? '#FFB37A'
          : (this.watchedEps.indexOf(ep.name) >= 0 ? '#7A7A86' : '#C9C9D4'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
    }
    // 胶囊正好包住片名：内容多长就多宽，短集名给 96 保可点区，长名上限 520 防撑满整行。
    // Text 不设 width('100%')，否则循环依赖父宽会把单个胶囊撑到整行。
    .constraintSize({ minWidth: 96, maxWidth: 520 })
    .flexShrink(0)
    .padding({ left: 12, right: 12 })
    .height(60)
    .justifyContent(FlexAlign.Center)
    .borderRadius(14)
    .backgroundColor(this.lastEp === ep.name ? '#22FF8A3D' : '#10FFFFFF')
    .border({
      width: this.lastEp === ep.name ? 1.5 : 1,
      color: this.lastEp === ep.name ? '#8CFF8A3D' : '#1AFFFFFF'
    })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.focusId = 'ep-' + idx; })
    .onBlur(() => { this.focusId = ''; })
    .border({
      width: this.focusId === ('ep-' + idx) ? 2 : (this.lastEp === ep.name ? 1.5 : 1),
      color: this.focusId === ('ep-' + idx) ? '#FFD9BC'
        : (this.lastEp === ep.name ? '#8CFF8A3D' : '#1AFFFFFF')
    })
    .onClick(() => { this.play(ep); })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // ---- 背景：海报模糊铺底 + 压暗 ----
      if (this.heroPicUrl().length > 0) {
        Image(this.heroPicUrl())
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .blur(70)
          .opacity(0.44)
      }
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 155,
          colors: [['#B308090B', 0.0], ['#D908090B', 0.5], ['#08090B', 0.88]]
        })

      if (this.loading) {
        Column({ space: 14 }) {
          LoadingProgress().width(48).height(48)
          if (this.gateNote.length > 0) {
            Text(this.gateNote)
              .fontSize(14)
              .fontColor('#8E8E9A')
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else if (this.err.length > 0 && this.lines.length === 0) {
        Column({ space: 20 }) {
          Text(this.err)
            .fontSize(16)
            .fontColor('#FF8B7A')
          Row({ space: 14 }) {
            Row() {
              Text('返回')
                .fontSize(16)
                .fontColor('#EDEDF2')
            }
            .height(52)
            .padding({ left: 30, right: 30 })
            .borderRadius(26)
            .backgroundColor('#16FFFFFF')
            .focusable(true)
            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
            .onClick(() => { router.back(); })
            // 这条分享可能只是这个站点的资源没了，同名的片子别的站多半还有
            Row() {
              Text('换个站点找')
                .fontSize(16)
                .fontColor('#150A04')
            }
            .height(52)
            .padding({ left: 30, right: 30 })
            .borderRadius(26)
            .backgroundColor('#FF8A3D')
            .focusable(true)
            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
            .onClick(() => {
              router.pushUrl({ url: 'pages/Search', params: { kw: this.name } });
            })
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        Column() {
          // ---- 顶部一行：只放返回。不再为它单开一列——那一列会把内容左边界
          // 顶到 200 多，跟首页 / 点播页的边距完全对不上 ----
          Row() {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(17)
                .fontColor(['#EDEDF2'])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text('返回')
                .fontSize(15)
                .fontColor('#EDEDF2')
            }
            .height(44)
            .padding({ left: 16, right: 20 })
            .borderRadius(22)
            .backgroundColor('#16FFFFFF')
            .border({ width: 1, color: this.focusId === 'back' ? '#FFD9BC' : '#24FFFFFF' })
            .focusable(true)
            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
            .onFocus(() => { this.focusId = 'back'; })
            .onBlur(() => { this.focusId = ''; })
            .onClick(() => { router.back(); })
            Blank()
          }
          .width('100%')
          .margin({ bottom: 18 })

          // ---- 主体：海报 + 信息 ----
          Row() {
            // 竖版海报
            Stack({ alignContent: Alignment.TopStart }) {
              Row()
                .width(268)
                .height(392)
                .borderRadius(20)
                .backgroundColor('#1A1B22')
              if (this.heroPicUrl().length > 0) {
                Image(this.heroPicUrl())
                  .width(268)
                  .height(392)
                  .objectFit(ImageFit.Cover)
                  .borderRadius(20)
                  .onError(() => {
                    // 外链被挡时再走一次本地通道（已经成功过的不会再发请求）
                    this.ensurePic();
                  })
              }
              Column()
                .width(268)
                .height(130)
                .margin({ top: 262 })
                .linearGradient({
                  angle: 180,
                  colors: [['#00000000', 0.0], ['#99000000', 1.0]]
                })
            }
            .width(268)
            .height(392)
            .clip(true)
            .borderRadius(20)
            .border({ width: 1, color: '#21FFFFFF' })
            .shadow({ radius: 56, color: '#99000000', offsetX: 0, offsetY: 24 })

            // 信息列
            Column() {
              // 标签：优先豆瓣类型（悬疑 / 犯罪 / 剧情），比采集站的「欧美动漫」有信息量
              Row() {
                ForEach(this.tags(), (t: string) => {
                  this.chip(t, false, false)
                }, (t: string, i: number) => t + String(i))
              }
              .margin({ bottom: 12 })

              // 片名
              Text(this.name)
                .fontSize(42)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFFFFF')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')

              // 评分 + 元信息：年份 · 地区 · 片长 · 更新状态 · 资源站
              Row({ space: 10 }) {
                if (this.scoreText().length > 0) {
                  Text('★')
                    .fontSize(14)
                    .fontColor('#FFC24B')
                  Text(this.scoreText())
                    .fontSize(17)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#FFD08A')
                  Text('·')
                    .fontSize(14)
                    .fontColor('#55555F')
                }
                Text(this.metaLine())
                  .fontSize(15)
                  .fontColor('#A5A5B0')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .margin({ top: 12, bottom: 8 })

              // 演职员：站点没给就不画这一行，不占位置
              if (this.castLine().length > 0) {
                Text(this.castLine())
                  .fontSize(14)
                  .fontColor('#8A8A96')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                  .margin({ bottom: 10 })
              }

              // 简介：返回按钮从顶栏挪到左列后多出一行的纵向空间，这里从 3 行放到 5 行
              Text(this.content.length > 0 ? this.content : '暂无简介')
                .fontSize(15)
                .lineHeight(24)
                .fontColor('#9C9CA8')
                .maxLines(5)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')

              // 播放 / 收藏
              Row({ space: 14 }) {
                // 播放 / 继续观看
                Row({ space: 10 }) {
                  SymbolGlyph($r('sys.symbol.play_fill'))
                    .fontSize(17)
                    .fontColor(['#150A04'])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  Text(this.playLabel())
                    .fontSize(18)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#150A04')
                }
                .height(60)
                .padding({ left: 32, right: 36 })
                .borderRadius(18)
                .linearGradient({
                  angle: 90,
                  colors: [['#FFA847', 0.0], ['#FF6138', 1.0]]
                })
                .shadow({ radius: 28, color: '#5CFF7833', offsetX: 0, offsetY: 12 })
                .id('detail-play')
                .focusable(true)
                .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                .defaultFocus(true)
                .onFocus(() => { this.focusId = 'play'; })
                .onBlur(() => { this.focusId = ''; })
                .scale({ x: this.focusId === 'play' ? 1.04 : 1, y: this.focusId === 'play' ? 1.04 : 1 })
                .animation({ duration: 140 })
                .onClick(() => {
                  const ep: VodEpisode | null = this.resumeEp();
                  if (ep !== null) {
                    this.play(ep);
                  }
                })

                // 收藏
                Row({ space: 9 }) {
                  SymbolGlyph(this.fav ? $r('sys.symbol.bookmark_fill') : $r('sys.symbol.bookmark'))
                    .fontSize(17)
                    .fontColor([this.fav ? '#FFB37A' : '#EDEDF2'])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  Text(this.fav ? '已收藏' : '收藏')
                    .fontSize(18)
                    .fontColor(this.fav ? '#FFB37A' : '#EDEDF2')
                }
                .height(60)
                .padding({ left: 28, right: 32 })
                .borderRadius(18)
                .backgroundColor('#16FFFFFF')
                .border({ width: 1, color: this.focusId === 'fav' ? '#FFD9BC' : '#2EFFFFFF' })
                .focusable(true)
                .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                .onFocus(() => { this.focusId = 'fav'; })
                .onBlur(() => { this.focusId = ''; })
                .onClick(() => { this.toggleFav(); })
              }
              .margin({ top: 20 })

              // 线路切换：单独一行、独立按钮，比播放/收藏小一号，别跟它们挤在一起误点
              if (this.lines.length > 1) {
                Row({ space: 12 }) {
                  Text('线路')
                    .fontSize(14)
                    .fontColor('#7E7E8A')
                    .margin({ right: 4 })
                  ForEach(this.lines, (l: PlayLine, i: number) => {
                    Row({ space: 6 }) {
                      if (i === this.lineIdx) {
                        // 选中标记，避免只靠颜色深浅区分（电视上不明显）
                        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
                          .fontSize(13)
                          .fontColor(['#150A04'])
                          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      }
                      Text(l.unsupported ? (l.name + ' · 暂不支持') : l.name)
                        .fontSize(14)
                        .fontWeight(i === this.lineIdx ? FontWeight.Medium : FontWeight.Normal)
                        .fontColor(i === this.lineIdx ? '#150A04' : (l.unsupported ? '#63636E' : '#EDEDF2'))
                        .maxLines(1)
                    }
                    .height(42)
                    .padding({ left: 16, right: 16 })
                    .borderRadius(12)
                    .backgroundColor(i === this.lineIdx ? '#FF8A3D' : (l.unsupported ? '#0BFFFFFF' : '#16FFFFFF'))
                    .border({
                      width: 1,
                      color: i === this.lineIdx ? '#FF8A3D' : (l.unsupported ? '#16FFFFFF' : '#2EFFFFFF')
                    })
                    // 暂不支持的盘只是告诉用户「站点给了这条」，不做成能点的假按钮
                    .focusable(!l.unsupported)
                    .scale({
                      x: this.focusId === ('ln-' + i) ? 1.05 : 1,
                      y: this.focusId === ('ln-' + i) ? 1.05 : 1
                    })
                    .animation({ duration: 140 })
                    .onFocus(() => { this.focusId = 'ln-' + i; })
                    .onBlur(() => { this.focusId = ''; })
                    .onClick(() => {
                      if (!l.unsupported) {
                        this.lineIdx = i;
                      }
                    })
                  }, (l: PlayLine, i: number) => l.name + String(i) + (l.unsupported ? 'U' : ''))
                }
                .margin({ top: 14 })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            .margin({ left: 40 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
          .margin({ top: 8 })

          // ---- 选集：跟在上方信息之后自然排，不贴底 ----
          Column() {
            Row() {
              Text('选集')
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFFFFF')
              Text(this.eps().length > 0
                ? '　共 ' + this.eps().length.toString() + ' 集' +
                  (this.lastEp.length > 0 ? ' · 上次看到 ' + this.lastEp : '')
                : '')
                .fontSize(13)
                .fontColor('#8E8E9A')
              Blank()
            }
            .width('100%')
            .margin({ bottom: 14 })

            if (this.eps().length === 0) {
              Text('这个片源没有返回播放地址')
                .fontSize(14)
                .fontColor('#8E8E9A')
            } else {
              // 流式排布：胶囊宽度随片名自适应，长文件名（如 2160p...iso）撑满整行显示两行，
              // 短集名仍挤成一行多个。原来定死 11 列 Grid，一格 95px，长名字全被截掉。
              Scroll() {
                Flex({ wrap: FlexWrap.Wrap,
                  space: { main: LengthMetrics.px(12), cross: LengthMetrics.px(12) },
                  alignItems: ItemAlign.Start }) {
                  ForEach(this.eps(), (ep: VodEpisode, idx: number) => {
                    this.epCell(ep, idx)
                    // key 必须带上线路号：两条线路的集名完全一样（第01集…），
                    // 只用集名做 key 会复用节点，切线路后点开还是上一条线路的地址
                  }, (ep: VodEpisode, idx: number) => String(this.lineIdx) + '-' + ep.name + String(idx)
                    + (this.lastEp === ep.name ? 'L' : (this.watchedEps.indexOf(ep.name) >= 0 ? 'W' : '')))
                }
                .width('100%')
              }
              // 最多两行高，超出的集在 Scroll 内部滚，不把详情页撑出屏幕
              .height(this.epsGridH())
              .width('100%')
              .scrollBar(BarState.Off)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: 26 })
        }
        .width('100%')
        .height('100%')
        // 边距跟首页 / 点播页统一：左 56、上 28，不再为返回按钮单独让出一条 200 宽的竖列
        .padding({ left: 56, right: 56, top: 28, bottom: 32 })
        .alignItems(HorizontalAlign.Start)
      }

      // 网页模式（XPath）规则取剧集要在真页面里跑，这里挂一个隐藏 WebView
      SniffWeb()
      // 站点人机验证用的浏览器：平时看不见，需要用户点验证时展开成全屏
      GateWebView({
        visible: this.gateVisible,
        onCancel: () => {
          this.gateVisible = false;
        }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#08090B')
  }
}

