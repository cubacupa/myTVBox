import { common } from '@kit.AbilityKit';
import { promptAction, router } from '@kit.ArkUI';
import { AppState } from '../utils/AppState';
import { ConfigStore } from '../utils/ConfigStore';
import { ApiStore, SavedApi } from '../utils/ApiStore';
import { BuiltinConfig } from '../utils/BuiltinConfig';
import { SiteCfg, RepoCfg, RepoScanResult, LiveCfg } from '../model/TvBoxModels';
import { SiteDrop } from '../utils/GuardSite';
import { LiveSrcProbe } from '../utils/LiveSrcProbe';
import { SourceProbe, ProbeTarget } from '../utils/SourceProbe';
import { MySitesStore } from '../utils/MySitesStore';
import { BgmSiteStore } from '../utils/BgmSiteStore';
import { PinStore } from '../utils/PinStore';
import { DoubanAuth } from '../utils/DoubanAuth';
import { NetDiskLogin } from '../utils/NetDiskLogin';
import { HttpUtil } from '../utils/HttpUtil';
import { pushServer } from '../utils/PushServer';
import { RadioApi } from '../utils/RadioApi';
import { loadRuleSite } from '../utils/KazumiRuleApi';
import { QrView } from '../components/QrView';
import { SideNav } from '../components/SideNav';
import { PRESS_OPACITY } from '../utils/UiFx';

/**
 * 设置页配色。与首页 / 收藏 / 历史同一套：近黑底 + 琥珀高亮，
 * 卡片比底色亮一点、描边比卡片亮一点，层级靠明度差而不是靠颜色。
 */
const C_CARD: string = '#0F1015';
const C_LINE: string = '#1A1B22';
const C_INPUT: string = '#16171E';
const C_ACCENT: string = '#FF8A3D';
const C_SUB: string = '#8E8E9A';
const C_DIM: string = '#6E6E7A';

/** 按钮统一尺寸：全页按钮都按「体检」这一档（细长条），高度与圆角一起统一 */
const BTN_H: number = 34;
const BTN_R: number = 9;

/**
 * 设置页：点播源与直播源分开载入。
 *
 * 为什么要分两个：
 *   采集接口经常"点播废了、直播还活着"（或者反过来）。放在同一个地址槽里，
 *   换点播就顺手把能用的直播源也换掉了，所以这里做成两块互不干扰的来源：
 *     · 点播源 → sites / parses / 当前站点
 *     · 直播源 → lives（不填就跟随点播源那份配置）
 *
 * 两块左右并列、各占半屏；每块内部两行：
 *   第一行 = 名称 30% + 地址 70%（按 layoutWeight 3:7 分）
 *   第二行 = 载入 / 清空 / 手机推送，占满整行并靠右对齐
 * 按钮不放第一行：半屏宽度下三个按钮会把地址输入框挤到几乎看不见。
 * 点播源卡片下面是已保存接口（不单列标题），再下面一张卡是 Kazumi 规则：
 * 填规则名或规则链接即载入，载入的番剧站列表直接接在该卡输入区下方。
 */
@Entry
@Component
struct Settings {
  // ---- 点播源 ----
  @State vodAddr: string = '';
  @State vodName: string = '';
  @State vodAutoName: string = '';
  // ---- 直播源 ----
  @State liveAddr: string = '';
  @State liveName: string = '';
  @State liveAutoName: string = '';
  @State liveOwn: boolean = false;
  // ---- 电台源 ----
  @State radioAddr: string = '';

  @State saved: SavedApi[] = [];
  @State sites: SiteCfg[] = [];
  /** 番剧站：只有 type=9 的 Kazumi 规则站，和资源站分开列 */
  @State bgmSites: SiteCfg[] = [];
  @State bgmKey: string = '';
  /** 被删掉的番剧站个数：有的话列表尾巴给「恢复已删除」 */
  @State bgmGoneN: number = 0;
  /** 点播源 / 番剧源下方的列表默认收起：这两处列表最长，一进来就占满整栏 */
  @State vodListOpen: boolean = false;
  @State bgmListOpen: boolean = false;
  /** 资源站列表同样默认收起：它跟点播源是同一份配置，一屏放不下三份长列表 */
  @State siteListOpen: boolean = false;
  @State dropped: number = 0;
  /** 被过滤的 spider 站与原因（点「已过滤」看） */
  @State droppedRows: SiteDrop[] = [];
  @State dropOpen: boolean = false;
  @State lives: LiveCfg[] = [];
  @State repos: RepoCfg[] = [];
  @State rows: RepoScanResult[] = [];
  @State scanning: boolean = false;
  @State scanTip: string = '';
  @State probeBusy: boolean = false;
  @State probeTick: number = 0;
  @State repoName: string = '';
  @State curKey: string = '';
  @State configName: string = '';
  @State usableCount: number = 0;
  @State parseCount: number = 0;
  @State errMsg: string = '';
  /** '' | 'vod' | 'live'：哪一块正在联网，用来禁掉重复点击 */
  @State busy: string = '';

  /** 还有几个内置站被移除（>0 时资源站卡片显示「恢复内置站」） */
  @State removedBuiltinCount: number = 0;
  /** 当前点播源就是 Default：只有这时资源站行才给「删除」（删的是 Default 自己的站） */
  @State isDefaultCfg: boolean = true;
  /** 已经被收进 Default 的站点 api（归一化后），用来把「收录」显示成「已收录」 */
  @State collectedApis: string[] = [];
  // 家长锁：4 位 PIN，设置后点播页隐藏带敏感字样的二级分类
  @State pinHas: boolean = false;
  @State pinText: string = '';
  // 清除 PIN 前先验证，避免别人一按就关掉家长锁
  @State pinClearOpen: boolean = false;
  @State pinClearInput: string = '';
  @State pinClearErr: string = '';

  // 豆瓣登录（可选）：Cookie 导入，缓解按名搜索的 IP 风控。
  // 界面在「账号登录」页（pages/NetDiskLogin），这里只读状态做汇总。
  @State doubanHas: boolean = false;

  /** 已登录网盘数量，从账号登录页返回时刷新 */
  @State ndCount: number = 0;

  // 改名浮层
  @State renameOpen: boolean = false;
  @State renameUrl: string = '';
  @State renameText: string = '';
  @State renamePlaceholder: string = '新名字';

  // 手机推送浮层
  @State pushOpen: boolean = false;
  /** 'vod' | 'live'：推进来的地址该填哪个框 */
  @State pushTarget: string = 'vod';
  @State pushUrl: string = '';
  @State pushErr: string = '';
  @State pushMsg: string = '';
  @State pushDiag: string = '';
  private pushTimer: number = -1;

  // Kazumi 规则：直接填规则名或规则链接，回车即载入
  @State ruleText: string = '';
  @State ruleBusy: boolean = false;


  aboutToDisappear(): void {
    this.closePush();
  }

  aboutToAppear(): void {
    NetDiskLogin.init(getContext(this) as common.Context);
    this.ndCount = NetDiskLogin.loggedCount();
    this.doubanHas = DoubanAuth.has();
    this.boot();
  }

  /** 从账号登录页返回时刷新已登录数量 */
  onPageShow(): void {
    this.ndCount = NetDiskLogin.loggedCount();
    this.doubanHas = DoubanAuth.has();
  }

  private async boot(): Promise<void> {
    const ctx = getContext(this) as common.Context;
    DoubanAuth.init(ctx);
    try {
      await ConfigStore.init(ctx);
    } catch (e) {
      this.say((e as Error).message);
    }
    RadioApi.init(ctx);
    this.repos = AppState.repos;
    this.buildRows();
    this.sync();
  }

  private sync(): void {
    this.vodAddr = AppState.configUrl;
    this.vodName = AppState.configName;
    this.vodAutoName = AppState.configName;
    this.configName = AppState.configName;
    this.liveOwn = AppState.hasOwnLive();
    this.liveAddr = AppState.liveUrl;
    this.liveName = AppState.liveName;
    this.liveAutoName = AppState.liveName;
    this.radioAddr = RadioApi.sourceUrl();
    this.sites = AppState.vodSites();
    this.bgmSites = AppState.bgmSites();
    this.bgmGoneN = BgmSiteStore.goneCount();
    this.bgmKey = AppState.bgmSite === null ? '' : AppState.bgmSite.key;
    this.dropped = AppState.droppedSites();
    this.droppedRows = AppState.droppedGuardList();
    this.lives = AppState.lives;
    this.parseCount = AppState.cfg.parses.length;
    this.repoName = AppState.repoName;
    this.usableCount = this.sites.length;
    this.curKey = AppState.currentSite !== null ? AppState.currentSite.key : '';
    this.errMsg = AppState.err;
    const ctx = getContext(this) as common.Context;
    this.saved = ConfigStore.savedApis(ctx);
    this.isDefaultCfg = BuiltinConfig.isBuiltin(AppState.configUrl);
    this.collectedApis = MySitesStore.apis(ctx);
    this.removedBuiltinCount = MySitesStore.removedBuiltinCount(ctx);
    this.pinHas = PinStore.get(ctx).length === 4;
    this.doubanHas = DoubanAuth.has();
  }

  private buildRows(): void {
    const out: RepoScanResult[] = [];
    for (const r of this.repos) {
      const row = new RepoScanResult();
      row.name = r.name;
      row.url = r.url;
      row.msg = '未扫描';
      out.push(row);
    }
    this.rows = out;
    this.scanTip = '';
  }

  // ---------- 源接口体检 ----------

  /** 体检范围：地址簿 + 当前点播站点 + 当前直播源 + 多仓仓库 */
  private probeTargets(): ProbeTarget[] {
    const out: ProbeTarget[] = [];
    for (const a of this.saved) {
      out.push({ url: a.url, name: a.name });
    }
    for (const s of this.sites) {
      out.push({ url: s.api, name: s.name });
    }
    for (const s of this.bgmSites) {
      out.push({ url: s.api, name: s.name });
    }
    for (const l of this.lives) {
      out.push({ url: l.url, name: l.name });
    }
    for (const r of this.rows) {
      out.push({ url: r.url, name: r.name });
    }
    return out;
  }

  private async probeSources(): Promise<void> {
    if (SourceProbe.isRunning()) {
      return;
    }
    this.probeBusy = true;
    this.probeTick++;
    this.say('正在体检，完成后会显示响应耗时');
    await SourceProbe.run(this.probeTargets());
    this.probeBusy = false;
    this.probeTick++;
    this.refreshSourceLists();
    this.say('体检完成');
  }

  /** 结果在静态缓存里，换数组引用让 ForEach 重画 */
  private refreshSourceLists(): void {
    this.saved = this.saved.slice();
    this.sites = this.sites.slice();
    this.bgmSites = this.bgmSites.slice();
    this.lives = this.lives.slice();
    this.rows = this.rows.slice();
  }

  private probeLabel(url: string): string {
    // 读一下 tick，让体检完成后的 @State 变化把这段文本一起重画
    const tick: number = this.probeTick;
    return tick >= 0 ? SourceProbe.label(url) : '';
  }

  // ---------- 手机扫码推送 ----------

  /**
   * 电视上打字太痛苦：手机扫码把地址推过来。
   * 电视起一个局域网 HTTP 服务，二维码里就是它的地址；手机提交后
   * 这里轮询 take()，拿到就填进对应的输入框。
   */
  private async openPush(target: string): Promise<void> {
    this.stopPoll();
    this.pushTarget = target;
    this.pushUrl = '';
    this.pushErr = '';
    this.pushMsg = '';
    this.pushOpen = true;
    await pushServer.start(target === 'rule' ? target : 'addr');
    if (!pushServer.isRunning()) {
      this.pushErr = pushServer.error();
      return;
    }
    this.pushUrl = pushServer.url();
    if (this.pushUrl.length === 0) {
      this.pushErr = '服务起来了但地址是空的';
      return;
    }
    this.startPoll();
  }

  private startPoll(): void {
    this.stopPoll();
    this.pushTimer = setInterval(() => {
      if (pushServer.diag !== this.pushDiag) {
        this.pushDiag = pushServer.diag;
      }
      const v = pushServer.take();
      if (v.length === 0) {
        return;
      }
      if (this.pushTarget === 'live') {
        this.liveAddr = v;
        this.suggestLiveName();
      } else if (this.pushTarget === 'radio') {
        this.radioAddr = v;
      } else if (this.pushTarget === 'rule') {
        this.ruleText = v;
      } else {
        this.vodAddr = v;
        this.suggestVodName();
      }
      this.pushMsg = this.pushTarget === 'rule' ? '收到规则，回去点「载入」' : '收到，已填进输入框';
      this.stopPoll();
      setTimeout(() => {
        this.pushOpen = false;
        pushServer.stop();
      }, 1400);
    }, 400);
  }

  private stopPoll(): void {
    if (this.pushTimer >= 0) {
      clearInterval(this.pushTimer);
      this.pushTimer = -1;
    }
  }

  private closePush(): void {
    this.stopPoll();
    this.pushOpen = false;
    pushServer.stop();
  }

  /**
   * 地址变了以后给名称一个建议值。
   * ① 用户自己敲过名字就不再覆盖；② 地址清空时名字跟着清空；
   * ③ 地址还没打完先不填，免得名字停在半截字符。
   */
  private suggestVodName(): void {
    const a: string = this.vodAddr.trim();
    const cur: string = this.vodName.trim();
    const manual: boolean = cur.length > 0 && cur !== this.vodAutoName;
    if (a.length === 0) {
      if (!manual) {
        this.vodName = '';
        this.vodAutoName = '';
      }
      return;
    }
    if (manual || a.indexOf('.') < 0) {
      return;
    }
    this.vodName = a === AppState.configUrl ? AppState.configName
      : (BuiltinConfig.isBuiltin(a) ? BuiltinConfig.NAME : ApiStore.guessName(a));
    this.vodAutoName = this.vodName;
  }

  private suggestLiveName(): void {
    const a: string = this.liveAddr.trim();
    const cur: string = this.liveName.trim();
    const manual: boolean = cur.length > 0 && cur !== this.liveAutoName;
    if (a.length === 0) {
      if (!manual) {
        this.liveName = '';
        this.liveAutoName = '';
      }
      return;
    }
    if (manual || a.indexOf('.') < 0) {
      return;
    }
    this.liveName = ApiStore.guessName(a);
    this.liveAutoName = this.liveName;
  }

  // ---------- 载入 ----------

  private async loadVod(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.busy = 'vod';
    this.say('正在拉取点播配置…');
    const ctx = getContext(this) as common.Context;
    try {
      const m = await ConfigStore.importAddress(ctx, this.vodAddr, this.vodName);
      this.repos = AppState.repos;
      this.rows = [];
      if (this.repos.length > 0) {
        this.buildRows();
        this.say(m + '（点下方仓库加载，或先「扫描全部」找出能用的）');
      } else {
        this.say(m);
      }
      this.sync();
    } catch (e) {
      this.say('点播源载入失败：' + (e as Error).message);
    } finally {
      this.busy = '';
    }
  }

  private async loadLiveSrc(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.busy = 'live';
    this.say('正在拉取直播源…');
    const ctx = getContext(this) as common.Context;
    try {
      this.say(await ConfigStore.loadLive(ctx, this.liveAddr, this.liveName));
      this.sync();
    } catch (e) {
      this.say('直播源载入失败：' + (e as Error).message);
    } finally {
      this.busy = '';
    }
  }

  /** 清掉独立直播源，回到「跟随点播源」 */
  private backToVodLive(): void {
    const ctx = getContext(this) as common.Context;
    ConfigStore.clearLive(ctx);
    this.say('直播源已跟随点播源（' + this.livesAfterFollow() + '）');
    this.sync();
  }

  private livesAfterFollow(): string {
    const n: number = AppState.cfg.lives.length;
    return n > 0 ? '当前点播配置里有 ' + n + ' 个直播列表' : '当前点播配置里没有 lives，直播页会提示无源';
  }

  /** 地址簿点一条：载入为点播源 */
  private async useSavedAsVod(a: SavedApi): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.vodAddr = a.url;
    this.vodName = a.name;
    this.vodAutoName = a.name;
    await this.loadVod();
  }

  /** 地址簿点一条：设为直播源 */
  private async useSavedAsLive(a: SavedApi): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.liveAddr = a.url;
    this.liveName = a.name;
    this.liveAutoName = a.name;
    await this.loadLiveSrc();
  }

  private clearVodInput(): void {
    this.vodAddr = '';
    this.vodName = '';
    this.vodAutoName = '';
  }

  private clearLiveInput(): void {
    this.liveAddr = '';
    this.liveName = '';
    this.liveAutoName = '';
  }

  // ---------- 电台源 ----------

  private async loadRadioSrc(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    const u: string = this.radioAddr.trim();
    if (u.length === 0) {
      this.say('先填电台源地址');
      return;
    }
    this.busy = 'radio';
    this.say('正在拉取电台源…');
    const ctx = getContext(this) as common.Context;
    try {
      RadioApi.init(ctx);
      const err: string = await RadioApi.setSource(ctx, u);
      if (err.length > 0) {
        this.say('电台源载入失败：' + err);
      } else {
        this.say('电台源已导入，共 ' + RadioApi.sourceCount() + ' 个台');
      }
    } catch (e) {
      this.say('电台源载入失败：' + (e as Error).message);
    } finally {
      this.busy = '';
      this.sync();
    }
  }

  private clearRadioSrc(): void {
    const ctx = getContext(this) as common.Context;
    RadioApi.init(ctx);
    RadioApi.clearSource(ctx);
    this.radioAddr = '';
    this.say('已清空电台源');
    this.sync();
  }

  /** 电台源卡片的状态行：已导入多少台 / 未设置 */
  private radioStatus(): string {
    // 读一下 busy：拉取期间 → 完成时 busy 变回 ''，这行文字才会跟着重算
    if (this.busy === 'radio') {
      return '正在拉取电台源…';
    }
    const u: string = this.radioAddr.trim();
    if (u.length === 0) {
      return '当前：未设置电台源';
    }
    const n: number = RadioApi.sourceCount();
    const age: string = RadioApi.ageText();
    return '当前：' + n.toString() + ' 个台' + (age.length > 0 ? ' · ' + age : '');
  }

  // ---------- 改名 / 删除 ----------

  private openRename(a: SavedApi): void {
    this.renameUrl = a.url;
    this.renameText = '';
    this.renamePlaceholder = '原名：' + a.name + '，输入新名字';
    this.renameOpen = true;
  }

  private doRename(): void {
    const nm: string = this.renameText.trim();
    if (nm.length === 0) {
      this.say('名字不能为空');
      return;
    }
    const ctx = getContext(this) as common.Context;
    ConfigStore.renameApi(ctx, this.renameUrl, nm);
    this.renameOpen = false;
    this.say('已改名为「' + nm + '」');
    this.sync();
  }

  private delSaved(a: SavedApi): void {
    const ctx = getContext(this) as common.Context;
    ConfigStore.removeApi(ctx, a.url);
    const isCur: boolean = a.url === AppState.configUrl;
    this.say('已从列表移除「' + a.name + '」' + (isCur ? '，但当前点播源还是它（地址没变）' : ''));
    this.sync();
  }

  // ---------- 多仓 ----------

  private async scanAll(): Promise<void> {
    if (this.scanning || this.rows.length === 0) {
      return;
    }
    this.scanning = true;
    this.scanTip = '正在扫描…';
    const BATCH: number = 3;
    const total: number = this.rows.length;
    let finished: number = 0;
    for (let i = 0; i < total; i += BATCH) {
      const end: number = Math.min(i + BATCH, total);
      const jobs: Promise<RepoScanResult>[] = [];
      for (let j = i; j < end; j++) {
        const repo = new RepoCfg();
        repo.name = this.rows[j].name;
        repo.url = this.rows[j].url;
        jobs.push(ConfigStore.scanOne(repo));
      }
      this.scanTip = '正在扫描 ' + end + ' / ' + total + '…';
      const done: RepoScanResult[] = await Promise.all(jobs);
      const next: RepoScanResult[] = this.rows.slice();
      for (let k = 0; k < done.length; k++) {
        next[i + k] = done[k];
        finished++;
      }
      this.rows = next;
    }
    const sorted: RepoScanResult[] = this.rows.slice();
    sorted.sort((a: RepoScanResult, b: RepoScanResult) => b.usable - a.usable);
    this.rows = sorted;
    let ok: number = 0;
    for (const r of sorted) {
      if (r.ok) {
        ok++;
      }
    }
    this.scanTip = '扫描完成：' + ok + ' / ' + finished + ' 个仓库有可用站点'
      + (ok === 0 ? '。这份多仓里没有能跑的站点（几乎全是 spider 型），换一份配置更快' : '');
    this.scanning = false;
  }

  private async useRepoUrl(name: string, url: string): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.busy = 'vod';
    this.say('正在加载「' + name + '」…');
    const ctx = getContext(this) as common.Context;
    const r = new RepoCfg();
    r.name = name;
    r.url = url;
    try {
      this.say(await ConfigStore.importRepo(ctx, r));
      this.sync();
    } catch (e) {
      this.say('加载仓库失败：' + (e as Error).message);
    } finally {
      this.busy = '';
    }
  }

  private async useSite(s: SiteCfg): Promise<void> {
    if (!AppState.isUsable(s)) {
      this.say('「' + s.name + '」依赖 spider，已从列表过滤');
      return;
    }
    const ctx = getContext(this) as common.Context;
    await ConfigStore.setSite(ctx, s);
    this.curKey = s.key;
    this.say('已切换到「' + s.name + '」，回点播页刷新即可');
  }

  /** 切换番剧站：只动番剧链路，点播当前站保持不变 */
  private async useBgmSite(s: SiteCfg): Promise<void> {
    if (s.type !== 9) {
      this.say('「' + s.name + '」不是番剧站');
      return;
    }
    const ctx = getContext(this) as common.Context;
    await ConfigStore.setBgmSite(ctx, s);
    this.bgmKey = s.key;
    this.say('番剧站已切到「' + s.name + '」');
  }

  /**
   * 删掉一个番剧站。
   * 池子是「载入配置就吸收」维护的，所以光从池里摘不够——同时记一条墓碑，
   * 以后载入同一份配置也不会把它吸回来。改主意了点列表下面的「恢复已删除」。
   */
  private delBgmSite(s: SiteCfg): void {
    const ctx = getContext(this) as common.Context;
    const wasCur: boolean = s.key === this.bgmKey;
    BgmSiteStore.remove(s);
    // 删的正好是当前站 → 落到剩下的第一个（池空则清空 bgmSite），并写盘
    if (wasCur) {
      ConfigStore.dropBgmSite(ctx);
    }
    this.sync();
    this.say('已删除番剧站「' + s.name + '」'
      + (wasCur && this.bgmSites.length > 0 ? '，当前站落到「' + this.bgmSites[0].name + '」' : ''));
  }

  private restoreBgmSites(): void {
    const n: number = this.bgmGoneN;
    const before: number = this.bgmSites.length;
    BgmSiteStore.restoreAll();
    // 墓碑一清，当场把当前配置里的规则站吸回来，不用再让用户载入一次
    BgmSiteStore.absorb(AppState.cfg.sites);
    this.sync();
    const back: number = this.bgmSites.length - before;
    this.say('已取消删除 ' + n.toString() + ' 个'
      + (back > 0 ? '，' + back.toString() + ' 个回到列表' : '，重新载入那份配置后会回来'));
  }

  private delMySite(s: SiteCfg): void {    const ctx = getContext(this) as common.Context;
    this.say(MySitesStore.removeSite(ctx, s));
    // Default 是静态拼出来的，写盘后要重新解析一次，资源站列表才会少一行；
    // applyText 会按 key 重新绑定当前站，删掉的正好是当前站时自动落到剩下的第一个
    if (BuiltinConfig.isBuiltin(AppState.configUrl)) {
      ConfigStore.applyText(BuiltinConfig.text());
    }
    this.sync();
  }

  /**
   * 当前载入的是别人的接口时，资源站里的站不在 Default 里，删也删不掉。
   * 这时给的是「收录」：把这条 station 抄进自己的 Default，以后切回 Default 就还在。
   */
  private collectSite(s: SiteCfg): void {
    const ctx = getContext(this) as common.Context;
    const api: string = (s.api ?? '').trim();
    if (this.isCollected(api)) {
      this.say('「' + s.name + '」已经在 Default 里了');
      return;
    }
    const msg: string = MySitesStore.save(ctx, s);
    this.sync();
    this.say(this.isDefaultCfg ? msg : msg + '（当前点播源不是 Default，切回 Default 就能看到）');
  }

  private isCollected(api: string): boolean {
    const key: string = MySitesStore.normApi(api);
    return key.length > 0 && this.collectedApis.indexOf(key) >= 0;
  }

  private restoreBuiltins(): void {
    const ctx = getContext(this) as common.Context;
    this.say(MySitesStore.restoreBuiltins(ctx));
    if (BuiltinConfig.isBuiltin(AppState.configUrl)) {
      ConfigStore.applyText(BuiltinConfig.text());
    }
    this.sync();
  }

  private savePin(): void {
    const ctx = getContext(this) as common.Context;
    const v: string = this.pinText.trim();
    if (!/^\d{4}$/.test(v)) {
      this.say('请输入正好 4 位数字');
      return;
    }
    if (!PinStore.set(ctx, v)) {
      this.say('保存失败：本地文件写不进去');
      return;
    }
    this.pinText = '';
    this.pinHas = true;
    this.say('PIN 已设置');
  }

  /** 清除前先要 PIN：不验的话谁都能一按就关掉家长锁 */
  private askClearPin(): void {
    if (!this.pinHas) {
      this.say('还没有设置 PIN');
      return;
    }
    this.pinClearInput = '';
    this.pinClearErr = '';
    this.pinClearOpen = true;
  }

  private doClearPin(): void {
    const ctx = getContext(this) as common.Context;
    if (this.pinClearInput.trim() !== PinStore.get(ctx)) {
      this.pinClearErr = 'PIN 不对，无法清除';
      return;
    }
    PinStore.clear(ctx);
    this.pinText = '';
    this.pinHas = false;
    this.pinClearOpen = false;
    this.pinClearInput = '';
    this.pinClearErr = '';
    this.say('PIN 已清除');
  }

  // ---------- Kazumi 规则站 ----------

  /**
   * 填规则名（如 giriGiriLove）或规则链接（…/xxx.json），也能吃整段规则 JSON。
   * 取到后收进 Default 并直接切过去，少一步点击。
   */
  private async loadRule(): Promise<void> {
    if (this.ruleBusy) {
      return;
    }
    const input: string = this.ruleText.trim();
    if (input.length === 0) {
      this.say('先填规则名或规则链接');
      return;
    }
    this.ruleBusy = true;
    try {
      const res = await loadRuleSite(input);
      if (res.site === null) {
        this.say(res.msg);
        return;
      }
      const ctx = getContext(this) as common.Context;
      const site: SiteCfg = res.site;
      const api: string = site.api ?? '';
      // 番剧站独立成池：不看当前点播源是谁，载入即可用、可播
      const existed: boolean = BgmSiteStore.has(BgmSiteStore.idOf(site));
      // 顺带收进「自己的 Default」，以后点播侧也能在 Default 里看到这条站
      if (!MySitesStore.contains(ctx, api)) {
        MySitesStore.save(ctx, site);
      }
      BgmSiteStore.add(site);
      await ConfigStore.setBgmSite(ctx, site);
      this.sync();
      this.ruleText = '';
      this.say((existed ? '已更新番剧站「' : '已加入番剧站「')
        + ((site.name ?? '').trim().length > 0 ? site.name : api) + '」');
    } catch (e) {
      this.say('载入规则失败：' + (e as Error).message);
    } finally {
      this.ruleBusy = false;
    }
  }

  /** 操作反馈一律走 toast：短暂停留，不在页面上占一行常驻文字 */
  private say(text: string): void {
    const s: string = (text ?? '').trim();
    if (s.length === 0) {
      return;
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: s, duration: 2200 });
    } catch (e) {
      try {
        promptAction.showToast({ message: s, duration: 2200 });
      } catch (e2) {
        // 提示失败不影响操作本身
      }
    }
  }

  // ---------- UI ----------

  /**
   * 卡片标题。base 传常量文案，countOf 传 'vod' / 'bgm' 表示后面要挂计数。
   * 计数刻意在 secTitle() 里读 this：@Builder 的参数按值传递，把长度拼进实参不会跟着列表刷新。
   */
  @Builder
  section(title: string, countOf: string = '') {
    Row({ space: 9 }) {
      Row()
        .width(3)
        .height(13)
        .borderRadius(2)
        .backgroundColor(C_ACCENT)
      Text(this.secTitle(title, countOf))
        .fontSize(13.5)
        .fontColor('#C9C9D4')
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .margin({ top: 12, bottom: 14 })
  }

  private secTitle(base: string, countOf: string): string {
    if (countOf === 'vod') {
      return base + '（' + this.saved.length.toString() + '个接口）';
    }
    if (countOf === 'bgm') {
      return base + '（' + this.bgmSites.length.toString() + '个规则）';
    }
    return base;
  }

  /**
   * 列表收起 / 展开。文案在 builder 里读 this，参数按值传递不会跟着刷新。
   * which = 'vod' | 'bgm' | 'site'，三份列表各自独立。
   */
  @Builder
  foldBtn(which: string) {
    Row({ space: 6 }) {
      Text(this.isOpen(which) ? '收起' : '展开')
        .fontSize(13)
        .fontColor('#C9C9D4')
      Text(this.isOpen(which) ? '▴' : '▾')
        .fontSize(15)
        .fontColor('#C9C9D4')
    }
    .height(BTN_H)
    .padding({ left: 14, right: 14 })
    .borderRadius(BTN_R)
    .backgroundColor('#22232C')
    .border({ width: 1, color: '#33343F' })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onClick(() => {
      if (which === 'vod') {
        this.vodListOpen = !this.vodListOpen;
      } else if (which === 'site') {
        this.siteListOpen = !this.siteListOpen;
      } else {
        this.bgmListOpen = !this.bgmListOpen;
      }
    })
  }

  /** 番剧站列表尾巴的「恢复已删除」：被删过的站记在墓碑里，这里是唯一出口 */
  @Builder
  bgmRestore() {
    Button('恢复已删除的 ' + this.bgmGoneN.toString() + ' 个')
      .height(BTN_H).fontSize(12).fontColor('#FFB37A')
      .backgroundColor('#2A2118').borderRadius(BTN_R)
      .width('100%')
      .focusable(true)
      .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
      .onClick(() => { this.restoreBgmSites(); })
  }

  private isOpen(which: string): boolean {
    if (which === 'vod') {
      return this.vodListOpen;
    }
    return which === 'site' ? this.siteListOpen : this.bgmListOpen;
  }

  /** 资源站标题里的括号内容：接口名 + 站数 */
  private siteTitle(): string {
    const name: string = this.configName.length > 0 ? this.configName : '未载入';
    return name + ' · ' + this.sites.length + ' 站';
  }

  /** 页面顶栏：标题 + 数据胶囊，右侧留给状态提示 */
  @Builder
  pageHeader() {
    Row() {
      Row({ space: 12 }) {
        Text('设置')
          .fontSize(34)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
        Text(this.configName.length > 0 ? this.configName : '未载入')
          .fontSize(12.5)
          .fontColor(C_SUB)
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .borderRadius(7)
          .backgroundColor('#12FFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 220 })
        Text('点播源、直播源、电台源各存一份，改完立刻生效')
          .fontSize(12.5)
          .fontColor('#7E7E8A')
      }
      // 与标题垂直居中：底对齐时小字被压到 34 号字的字形底缘
      .alignItems(VerticalAlign.Center)

      Blank()

      Row({ space: 10 }) {
        Row({ space: 7 }) {
          Text('可用站点')
            .fontSize(12)
            .fontColor(C_DIM)
          Text(this.usableCount.toString())
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFB37A')
        }
        .height(32)
        .padding({ left: 13, right: 13 })
        .borderRadius(16)
        .backgroundColor('#12FFFFFF')

        if (this.droppedRows.length > 0) {
          Row({ space: 7 }) {
            Text('已过滤')
              .fontSize(12)
              .fontColor(C_DIM)
            Text(this.droppedRows.length.toString())
              .fontSize(12.5)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_SUB)
          }
          .height(32)
          .padding({ left: 13, right: 13 })
          .borderRadius(16)
          .backgroundColor('#12FFFFFF')
          .onClick(() => { this.dropOpen = true; })
        }

        Row({ space: 7 }) {
          Text('直播')
            .fontSize(12)
            .fontColor(C_DIM)
          Text(this.lives.length.toString())
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.lives.length > 0 ? '#7FD88A' : C_SUB)
        }
        .height(32)
        .padding({ left: 13, right: 13 })
        .borderRadius(16)
        .backgroundColor('#12FFFFFF')
      }
    }
    .width('100%')
    .height(56)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 44, right: 36 })
    .margin({ top: 26, bottom: 6 })
  }

  /**
   * 输入框：按 3:7 分宽（名称 30% / 地址 70%），按钮另起一行右对齐。
   *
   * 注意：这里四个 builder 都不带参数。@Builder 的入参是值传递，父组件状态
   * 变了不会重建节点 —— 带参数的话，手机推送把地址写进 this.vodAddr，
   * 输入框里会一直显示旧内容。
   */
  @Builder
  vodNameBox() {
    TextInput({ text: this.vodName, placeholder: '名称（留空用域名）' })
      .layoutWeight(3)
      .height(46)
      .fontSize(14)
      .fontColor('#FFFFFF')
      .placeholderColor('#5C5C68')
      .placeholderFont({ size: 14, weight: FontWeight.Normal })
      .backgroundColor(C_INPUT)
      .borderRadius(12)
      .border({ width: 1, color: '#20212A' })
      .padding({ left: 14, right: 14 })
      .onChange((v: string) => { this.vodName = v; })
  }

  @Builder
  vodAddrBox() {
    TextInput({ text: this.vodAddr, placeholder: '配置地址 https://.../config.json' })
      .layoutWeight(7)
      .height(46)
      .fontSize(14)
      .fontColor('#FFFFFF')
      .placeholderColor('#5C5C68')
      .placeholderFont({ size: 14, weight: FontWeight.Normal })
      .backgroundColor(C_INPUT)
      .borderRadius(12)
      .border({ width: 1, color: '#20212A' })
      .padding({ left: 14, right: 14 })
      .onChange((v: string) => {
        this.vodAddr = v;
        this.suggestVodName();
      })
  }

  @Builder
  liveNameBox() {
    TextInput({ text: this.liveName, placeholder: '名称' })
      .layoutWeight(3)
      .height(46)
      .fontSize(14)
      .fontColor('#FFFFFF')
      .placeholderColor('#5C5C68')
      .placeholderFont({ size: 14, weight: FontWeight.Normal })
      .backgroundColor(C_INPUT)
      .borderRadius(12)
      .border({ width: 1, color: '#20212A' })
      .padding({ left: 14, right: 14 })
      .onChange((v: string) => { this.liveName = v; })
  }

  @Builder
  liveAddrBox() {
    TextInput({ text: this.liveAddr, placeholder: 'm3u / txt 直链或配置地址' })
      .layoutWeight(7)
      .height(46)
      .fontSize(14)
      .fontColor('#FFFFFF')
      .placeholderColor('#5C5C68')
      .placeholderFont({ size: 14, weight: FontWeight.Normal })
      .backgroundColor(C_INPUT)
      .borderRadius(12)
      .border({ width: 1, color: '#20212A' })
      .padding({ left: 14, right: 14 })
      .onChange((v: string) => {
        this.liveAddr = v;
        this.suggestLiveName();
      })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 背景：暗底 + 左上角一层暖光，和首页 / 收藏 / 历史同一套
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [['#1F1A1208', 0.0], ['#0C08090B', 0.45], ['#08090B', 1.0]]
        })

      Row() {
        SideNav({ active: 6 })
        Column() {
        this.pageHeader()

        // 左右两栏各自独立滚动：某一栏内容少了不会被另一栏撑出空白
        Row() {
          // ---------- 左栏：点播 / 家长锁 / 接口 ----------
          Scroll() {
            Column({ space: 14 }) {
              // ---------- 点播源：输入区 + 已保存接口 + 多仓仓库，同一张卡 ----------
              Column() {
                this.section('点播源 · 影视', 'vod')

                Row() {
                  this.vodNameBox()
                  Row().width(10)
                  this.vodAddrBox()
                }
                .width('100%')

                // 操作按钮另起一行：占满整行宽度后靠右对齐，挤在第一行会把地址框压没
                Row() {
                  this.foldBtn('vod')
                  Blank()
                  Button(this.busy === 'vod' ? '载入中…' : '载入')
                    .height(BTN_H).fontSize(13).fontColor('#150A04').backgroundColor('#FF8A3D')
                    .borderRadius(BTN_R)
                    .onClick(() => { this.loadVod(); })
                  Button('清空')
                    .height(BTN_H).fontSize(13).fontColor('#B9B9C4').backgroundColor('#232530')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.clearVodInput(); })
                  Button('手机推送')
                    .height(BTN_H).fontSize(13).fontColor('#8ED0FF').backgroundColor('#152B33')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.openPush('vod'); })
                }
                .width('100%')
                .justifyContent(FlexAlign.End)
                .margin({ top: 10 })

                if (this.errMsg) {
                  Text('存储提示：' + this.errMsg)
                    .fontSize(12).fontColor('#FF9A9A').width('100%').margin({ top: 6 })
                }

                // ---------- 已保存接口：不单独成卡，直接接在输入区下面 ----------
                if (this.vodListOpen && this.saved.length > 0) {
                  Divider().color('#1A1B22').margin({ top: 16, bottom: 12 })

                  ForEach(this.saved, (a: SavedApi, idx: number) => {
                    // 名称 + 地址 + 按钮回到同一行：接口名一般不长，信息区让出宽度给按钮
                    Row() {
                      Column() {
                        Row() {
                          Text(a.name)
                            .fontSize(16)
                            .fontWeight(FontWeight.Medium)
                            .fontColor(a.url === this.vodAddr ? '#FF8A3D' : '#E4E4EC')
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .constraintSize({ maxWidth: 300 })
                        }
                        Text(BuiltinConfig.isBuiltin(a.url) ? BuiltinConfig.DESC : a.url)
                          .fontSize(11).fontColor('#5C5C68').width('100%')
                          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                          .margin({ top: 4 })
                        if (this.probeLabel(a.url).length > 0) {
                          Text(this.probeLabel(a.url))
                            .fontSize(11)
                            .fontColor(SourceProbe.rank(a.url) === 0 ? '#7FD88A' : '#FF9A9A')
                            .margin({ top: 4 })
                        }
                      }
                      .layoutWeight(1)
                      .alignItems(HorizontalAlign.Start)

                      // 已经在用的那个直接变成状态文字，不给点（再点一次也是重新载入）
                      if (a.url === this.vodAddr) {
                        Text('点播中')
                          .fontSize(13).fontColor('#9A6636')
                          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                          .backgroundColor('#201812').borderRadius(9).margin({ left: 10 })
                      } else {
                        Text('载入点播')
                          .fontSize(13).fontColor('#FFB077')
                          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                          .backgroundColor('#2A1B0C').borderRadius(9).margin({ left: 10 })
                          .focusable(true)
                          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                          .onClick(() => { this.useSavedAsVod(a); })
                      }
                      if (this.liveOwn && a.url === this.liveAddr) {
                        Text('直播中')
                          .fontSize(13).fontColor('#5E9A6A')
                          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                          .backgroundColor('#141E16').borderRadius(9).margin({ left: 8 })
                      } else {
                        Text('设为直播')
                          .fontSize(13).fontColor('#7FD88A')
                          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                          .backgroundColor('#12210F').borderRadius(9).margin({ left: 8 })
                          .focusable(true)
                          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                          .onClick(() => { this.useSavedAsLive(a); })
                      }
                      // 内置配置改不了名、也删不掉（它不在磁盘地址簿里，删了会立刻回来）
                      if (!BuiltinConfig.isBuiltin(a.url)) {
                        Text('改名')
                          .fontSize(13).fontColor('#8E8E9A')
                          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                          .backgroundColor('#232530').borderRadius(9).margin({ left: 8 })
                          .focusable(true)
                          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                          .onClick(() => { this.openRename(a); })
                        Text('删除')
                          .fontSize(13).fontColor('#FF9A9A')
                          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                          .backgroundColor('#232530').borderRadius(9).margin({ left: 6 })
                          .focusable(true)
                          .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                          .onClick(() => { this.delSaved(a); })
                      }
                    }
                    .width('100%')
                    .padding({ left: 16, right: 12, top: 12, bottom: 12 })
                    .backgroundColor(a.url === this.vodAddr ? '#241A0D' : '#14151C')
                    .borderRadius(12)
                    .margin({ bottom: 8 })
                  }, (a: SavedApi, idx: number) => idx + '|' + a.url + '|' + a.name)

                  // 界面上只留一条操作提示；技术原因（spider 运行时）写在代码注释和对话里
                  Text('点播源和直播源各存一份，互不影响：某个接口只有直播能用时，点「设为直播」即可。')
                    .fontSize(13).fontColor('#7E7E8A').width('100%').margin({ top: 10 })
                }

                // ---------- 多仓仓库：和接口同属「来源」，跟在左列 ----------
                if (this.vodListOpen && this.rows.length > 0) {
                  Row() {
                    Text('多仓仓库（共 ' + this.rows.length + ' 个 · 载入后作用在点播源）')
                      .fontSize(16).fontColor('#FF8A3D').fontWeight(FontWeight.Bold)
                      .layoutWeight(1)
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Button(this.scanning ? '扫描中…' : '扫描全部')
                      .height(BTN_H).fontSize(13)
                      .borderRadius(BTN_R)
                      .backgroundColor(this.scanning ? '#232530' : '#FF8A3D')
                      .fontColor(this.scanning ? '#FFFFFF' : '#150A04')
                      .onClick(() => { this.scanAll(); })
                  }
                  .width('100%')
                  .margin({ top: 20, bottom: 10 })

                  if (this.scanTip) {
                    Text(this.scanTip).fontSize(13).fontColor('#8E8E9A').width('100%').margin({ bottom: 10 })
                  }

                  ForEach(this.rows, (r: RepoScanResult) => {
                    Row() {
                      Text(r.name).fontSize(15).fontColor('#E4E4EC').layoutWeight(1).maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(r.msg)
                        .fontSize(12)
                        .fontColor(r.ok ? '#7FD88A' : (r.msg === '未扫描' ? '#7E7E8A' : '#FF9A9A'))
                        .margin({ right: 12 })
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(this.busy === 'vod' ? '…' : '加载').fontSize(14).fontColor('#FF8A3D')
                    }
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
                    .backgroundColor(r.ok ? '#12200F' : '#14151C')
                    .borderRadius(12)
                    .margin({ bottom: 8 })
                    .focusable(true)
                    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                    .onClick(() => { this.useRepoUrl(r.name, r.url); })
                  }, (r: RepoScanResult, idx: number) => idx + '|' + r.url)
                }
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 6, bottom: 18 })
              .backgroundColor(C_CARD)
              .borderRadius(20)
              .border({ width: 1, color: C_LINE })
              .alignItems(HorizontalAlign.Start)

              // ---------- 资源站：从当前点播配置里挑一个当站点 ----------
              // 和点播源是同一份配置，所以紧跟在它下面。默认收起，标题里直接给
              // 「接口名 · n 站」，一眼能看出载入的是哪份、有几个站可用。
              Column() {
                Row() {
                  Row({ space: 9 }) {
                    Row()
                      .width(3)
                      .height(13)
                      .borderRadius(2)
                      .backgroundColor(C_ACCENT)
                    Text('资源站（' + this.siteTitle() + '）')
                      .fontSize(13.5)
                      .fontColor('#C9C9D4')
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .layoutWeight(1)
                  .alignItems(VerticalAlign.Center)

                  this.foldBtn('site')
                }
                .width('100%')
                .margin({ top: 8, bottom: this.siteListOpen ? 4 : 0 })
                .alignItems(VerticalAlign.Center)

                if (this.siteListOpen) {
                  // 展开后才有这一行：左边说这列是干什么的，右边体检。
                  // 体检范围含地址簿 + 站点 + 直播源 + 仓库，不裹在 sites.length>0 里。
                  Row() {
                    Text('选一个作为当前点播站点')
                      .fontSize(12.5)
                      .fontColor('#7E7E8A')
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Blank()
                    Button(this.probeBusy ? '体检中…' : '体检')
                      .height(BTN_H).fontSize(12)
                      .fontColor(this.probeBusy ? '#8E8E9A' : '#150A04')
                      .backgroundColor(this.probeBusy ? '#232530' : '#FF8A3D')
                      .borderRadius(BTN_R)
                      .onClick(() => { this.probeSources(); })
                  }
                  .width('100%')
                  .margin({ bottom: 12 })
                  .alignItems(VerticalAlign.Center)

                  if (this.removedBuiltinCount > 0) {
                    Button('恢复内置站（已移除 ' + this.removedBuiltinCount + ' 个）')
                      .height(BTN_H).fontSize(12).fontColor('#FFB37A')
                      .backgroundColor('#2A2118').borderRadius(BTN_R)
                      .width('100%').margin({ bottom: 8 })
                      .onClick(() => { this.restoreBuiltins(); })
                  }

                  if (this.sites.length > 0) {
                    ForEach(this.sites, (s: SiteCfg) => {
                      Row() {
                        // 切换和删除做成平级点击区：ArkTS 的 ClickEvent 没有
                        // stopPropagation，嵌套的话点删除会连带触发整行的切换
                        Row() {
                          Text(s.name).fontSize(15)
                            .fontColor(s.key === this.curKey ? '#FF8A3D' : '#E4E4EC')
                            .layoutWeight(1).maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          Text(this.probeLabel(s.api).length > 0 ? this.probeLabel(s.api) : ('type ' + s.type))
                            .fontSize(12)
                            .fontColor(SourceProbe.rank(s.api) === 0 ? '#7FD88A' : '#FF9A9A')
                            .margin({ right: 8 })
                          Text(s.key === this.curKey ? '当前' : '切换')
                            .fontSize(12)
                            .fontColor(s.key === this.curKey ? '#FF8A3D' : '#7FD88A')
                        }
                        .layoutWeight(1)
                        .focusable(true)
                        .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                        .onClick(() => { this.useSite(s); })

                        // Default 自己的站才谈得上「删除」（删的是内置/自己收录的）；
                        // 载入别人的接口时这些站跟着接口走，删了下次载入还会回来，改成「收录」收进 Default
                        if (this.isDefaultCfg) {
                          Text('删除')
                            .fontSize(12).fontColor('#FF9A9A')
                            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                            .backgroundColor('#2A1719').borderRadius(9)
                            .margin({ left: 8 })
                            .focusable(true)
                            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                            .onClick(() => { this.delMySite(s); })
                        } else if (this.isCollected(s.api ?? '')) {
                          Text('已收录')
                            .fontSize(12).fontColor('#6E6E7A')
                            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                            .backgroundColor('#1C1D25').borderRadius(9)
                            .margin({ left: 8 })
                        } else {
                          Text('收录')
                            .fontSize(12).fontColor('#FFB077')
                            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                            .backgroundColor('#2A1B0C').borderRadius(9)
                            .margin({ left: 8 })
                            .focusable(true)
                            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                            .onClick(() => { this.collectSite(s); })
                        }
                      }
                      .width('100%')
                      .padding({ left: 16, right: 16, top: 13, bottom: 13 })
                      .backgroundColor(s.key === this.curKey ? '#241A0D' : '#14151C')
                      .borderRadius(12)
                      .margin({ bottom: 8 })
                    }, (s: SiteCfg, idx: number) => idx + '|' + s.key)
                  } else {
                    Text('这份配置里没有可用的采集站，换一个接口，'
                      + '或到「直播源」单独挂一份能用的直播地址。')
                      .fontSize(13).fontColor('#E0B341').width('100%').margin({ top: 8 })
                  }
                }
              }
              .width('100%')
              // 收起时整张卡只剩一行标题：底部留 14 和顶部 (6+8) 对称，否则下沿凭空多一截空
              .padding({ left: 20, right: 20, top: 6, bottom: this.siteListOpen ? 18 : 14 })
              .backgroundColor(C_CARD)
              .borderRadius(20)
              .border({ width: 1, color: C_LINE })
              .alignItems(HorizontalAlign.Start)

              // ---------- 番剧源：输入框一张卡，番剧站列表直接接在下面 ----------
              // 番剧走独立链路：规则站按番剧建条目，没有苹果CMS 的分类树，
              // 混在资源站里会多出只有「最新更新」一类的站，点播也没法用。
              Column() {
                this.section('番剧源 · 追番必用', 'bgm')
                Row() {
                  TextInput({
                    text: this.ruleText,
                    placeholder: 'Kazumi 规则名或链接，如 giriGiriLove'
                  })
                    .layoutWeight(1)
                    .height(46)
                    .fontSize(14)
                    .fontColor('#FFFFFF')
                    .placeholderColor('#5C5C68')
                    // 不显式给占位符字号，它会回落到系统默认 16fp，比正文粗大一截
                    .placeholderFont({ size: 14, weight: FontWeight.Normal })
                    .backgroundColor(C_INPUT)
                    .borderRadius(12)
                    .border({ width: 1, color: '#20212A' })
                    .padding({ left: 14, right: 14 })
                    .enterKeyType(EnterKeyType.Go)
                    .onChange((v: string) => { this.ruleText = v; })
                    .onSubmit(() => { this.loadRule(); })
                }
                .width('100%')

                Row() {
                  this.foldBtn('bgm')
                  Blank()
                  Button(this.ruleBusy ? '载入中…' : '载入')
                    .height(BTN_H).fontSize(13).fontColor('#150A04').backgroundColor('#FF8A3D')
                    .borderRadius(BTN_R)
                    .onClick(() => { this.loadRule(); })
                  Button('清空')
                    .height(BTN_H).fontSize(13).fontColor('#B9B9C4').backgroundColor('#232530')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.ruleText = ''; })
                  Button('手机推送')
                    .height(BTN_H).fontSize(13).fontColor('#8ED0FF').backgroundColor('#152B33')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.openPush('rule'); })
                }
                .width('100%')
                .justifyContent(FlexAlign.End)
                .margin({ top: 10 })

                if (this.bgmListOpen) {
                if (this.bgmSites.length > 0) {
                  Divider().color('#1A1B22').margin({ top: 16, bottom: 12 })

                  ForEach(this.bgmSites, (s: SiteCfg) => {
                    Row() {
                      // 切换和删除做成平级点击区：ArkTS 的 ClickEvent 没有 stopPropagation，
                      // 嵌套的话点删除会连带把站点切过去
                      Row() {
                        Text(s.name).fontSize(15)
                          .fontColor(s.key === this.bgmKey ? '#FF8A3D' : '#E4E4EC')
                          .layoutWeight(1).maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        Text(this.probeLabel(s.api).length > 0 ? this.probeLabel(s.api) : '规则站')
                          .fontSize(12)
                          .fontColor('#8E8E9A')
                          .margin({ right: 8 })
                        Text(s.key === this.bgmKey ? '当前' : '切换')
                          .fontSize(12)
                          .fontColor(s.key === this.bgmKey ? '#FF8A3D' : '#7FD88A')
                      }
                      .layoutWeight(1)
                      .focusable(true)
                      .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                      .onClick(() => { this.useBgmSite(s); })

                      Text('删除')
                        .fontSize(12).fontColor('#FF9A9A')
                        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                        .backgroundColor('#2A1719').borderRadius(9)
                        .margin({ left: 8 })
                        .focusable(true)
                        .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
                        .onClick(() => { this.delBgmSite(s); })
                    }
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
                    .backgroundColor(s.key === this.bgmKey ? '#241A0D' : '#14151C')
                    .borderRadius(12)
                    .margin({ bottom: 8 })
                  }, (s: SiteCfg, idx: number) => 'bgm' + idx + '|' + s.key)

                  if (this.bgmGoneN > 0) {
                    this.bgmRestore()
                  }
                } else {
                  Text('这份配置里没有番剧站（type 9 规则站）。'
                    + '番剧页只能在这类站里搜片，换一份带规则站的接口才会出现。')
                    .fontSize(13).fontColor('#E0B341').width('100%').margin({ top: 8 })
                  if (this.bgmGoneN > 0) {
                    this.bgmRestore()
                  }
                }
                }
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 6, bottom: 18 })
              .backgroundColor(C_CARD)
              .borderRadius(20)
              .border({ width: 1, color: C_LINE })
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .padding({ left: 44, right: 8, top: 14, bottom: 34 })
          }
          .layoutWeight(1)
          .height('100%')
          .align(Alignment.TopStart)
          .scrollBar(BarState.Off)

          // ---------- 右栏：直播源 / 家长锁 + 账号 ----------
          Scroll() {
            Column({ space: 14 }) {
              // ---------- 直播源 ----------
              Column() {
                this.section('直播源 · 电视频道（lives）')

                Row() {
                  this.liveNameBox()
                  Row().width(10)
                  this.liveAddrBox()
                }
                .width('100%')

                // 操作按钮另起一行：「跟随点播源」贴左，其余按钮靠右
                Row() {
                  if (this.liveOwn) {
                    Button('跟随点播源')
                      .height(BTN_H).fontSize(13).fontColor('#B9B9C4').backgroundColor('#232530')
                      .borderRadius(BTN_R)
                      .onClick(() => { this.backToVodLive(); })
                  }
                  Blank()
                  Button(this.busy === 'live' ? '载入中…' : '载入')
                    .height(BTN_H).fontSize(13).fontColor('#150A04').backgroundColor('#FF8A3D')
                    .borderRadius(BTN_R)
                    .onClick(() => { this.loadLiveSrc(); })
                  Button('清空')
                    .height(BTN_H).fontSize(13).fontColor('#B9B9C4').backgroundColor('#232530')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.clearLiveInput(); })
                  Button('手机推送')
                    .height(BTN_H).fontSize(13).fontColor('#8ED0FF').backgroundColor('#152B33')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.openPush('live'); })
                }
                .width('100%')
                .margin({ top: 10 })

                // 状态行独占一行；源名清单另开一行，别让它贴着「当前：…」把这句话挤成两截。
                Text(this.liveOwn
                  ? '当前：独立直播源「' + (this.liveName.length > 0 ? this.liveName : '未命名')
                    + '」· 直播列表 ' + this.lives.length + ' 个'
                  : '当前：跟随点播源「' + (this.configName.length > 0 ? this.configName : '未命名')
                    + '」· 直播列表 ' + this.lives.length + ' 个')
                  .fontSize(13)
                  .fontColor('#8E8E9A')
                  .width('100%')
                  .margin({ top: 6 })

                if (this.lives.length > 0) {
                  Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                    ForEach(this.lives, (l: LiveCfg, idx: number) => {
                      Text(l.name + (LiveSrcProbe.isBad(l.url) ? ' · 空' : '')
                        + (this.probeLabel(l.url).length > 0 ? ' · ' + this.probeLabel(l.url) : ''))
                        .fontSize(12.5)
                        .fontColor(LiveSrcProbe.isBad(l.url) || SourceProbe.rank(l.url) === 1
                          ? '#6b6b6b' : '#cccccc')
                        .backgroundColor(LiveSrcProbe.isBad(l.url) ? '#101116' : '#1A1B22')
                        .borderRadius(8)
                        .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                        .margin({ right: 8, top: 6 })
                    }, (l: LiveCfg, idx: number) => l.name + String(idx))
                  }
                  .width('100%')
                  .margin({ top: 2 })
                }
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 6, bottom: 18 })
              .backgroundColor(C_CARD)
              .borderRadius(20)
              .border({ width: 1, color: C_LINE })

              // ---------- 电台源：网络电台表不内置，填地址拉一份或手机推送 ----------
              Column() {
                this.section('电台源 · 网络电台')

                TextInput({ text: this.radioAddr, placeholder: '电台源地址：json / m3u / txt / pls 直链' })
                  .width('100%')
                  .height(46)
                  .fontSize(14)
                  .fontColor('#FFFFFF')
                  .placeholderColor('#5C5C68')
                  .placeholderFont({ size: 14, weight: FontWeight.Normal })
                  .backgroundColor(C_INPUT)
                  .borderRadius(12)
                  .border({ width: 1, color: '#20212A' })
                  .padding({ left: 14, right: 14 })
                  .onChange((v: string) => { this.radioAddr = v; })

                Row() {
                  Blank()
                  Button(this.busy === 'radio' ? '载入中…' : '载入')
                    .height(BTN_H).fontSize(13).fontColor('#150A04').backgroundColor('#FF8A3D')
                    .borderRadius(BTN_R)
                    .onClick(() => { this.loadRadioSrc(); })
                  Button('清空')
                    .height(BTN_H).fontSize(13).fontColor('#B9B9C4').backgroundColor('#232530')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.clearRadioSrc(); })
                  Button('手机推送')
                    .height(BTN_H).fontSize(13).fontColor('#8ED0FF').backgroundColor('#152B33')
                    .borderRadius(BTN_R).margin({ left: 10 })
                    .onClick(() => { this.openPush('radio'); })
                }
                .width('100%')
                .margin({ top: 10 })

                Text(this.radioStatus())
                  .fontSize(13)
                  .fontColor('#8E8E9A')
                  .width('100%')
                  .margin({ top: 6 })
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 6, bottom: 18 })
              .backgroundColor(C_CARD)
              .borderRadius(20)
              .border({ width: 1, color: C_LINE })
              // ---------- 家长锁 + 账号：并排各占一半，跟在电台源下面 ----------
              // 用 Flex 而不是 Row：Row 的交叉轴不支持 Stretch，两张卡会一高一矮
              Flex({ direction: FlexDirection.Row, alignItems: ItemAlign.Stretch }) {
                // 家长锁：状态贴标题行居右
                Column() {
                  Row() {
                    Row({ space: 9 }) {
                      Row()
                        .width(3)
                        .height(13)
                        .borderRadius(2)
                        .backgroundColor(C_ACCENT)
                      Text('家长锁 · PIN')
                        .fontSize(13.5)
                        .fontColor('#C9C9D4')
                        .fontWeight(FontWeight.Medium)
                    }
                    Blank()
                    Text(this.pinHas ? '● 已设置' : '○ 未设置')
                      .fontSize(12.5)
                      .fontColor(this.pinHas ? '#7FD88A' : '#7E7E8A')
                  }
                  .width('100%')
                  .margin({ top: 12, bottom: 14 })

                  Row({ space: 10 }) {
                    TextInput({ text: this.pinText, placeholder: '4 位数字' })
                      .layoutWeight(1)
                      .height(44).fontSize(15)
                      .fontColor('#FFFFFF').placeholderColor('#5C5C68')
                      .placeholderFont({ size: 15, weight: FontWeight.Normal })
                      .backgroundColor('#14151C').borderRadius(12)
                      // 数字键盘 + 圆点掩码：PIN 不明文显示
                      .type(InputType.NUMBER_PASSWORD)
                      .showPasswordIcon(false)
                      .enableAutoFill(false)
                      .inputFilter('[0-9]')
                      .maxLength(4)
                      .onChange((v: string) => { this.pinText = v; })
                    // 清除是低频且破坏性的操作，做成输入框旁边的小按钮，不抢主操作
                    Button('清除')
                      .height(BTN_H).fontSize(13).fontColor('#B9B9C4')
                      .backgroundColor('#232530').borderRadius(BTN_R)
                      .onClick(() => { this.askClearPin(); })
                  }
                  .width('100%')

                  Button(this.pinHas ? '修改' : '设置')
                    .width('100%').height(BTN_H).fontSize(13).fontColor('#150A04')
                    .backgroundColor('#FF8A3D').borderRadius(BTN_R)
                    .margin({ top: 10 })
                    .onClick(() => { this.savePin(); })

                }
                .layoutWeight(1)
                .alignSelf(ItemAlign.Stretch)
                .padding({ left: 20, right: 20, top: 6, bottom: 18 })
                .backgroundColor(C_CARD)
                .borderRadius(20)
                .border({ width: 1, color: C_LINE })
                .alignItems(HorizontalAlign.Start)

                Row().width(14)

                // 账号（网盘 + 豆瓣，都在账号页里扫码）
                Column() {
                  Row() {
                    Row({ space: 9 }) {
                      Row()
                        .width(3)
                        .height(13)
                        .borderRadius(2)
                        .backgroundColor(C_ACCENT)
                      Text('账号 · 网盘')
                        .fontSize(13.5)
                        .fontColor('#C9C9D4')
                        .fontWeight(FontWeight.Medium)
                    }
                    Blank()
                  }
                  .width('100%')
                  .margin({ top: 12, bottom: 14 })

                  Text(this.ndCount > 0 ? ('已登录 ' + this.ndCount + ' 个网盘') : '还没有登录任何网盘')
                    .fontSize(13)
                    .fontColor(this.ndCount > 0 ? '#7FD88A' : C_DIM)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  // 豆瓣账号跟网盘账号是同一类信息，两行并排看不出主次，折成两行罗列
                  Text(this.doubanHas ? '豆瓣已登录' : '豆瓣未登录')
                    .fontSize(13)
                    .fontColor(this.doubanHas ? '#7FD88A' : C_DIM)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 5 })
                  Blank()
                  Button('账号登录')
                    .width('100%').height(BTN_H).fontSize(13).fontColor('#150A04')
                    .backgroundColor('#FF8A3D').borderRadius(BTN_R)
                    .margin({ top: 10 })
                    .onClick(() => {
                      router.pushUrl({ url: 'pages/NetDiskLogin' }).catch(() => {});
                    })
                }
                .layoutWeight(1)
                .alignSelf(ItemAlign.Stretch)
                .padding({ left: 20, right: 20, top: 6, bottom: 18 })
                .backgroundColor(C_CARD)
                .borderRadius(20)
                .border({ width: 1, color: C_LINE })
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
            }
            .width('100%')
            .padding({ left: 8, right: 36, top: 14, bottom: 34 })
          }
          .layoutWeight(1)
          .height('100%')
          .align(Alignment.TopStart)
          .scrollBar(BarState.Off)
        }
        .layoutWeight(1)
        .width('100%')
        .alignItems(VerticalAlign.Top)
        }
        .layoutWeight(1)
        .height('100%')
      }
      .width('100%')
      .height('100%')

      // ---------- 清除 PIN 前先验证 ----------
      if (this.pinClearOpen) {
        Column() {
          Column() {
            Text('输入 PIN 以清除').fontSize(20).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
            TextInput({ text: this.pinClearInput, placeholder: '4 位数字' })
              .width('100%').height(48).fontSize(18)
              .fontColor('#FFFFFF').placeholderColor('#5C5C68')
              .backgroundColor('#232530').borderRadius(12)
              .type(InputType.NUMBER_PASSWORD)
              .showPasswordIcon(false)
              .enableAutoFill(false)
              .inputFilter('[0-9]')
              .maxLength(4)
              .margin({ top: 16 })
              .defaultFocus(true)
              .onChange((v: string) => { this.pinClearInput = v; })
            if (this.pinClearErr.length > 0) {
              Text(this.pinClearErr).fontSize(13).fontColor('#FF9A9A').width('100%').margin({ top: 8 })
            }
            Row() {
              Button('取消')
                .fontSize(14).height(40).backgroundColor('#232530').fontColor('#FFFFFF')
                .onClick(() => { this.pinClearOpen = false; })
              Button('确认清除')
                .fontSize(14).height(40).backgroundColor('#FF8A3D').fontColor('#150A04')
                .margin({ left: 12 })
                .onClick(() => { this.doClearPin(); })
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            .margin({ top: 16 })
          }
          .width(400)
          .backgroundColor('#12131A')
          .borderRadius(20)
          .padding(24)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')
        .justifyContent(FlexAlign.Center)
      }

      // ---------- 改名浮层 ----------
      if (this.renameOpen) {
        Column() {
          Column() {
            Text('给接口改名').fontSize(20).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
            Text(this.renameUrl)
              .fontSize(11).fontColor('#5C5C68').width('100%').margin({ top: 6 })
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            TextInput({ text: this.renameText, placeholder: this.renamePlaceholder })
              .width('100%')
              .height(48)
              .fontSize(15)
              .fontColor('#FFFFFF')
              .placeholderColor('#5C5C68')
              .backgroundColor('#232530')
              .borderRadius(12)
              .margin({ top: 16 })
              .defaultFocus(true)
              .onChange((v: string) => { this.renameText = v; })
            Row() {
              Button('取消')
                .fontSize(14).height(40).backgroundColor('#232530').fontColor('#FFFFFF')
                .onClick(() => { this.renameOpen = false; })
              Button('保存')
                .fontSize(14).height(40).backgroundColor('#FF8A3D').fontColor('#150A04')
                .margin({ left: 12 })
                .onClick(() => { this.doRename(); })
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            .margin({ top: 16 })
          }
          .width('46%')
          .backgroundColor('#12131A')
          .borderRadius(20)
          .padding(24)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')
        .justifyContent(FlexAlign.Center)
      }

      // ---------- 手机推送浮层 ----------
      if (this.pushOpen) {
        Column() {
          Column() {
            Text(this.pushTarget === 'live' ? '手机推送 · 直播源'
              : (this.pushTarget === 'rule' ? '手机推送 · Kazumi 规则'
                : (this.pushTarget === 'radio' ? '手机推送 · 电台源' : '手机推送 · 点播源')))
              .fontSize(19).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)

            if (this.pushErr.length > 0) {
              Text(this.pushErr).fontSize(14).fontColor('#FF9A9A')
                .width('100%').margin({ top: 14 })
            } else if (this.pushUrl.length === 0) {
              Row() {
                LoadingProgress().width(26).height(26).color('#FF8A3D')
                Text('正在启动本地服务…').fontSize(14).fontColor('#999999').margin({ left: 10 })
              }
              .margin({ top: 18 })
            } else {
              Text(this.pushTarget === 'rule'
                ? '手机连同一个 Wi-Fi → 扫码 → 填规则名或链接 → 点推送'
                : '手机连同一个 Wi-Fi → 扫码 → 填地址 → 点推送')
                .fontSize(13).fontColor('#8E8E9A').margin({ top: 8 })
              QrView({ content: this.pushUrl, box: 240 })
                .margin({ top: 12 })
              Text(this.pushMsg.length > 0
                ? this.pushMsg
                : '这个服务只在电视上开着 App 时有效')
                .fontSize(13)
                .fontColor(this.pushMsg.length > 0 ? '#7fd88a' : '#666666')
                .margin({ top: 12 })
              if (this.pushDiag.length > 0) {
                Text(this.pushDiag)
                  .fontSize(11).fontColor('#7E7E8A').margin({ top: 6 })
                  .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }

            Button('关闭')
              .fontSize(14).height(38).backgroundColor('#232530').fontColor('#FFFFFF')
              .margin({ top: 16 })
              .onClick(() => { this.closePush(); })
          }
          .width(360)
          .backgroundColor('#12131A')
          .borderRadius(20)
          .padding(20)
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')
        .justifyContent(FlexAlign.Center)
      }

      // ---------- 被过滤的站点：原因摊开 ----------
      if (this.dropOpen) {
        Column() {
          Column() {
            Row() {
              Text('被过滤的站点').fontSize(19).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
              Blank()
              Text(this.droppedRows.length.toString() + ' 个')
                .fontSize(13).fontColor(C_SUB)
            }
            .width('100%')

            Text('这些站需要自带的 spider 运行时，或订阅里缺参数，装上也播不了')
              .fontSize(12.5).fontColor('#7E7E8A').margin({ top: 8 })

            Scroll() {
              Column() {
                ForEach(this.droppedRows, (d: SiteDrop, i: number) => {
                  Column() {
                    Text(d.name).fontSize(14).fontColor('#FFFFFF')
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                    Text(d.why.length > 0 ? d.why : (d.api.length > 0 ? d.api : '未知原因'))
                      .fontSize(11.5).fontColor('#7E7E8A').margin({ top: 3 })
                      .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                  }
                  .alignItems(HorizontalAlign.Start)
                  .width('100%')
                  .padding({ top: 9, bottom: 9 })
                  .border({ width: { bottom: 1 }, color: C_LINE })
                }, (d: SiteDrop, i: number) => d.name + '|' + i.toString())
              }
              .width('100%')
            }
            .width('100%')
            .height(300)
            .margin({ top: 12 })
            .align(Alignment.TopStart)
            .scrollBar(BarState.Auto)

            Button('关闭')
              .fontSize(14).height(38).backgroundColor('#232530').fontColor('#FFFFFF')
              .margin({ top: 14 })
              .onClick(() => { this.dropOpen = false; })
          }
          .width(480)
          .backgroundColor('#12131A')
          .borderRadius(20)
          .padding(20)
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#B3000000')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#08090B')
  }
}
