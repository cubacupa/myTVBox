import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppState } from '../utils/AppState';
import { SiteApi, VodListResult } from '../utils/SiteApi';
import { SiteCfg } from '../model/TvBoxModels';
import { VodItem } from '../model/VodItem';
import { BangumiApi, BgmDay, BgmItem } from '../utils/BangumiApi';
import { FileStore } from '../utils/FileStore';
import { SideNav } from '../components/SideNav';
import { PRESS_OPACITY } from '../utils/UiFx';

/**
 * 番剧页：Bangumi 每日放送（周历）。
 *
 * 只做「浏览 + 落地」两件事：上面按星期选一天，下面铺当天的番剧海报墙；
 * 点海报先按番剧名在当前站点搜一次，搜到才进详情（和首页豆瓣卡片同一条路径）。
 * 页面自己不存任何片源，也不碰收藏/记录——那些仍由详情页统一写。
 *
 * 接口走 BangumiApi（内置镜像），原因写在 BangumiApi.ets 的头部注释里。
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
  @State days: BgmDay[] = [];
  @State sel: number = BangumiApi.todayWeekday();
  @State loading: boolean = false;
  @State err: string = '';
  /** 正在搜片的番剧名，空表示不在搜 */
  @State busyName: string = '';
  /** 底部一次性提示（搜不到 / 没片源） */
  @State note: string = '';
  @State srcName: string = '';
  /** 焦点/悬停的卡片 id，用来做放大和描边 */
  @State focusId: string = '';
  @State hoverId: string = '';

  aboutToAppear(): void {
    const fresh: boolean = weekCache.length > 0 && (Date.now() - weekAt) < CACHE_TTL_MS;
    if (fresh) {
      this.days = weekCache;
      this.srcName = weekSrc;
      this.ensureSel();
      return;
    }
    const disk: BgmDay[] = this.readCache();
    if (disk.length > 0) {
      weekCache = disk;
      weekAt = Date.now();
      this.days = disk;
      this.ensureSel();
      // 盘上有就先用，网络结果到了再替换（不阻塞首屏）
      this.load();
      return;
    }
    this.load();
  }

  /** 读盘上的周历缓存，过期返回空 */
  private readCache(): BgmDay[] {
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
      if (Date.now() - c.t > DISK_TTL_MS) {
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

  onPageShow(): void {
    if (this.days.length > 0) {
      return;
    }
    this.load();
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
      this.err = (e as Error).message;
      hilog.error(0x0000, 'TVBOX_BGM', 'week failed: %{public}s', this.err);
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

  // ---------- 搜索落地 ----------

  /**
   * 点海报：先到动漫站（Kazumi 规则站）找，找不到再退到当前采集站。
   *
   * 番剧的正确归属是动漫站——那里按番剧建条目，集数、季数都对得上；
   * 综合采集站经常只上第一季，按番名搜第二个名字还能命中第一季的条目。
   * 所以顺序不能反。
   */
  private async pick(it: BgmItem): Promise<void> {
    if (this.busyName.length > 0) {
      return;
    }
    const sites: SiteCfg[] = this.sourceSites();
    if (sites.length === 0) {
      this.noteOf('还没载入片源，去设置里配一份接口再点');
      return;
    }
    this.busyName = it.name;
    this.note = '';
    const q: string = this.coreName(it.name);
    hilog.info(0x0000, 'TVBOX_BGM', 'pick id=%{public}d name=%{public}s q=%{public}s sites=%{public}d',
      it.id, it.name, q, sites.length);
    try {
      for (const site of sites) {
        const t0: number = Date.now();
        let r: VodListResult | null = null;
        try {
          r = await SiteApi.search(site, q, 1);
        } catch (e) {
          hilog.error(0x0000, 'TVBOX_BGM', 'search site=%{public}s err=%{public}s',
            site.name, (e as Error).message);
          continue;
        }
        const ms: number = Date.now() - t0;
        const hit: VodItem | null = r.items.length === 0 ? null : this.bestMatch(r.items, q);
        hilog.info(0x0000, 'TVBOX_BGM', 'search site=%{public}s type=%{public}d ret=%{public}d hit=%{public}s ms=%{public}d',
          site.name, site.type, r.items.length, hit === null ? 'none' : hit.vod_name, ms);
        if (hit === null) {
          continue;
        }
        if (!this.seasonOk(it.name, hit.vod_name)) {
          hilog.info(0x0000, 'TVBOX_BGM', 'skip %{public}s (季节不符)', hit.vod_name);
          continue;
        }
        const pic: string = (hit.vod_pic === undefined ? '' : hit.vod_pic).length > 0
          ? (hit.vod_pic as string) : it.cover;
        router.pushUrl({
          url: 'pages/Detail',
          params: {
            key: site.key,
            vodId: hit.vod_id.toString(),
            name: hit.vod_name,
            pic: pic,
            content: it.summary,
            dbId: ''
          }
        }).catch(() => {});
        return;
      }
      this.noteOf('动漫站里没找到《' + it.name + '》，可以换个站点再试');
    } finally {
      this.busyName = '';
    }
  }

  /** 番剧先找动漫站（规则站），最多三个；再把当前采集站垫在最后 */
  private sourceSites(): SiteCfg[] {
    const out: SiteCfg[] = [];
    const all: SiteCfg[] = AppState.usableSites();
    for (const s of all) {
      if (SiteApi.isKazumi(s) && out.length < 3) {
        out.push(s);
      }
    }
    const cur: SiteCfg | null = AppState.currentSite;
    if (cur !== null) {
      let dup: boolean = false;
      for (const s of out) {
        if (s.key === cur.key) {
          dup = true;
        }
      }
      if (!dup) {
        out.push(cur);
      }
    }
    return out;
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
   * 搜索词逐级降级。
   * Bangumi 的中文名经常带一长串副标题（「××转生为××的弑神武人华丽无双录」），
   * 站点按整串搜常用 0 结果。先全名，再按标点切掉副标题，再退到前 8 / 前 5 个字，
   * 最后用日文原名，命中一个就停。
   */
  private queries(it: BgmItem): string[] {
    const out: string[] = [];
    const push = (v: string): void => {
      const t: string = v.trim();
      if (t.length >= 2 && out.indexOf(t) < 0) {
        out.push(t);
      }
    };
    const core: string = this.coreName(it.name);
    push(core);
    if (core.length > 6) {
      push(core.substring(0, 6));
    }
    push(it.name);
    return out;
  }

  /** 去掉括号内容、按副标题分隔符切出主名（站点上通常只登主名） */
  private coreName(name: string): string {
    const noParen: string = name
      .replace(/[（(【\[][^）)】\]]*[）)】\]]/g, '')
      .trim();
    const parts: string[] = noParen.split(/[：:·‧・~～—－|｜\/／\s]+/);
    let first: string = '';
    for (const p of parts) {
      if (p.trim().length > 0) {
        first = p.trim();
        break;
      }
    }
    if (first.length >= 4) {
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
    return s.replace(/[\s·:：\-—_()（）\[\]【】]/g, '').toLowerCase();
  }

  // ---------- UI ----------

  @Builder
  pageHeader() {
    Row({ space: 12 }) {
      Text('番剧')
        .fontSize(34)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
      Text('BANGUMI')
        .fontSize(11)
        .fontColor('#FFB37A')
        .padding({ left: 9, right: 9, top: 3, bottom: 3 })
        .borderRadius(7)
        .backgroundColor('#1FFF8A3D')
      Text(this.srcName.length > 0 ? this.srcName : (this.loading ? '正在取放送表…' : ''))
        .fontSize(12.5)
        .fontColor(C_SUB)
      Blank()
      if (this.loading) {
        Text('加载中')
          .fontSize(12.5)
          .fontColor(C_DIM)
      } else {
        Text('刷新')
          .fontSize(13)
          .fontColor('#C9C9D4')
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(10)
          .backgroundColor('#14FFFFFF')
          .border({ width: 1, color: '#22FFFFFF' })
          .focusable(true)
          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
          .onClick(() => {
            weekAt = 0;
            this.load();
          })
      }
    }
    .height(56)
    .alignItems(VerticalAlign.Center)
    .width('100%')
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
          Column() {
            Text('找片…')
              .fontSize(12)
              .fontColor('#FFFFFF')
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
      Text('正在取放送表…')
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

  @Builder
  emptyDay() {
    Column({ space: 10 }) {
      Text('这天没有放送')
        .fontSize(15)
        .fontColor('#C9C9D4')
      Text('换一天看看')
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
          this.weekBar()

          if (this.err.length > 0) {
            Column() {
              this.errCard()
            }
            .width('100%')
            .padding({ left: 44, right: 36 })
          } else {
            Scroll() {
              Column({ space: ROW_GAP }) {
                if (this.days.length === 0 && this.loading) {
                  this.loadingCard()
                } else if (this.dayOf(this.sel) === null
                  || (this.dayOf(this.sel) as BgmDay).items.length === 0) {
                  this.emptyDay()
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
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
