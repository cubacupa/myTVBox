import { router } from '@kit.ArkUI';
import { media } from '@kit.MediaKit';
import { image } from '@kit.ImageKit';
import { KeyCode } from '@kit.InputKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { PlayProgress } from '../utils/PlayProgress';
import { PlayUrlResolver } from '../utils/PlayUrlResolver';
import { PlayHeaders } from '../utils/PlayHeaders';
import { PosterStore } from '../utils/PosterStore';
import { RatingStore } from '../utils/RatingStore';
import { LiveMarkStore } from '../utils/LiveMarkStore';
import { PlayErrorText } from '../utils/PlayErrorText';
import { LocalPrefetch } from '../utils/LocalPrefetch';
import { MkvTracks, MkvTrack } from '../utils/MkvTracks';
import { AppState } from '../utils/AppState';
import { SniffWeb } from '../components/SniffWeb';
import { sniffer } from '../utils/WebSniffer';
import { PRESS_OPACITY } from '../utils/UiFx';
import { SubFetch } from '../utils/SubFetch';
import { SubRender, SubCue } from '../utils/SubRender';
import { pushServer, PushedFile } from '../utils/PushServer';
import { QrView } from '../components/QrView';
import { MpvEngine } from '../utils/MpvEngine';

/** 深于此才值得为续播等一整窗下载；更浅的进度直接从头播，体验更连贯 */
const RESUME_MIN_MS: number = 5 * 60 * 1000;

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBoxPlayer';
const SPEEDS: number[] = [1.0, 1.25, 1.75, 2.0];
/**
 * 快进退：短按一次 60s；按住超过 SEEK_HOLD_MS 进入「预览找点」，
 * 期间完全不 seek，每 SEEK_TICK_MS 走一格（同样 60s），屏幕中间实时显示目标时间，
 * 松手才真正跳一次。固定步进不做加速：预览模式下越按越快很容易一下冲过片尾，
 * 1 分钟 / 300ms 约等于 1 秒扫 3 分钟片长，45 分钟的剧集按住 3 秒能走 10 分钟，
 * 够快也还能微调。
 */
const SEEK_BASE: number = 60000;
const SEEK_STEP: number = 60000;
const SEEK_HOLD_MS: number = 450;
const SEEK_TICK_MS: number = 300;
/** Up 事件偶发丢失时的兜底：最多预览 40 格（12 秒）就自动收口并跳转 */
const SEEK_MAX_TICKS: number = 40;
/**
 * 主动 seek 后的缓冲豁免窗口（毫秒）。
 * AVPlayer seek 完必须重新拉目标位置的分片、必然抛 BUFFERING_START，
 * 这是预期行为而非网络卡顿。4 秒足够覆盖一次正常的重新缓冲，
 * 超时还没缓出来才按真卡顿计；连续快进会不断刷新这个窗口。
 */
const SEEK_BUFFER_GRACE_MS: number = 4000;
/** 长按 OK 判定为「播放/暂停」的时长（仅普通方向键遥控器；灵犀遥控器的 KeyEvent 到不了播放页） */
const OK_LONG_MS: number = 600;
/** 长按画面空白判定为「播放/暂停」的时长：触摸事件在灵犀遥控器上是可靠的 */
const SCREEN_LONG_MS: number = 500;
/** 控制栏自动隐藏延时 */
const UI_HIDE_MS: number = 5000;
/**
 * 直播「僵死」判定：播放位置连续这么久不前进，就认为这条流已经废了。
 *
 * BBC 这类境外 HLS 直播有个典型表现——起播正常，播一分多钟画面定住，
 * 但状态还是 playing、也不报 error，看门狗（只盯 prepare）永远等不到。
 * 这种情况靠加大缓冲救不了（20 秒水箱已经蓄满过），只能发现就重连。
 * 8 秒约等于两个 4 秒分片，正常抖动扛得过去，真僵死也不会让人干等太久。
 */
const LIVE_STALL_MS: number = 8000;
/** 进入 playing 后这段时间内的缓冲算「起播预缓冲」，之后的一律按真卡顿处理 */
const LIVE_START_GRACE_MS: number = 8000;
/** 自动重连的统计窗口：窗口内次数超上限就不再自动重连，避免无限重启 */
const LIVE_RECOVER_WINDOW_MS: number = 180000;
const LIVE_RECOVER_MAX: number = 3;

/**
 * 清掉字幕里的排版标记，只留文字。
 * 夸克云端转码出来的 mov_text 字幕带着 `<font size="20">` 这类 HTML 标签，
 * 原样贴到 Text 里会把标签当正文显示出来；ASS 转出来的则是 `{\an8}` 这种覆盖块。
 */
/**
 * 部分片源引擎把 ASS 的整行原样塞进 text：
 *   1985,0,Default,,0,0,0,,微博：4K影视汇
 *   （Layer,?,Style,Name,MarginL,MarginR,MarginV,Effect,正文）
 * 不剥掉这串字段，画面上就会顶着「1985,0,Default,,0,0,0,,」。
 * 判据：整行以数字开头、逗号够多、且前缀全是 ASCII 字段名/数字——
 * 避免把正常台词里的逗号当字段切了。
 */
function stripSubPrefix(t: string): string {
  const head = /^\s*\d+\s*,/.test(t);
  if (!head) {
    return t;
  }
  const cut: number = t.lastIndexOf(',,');
  if (cut > 0 && cut < 120) {
    const prefix: string = t.substring(0, cut);
    if (/^[\x20-\x7E]*$/.test(prefix)) {   // 前缀必须全是 ASCII，否则是正文
      return t.substring(cut + 2);
    }
  }
  // 没有空字段（Effect 非空）的严格 ASS 行：正文在第 9 个逗号之后
  let n: number = 0;
  for (let i = 0; i < t.length && i < 200; i++) {
    if (t.charAt(i) === ',') {
      n++;
      if (n === 9) {
        return t.substring(i + 1);
      }
    }
  }
  return t;
}

function cleanSub(t: string): string {
  if (!t || t.length === 0) {
    return '';
  }
  let s: string = stripSubPrefix(t);
  s = s.replace(/\{[^}]*\}/g, '');        // ASS/SSA 覆盖块 {\an8} {\pos(x,y)}
  s = s.replace(/<[^>]*>/g, '');          // <font size="20"> <i> <c.yellow> </font>
  s = s.replace(/\\N/g, '\n');            // ASS 换行
  s = s.replace(/\\n/g, '\n');
  s = s.replace(/\\h/g, ' ');
  s = s.replace(/&nbsp;/g, ' ');
  s = s.replace(/&amp;/g, '&');
  s = s.replace(/&lt;/g, '<');
  s = s.replace(/&gt;/g, '>');
  return s.trim();
}

interface PlayerParams {
  url: string;
  title: string;
  flag: string;
  progId: string;
  isLive: boolean;
  /** 直播：同一频道的全部线路（源站常给同频道好几条地址） */
  lines?: string[];
  /** 直播：从第几条线路开始（直播页会优先放「上次能放的」那条） */
  lineIdx?: number;
  /** 直播：频道身份（tvg-id 或频道名），用来记住「最后能放的线路」 */
  liveKey?: string;
  /** 点播剧集：整条线路的全部集地址（多集时带，用于控制条上的上/下集） */
  eps?: string[];
  /** 点播剧集：与 eps 一一对应的集名（"第01集"） */
  epNames?: string[];
  /** 点播剧集：当前播的是第几集（0 起） */
  epIdx?: number;
  /** 点播剧集：每集 progId 的前缀（siteKey_vodId_线路名_），切集时拼播放进度用 */
  progBase?: string;
  /** 点播剧集：片名，切集后重建标题「片名 · 集名」 */
  nameBase?: string;
}

/**
 * 一条可选轨道（来自 AVPlayer.getTrackDescription）。
 * MKV 这类容器里常有多条字幕 / 多条音轨，控制条上要能挑。
 */
interface TrackItem {
  /** 播放器内部的轨道号，selectTrack / deselectTrack 都用它 */
  idx: number;
  /** 菜单里显示的名字：优先 track_name（如「国语」「简体」），否则按语言码/序号兜底 */
  label: string;
  /** 副行信息：语言 + 编码，如「chi · application/x-subrip」 */
  detail: string;
}

/**
 * 播放页：支持点播 / 直播。
 *
 * 交互（本机遥控器是「指向式」air mouse：方向键被系统转成光标移动，OK 转成鼠标点击，
 * 应用侧收不到任何 KeyEvent，所以控制必须走指针语义，不能靠焦点导航）：
 *   移动遥控器   → 光标移动，按钮高亮
 *   点按钮       → 执行（播放/暂停、快退、快进、倍速、退出）
 *   长按快退/快进 → 不真跳，屏幕中间实时显示目标时间，松手才跳一次
 *   点空白       → 显隐控制层（片名 / 进度条 / 按钮）
 *   返回键       → 保存进度退出
 *
 * 键盘/按键路径仍然保留（handleKey），以便换成带方向键的遥控器时可直接用。
 */
@Entry
@Component
struct Player {
  private xcController: XComponentController = new XComponentController();
  @State surfaceId: string = '';
  @State title: string = '';
  @State isPlaying: boolean = false;
  @State resolving: boolean = false;
  @State curTime: number = 0;
  @State durTime: number = 0;
  @State speedIdx: number = 0;
  @State isLive: boolean = false;
  @State errMsg: string = '';
  /**
   * 是否已经真正播起来过。
   *
   * 以前 UI 只有「解析中 / 有错误 / 否则=已暂停」三态，于是从解析完成到
   * prepare+play 成功这几秒（真机实测有 19 秒的）会显示「已暂停」，
   * 让人以为是自己按错了。现在多一个连接中状态，只有播起来之后停住才叫暂停。
   */
  @State connecting: boolean = true;
  /** 直链预取进度（0-100）：-1 表示当前不走预取，界面不显示 */
  @State fetchPct: number = -1;
  /** 起播后要提示的一句话（如网盘会员限画质），播起来才弹 */
  private pendingNote: string = '';
  /** 直播线路序号（1 起）与总数，用于「线路 2/5」和换线路按钮 */
  @State lineNo: number = 1;
  @State lineCount: number = 0;
  /** 控制层（片名 / 进度条 / 按钮）是否显示 */
  @State uiVisible: boolean = true;
  /** 快进快退、倍速这类操作的即时提示，独立于控制层 */
  @State tipText: string = '';
  /** 当前这条字幕（来自引擎的 subtitleUpdate，内置字幕轨也走这里）；空串 = 不显示 */
  @State subText: string = '';
  /** 字幕自动消失的定时器（引擎空档不推空串，靠 duration 自己清） */
  private subTimer: number = -1;
  /** 片源里的字幕轨（MKV 内置轨）；空 = 没有可选项，控制条不画字幕按钮 */
  @State subTracks: TrackItem[] = [];
  /** 片源里的音轨；空 = 单音轨，菜单不出「音轨」段 */
  @State audTracks: TrackItem[] = [];
  /** 当前选中的字幕轨号；-1 = 没问到引擎选中的是哪条 */
  @State curSub: number = -1;
  /**
   * 字幕开关（用户意愿）。和 curSub 彻底解耦：
   * 部分片源 getTrackDescription() 不返回字幕轨（0 sub），但引擎照样推 subtitleUpdate，
   * 若拿 curSub<0 当「字幕关闭」判据，这类片的字幕会被全部丢弃。
   */
  @State subOn: boolean = true;
  /** 引擎推过字幕、或轨道表里报过字幕轨；用来决定控制条画不画「字幕」按钮 */
  @State subSeen: boolean = false;
  /** 已挂上的外挂字幕（沙箱路径）；空串 = 没挂，走片源内置轨 */
  @State subFile: string = '';
  /** 外挂字幕解析出来的时间轴。非空时字幕由自己按 currentTime 画，引擎推的一律丢弃 */
  private extCues: SubCue[] = [];
  /** 外挂字幕的来历，菜单里显示用（文件名或地址） */
  @State subFrom: string = '';
  /** 手机推送字幕的浮层状态 */
  @State pushOpen: boolean = false;
  @State pushUrl: string = '';
  @State pushMsg: string = '';
  private pushTimer: number = -1;
  /** 音轨本机解不了的提示（DDP / AC3 / DTS / TrueHD）；空 = 不提示 */
  @State audioWarn: string = '';
  private audioWarnTimer: number = -1;
  /** 当前选中的音轨号；-1 = 未知（引擎自己选的，没问出来） */
  @State curAud: number = -1;
  /** 字幕/音轨选择菜单是否展开 */
  @State menuOn: boolean = false;
  /** 展开的是哪一栏：'sub' 字幕 / 'aud' 音轨。两个按钮各开各的，不再互相顶替 */
  @State menuMode: string = '';
  /** 菜单里光标悬停的行（用轨道号 + 类型拼的 key），用于高亮 */
  @State menuHover: string = '';
  /** 长按快进退的居中大提示：主行目标时间、副行偏移量；独立于 tipText 与控制层 */
  @State seekPreviewOn: boolean = false;  @State seekPreviewMain: string = '';
  @State seekPreviewSub: string = '';
  // ---- 遥控器是「光标 / 鼠标」语义：用指针事件驱动 ----
  /** 当前光标悬停的按钮 key，用于高亮反馈（air mouse 一定要有视觉反馈） */
  @State hoverKey: string = '';
  /** 「实际大小 / 全屏」：true = 画面按片源原始像素 1:1 显示（XComponent 缩到视频宽高） */
  @State actualSize: boolean = false;
  /** 点播卡死检测：连续多少个 500ms 刻度位置没动 */
  private stallTicks: number = 0;
  private stallPos: number = -1;
  /** 自愈尝试的次数与时间窗，避免在真坏片上连打 */
  private stallHits: number = 0;
  private stallTs: number = 0;
  /** 右上角信息里的时钟（HH:MM） */
  @State clockText: string = '';
  /** 片源原始分辨率（物理像素）；0 = 拿不到，此时不允许切实际大小 */
  @State videoW: number = 0;
  @State videoH: number = 0;
  private player: media.AVPlayer | null = null;
  private rawUrl: string = '';
  /** 点播多集：整条线路的地址 / 集名，上/下集就靠这两个数组切（直播不填） */
  private epUrls: string[] = [];
  private epNames: string[] = [];
  private progBase: string = '';
  private nameBase: string = '';
  /** 当前集序号（0 起）；-1 = 没有剧集信息，控制条不显示上/下集 */
  @State epIdx: number = -1;
  @State epCount: number = 0;
  private playUrl: string = '';
  private flag: string = '';
  private progId: string = '';
  private preparedReady: boolean = false;
  private surfaceReady: boolean = false;
  private started: boolean = false;
  /** 有一次跳转正在等本地缓存追上：期间不再接受新的跳转，避免连环 seek */
  private pendingSeek: boolean = false;
  /** 预取到本地的文件：路径与文件句柄（播放器要用 fdSrc 播它） */
  private localPath: string = '';
  private localFd: number = -1;
  /** 轨道表报出的、本机解不了的音轨编码（如 E-AC3）；空 = 能正常出声 */
  private audioDeadCode: string = '';
  /** 双引擎兜底：音轨本机 AVPlayer 解不了时改由 libmpv 接管（false = 纯 AVPlayer） */
  private mpv: MpvEngine | null = null;
  private mpvOn: boolean = false;
  private mpvLoaded: boolean = false;
  private mpvFailed: boolean = false;
  private mpvStartTs: number = 0;
  private mpvTarget: string = '';
  /** 当前 AVPlayer 正在播的起播地址（本地路径或网络地址），运行时切 mpv 要用 */
  private avTarget: string = '';
  /** 冷启动时 surface 还没就绪：记下这次 mpv 起播请求，等 XComponent onLoad 再接 */
  private pendingMpvOn: boolean = false;
  private pendingMpvTarget: string = '';
  private pendingMpvHeaders: Record<string, string> | null = null;
  private pendingMpvStartMs: number = 0;
  /** mpv 起播后要跳到的续播点（ms，0 = 从头） */
  private mpvResumeMs: number = 0;
  /** 进度条在窗口里的左上角 x（vp）：纠正某些机型把 click 坐标给成全局/物理像素 */
  private barGlobalX: number = 0;
  /**
   * 大跨度跳转后待落的目标（ms）。新实例要**先正常起播、进入 playing** 再 seek：
   * prepared/paused 状态下大跨度 seek 会被播放器整个丢掉（实测 target 5672s，
   * 落点还是 6.7s，等于没跳），而 playing 状态下同一目标 0.5s 内就落地。
   */
  private pendingJumpMs: number = -1;
  /**
   * 用户想要的状态（意图），和引擎实际 state 分开。
   * play()/pause() 都是异步的，连续快速点会有竞态：play 还没回来就点了暂停，
   * play().then 随后把 isPlaying 又设回 true，界面显示暂停但实际还在播。
   * 所有异步回调落地前都要先看这个意图；playing 状态里发现意图是暂停就强制拉回。
   */
  private wantPlaying: boolean = true;
  /** 内部主动暂停（取预取窗口）的豁免截止时间：这段时间 paused 回调不自动恢复 */
  private internalPauseUntilTs: number = 0;
  /** enforcePause 防重入：连续两次回拉不能同时打 pause() */
  private pauseEnforceInFlight: boolean = false;
  /**
   * 待生效的倍速/音量。prepared 之前 setSpeed/setVolume 会抛 5400102，
   * 先记下来，等 prepared 状态里一次性落地。
   */
  private pendingSpeed: number = -1;
  private pendingVolume: number = -1;
  private inited: boolean = false;
  private prepareCalled: boolean = false;
  /**
   * surface 失效（401）的连续重试次数。
   * 真机上 HDR/杜比视界片子会让系统切显示模式、surface 被重建，
   * 旧的 surfaceId 直接失效。原来这里是无条件立刻重试，用的是同一个坏 ID，
   * 于是每 3ms 报一次 401 无限刷屏（日志实测 3000+ 条，把 hilog 缓冲冲爆）。
   * 现在：强制重新取 ID + 退避 + 次数上限，取不到就明说。
   */
  private surfaceFails: number = 0;
  private savedProgress: number = 0;
  /** 最近一次「一集播完」的时间戳：completed 会重复上报，用它去重，免得连跳两集 */
  private completedTs: number = 0;
  /** 本集是否已经处理过「播完」：切集时归零。没有它，最后一集会每 1.5s 重新提示一次 */
  private completedFired: boolean = false;
  private timer: number = -1;
  private ctx: common.Context | null = null;

  // ---- 按键状态 ----
  private holdKey: number = 0;        // 当前按住的左右方向（-1 左 / 1 右 / 0 无）
  private holdLong: boolean = false;  // 是否越过判定阈值、进入「预览找点」
  private holdBase: number = 0;       // 按下瞬间的播放位置（目标以它为基准，不随播放漂移）
  private holdTarget: number = 0;     // 当前预览目标时间
  private holdTicks: number = 0;
  private holdDelayTimer: number = -1; // 短按 / 长按判定
  private holdTimer: number = -1;      // 预览步进
  private previewHideTimer: number = -1;
  /** 最近一次快进退松手的时间戳，用于抑制长按松开后紧跟的 onClick 重复跳 */
  private lastSeekEndTs: number = 0;
  /** 最近一次点击按钮的时间戳：ClickEvent 不能 stopPropagation，用它把冒泡到根容器的点击排除掉 */
  private lastBtnTapTs: number = 0;
  /** 同一次点击可能被「控制层」和「透明点击层」各收一次，用它去重 */
  private lastTapTs: number = 0;
  private okTimer: number = -1;
  private okLongFired: boolean = false;
  /** 画面长按：短按显隐 / 长按播放暂停 */
  private screenHoldTimer: number = -1;
  private screenLongFired: boolean = false;
  private lastSpeedTs: number = 0;
  private uiTimer: number = -1;
  private tipTimer: number = -1;
  /** 进度条可点击区域的实际宽度(vp)：把 ClickEvent.x 换算成目标时间 */
  private barWidth: number = 0;
  /** 最近一次点进度条的时间戳：touch / mouse / click 可能重复到达，用它去重 */
  private lastBarTapTs: number = 0;
  /** setPlaybackStrategy 完成前不能 prepare（策略只允许在 initialized 状态设置） */
  private strategyReady: boolean = false;
  /** 30s 窗口内的缓冲次数，用于提示换线路 */
  private bufferStalls: number = 0;
  private firstStallTs: number = 0;
  /** 本次播放缓存水位的峰值(ms)：用来判断 20 秒水箱到底蓄起来过没有 */
  private cachePeak: number = 0;
  /**
   * 已经缓冲到的绝对位置(ms)，画在进度条底层当灰条。
   * CACHED_DURATION 报的是「从当前位置还能播多久」，BUFFERING_PERCENT 报百分比，
   * 两种都折算成绝对位置取大值；没收到就退回 curTime（不画超出播放头的灰条）。
   */
  @State bufferedMs: number = 0;
  /** 同一次卡顿会被拆成多个 BUFFERING_START，1.5s 内只算一次 */
  private lastStallTs: number = 0;
  /** 主动 seek 引起的预期缓冲，豁免到这个时刻为止（见 markUserSeek） */
  private seekBufferUntilTs: number = 0;
  /** 直播僵死监测：上次观察到的播放位置，以及它最后一次前进的时刻 */
  private liveStallPos: number = -1;
  private liveStallTs: number = 0;
  /** 本次播放有没有见过位置前进：一次都没前进过就不判僵死，避免误伤 currentTime 恒为 0 的源 */
  private liveSawProgress: boolean = false;
  /**
   * 进入 playing 的时刻。用来区分「起播预缓冲」和「播着播着卡住」。
   *
   * 之前用 curTime<=0 判断，对 BBC 这种流完全失效：AVPlayer 对它从不上报
   * 位置增长（一直是 0/-1），于是播了一分钟真卡住时，日志里打的还是
   * 「buffer prime at start (ignored)」，卡死被当成起播忽略掉了。
   */
  private playStartedTs: number = 0;
  /** 直播卡死后的重连定时器：BUFFERING_START 起算，END 就取消 */
  private stallTimer: number = -1;
  /** 自动重连计数与上次重连时刻（窗口外自动清零） */
  private liveRecoveries: number = 0;
  private lastRecoverTs: number = 0;
  /** 直播多线路：同一频道的全部地址，以及当前用第几条 */
  private liveUrls: string[] = [];
  private linePos: number = 0;
  /** 频道身份，用于记住「最后能放的线路」 */
  private liveKey: string = '';
  /** 本次进入已经自动试过几条线路，避免在全部是死链时无限重试 */
  private autoTried: number = 0;
  /** 播放器代次：换线路会重建 AVPlayer，旧实例的异步回调必须丢掉 */
  private gen: number = 0;
  /** 连接看门狗：prepare 卡住时 AVPlayer 可能几十秒都不报错 */
  private watchdog: number = -1;
  /**
   * 「连接中」遮罩延时显示，借鉴 Bolt-IPTV 的 TuneReason：
   * 用户主动换台/换线时先保持上一帧，500ms 还没画面才弹遮罩；
   * 首次进入 / 错误重试 300ms 就弹，避免长时间纯黑让人以为按错了。
   */
  @State showConnecting: boolean = false;
  private connectUiTimer: number = -1;
  /** 本次起播原因：boot / user / error，只用于遮罩策略与日志 */
  private tuneReason: string = 'boot';
  /** 同一条线路的错误重试次数（成功起播后归零），先重试再换线 */
  private sameLineRetries: number = 0;
  /**
   * 换线路/切集时冻结的最后一帧，盖在 XComponent 上当封面。
   * XComponent 是独立 surface，componentSnapshot 抓不到，必须走
   * image.createPixelMapFromSurfaceSync(this.surfaceId)。
   */
  @State freezeFrame: image.PixelMap | null = null;

  aboutToAppear(): void {
    const p = router.getParams() as PlayerParams;
    this.rawUrl = p.url ?? '';
    this.title = p.title ?? '';
    this.flag = p.flag ?? '';
    this.isLive = p.isLive ?? false;
    this.progId = p.progId ?? '';
    // 直播多线路：直播页把同一频道的所有地址一起带过来
    const ls: string[] | undefined = p.lines;
    if (this.isLive && ls !== undefined) {
      for (const u of ls) {
        if (typeof u === 'string' && u.startsWith('http')) {
          this.liveUrls.push(u);
        }
      }
    }
    if (this.liveUrls.length === 0 && this.rawUrl.length > 0) {
      this.liveUrls.push(this.rawUrl);
    }
    const at: number = p.lineIdx ?? 0;
    this.linePos = (at >= 0 && at < this.liveUrls.length) ? at : 0;
    this.lineCount = this.liveUrls.length;
    this.lineNo = this.linePos + 1;
    this.liveKey = p.liveKey ?? '';
    // 点播多集：详情页把整条线路一起带过来，切集不用再回详情页拉一次接口
    const eu: string[] | undefined = p.eps;
    const en: string[] | undefined = p.epNames;
    if (!this.isLive && eu !== undefined) {
      for (const u of eu) {
        if (typeof u === 'string' && u.length > 0) {
          this.epUrls.push(u);
        }
      }
      if (en !== undefined) {
        for (const n of en) {
          this.epNames.push(typeof n === 'string' ? n : '');
        }
      }
      while (this.epNames.length < this.epUrls.length) {
        this.epNames.push('');
      }
      this.epCount = this.epUrls.length;
      const ei: number = p.epIdx ?? -1;
      this.epIdx = (ei >= 0 && ei < this.epCount) ? ei : -1;
      this.progBase = p.progBase ?? '';
      this.nameBase = p.nameBase ?? '';
    }
    const ctx = getContext(this) as common.Context;
    this.ctx = ctx;
    // 播放期间停掉后台刮削：豆瓣评分 / 按名搜索 / 海报下载都会跟视频分片抢带宽
    PosterStore.pause();
    RatingStore.pause();
    this.prepareAndStart();
  }

  /**
   * 按线路名匹配解析接口；没有匹配则退到第一个「有效」的解析。
   * 配置里的 parses 常有 {"name":"Json聚合","url":"Demo"} 这类占位项，
   * 必须过滤掉，否则会拼出 Demohttps://... 这种非法地址，播放器报 unsupported type。
   */
  private pickJx(): string {
    if (PlayUrlResolver.isDirect(this.rawUrl)) {
      return '';
    }
    const flag = (this.flag ?? '').toLowerCase();
    if (flag) {
      for (const p of AppState.cfg.parses) {
        if (PlayUrlResolver.isValidJx(p.url) && p.flags.length > 0 && p.flags.includes(flag)) {
          return p.url;
        }
      }
    }
    for (const p of AppState.cfg.parses) {
      if (PlayUrlResolver.isValidJx(p.url)) {
        return p.url;
      }
    }
    return '';
  }

  private async prepareAndStart(reason: string = 'boot'): Promise<void> {
    if (this.isLive && this.linePos >= 0 && this.linePos < this.liveUrls.length) {
      // 换线路时也走这里：当前线路地址就是这次要播的地址
      this.rawUrl = this.liveUrls[this.linePos];
    }
    this.connecting = true;
    this.markTune(reason);
    if (!this.isLive && this.ctx !== null && this.progId) {
      this.savedProgress = await PlayProgress.get(this.ctx, this.progId);
      // 每次起播都记一笔：详情页据此把看过的集标暗、把最近一集标出来。
      // 换上/下集也走 prepareAndStart，所以这一处就够了。
      PlayProgress.mark(this.ctx, this.progId).catch(() => {});
    }
    // 非直链、也没有可用解析接口时，解析器会去抓网页 / 猜 index.m3u8，需要时间
    const needResolve: boolean = !PlayUrlResolver.isDirect(this.rawUrl);
    this.resolving = needResolve;
    let playUrl = this.rawUrl;
    try {
      if (needResolve) {
        playUrl = await PlayUrlResolver.resolve(this.rawUrl, this.pickJx());
      } else {
        // 直链也过一遍：接口/规则站给的地址可能把 ? 写成了 &
        playUrl = PlayUrlResolver.normalizeMediaUrl(this.rawUrl);
      }
    } catch (e) {
      this.resolving = false;
      this.connecting = false;
      this.errMsg = '解析播放地址失败：' + (e as Error).message + '\n原始地址：' + this.rawUrl;
      return;
    }
    this.resolving = false;
    if (!playUrl) {
      this.connecting = false;
      // 网盘链路失败的原因在账号侧（额度 / 空间 / 分享失效），照实说出来；
      // 其它情况才提示换线路
      const why: string = PlayUrlResolver.lastReason;
      this.errMsg = why.length > 0
        ? ('这条线路取不到播放地址：' + why + '\n' + this.rawUrl)
        : ('这条线路取不到播放地址，换一条线路试试\n' + this.rawUrl);
      return;
    }
    this.playUrl = playUrl;
    this.pendingNote = PlayHeaders.getNote(playUrl);
    let target: string = playUrl;
    if (!this.isLive && this.ctx !== null && !PlayHeaders.isStream(playUrl)
      && LocalPrefetch.canPrefetch(playUrl)) {
      target = await this.prefetchLocally(playUrl);
    } else {
      LocalPrefetch.cancel();
      this.fetchPct = -1;
    }
    await this.initPlayer(target);
  }

  /**
   * 直链 mp4 先拉到本地再播。
   *
   * 这类签名直链的 CDN 卡的是「请求次数」：一次要 24MB 没问题，
   * 一分钟要十几次就 403（等一分钟才恢复）。播放器正好是按小块狂要的那种，
   * 于是播一两分钟就断流、每帧报 stream is unsupported。
   * 换成 App 自己用几次大块请求拉下来，播放器只读本地文件，问题就不存在了。
   *
   * 拉不到就回落成网络直连，功能不因此变差。
   */
  private async prefetchLocally(url: string): Promise<string> {
    const ctx: common.Context | null = this.ctx;
    if (ctx === null) {
      return url;
    }
    this.fetchPct = 0;
    try {
      const path: string = await LocalPrefetch.begin(ctx, url,
        (done: number, total: number) => {
          this.fetchPct = total > 0 ? Math.min(99, Math.round(done * 100 / total)) : 0;
        });
      this.fetchPct = -1;
      hilog.info(DOMAIN, TAG, 'prefetch ready: %{public}s', path);
      this.detectDeadAudio(path);
      return path;
    } catch (e) {
      this.fetchPct = -1;
      hilog.warn(DOMAIN, TAG, 'prefetch failed, fallback to network: %{public}s',
        (e as Error).message);
      return url;
    }
  }

  /**
   * 预取完成后先看一眼音轨编码：MKV 的音轨是 E-AC3/DTS/TrueHD 时系统解不出来，
   * 只有画面没声音。轨道表（getTrackDescription）有时干脆不报音轨，
   * 所以这里按容器自己读一遍，早一点把提示挂出来。
   *
   * 注：AC3 不在此列（系统有 audio/ac3 软解，实测正常出声）。
   * 也不做转封装、不再另开一路解码（两条时间轴实测必然不同步、爆音），
   * 这类片就是「有画面、无声」，给提示让用户换其他版本。
   */
  private detectDeadAudio(path: string): void {
    if (this.isLive) {
      return;
    }
    let dead: string = '';
    try {
      const meta: MkvTrack[] = MkvTracks.read(path);
      for (let i = 0; i < meta.length; i++) {
        if (meta[i].type === 2) {
          const d: string = this.audioDead(meta[i].codec);
          if (d.length > 0) {
            dead = d;
            break;
          }
        }
      }
    } catch (e) {
      return;
    }
    if (dead.length === 0) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'audio dead by container: %{public}s', dead);
    this.audioDeadCode = dead;
  }

  /** 给 mpv 组请求头：网盘登记的 Cookie/UA/Referer 优先，其次嗅探到的 Referer；签名直链不带 */
  private headersFor(url: string): Record<string, string> | null {
    if (!PlayUrlResolver.isHttpUrl(url)) {
      return null;
    }
    const ext: Record<string, string> | null = PlayHeaders.get(url);
    if (ext !== null) {
      return ext;
    }
    const ref: string = PlayUrlResolver.isSelfSigned(url) ? '' : sniffer.refererOf(url);
    if (ref.length === 0) {
      return null;
    }
    const hs: Record<string, string> = JSON.parse('{}') as Record<string, string>;
    hs['Referer'] = ref;
    return hs;
  }

  /**
   * 交给 libmpv 起播（画面画进现有 XComponent 的 surface）。
   * 返回 false = 内核没建起来，调用方退回 AVPlayer（只有画面没有声音）。
   */
  private startMpv(target: string, headers: Record<string, string> | null, startMs: number): boolean {
    if (this.isLive || target.length === 0) {
      return false;
    }
    const sid: string = this.surfaceId.length > 0
      ? this.surfaceId : this.xcController.getXComponentSurfaceId();
    if (sid.length === 0) {
      hilog.warn(DOMAIN, TAG, 'mpv: surface not ready');
      return false;
    }
    // 同一个 surface 同时只能给一个渲染方：先放掉 AVPlayer
    if (this.player !== null) {
      this.releaseAvForMpv();
    }
    if (this.mpv === null) {
      this.mpv = new MpvEngine();
    }
    const w: number = this.videoW > 0 ? this.videoW : 1920;
    const h: number = this.videoH > 0 ? this.videoH : 1080;
    if (!this.mpv.start(sid, w, h)) {
      hilog.error(DOMAIN, TAG, 'mpv start failed, fallback to AVPlayer');
      this.mpvFailed = true;
      this.stopMpv();
      return false;
    }
    const isLocal: boolean = target.startsWith('/');
    this.localPath = isLocal ? target : '';
    this.mpvTarget = target;
    this.mpvResumeMs = startMs > 0 ? 0 : this.savedProgress;
    const e: MpvEngine = this.mpv;
    if (isLocal) {
      // 稀疏预取文件：关流缓存、压住预读量，别越过后台下载水位读进零区
      e.setOption('cache', 'no');
      e.setOption('demuxer-max-bytes', '24MiB');
      e.setOption('demuxer-readahead-secs', '10');
    } else {
      e.setOption('cache-secs', '20');
    }
    if (this.speedIdx > 0) {
      e.setOption('speed', SPEEDS[this.speedIdx].toFixed(2));
    }
    if (startMs > 0) {
      e.setOption('start', (startMs / 1000).toFixed(3));
    }
    this.gen++;
    this.mpvOn = true;
    this.mpvLoaded = false;
    this.mpvStartTs = Date.now();
    this.clearAudioWarn();
    this.clearFreeze();
    this.errMsg = '';
    this.connecting = true;
    this.started = true;
    this.isPlaying = true;
    this.wantPlaying = true;
    this.playStartedTs = 0;
    this.durTime = 0;
    this.curTime = startMs;
    this.bufferedMs = startMs;
    this.subText = '';
    this.clearWatchdog();
    this.startTimer();
    hilog.info(DOMAIN, TAG, 'mpv start target=%{public}s local=%{public}s start=%{public}d',
      target.slice(0, 200), String(isLocal), startMs);
    e.load(target, headers);
    return true;
  }

  /** 切到 mpv 前放掉 AVPlayer，但保留 localPath（外挂字幕缓存键还要用） */
  private releaseAvForMpv(): void {
    const p: media.AVPlayer | null = this.player;
    this.player = null;
    this.gen++;
    if (this.subTimer >= 0) {
      clearTimeout(this.subTimer);
      this.subTimer = -1;
    }
    this.disarmStallRecover();
    this.clearWatchdog();
    this.subTracks = [];
    this.audTracks = [];
    this.curSub = -1;
    this.curAud = -1;
    this.subSeen = false;
    this.menuOn = false;
    this.menuMode = '';
    this.menuHover = '';
    if (this.localFd >= 0) {
      try {
        fs.closeSync(this.localFd);
      } catch (e) {
      }
      this.localFd = -1;
    }
    if (p !== null) {
      try {
        p.off('stateChange');
        p.off('error');
        p.off('subtitleUpdate');
        p.off('bufferingUpdate');
        p.off('timeUpdate');
        p.off('durationUpdate');
        p.off('videoSizeChange');
        p.off('speedDone');
        p.off('seekDone');
      } catch (e) {
      }
      p.release().catch(() => {});
    }
    this.preparedReady = false;
    this.started = false;
    this.inited = false;
    this.prepareCalled = false;
    this.strategyReady = false;
    this.surfaceFails = 0;
    this.connecting = true;
  }

  private stopMpv(): void {
    if (this.mpv !== null) {
      this.mpv.destroy();
      this.mpv = null;
    }
    this.mpvOn = false;
    this.mpvLoaded = false;
    this.mpvTarget = '';
  }

  /** mpv 起不来 / 起播超时：停掉内核，改回 AVPlayer 并挂上无声提示 */
  private onMpvFail(reason: string): void {
    if (!this.mpvOn) {
      return;
    }
    hilog.warn(DOMAIN, TAG, 'mpv failed (%{public}s) at %{public}dms, fallback AVPlayer', reason, this.curTime);
    const target: string = this.mpvTarget;
    this.stopMpv();
    this.mpvFailed = true;
    this.mpvResumeMs = 0;
    this.pendingSeek = false;
    this.pendingJumpMs = -1;
    this.connecting = true;
    this.isPlaying = false;
    if (this.audioDeadCode.length > 0) {
      this.showAudioWarn(this.audioDeadCode);
    }
    if (target.length > 0) {
      this.initPlayer(target);
    } else {
      this.errMsg = '播放内核起不来，返回重试';
      this.connecting = false;
    }
  }

  private async initPlayer(url: string): Promise<void> {
    const isLocal: boolean = url.startsWith('/');
    if (!PlayUrlResolver.isHttpUrl(url) && !isLocal) {
      // 交给 AVPlayer 只会得到 "unsupported type"，先拦下来给出可读原因
      this.connecting = false;
      this.errMsg = '播放地址不是 http(s) 链接，播放器无法识别：\n' + url;
      return;
    }
    this.avTarget = url;
    // 无声音轨（E-AC3 / DTS / TrueHD）：优先交给 libmpv 双引擎兜底，起不来才退回 AVPlayer 挂提示
    if (!this.isLive && this.audioDeadCode.length > 0) {
      if (!this.mpvFailed) {
        const hs: Record<string, string> | null = isLocal ? null : this.headersFor(url);
        const sid: string = this.surfaceId.length > 0
          ? this.surfaceId : this.xcController.getXComponentSurfaceId();
        if (sid.length === 0) {
          // 冷启动时预取比 XComponent onLoad 先完成：等 surface 回来再起 mpv
          this.pendingMpvOn = true;
          this.pendingMpvTarget = url;
          this.pendingMpvHeaders = hs;
          this.pendingMpvStartMs = 0;
          hilog.info(DOMAIN, TAG, 'mpv deferred: surface not ready');
          return;
        }
        if (this.startMpv(url, hs, 0)) {
          return;
        }
      }
      this.showAudioWarn(this.audioDeadCode);
    }
    try {
      // 换线路会重建播放器：用代次号让旧实例的异步回调全部失效
      this.gen++;
      this.surfaceFails = 0;
      // 换集/换线路后旧字幕不能留在屏上，等新实例的 subtitleUpdate 重新推
      this.subText = '';
      const g: number = this.gen;
      const p: media.AVPlayer = await media.createAVPlayer();
      if (g !== this.gen) {
        p.release().catch(() => {});
        return;
      }
      this.player = p;
      p.on('stateChange', (state: string) => {
        if (g !== this.gen) {
          return;
        }
        hilog.info(DOMAIN, TAG, 'state: %{public}s', state);
        if (state === 'initialized') {
          this.inited = true;
          // 策略只允许在 initialized 状态设置，且必须设完再 prepare；
          // prepare 太早还会报 "Please obtain the surface from XComponentController"
          this.applyStrategyAndPrepare();
        } else if (state === 'prepared') {
          this.preparedReady = true;
          this.errMsg = '';
          try {
            this.durTime = p.duration;
          } catch (e) {
            this.durTime = 0;
          }
          // 提前设的倍速/音量到这里才落地：prepared 之前调会抛 5400102
          if (this.pendingSpeed > 0) {
            const idx: number = SPEEDS.indexOf(this.pendingSpeed);
            if (idx >= 0) {
              this.speedIdx = idx;
              this.applySpeed();
            }
            this.pendingSpeed = -1;
          }
          if (this.pendingVolume >= 0) {
            try {
              p.setVolume(this.pendingVolume);
            } catch (e) {
              hilog.warn(DOMAIN, TAG, 'pending volume failed: %{public}s', (e as Error).message);
            }
            this.pendingVolume = -1;
          }
          this.applyScaleMode();
          // 外挂字幕必须在 fdSrc 设好之后挂，prepared 是最早的稳妥时机
          this.autoAttachSub();
          // 轨道表只有在 prepared 之后才拿得到（提前调报 5400102）
          this.loadTracks(p, g);
          this.tryPlay();
        } else if (state === 'playing') {
          // 用户已经点了暂停，但 pause() 还在异步路上、引擎先一步进了 playing：
          // 立刻把它拉回暂停，否则画面在播、界面却显示暂停。
          if (!this.wantPlaying) {
            this.enforcePause(g);
            return;
          }
          this.errMsg = '';
          this.isPlaying = true;
          this.connecting = false;
          this.clearTune();          // 画面已出：撤掉还没弹的连接遮罩
          this.clearFreeze();        // 新画面接管，撤掉冻结封面
          this.sameLineRetries = 0;  // 这条线路成了，清零同线重试
          this.surfaceFails = 0;
          this.playStartedTs = Date.now();
          this.clearWatchdog();
          this.rememberLine();
          // 跳转排队到这里才落：prepared/paused 状态下 seek 会被静默丢掉
          if (this.pendingJumpMs >= 0) {
            const jumpTo: number = this.pendingJumpMs;
            this.pendingJumpMs = -1;
            this.doSeek(jumpTo);
          }
          if (this.pendingNote.length > 0) {
            this.showTip(this.pendingNote);
            this.pendingNote = '';
          }
        } else if (state === 'paused') {
          // 引擎进了 paused，但用户其实想播（pause() 是系统/别人打的，或
          // 早先那次异步 pause 落了地而用户随后又点了播放）——恢复意图
          const internalPause: boolean = Date.now() < this.internalPauseUntilTs;
          if (internalPause) {
            this.internalPauseUntilTs = 0;
          }
          if (this.wantPlaying && !internalPause && g === this.gen) {
            try {
              p.play().catch(() => {});
              return;
            } catch (e) {
              // 落不下去就按普通暂停处理
            }
          }
          this.isPlaying = false;
          this.closePauseAudio();
        } else if (state === 'completed'
          || state === 'stopped' || state === 'idle') {
          // 由播放器自己转的状态（片尾结束、系统打断）也要同步，否则按钮文字会错
          this.isPlaying = false;
          this.closePauseAudio();
          if (state === 'completed') {
            this.onCompleted();
          }
        }
      });
      p.on('error', (err: BusinessError) => {
        if (g !== this.gen) {
          return;
        }
        hilog.error(DOMAIN, TAG, 'player error: %{public}s / code %{public}d', err.message, err.code);
        // 401 = surface 失效（HDR/杜比视界切显示模式会重建 surface）。
        // 关键：必须先丢掉缓存的旧 surfaceId 再重取，否则拿同一个坏 ID 反复 prepare，
        // 实测会以每 3ms 一次的频率无限刷 401，把日志缓冲冲爆、播放永远起不来。
        if (err.code === 401 && this.inited) {
          this.surfaceFails++;
          if (this.surfaceFails > 4) {
            this.onPlayFail(url, '画面表面反复失效（' + err.message + '）', '401');
            return;
          }
          this.prepareCalled = false;
          this.surfaceId = '';
          const backoff: number = 350 * this.surfaceFails;
          setTimeout(() => {
            if (g !== this.gen) {
              return;
            }
            hilog.info(DOMAIN, TAG, 'retry surface #%{public}d after %{public}dms',
              this.surfaceFails, backoff);
            this.attachSurfaceAndPrepare();
          }, backoff);
          return;
        }
        this.onPlayFail(url, err.message, String(err.code));
      });
      // 字幕：引擎对**内置**字幕轨也会抛 subtitleUpdate（设备日志里一直刷
      // "can not find Subtitle callback"，就是这个事件没人接）。接住后自己画在画面底部，
      // 不走 addSubtitleFromUrl —— 那是给外挂 srt 用的，我们播的是本地 fd。
      p.on('subtitleUpdate', (info: media.SubtitleInfo) => {
        if (g !== this.gen) {
          return;
        }
        // 挂了外挂字幕就完全交给自绘链路：引擎这条是片源内置轨，
        // 让它显示出来等于把外挂字幕和内置字幕叠在一起。
        if (this.extCues.length > 0) {
          return;
        }
        const t: string = cleanSub(info.text ?? '');
        hilog.info(DOMAIN, TAG, 'subtitle %{public}dms: %{public}s', info.startTime ?? 0,
          t.length > 60 ? t.substring(0, 60) : t);
        // 用户在菜单里关掉字幕后，引擎可能仍在推这条轨（部分机型 deselect 无效），
        // 这里直接丢弃，保证界面上真的不显示。
        // 判据只能用用户开关 subOn，**不能**用 curSub：见 subOn 的注释。
        if (!this.subOn) {
          this.subText = '';
          return;
        }
        // 引擎真的在推字幕 → 即便轨道表里没报字幕轨，也要让「字幕」按钮出现
        if (!this.subSeen) {
          this.subSeen = true;
        }
        // 整条只有标记没有文字（`{\an8}` 独占一行之类），当作空档处理
        if (t.length === 0) {
          this.subText = '';
          return;
        }
        // 引擎只在有台词时推事件，**空档不推空串**，所以必须按 duration 自己清，
        // 否则上一句会一直挂在画面上
        if (this.subTimer >= 0) {
          clearTimeout(this.subTimer);
          this.subTimer = -1;
        }
        this.subText = t;
        const hold: number = info.duration ?? 0;
        if (hold > 0) {
          this.subTimer = setTimeout(() => {
            if (g === this.gen) {
              this.subText = '';
              this.subTimer = -1;
            }
          }, hold);
        }
      });
      // 缓冲诊断：区分「网络断档」和「解码慢」，并在频繁缓冲时提示换线路
      this.player.on('bufferingUpdate', (type: media.BufferingInfoType, value: number) => {
        if (type === media.BufferingInfoType.BUFFERING_START) {
          // 起播预缓冲阶段 AVPlayer 会在几十毫秒内连抛多次 START/END
          // （真机实测同毫秒 6 次）。这不是卡顿，计入 stall 会立刻误报
          // 「频繁缓冲，建议换线路」，还会弹提示挡住刚出来的画面。
          //
          // 判定用「进 playing 多久」而不是 currentTime：BBC 这类流的
          // currentTime 从不上报增长，拿它判断等于把所有真卡顿都当起播忽略。
          const startedAgo: number = this.playStartedTs > 0
            ? Date.now() - this.playStartedTs : -1;
          const stillStarting: boolean = startedAgo < 0 || startedAgo < LIVE_START_GRACE_MS;
          if (this.curTime <= 0 && stillStarting) {
            hilog.info(DOMAIN, TAG, 'buffer prime at start (ignored)');
            return;
          }
          const now: number = Date.now();
          // 主动跳转（快进/快退/点进度条/续播起跳）后重新拉流抛出的 START 是预期缓冲：
          // 不计入 stall、也不弹「网络缓冲中…」盖掉「快进 60 秒」/「跳转至 mm:ss」。
          // 窗口内即使被拆成多个 START 也一律豁免；超时仍在缓冲才按真卡顿处理。
          if (now < this.seekBufferUntilTs) {
            hilog.info(DOMAIN, TAG, 'buffer after user seek (ignored) at %{public}dms',
              this.curTime);
            return;
          }
          this.seekBufferUntilTs = 0;
          // 一次卡顿常被拆成多个 START，1.5s 内只算一次
          if (now - this.lastStallTs < 1500) {
            return;
          }
          this.lastStallTs = now;
          if (now - this.firstStallTs > 30000) {
            this.firstStallTs = now;
            this.bufferStalls = 0;
          }
          this.bufferStalls++;
          hilog.info(DOMAIN, TAG, 'buffer START #%{public}d at %{public}dms',
            this.bufferStalls, this.curTime);
          // 直播真卡顿：开始计自杀时间，END 没来就重连（见 armStallRecover）
          if (this.isLive) {
            this.armStallRecover();
          }
          if (this.bufferStalls >= 3) {
            this.bufferStalls = 0;
            this.showTip('这条线路频繁缓冲，建议返回换一条线路');
          } else {
            this.showTip('网络缓冲中…');
          }
        } else if (type === media.BufferingInfoType.BUFFERING_END) {
          hilog.info(DOMAIN, TAG, 'buffer END at %{public}dms (peak %{public}dms)',
            this.curTime, this.cachePeak);
          // 缓过来了就不需要重连，撤掉倒计时
          this.disarmStallRecover();
        } else if (type === media.BufferingInfoType.CACHED_DURATION) {
          // 记峰值：只按「跨过整秒」打点，既能看出水位到底到过多少，又不会刷屏
          if (value > this.cachePeak) {
            const grew: boolean = Math.floor(value / 1000) > Math.floor(this.cachePeak / 1000);
            this.cachePeak = value;
            if (grew) {
              hilog.info(DOMAIN, TAG, 'buffer peak: %{public}dms', value);
            }
          }
          // value 是从当前位置起还能播多久，换算成绝对位置画灰条
          if (value > 0) {
            this.bufferedMs = Math.max(this.bufferedMs, this.curTime + value);
          }
          if (value < 3000) {
            // 剩余可播时长不足 3 秒，快见底了
            hilog.info(DOMAIN, TAG, 'buffer low: %{public}dms', value);
          }
        } else if (type === media.BufferingInfoType.BUFFERING_PERCENT) {
          // CACHED_DURATION 不是所有片源都报（HLS 常只给百分比），
          // 这里按 duration 折算成绝对位置，两种方式取大值
          const pct: number = Math.min(100, Math.max(0, value));
          if (this.durTime > 0) {
            this.bufferedMs = Math.max(this.bufferedMs,
              Math.floor(this.durTime * pct / 100));
          }
        }
      });
      // 抓来的流地址大多验 Referer（直接请求会 410），把嗅探时记录的页面带上。
      // 例外：带签名的 CDN 直链（腾讯 dis_k、天翼云 X-Amz-* 等）鉴权已在 URL 里，
      // 再带 Referer 反而命中防盗链返回 404（播放器报 5411007），实测确认。
      const ref: string = PlayUrlResolver.isSelfSigned(url) ? '' : sniffer.refererOf(url);
      // 网盘直链要带 Cookie/UA/Referer，解析时已经登记好，优先用它
      const ext: Record<string, string> | null = PlayHeaders.get(url);
      if (isLocal) {
        // 本地预取文件：AVPlayer 的 url 只认网络地址或 fd://，本地文件必须走 fdSrc
        this.closeLocalFd();
        const f: fs.File = fs.openSync(url, fs.OpenMode.READ_ONLY);
        this.localPath = url;
        this.localFd = f.fd;
        let size: number = 0;
        try {
          size = fs.statSync(url).size;
        } catch (e) {
          size = 0;
        }
        const src: media.AVFileDescriptor = { fd: f.fd, offset: 0, length: size };
        p.fdSrc = src;
        hilog.info(DOMAIN, TAG, 'play local, %{public}d bytes', size);
      } else if (ext !== null) {
        try {
          const src: media.MediaSource = media.createMediaSourceWithUrl(url, ext);
          const pr: Object | undefined = p.setMediaSource(src) as Object | undefined;
          if (pr !== undefined && pr !== null) {
            (pr as Promise<void>).catch((e: BusinessError) => {
              hilog.error(DOMAIN, TAG, 'setMediaSource failed: %{public}s / %{public}d',
                e.message, e.code);
            });
          }
        } catch (e) {
          hilog.error(DOMAIN, TAG, '带请求头起播失败: %{public}s', (e as Error).message);
          p.url = url;
        }
      } else if (ref.length > 0) {
        const hs: Record<string, string> = JSON.parse('{}') as Record<string, string>;
        if (ref.length > 0) {
          hs['Referer'] = ref;
        }
        try {
          const src: media.MediaSource = media.createMediaSourceWithUrl(url, hs);
          // 这版 SDK 的 setMediaSource 实际返回 undefined，不能直接 .catch
          const pr: Object | undefined = p.setMediaSource(src) as Object | undefined;
          if (pr !== undefined && pr !== null) {
            (pr as Promise<void>).catch((e: BusinessError) => {
              hilog.error(DOMAIN, TAG, 'setMediaSource failed: %{public}s / %{public}d',
                e.message, e.code);
            });
          }
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'createMediaSource threw: %{public}s', (e as Error).message);
          p.url = url;
        }
      } else {
        p.url = url;
      }
      // 直播也跑计时器：curTime 用来分辨「起播预缓冲」和「真卡顿」，
      // 顺便让直播中途的缓冲提示也能出来
      this.startTimer();
      // 保底：onLoad 有时晚于 initialized，定时再查一次 surface
      setTimeout(() => {
        if (g === this.gen) {
          this.attachSurfaceAndPrepare();
        }
      }, 400);
      // prepare 卡死时 AVPlayer 可能几十秒都不报错（真机见过 19 秒没动静），
      // 用看门狗兜住。只给直播用：点播的 prepare 偶发慢一点但能成功，
      // 用超时去判死会把「慢但能放」误判成失败。
      if (this.isLive) {
        this.startWatchdog();
      }
    } catch (e) {
      this.connecting = false;
      this.errMsg = '初始化播放器失败：' + (e as Error).message + '\n地址：' + url;
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', (e as Error).message);
    }
  }

  // ---------------- 内置字幕 / 音轨 ----------------

  /**
   * 读取片源里的字幕轨与音轨。
   *
   * 只有 prepared 之后 getTrackDescription 才能调（提前调报 5400102），
   * 而且它一次返回全部轨道（视频/音频/字幕混在一起），必须靠 track_type 分流。
   * 菜单回传给 selectTrack 的必须是引擎给的 track_index，不能拿数组下标顶替：
   * MKV 里视频轨占 0，字幕轨往往是 2、3 这种跳号。
   */
  private async loadTracks(p: media.AVPlayer, g: number): Promise<void> {
    let desc: media.MediaDescription[] = [];
    try {
      desc = await p.getTrackDescription();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getTrackDescription failed: %{public}s', (e as Error).message);
      return;
    }
    if (g !== this.gen) {
      return;
    }
    // 引擎对 MKV 不返回轨道名和语言（6 条字幕全叫 "subtitle"、lang 为空），
    // 只能自己读文件头的 Tracks。本地预取过才有文件，没有就退回按序号显示。
    let meta: MkvTrack[] = [];
    if (this.localPath.length > 0) {
      meta = MkvTracks.read(this.localPath);
    }
    const subs: TrackItem[] = [];
    const auds: TrackItem[] = [];
    // 系统 AVCodec 缺 DDP/AC3/DTS/TrueHD 解码器：整片只有这类音轨时播出来就是没声，
    // 提前在画面上说一句，别让人干等半小时才发现
    let audDead: string = '';
    let audOk: boolean = false;
    for (let i = 0; i < desc.length; i++) {
      const d: media.MediaDescription = desc[i];
      const rawType: Object = d['track_type'];
      const type: number = typeof rawType === 'number' ? rawType as number : -1;
      const isSub: boolean = type === media.MediaType.MEDIA_TYPE_SUBTITLE;
      if (!isSub && type !== media.MediaType.MEDIA_TYPE_AUD) {
        continue;
      }
      const rawIdx: Object = d['track_index'];
      const idx: number = typeof rawIdx === 'number' ? rawIdx as number : -1;
      if (idx < 0) {
        continue;
      }
      const rawName: Object = d['track_name'];
      const name: string = typeof rawName === 'string' ? rawName as string : '';
      const rawLang: Object = d['language'];
      const lang: string = typeof rawLang === 'string' ? rawLang as string : '';
      const rawMime: Object = d['codec_mime'];
      const mime: string = typeof rawMime === 'string' ? rawMime as string : '';
      // 引擎的 track_index 与 MKV 的 TrackNumber 差 1（实测音轨 1/2 → 2/3，字幕 3..8 → 4..9）
      const mkv: MkvTrack | null = this.matchMkv(meta, idx + 1);
      const tName: string = mkv !== null && mkv.name.length > 0 ? mkv.name : name;
      const tLang: string = mkv !== null
        ? (mkv.langIetf.length > 0 ? mkv.langIetf : mkv.lang) : lang;
      const tCodec: string = mkv !== null && mkv.codec.length > 0 ? mkv.codec : mime;
      const seq: number = (isSub ? subs.length : auds.length) + 1;
      hilog.info(DOMAIN, TAG, 'track idx=%{public}d type=%{public}d name=[%{public}s] lang=[%{public}s] mkv=%{public}d',
        idx, type, tName, tLang, mkv !== null ? mkv.num : -1);
      const it: TrackItem = {
        idx: idx,
        label: this.trackLabel(isSub, tName, tLang, seq),
        detail: this.codecShort(tCodec)
      };
      if (isSub) {
        subs.push(it);
      } else {
        auds.push(it);
        const dead: string = this.audioDead(tCodec);
        if (dead.length > 0) {
          if (audDead.length === 0) {
            audDead = dead;
          }
        } else {
          audOk = true;
        }
      }
    }
    // 引擎自己选中了哪几条：问不出来（老机型 / 单轨）就按第一条兜底
    let sel: number[] = [];
    try {
      sel = await p.getSelectedTracks();
    } catch (e) {
      sel = [];
    }
    if (g !== this.gen) {
      return;
    }
    this.subTracks = subs;
    if (subs.length > 0) {
      this.subSeen = true;
    }
    this.audTracks = auds;
    this.curSub = -1;
    this.curAud = -1;
    for (let i = 0; i < sel.length; i++) {
      for (let j = 0; j < subs.length; j++) {
        if (subs[j].idx === sel[i]) {
          this.curSub = sel[i];
        }
      }
      for (let k = 0; k < auds.length; k++) {
        if (auds[k].idx === sel[i]) {
          this.curAud = sel[i];
        }
      }
    }
    if (this.curSub < 0 && subs.length > 0) {
      this.curSub = subs[0].idx;
    }
    if (this.curAud < 0 && auds.length > 0) {
      this.curAud = auds[0].idx;
    }
    hilog.info(DOMAIN, TAG, 'tracks: %{public}d sub / %{public}d aud, cur=%{public}d/%{public}d',
      subs.length, auds.length, this.curSub, this.curAud);
    if (auds.length > 0 && !audOk && audDead.length > 0) {
      // 记下编码，提示里要写清楚是哪一种
      hilog.info(DOMAIN, TAG, 'audio dead: %{public}s', audDead);
      this.audioDeadCode = audDead;
      if (!this.mpvFailed && !this.isLive && this.avTarget.length > 0
        && this.startMpv(this.avTarget, this.headersFor(this.avTarget), p.currentTime)) {
        return;
      }
      this.showAudioWarn(audDead);
    } else {
      this.audioDeadCode = '';
      this.clearAudioWarn();
    }
  }

  /**
   * 系统没有这些音频解码器（AVCodec 白名单只有 AAC/MP3/FLAC/Vorbis/AMR/G711/APE/OPUS）。
   * 返回编码短名用于提示，返回空串 = 能放。
   */
  private audioDead(codec: string): string {
    const s: string = codec.trim().toUpperCase();
    if (s.indexOf('EAC3') >= 0 || s.indexOf('E-AC3') >= 0) {
      return 'E-AC3';
    }
    if (s.indexOf('DTS') >= 0) {
      return 'DTS';
    }
    if (s.indexOf('TRUEHD') >= 0 || s.indexOf('MLP') >= 0) {
      return 'TrueHD';
    }
    return '';
  }

  private showAudioWarn(codec: string): void {
    // 这类片从头到尾都不会有声，提示一直挂着；换片/换线路时由 clearAudioWarn 收掉
    this.audioWarn = '此版本音轨是 ' + codec + '，本机放不出声，可换其他版本';
    if (this.audioWarnTimer !== -1) {
      clearTimeout(this.audioWarnTimer);
      this.audioWarnTimer = -1;
    }
  }

  private clearAudioWarn(): void {
    if (this.audioWarnTimer !== -1) {
      clearTimeout(this.audioWarnTimer);
      this.audioWarnTimer = -1;
    }
    this.audioWarn = '';
  }

  /** 在 MKV 头里按 TrackNumber 找对应轨道；没解析到就返回 null */
  private matchMkv(meta: MkvTrack[], num: number): MkvTrack | null {
    for (let i = 0; i < meta.length; i++) {
      if (meta[i].num === num) {
        return meta[i];
      }
    }
    return null;
  }

  /** 轨道名是不是「没有信息量」的通用词（这种名字不能直接显示） */
  private isGenericName(name: string): boolean {
    const s: string = name.trim().toLowerCase();
    return s.length === 0 || s === 'subtitle' || s === 'subtitles' || s === 'sub'
      || s === 'text' || s === 'srt' || s === 'ass' || s === '字幕'
      || s === 'audio' || s === 'sound' || s === 'track' || s === '音轨';
  }

  /**
   * 菜单里那一行写什么。
   * 顺序：MKV 里写的中文名（Simplified/Hong Kong…）→ 语言 → 序号。
   * 序号是最后的兜底：至少让「有 6 条、选第几条」这件事可操作。
   */
  private trackLabel(isSub: boolean, name: string, lang: string, seq: number): string {
    const cn: string = this.nameCn(name);
    if (cn.length > 0) {
      return cn;
    }
    if (!this.isGenericName(name)) {
      return name;
    }
    const lg: string = this.langName(lang);
    if (lg.length > 0) {
      return lg;
    }
    return (isSub ? '字幕 ' : '音轨 ') + seq;
  }

  /** MKV 轨道名常见写法 → 中文；认不出来返回空串，交给语言信息 */
  private nameCn(name: string): string {
    const s: string = name.trim().toLowerCase();
    if (s === 'simplified' || s === 'chs' || s === '简体' || s === '简体中文') {
      return '简体中文';
    }
    if (s === 'traditional' || s === 'cht' || s === '繁体' || s === '繁体中文') {
      return '繁体中文';
    }
    if (s === 'hong kong' || s === 'hongkong' || s === 'hk' || s === 'cantonese'
      || s === '粤语' || s === '广东话') {
      return '香港中文';
    }
    if (s === 'sdh' || s === 'cc' || s === '听障' || s === '听障字幕') {
      return '听障字幕';
    }
    if (s === 'forced' || s === '强制') {
      return '强制字幕';
    }
    if (s === 'chinese' || s === '中文') {
      return '中文';
    }
    if (s === 'english' || s === '英文') {
      return '英语';
    }
    return '';
  }

  private langName(code: string): string {
    const c: string = code.trim().toLowerCase();
    if (c === 'zh' || c === 'chi' || c === 'zho' || c === 'chs' || c === 'cht'
      || c === 'cmn' || c === 'zh-cn' || c === 'zh-hans') {
      return '中文';
    }
    if (c === 'yue' || c === 'zh-hk' || c === 'zh-tw') {
      return '广东话';
    }
    if (c === 'en' || c === 'eng') {
      return '英语';
    }
    if (c === 'ja' || c === 'jpn') {
      return '日语';
    }
    if (c === 'ko' || c === 'kor') {
      return '韩语';
    }
    if (c === 'und' || c === 'undetermined') {
      return '';
    }
    return code;
  }

  /** 编码缩到菜单能放下的几个字：S_TEXT/UTF8 → SRT，A_EAC3 → E-AC3 */
  private codecShort(codec: string): string {
    const s: string = codec.trim();
    if (s === 'S_TEXT/UTF8' || s === 'S_TEXT/SRT') {
      return 'SRT';
    }
    if (s === 'S_TEXT/ASS') {
      return 'ASS';
    }
    if (s === 'S_TEXT/SSA') {
      return 'SSA';
    }
    if (s === 'S_HDMV/PGS') {
      return 'PGS';
    }
    if (s === 'S_VOBSUB') {
      return 'VOBSUB';
    }
    if (s === 'A_EAC3') {
      return 'E-AC3';
    }
    if (s === 'A_AC3') {
      return 'AC3';
    }
    if (s === 'A_AAC') {
      return 'AAC';
    }
    if (s === 'A_DTS') {
      return 'DTS';
    }
    if (s === 'A_TRUEHD') {
      return 'TrueHD';
    }
    if (s === 'A_FLAC') {
      return 'FLAC';
    }
    let t: string = s;
    const cut: number = t.indexOf('/');
    if (cut >= 0) {
      t = t.substring(cut + 1);
    }
    if (t.startsWith('x-')) {
      t = t.substring(2);
    }
    return t.toUpperCase();
  }

  /** 右上角信息：分辨率 · 当前时间（分辨率拿不到时只留时间） */
  private infoText(): string {
    const res: string = (this.videoW > 0 && this.videoH > 0)
      ? this.videoW + '×' + this.videoH : '';
    if (res.length > 0 && this.clockText.length > 0) {
      return res + ' · ' + this.clockText;
    }
    return res.length > 0 ? res : this.clockText;
  }

  /** 有字幕轨、或引擎推过字幕 → 画「字幕」按钮 */
  private hasSubs(): boolean {
    return this.subTracks.length > 0 || this.subSeen;
  }

  /** 音轨要多于一条才值得画「音轨」按钮（单音轨没得选） */
  private hasAuds(): boolean {
    return this.audTracks.length > 1;
  }

  private toggleMenu(mode: string): void {
    if (mode === 'sub' && !this.hasSubs()) {
      return;
    }
    // 字幕菜单里除了选轨还有「手机推送字幕」，所以哪怕只有一条轨（甚至轨道表
    // 里一条都没报、只靠 subtitleUpdate 推来的那种），也必须弹菜单，
    // 不能拿按钮当纯开关——否则推送入口永远点不到。
    if (mode === 'aud' && !this.hasAuds()) {
      return;
    }
    if (this.menuOn && this.menuMode === mode) {
      this.menuOn = false;
      this.menuHover = '';
      this.scheduleHide();
      return;
    }
    this.menuMode = mode;
    this.menuOn = true;
    this.menuHover = '';
    // 菜单开着时不能让控制条按 5 秒自动隐藏，否则点一半就没了
    this.clearHide();
    this.uiVisible = true;
  }

  private closeMenu(): void {
    this.menuOn = false;
    this.menuHover = '';
    this.scheduleHide();
  }

  // ---------------- 外挂字幕（手机推送 / 已保存） ----------------

  /**
   * 这一片的外挂字幕缓存名。
   * 优先用本地预取文件名（同片重播、切集都能各自对上）；
   * 远程直链（网盘直连、没走预取的那种）没有本地文件名可借，
   * 退回「片名哈希 + 集 + 线路」，同一片重进还是同一个键。
   */
  private subCacheKey(): string {
    const p: string = this.localPath;
    if (p.length === 0) {
      if (this.title.length === 0) {
        return '';
      }
      return 'r' + this.hashKey(this.title) + '_' + this.epIdx + '_' + this.lineNo;
    }
    const slash: number = p.lastIndexOf('/');
    let n: string = slash >= 0 ? p.substring(slash + 1) : p;
    const dot: number = n.lastIndexOf('.');
    if (dot > 0) {
      n = n.substring(0, dot);
    }
    return n;
  }

  /** 稳定小哈希，只给缓存文件名用，不用它做任何安全判断 */
  private hashKey(s: string): string {
    let h: number = 5381;
    for (let i = 0; i < s.length; i++) {
      h = ((h * 33) ^ s.charCodeAt(i)) >>> 0;
    }
    return h.toString(16);
  }

  private ctxOf(): common.UIAbilityContext | null {
    try {
      return this.getUIContext().getHostContext() as common.UIAbilityContext;
    } catch (e) {
      return null;
    }
  }

  /** prepared 之后把上次给这一片推过的字幕自动带回来 */
  private autoAttachSub(): void {
    if (this.isLive) {
      return;
    }
    const key: string = this.subCacheKey();
    if (key.length === 0) {
      return;
    }
    const ctx: common.UIAbilityContext | null = this.ctxOf();
    if (ctx === null) {
      return;
    }
    const path: string = SubFetch.cached(ctx, key);
    if (path.length === 0) {
      return;
    }
    this.subFile = path;
    const slash: number = path.lastIndexOf('/');
    this.subFrom = slash >= 0 ? path.substring(slash + 1) : path;
    hilog.info(DOMAIN, TAG, 'auto attach subtitle %{public}s', path);
    this.doAttachSub(path);
  }

  private async doAttachSub(path: string, fromPush: boolean = false): Promise<void> {
    const p = this.player;
    if (p === null) {
      return;
    }
    const g: number = this.gen;
    // 自己解析字幕、按播放时间画。不挂引擎：MateTV 实测 addSubtitleFromFd
    // 既不把字幕加进 getTrackDescription()，subtitleUpdate 也继续推内置轨，
    // 轨道表里根本没有外挂这条，selectTrack 无从下手。
    const cues: SubCue[] = SubRender.parse(path);
    if (g !== this.gen) {
      return;
    }
    if (cues.length === 0) {
      this.subFile = '';
      this.subFrom = '';
      const msg: string = '字幕文件读不出内容，只支持 srt / ass / vtt';
      if (fromPush) {
        this.pushMsg = msg;
      } else {
        this.showTip(msg);
      }
      return;
    }
    this.extCues = cues;
    this.subFile = path;
    this.subOn = true;
    this.subSeen = true;
    this.subText = '';
    if (this.subTimer >= 0) {
      clearTimeout(this.subTimer);
      this.subTimer = -1;
    }
    // 手机推送：收到就关掉二维码浮层，别挡着画面
    if (fromPush) {
      this.stopSubPush();
    }
    this.showTip('外挂字幕已挂上');
  }

  /** 开手机推送：电视起局域网服务，二维码里是上传页地址 */
  private async startSubPush(): Promise<void> {
    this.lastBtnTapTs = Date.now();
    this.menuOn = false;
    this.menuMode = '';
    if (this.isLive) {
      this.showTip('直播不支持外挂字幕');
      return;
    }
    this.pushOpen = true;
    this.pushUrl = '';
    this.pushMsg = '正在启动…';
    await pushServer.start('sub');
    if (!pushServer.isRunning()) {
      this.pushMsg = pushServer.error().length > 0 ? pushServer.error() : '推送服务起不来';
      return;
    }
    this.pushUrl = pushServer.url();
    if (this.pushUrl.length === 0) {
      this.pushMsg = '服务起来了但没拿到地址，检查电视 Wi-Fi';
      return;
    }
    this.pushMsg = '手机扫下面二维码，选字幕文件上传';
    this.startPushPoll();
  }

  private startPushPoll(): void {
    this.stopPushPoll();
    this.pushTimer = setInterval(() => {
      const f: PushedFile | null = pushServer.takeFile();
      if (f === null) {
        return;
      }
      this.onPushedFile(f);
    }, 800);
  }

  private stopPushPoll(): void {
    if (this.pushTimer !== -1) {
      clearInterval(this.pushTimer);
      this.pushTimer = -1;
    }
  }

  private onPushedFile(f: PushedFile): void {
    const ctx: common.UIAbilityContext | null = this.ctxOf();
    if (ctx === null) {
      return;
    }
    const key: string = this.subCacheKey();
    if (key.length === 0) {
      this.pushMsg = '这部片还没落盘，先播几秒再推';
      return;
    }
    const path: string = SubFetch.saveBytes(ctx, key, f.name, f.data);
    if (path.length === 0) {
      this.pushMsg = '只收 srt / ass / ssa / vtt';
      return;
    }
    hilog.info(DOMAIN, TAG, 'subtitle pushed: %{public}s (%{public}d bytes)',
      f.name, f.data.byteLength);
    this.subFile = path;
    this.subFrom = f.name;
    this.pushMsg = '已收到 ' + f.name + '，挂载中…';
    this.doAttachSub(path, true);
  }

  private stopSubPush(): void {
    this.stopPushPoll();
    this.pushOpen = false;
    this.pushUrl = '';
    this.pushMsg = '';
    pushServer.stop();
  }

  /**
   * 移除外挂字幕。自绘字幕清空后，引擎那条内置轨一直在推，画面立刻回到片源字幕，
   * 不需要也不应该去 selectTrack（这台设备上字幕轨 deselect/select 都不可靠）。
   */
  private removeSubFile(): void {
    this.lastBtnTapTs = Date.now();
    this.menuOn = false;
    this.menuMode = '';
    const ctx: common.UIAbilityContext | null = this.ctxOf();
    const key: string = this.subCacheKey();
    if (ctx !== null && key.length > 0) {
      SubFetch.remove(ctx, key);
    }
    this.extCues = [];
    this.subFile = '';
    this.subFrom = '';
    this.subOn = true;
    this.subText = '';
    if (this.subTimer >= 0) {
      clearTimeout(this.subTimer);
      this.subTimer = -1;
    }
    this.showTip('已移除外挂字幕');
    this.scheduleHide();
  }

  /**
   * 字幕总开关。关 = 丢掉引擎推来的字幕，不去动引擎的轨道状态
   * （deselectTrack 在字幕轨上会同步抛错、把进程打崩，这条路径不能碰）。
   */
  private setSubOn(on: boolean): void {
    this.subOn = on;
    if (!on) {
      this.subText = '';
      if (this.subTimer >= 0) {
        clearTimeout(this.subTimer);
        this.subTimer = -1;
      }
    }
    this.showTip(on ? '字幕已开启' : '字幕已关闭');
    this.scheduleHide();
  }

  /**
   * 菜单里点了一行。idx = -1 只对字幕有意义，表示「关闭字幕」。
   *
   * 关字幕不依赖引擎的 deselectTrack：部分机型对内置字幕轨不支持取消，
   * 所以除了尽力 deselect，还会把 curSub 置 -1 —— subtitleUpdate 那里会直接丢弃，
   * 界面上的字幕一定消失。
   */
  private async pickTrack(isSub: boolean, idx: number, label: string): Promise<void> {
    this.lastBtnTapTs = Date.now();
    this.menuOn = false;
    this.menuMode = '';
    const p = this.player;
    if (!p) {
      return;
    }
    if (isSub && idx < 0) {
      // 开关行：点一下翻转。关/开都只动软件层，**不调 deselectTrack**——
      // 实测 deselect 会把引擎的轨彻底丢了再也回不来，不支持的轨道上还会同步抛错
      // 打崩进程。文本轨照常推，显示与否由这里和 subtitleUpdate 存亡决定。
      this.setSubOn(!this.subOn);
      return;
    }
    const g: number = this.gen;
    try {
      const pr: Promise<void> | null = p.selectTrack(idx);
      if (pr !== null) {
        await pr;
      }
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'selectTrack %{public}d failed: %{public}s / %{public}d',
        idx, be.message, be.code);
      this.showTip('这条轨道切不过去（' + be.code + '）');
      return;
    }
    if (g !== this.gen) {
      return;
    }
    // promise 成功不代表真的切了：这台设备上就出现过 selectTrack 返回成功、
    // 但当前轨纹丝不动的情况。回读一次选中列表确认，没生效就别骗用户。
    let selected: number[] = [];
    try {
      selected = await p.getSelectedTracks();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getSelectedTracks failed: %{public}s', (e as Error).message);
    }
    if (g !== this.gen) {
      return;
    }
    if (selected.indexOf(idx) < 0) {
      hilog.warn(DOMAIN, TAG, 'selectTrack %{public}d lied: selected=[%{public}s]',
        idx, selected.join(','));
      this.showTip('这条轨道切不过去');
      return;
    }
    if (isSub) {
      this.curSub = idx;
      this.subOn = true;
      this.subText = '';
      this.showTip('字幕：' + label);
    } else {
      this.curAud = idx;
      this.showTip('音轨：' + label);
    }
    this.scheduleHide();
  }

  // ---------------- 直播多线路 ----------------

  /**
   * 一次「这条播不出来」的收口。
   *
   * 直播源里同一频道常挂 5 条地址，其中几条早就失效（真机日志：找不到主机、
   * IO 错误、容器格式不支持）。以前每条都要用户手动返回、再点下一个同名格子，
   * 现在就自动顺着往下试，试到能放为止；全试完才报错。
   */
  private onPlayFail(url: string, msg: string, code: string): void {
    this.clearWatchdog();
    // 直播：同一条线路先原地重连一次再换线。真机上大量「连不上」只是这一次
    // TCP 连接废了，重连即恢复；没撬动就按原来的顺序自动换下一条。
    if (this.isLive && this.sameLineRetries < 1) {
      this.sameLineRetries++;
      this.showTip('这次连接没成功，重连一次…');
      hilog.info(DOMAIN, TAG, 'retry same line %{public}d/%{public}d',
        this.linePos + 1, this.liveUrls.length);
      this.restartAt(this.linePos, false, 'error');
      return;
    }
    if (this.isLive && this.liveUrls.length > 1
      && this.autoTried < this.liveUrls.length - 1) {
      this.autoTried++;
      const next: number = (this.linePos + 1) % this.liveUrls.length;
      this.showTip('这条线路连不上，自动换下一条（' + (next + 1) + '/' + this.liveUrls.length + '）');
      hilog.info(DOMAIN, TAG, 'line %{public}d failed, try %{public}d', this.linePos + 1, next + 1);
      this.restartAt(next, false);
      return;
    }
    this.connecting = false;
    this.resolving = false;
    this.clearFreeze();   // 全部线路都失败：错误信息盖上去，封面没意义了
    hilog.error(DOMAIN, TAG, 'play failed for good: %{public}s (code %{public}s) %{public}s',
      msg, code, url);
    this.errMsg = PlayErrorText.classify(msg, code, PlayErrorText.extOf(url)) + '\n'
      + (this.isLive
        ? '返回换个频道试试'
        : '返回换一条线路，或换一个站点再试')
      + (code.length > 0 ? '\n诊断：code ' + code : '');
  }

  /** 换成第 pos 条线路重新起播 */
  private restartAt(pos: number, manual: boolean, reason: string = ''): void {
    if (pos < 0 || pos >= this.liveUrls.length) {
      return;
    }
    this.linePos = pos;
    this.lineNo = pos + 1;
    if (manual) {
      this.autoTried = 0;
      this.sameLineRetries = 0;
    }
    this.markTune(reason.length > 0 ? reason : (manual ? 'user' : 'error'));
    this.freezeLastFrame();   // 必须在 releasePlayer 前抓，否则 surface 已空
    this.releasePlayer();
    // 整族「准备状态」都要重置，否则 inited/prepareCalled 这些幂等守卫
    // 会把第二次初始化直接挡掉，表现为换线路后永远黑屏
    this.inited = false;
    this.strategyReady = false;
    this.prepareCalled = false;
    this.preparedReady = false;
    this.started = false;
    this.isPlaying = false;
    this.connecting = true;
    this.errMsg = '';
    this.resolving = false;
    this.durTime = 0;
    this.curTime = 0;
    // 僵死监测跟着重来：新连接要先「见过前进」才有资格被判僵死，
    // 否则一条连不上的线路会被 8 秒一刀切地反复重启
    this.liveStallPos = -1;
    this.liveStallTs = 0;
    this.liveSawProgress = false;
    this.playStartedTs = 0;
    this.disarmStallRecover();
    this.videoW = 0;   // 新线路分辨率要重新取，取不到就退回适应屏幕
    this.videoH = 0;
    // 新线路重新观察，别把上一条线路攒下的 stall 次数带过来凑够 3 次误报
    this.bufferStalls = 0;
    this.firstStallTs = 0;
    this.lastStallTs = 0;
    this.cachePeak = 0;
    this.seekBufferUntilTs = 0;
    this.rawUrl = this.liveUrls[pos];
    this.playUrl = '';
    hilog.info(DOMAIN, TAG, 'switch to line %{public}d/%{public}d',
      this.linePos + 1, this.liveUrls.length);
    this.initPlayer(this.rawUrl);
  }

  private switchLine(): void {
    if (!this.isLive || this.liveUrls.length <= 1) {
      return;
    }
    this.restartAt((this.linePos + 1) % this.liveUrls.length, true, 'user');
    this.showTip('线路 ' + this.lineNo + '/' + this.lineCount);
  }

  /** 是否显示/允许上/下集：多集且当前集定位成功 */
  private canSwitchEp(): boolean {
    return this.epCount > 1 && this.epIdx >= 0;
  }

  /**
   * 一集播完：多集剧自动接下一集；电影（单条链接）和最后一集什么都不做。
   *
   * completed 会被重复上报（同一个实例连抛多次），1.5 秒内只处理一次；
   * 切集后旧实例的代次已过期，它的回调进不来，所以不会一跳两集。
   */
  private onCompleted(): void {
    if (this.isLive) {
      // 直播流不存在「播完」：completed 就是断流。Bolt-IPTV 把 STATE_ENDED
      // 当断流处理，这里按同一套自救重连，1.5s 去重挡住重复上报。
      const t: number = Date.now();
      if (t - this.completedTs < 1500) {
        return;
      }
      this.completedTs = t;
      hilog.warn(DOMAIN, TAG, 'live stream ended, treat as disconnect');
      this.recoverLiveStall(t);
      return;
    }
    if (this.pendingJumpMs >= 0 || this.pendingSeek) {
      // 跳转窗口下载期间画面停住、后面还是零洞，播放器可能把「读不动」当成播完；
      // 这时候绝不能当成真的播完去切下一集
      hilog.info(DOMAIN, TAG, 'completed ignored during jump');
      return;
    }
    if (this.completedFired) {
      return;                 // 本集只认一次：兜底轮询会反复进来
    }
    const now: number = Date.now();
    if (now - this.completedTs < 1500) {
      return;
    }
    this.completedTs = now;
    this.completedFired = true;
    if (this.isLive || !this.canSwitchEp()) {
      return;                 // 直播没有「播完」，单集电影也没下一集
    }
    const next: number = this.epIdx + 1;
    if (next >= this.epCount) {
      this.showTip('已播完最后一集');
      return;
    }
    hilog.info(DOMAIN, TAG, 'completed, auto next ep %{public}d/%{public}d',
      next + 1, this.epCount);
    this.startEp(next, true);
  }

  private switchEp(delta: number): void {
    if (!this.canSwitchEp()) {
      return;
    }
    const want: number = this.epIdx + delta;
    if (want < 0) {
      this.showTip('已经是第一集');
      return;
    }
    if (want >= this.epCount) {
      this.showTip('已经是最后一集');
      return;
    }
    this.startEp(want);
  }

  /**
   * 切到第 idx 集（0 起）。
   * 和换线路是同一套路子：整个 AVPlayer 重建，所以「准备状态」这一族重置守卫
   * 必须一次性全部归位，否则 inited / prepareCalled 会把新一次初始化挡掉，表现为切集后黑屏。
   */
  private startEp(idx: number, auto: boolean = false): void {
    if (idx < 0 || idx >= this.epUrls.length) {
      return;
    }
    this.cancelSeek();            // 切集时丢弃未松手的预览，别拿上一集的时间去跳
    this.saveProgress();          // 先把当前集的进度落盘，再换
    this.completedFired = false;  // 新的一集要重新允许「播完自动接下一集」
    this.freezeLastFrame();       // 切集同样保留上一帧，别黑屏
    this.releasePlayer();
    this.epIdx = idx;
    this.inited = false;
    this.strategyReady = false;
    this.prepareCalled = false;
    this.preparedReady = false;
    this.started = false;
    this.isPlaying = false;
    this.connecting = true;
    this.markTune('user');
    this.errMsg = '';
    this.resolving = false;
    this.durTime = 0;
    this.curTime = 0;
    this.videoW = 0;   // 下一集分辨率可能不同，重新取
    this.videoH = 0;
    this.bufferStalls = 0;
    this.firstStallTs = 0;
    this.lastStallTs = 0;
    this.cachePeak = 0;
    this.seekBufferUntilTs = 0;
    this.savedProgress = 0;
    this.playUrl = '';
    this.rawUrl = this.epUrls[idx];
    const nm: string = this.epNames[idx];
    if (nm.length > 0 && this.progBase.length > 0) {
      this.progId = this.progBase + nm;
    }
    if (this.nameBase.length > 0) {
      this.title = nm.length > 0 ? this.nameBase + ' · ' + nm : this.nameBase;
    }
    this.showTip((auto ? '自动播放 ' : '') + '第 ' + (idx + 1) + '/' + this.epCount + ' 集');
    hilog.info(DOMAIN, TAG, 'switch ep %{public}d/%{public}d (auto=%{public}s)',
      idx + 1, this.epCount, String(auto));
    this.prepareAndStart(auto ? 'error' : 'user');
  }

  private releasePlayer(): void {
    this.stopMpv();
    this.pendingMpvOn = false;
    this.pendingMpvTarget = '';
    this.pendingMpvHeaders = null;
    this.mpvResumeMs = 0;
    this.mpvFailed = false;
    this.pendingSeek = false;
    this.pendingJumpMs = -1;
    this.avTarget = '';
    const p = this.player;
    this.player = null;
    // 代次 +1：旧实例随后抛出的 stateChange / error 全部按过期丢弃
    this.gen++;
    if (this.subTimer >= 0) {
      clearTimeout(this.subTimer);
      this.subTimer = -1;
    }
    this.disarmStallRecover();
    this.subText = '';
    this.bufferedMs = 0;
    this.cachePeak = 0;
    this.clearAudioWarn();
    // 换集/换线路后轨道表必须重读：新实例的 track_index 与上一集毫无关系
    // 外挂字幕也要清：否则上一集的解析结果会串到新片，直到 autoAttachSub 才纠正
    this.extCues = [];
    this.subFile = '';
    this.subFrom = '';
    this.subTracks = [];
    this.audTracks = [];
    this.curSub = -1;
    this.curAud = -1;
    // 新实例是否还有字幕要重新观察；用户开/关的意愿（subOn）保留
    this.subSeen = false;
    this.audioDeadCode = '';
    this.menuOn = false;
    this.menuMode = '';
    this.menuHover = '';
    if (p) {
      // 主动解绑旧实例的监听：gen 校验是第二道防线，先把回调源掐掉更干净。
      // 不解的话，release() 完成前旧实例还能抛一次 stateChange，
      // 误把新片的 isPlaying / 连接状态改掉。
      try {
        p.off('stateChange');
        p.off('error');
        p.off('subtitleUpdate');
        p.off('bufferingUpdate');
        p.off('timeUpdate');
        p.off('durationUpdate');
        p.off('videoSizeChange');
        p.off('speedDone');
        p.off('seekDone');
      } catch (e) {
        // 状态不对时 off 会抛，忽略：gen 校验仍然有效
      }
      p.release().catch(() => {});
    }
    // 本地预取文件的句柄要跟着播放器一起放掉，不然下次打开会占着文件
    this.closeLocalFd();
  }

  private closeLocalFd(): void {
    if (this.localFd >= 0) {
      try {
        fs.closeSync(this.localFd);
      } catch (e) {
        // 已关闭
      }
      this.localFd = -1;
    }
    // 本地文件的状态跟着句柄一起清，否则换到网络源后还留着上一片的路径
    this.localPath = '';
  }

  /** 播起来之后记下这条线路，下次点同一频道直接用它 */
  private rememberLine(): void {
    if (!this.isLive || this.ctx === null || this.liveUrls.length <= 1) {
      return;
    }
    LiveMarkStore.setLastGood(this.ctx, this.liveKey, this.liveUrls[this.linePos]);
  }

  private startWatchdog(): void {
    this.clearWatchdog();
    const g: number = this.gen;
    this.watchdog = setTimeout(() => {
      this.watchdog = -1;
      if (g !== this.gen || this.isPlaying || this.errMsg.length > 0) {
        return;
      }
      hilog.info(DOMAIN, TAG, 'watchdog: still no picture, treat as failed');
      this.onPlayFail(this.rawUrl, '12 秒内没有画面，这条线路可能已失效', '');
    }, 12000) as number;
  }

  private clearWatchdog(): void {
    if (this.watchdog !== -1) {
      clearTimeout(this.watchdog);
      this.watchdog = -1;
    }
  }

  /** 标记一次起播：取消上一个遮罩定时器，按原因决定多久后才允许弹「连接中」 */
  private markTune(reason: string): void {
    this.tuneReason = reason;
    if (this.connectUiTimer !== -1) {
      clearTimeout(this.connectUiTimer);
      this.connectUiTimer = -1;
    }
    this.showConnecting = false;
    const delay: number = reason === 'user' ? 500 : 300;
    this.connectUiTimer = setTimeout(() => {
      this.connectUiTimer = -1;
      if (this.connecting && this.errMsg.length === 0) {
        this.showConnecting = true;
      }
    }, delay) as number;
  }

  /** 画面已经出来（或失败收口）：遮罩与定时器都清掉 */
  private clearTune(): void {
    if (this.connectUiTimer !== -1) {
      clearTimeout(this.connectUiTimer);
      this.connectUiTimer = -1;
    }
    this.showConnecting = false;
  }

  /**
   * 换线路前把 surface 上最后一帧抓下来当封面。
   * 必须在 releasePlayer() 之前调用——播放器一释放，surface 内容就没了。
   * 抓不到（还没起播、surface 已失效、机型不支持）就静默跳过，不影响换线。
   */
  private freezeLastFrame(): void {
    const sid: string = this.surfaceId.length > 0
      ? this.surfaceId : this.xcController.getXComponentSurfaceId();
    if (sid.length === 0) {
      return;
    }
    try {
      const pm: image.PixelMap = image.createPixelMapFromSurfaceSync(sid);
      const old: image.PixelMap | null = this.freezeFrame;
      this.freezeFrame = pm;
      if (old !== null) {
        try {
          old.release();
        } catch (e) {
          // 旧封面释放失败无所谓，不挡新封面显示
        }
      }
      hilog.info(DOMAIN, TAG, 'froze last frame for seamless switch');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'freeze frame skipped: %{public}s', (e as Error).message);
    }
  }

  /** 新画面已经出来：撤掉冻结封面 */
  private clearFreeze(): void {
    const old: image.PixelMap | null = this.freezeFrame;
    this.freezeFrame = null;
    if (old !== null) {
      try {
        old.release();
      } catch (e) {
        // 忽略
      }
    }
  }

  /**
   * 挂 surface + prepare。两者顺序不能反：AVPlayer 的 prepare 依赖 surface 存在，
   * 否则底层取 surfaceId 失败，返回 401 且只有声音没有画面。
   */
  /**
   * 播放前设置缓冲策略 —— 这是「低画质也老卡」最有效的一处改动。
   *
   * 采集站的 m3u8 是单码率 + 2~3 秒的超短分片，每片一次独立请求且首字节要等
   * 0.42s；默认缓冲区只有几秒，连续几次抖动就见底停播。华为官方《在线视频
   * 播放卡顿优化》建议：媒体 >20MB 时把 preferredBufferDuration 设为 20（秒，
   * 取值 [1,20]），把水箱加大来吸收抖动。
   *
   * 起播/恢复门槛取 8 秒：实测这个源站单分片只换回 1.5~5.4 秒内容、慢片下载要
   * 6~8 秒，3 秒余量连一次慢片都扛不住，起播几十秒就见底。起播阶段没有播放消耗，
   * 是攒水最便宜的时刻，多等约 3 秒换 5 秒余量，比反复小卡更划算。
   *
   * setPlaybackStrategy 只允许在 initialized 状态调用，所以必须 await 完再 prepare。
   */
  private async applyStrategyAndPrepare(): Promise<void> {
    // 万一策略接口迟迟不返回，3 秒后也要放行，不能把播放卡死在 prepare 之前
    setTimeout(() => {
      if (!this.strategyReady) {
        this.strategyReady = true;
        this.attachSurfaceAndPrepare();
      }
    }, 3000);
    const p = this.player;
    if (p) {
      // 直播和点播要用两套水位，这是这块最容易被忽略的一处。
      //
      // 点播：片源全在服务器上，往前往后随便要，20 秒水箱能吸收抖动（见上）。
      // 直播：能缓冲的只有「已经播出来的」那段，live edge 后面根本没有内容。
      // 硬要 20 秒水位，播放器会一直想去抢未来 20 秒的分片，抢不到就反复
      // 重新缓冲——表现就是「播一会儿定住」。BBC 这种 4 秒分片、
      // 最高 720p 的流带宽很宽裕，6/3 秒足够扛抖动，还能贴住直播边缘。
      const bufferSec: number = this.isLive ? 6 : 20;
      const startSec: number = this.isLive ? 3 : 8;
      const core: media.PlaybackStrategy = {
        preferredBufferDuration: bufferSec,
        preferredBufferDurationForPlaying: startSec
      };
      try {
        await p.setPlaybackStrategy(core);
        hilog.info(DOMAIN, TAG, 'playbackStrategy ok: buffer=%{public}ds start=%{public}ds live=%{public}s',
          bufferSec, startSec, String(this.isLive));
      } catch (e) {
        // 个别机型不认起播水位字段，退回单字段再试，缓冲水位一定要保住
        try {
          await p.setPlaybackStrategy({ preferredBufferDuration: bufferSec });
          hilog.info(DOMAIN, TAG, 'playbackStrategy fallback ok: buffer=%{public}ds', bufferSec);
        } catch (e2) {
          hilog.error(DOMAIN, TAG, 'setPlaybackStrategy failed: %{public}s', (e2 as Error).message);
        }
      }
    }
    this.strategyReady = true;
    this.attachSurfaceAndPrepare();
  }

  private attachSurfaceAndPrepare(): void {
    if (!this.player || !this.inited || !this.strategyReady || this.prepareCalled) {
      return;
    }
    const sid: string = this.surfaceId.length > 0
      ? this.surfaceId
      : this.xcController.getXComponentSurfaceId();
    if (sid.length === 0) {
      return; // 等 onLoad/下一帧再试
    }
    this.surfaceId = sid;
    this.prepareCalled = true;
    try {
      this.player.surfaceId = sid;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'set surfaceId failed: %{public}s', (e as Error).message);
    }
    try {
      this.player.prepare();
    } catch (e) {
      this.prepareCalled = false;
      this.connecting = false;
      this.errMsg = '准备播放失败：' + (e as Error).message;
    }
  }

  /**
   * 画面比例。
   *
   * 坑：media.VideoScaleType 的默认值 VIDEO_SCALE_TYPE_FIT 名字看着像"适应窗口"，
   * SDK 注释的实际语义是 "stretched to fit the window"，即**拉伸填满**。
   * 非 16:9 的片源（2.0:1 / 2.35:1 的剧集、4:3 的老片）会被纵向硬撑成屏幕高，
   * 人物变瘦长 —— 就是"上下撑满、比例失调"的来源。
   *
   * 三个可选值：
   *   FIT = 0                 拉伸填满（默认，会变形）
   *   FIT_CROP = 1            保持比例，裁掉溢出部分（不变形，但切画面）
   *   SCALED_ASPECT = 2       保持比例居中，空缺处留黑（API 20+，正确做法）
   *
   * 这里用 SCALED_ASPECT。若片源本身就是 16:9，效果等同于全屏无黑边。
   */
  private applyScaleMode(): void {
    const p = this.player;
    if (!p) {
      return;
    }
    let w: number = 0;
    let h: number = 0;
    try {
      w = p.width;
      h = p.height;
    } catch (e) {
      // prepared 刚切过来时个别机型取不到，留 0 即可
    }
    if (w > 0 && h > 0) {
      this.videoW = w;
      this.videoH = h;
    }
    try {
      p.videoScaleType = media.VideoScaleType.VIDEO_SCALE_TYPE_SCALED_ASPECT;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'set videoScaleType failed: %{public}s', (e as Error).message);
    }
    hilog.info(DOMAIN, TAG, 'video %{public}dx%{public}d ratio %{public}s scale=SCALED_ASPECT',
      w, h, (w > 0 && h > 0) ? (w / h).toFixed(3) : '?');
  }

  private startTimer(): void {
    if (this.timer !== -1) {
      clearInterval(this.timer);
    }
    this.timer = setInterval(() => {
      {
        const now: Date = new Date();
        const t: string = now.getHours().toString().padStart(2, '0') + ':' +
          now.getMinutes().toString().padStart(2, '0');
        if (t !== this.clockText) {
          this.clockText = t;
        }
      }
      if (this.player) {
        try {
          this.curTime = this.player.currentTime;
          const d: number = this.player.duration;
          if (d > 0) {
            this.durTime = d;
          }
          // 播放头不会退到灰条后面：缓冲事件是脉冲式的，两次之间 curTime 会继续前进
          if (this.bufferedMs < this.curTime) {
            this.bufferedMs = this.curTime;
          }
          // 外挂字幕走自绘：按播放时间取当前该显示的那条。
          // 引擎那条链路在 extCues 非空时已经不往 subText 写了，这里独占。
          if (this.extCues.length > 0) {
            const line: string = this.subOn ? SubRender.pick(this.extCues, this.curTime) : '';
            if (line !== this.subText) {
              this.subText = line;
            }
          }
          // 兜底：部分 VOD HLS 播完不报 completed，而是停在 stopped（isPlaying 已为 false）。
          // 只在这种「已经不在播 + 进度到顶」的组合下补一次，播放中即使 duration 报小了也不会误跳。
          // onCompleted 自带 1.5s 去重，重复触发无副作用。
          if (!this.isLive && !this.isPlaying
            && this.durTime > 0 && this.curTime >= this.durTime - 800) {
            this.onCompleted();
          }
          if (this.isLive) {
            this.checkLiveStall();
          } else {
            this.checkVodStall();
          }
        } catch (e) {
          // 忽略瞬时异常
        }
      } else if (this.mpvOn && this.mpv !== null) {
        this.tickMpv();
      }
    }, 500) as number;
  }

  /** mpv 引擎的进度/状态轮询（500ms）：时间、起播确认、排队的跳转、播完 */
  private tickMpv(): void {
    const e: MpvEngine | null = this.mpv;
    if (e === null) {
      return;
    }
    try {
      const tp: number = e.timePosMs();
      const d: number = e.durationMs();
      if (d > 0 && Math.abs(d - this.durTime) > 500) {
        this.durTime = d;
      }
      if (tp > 0) {
        this.curTime = tp;
        if (!this.mpvLoaded) {
          this.mpvLoaded = true;
          hilog.info(DOMAIN, TAG, 'mpv playing %{public}d/%{public}d props: v=%{public}s a=%{public}s hw=%{public}s out=%{public}s',
            tp, this.durTime, e.prop('video-codec'), e.prop('audio-codec'),
            e.prop('hwdec-current'), e.prop('audio-out-params'));
        }
        if (this.connecting) {
          this.connecting = false;
          this.clearTune();
          this.clearFreeze();
          this.playStartedTs = Date.now();
          this.rememberLine();
        }
        if (this.mpvResumeMs > 0 && !this.pendingSeek && this.durTime > 0) {
          const r: number = this.mpvResumeMs;
          this.mpvResumeMs = 0;
          if (r > 3000 && r < this.durTime - 3000) {
            hilog.info(DOMAIN, TAG, 'mpv resume -> %{public}d', r);
            this.seekCached(r);
          }
        }
        if (this.pendingJumpMs >= 0 && !this.pendingSeek) {
          const j: number = this.pendingJumpMs;
          this.pendingJumpMs = -1;
          this.seekCached(j);
        }
        if (this.extCues.length > 0) {
          const line: string = this.subOn ? SubRender.pick(this.extCues, this.curTime) : '';
          if (line !== this.subText) {
            this.subText = line;
          }
        }
        if (this.bufferedMs < this.curTime) {
          this.bufferedMs = this.curTime;
        }
      }
      if (e.isEof()) {
        if (this.isPlaying) {
          this.isPlaying = false;
        }
        this.onCompleted();
      } else if (!this.isLive && !this.connecting && this.isPlaying
        && this.durTime > 0 && this.curTime >= this.durTime - 800) {
        this.onCompleted();
      }
      if (this.connecting && !this.mpvLoaded) {
        // 4 = 加载失败 / 5 = 重定向失败：不用等满 20 秒
        const er: number = e.endReason();
        if (er === 4 || er === 5) {
          this.onMpvFail('load error ' + er);
        } else if (Date.now() - this.mpvStartTs > 20000) {
          this.onMpvFail('起播超时');
        }
      }
    } catch (err) {
      // 忽略瞬时异常
    }
  }

  /**
   * 直播卡顿倒计时：BUFFERING_START 起算，LIVE_STALL_MS 内没等到 END 就重连。
   *
   * 之所以用缓冲事件而不是 currentTime：很多直播流（BBC 就是）从不上报
   * 位置增长，只有 BUFFERING_START/END 是可信的。短抖动会先来 END，
   * 倒计时自然撤销；真卡死就一直等不到 END，正好触发重连。
   */
  private armStallRecover(): void {
    if (this.stallTimer !== -1) {
      return;
    }
    const g: number = this.gen;
    this.stallTimer = setTimeout(() => {
      this.stallTimer = -1;
      if (g !== this.gen || !this.isLive) {
        return;   // 期间换过线路/退了页面，这个倒计时作废
      }
      this.recoverLiveStall(Date.now());
    }, LIVE_STALL_MS) as number;
  }

  private disarmStallRecover(): void {
    if (this.stallTimer !== -1) {
      clearTimeout(this.stallTimer);
      this.stallTimer = -1;
    }
  }

  /**
   * 点播卡死自愈。
   *
   * 本地文件是稀疏文件，未下载区全是零。播放器读到零区不会回头重读，
   * 就一直冻在那一帧（实测续播 18.8s、首块 40MB 下完，跳到 21.4s = 偏移 41.8MB
   * 正好撞上首块边界，画面再不动了，而后台还在以 10MB/s 往下填）。
   * 这里只负责发现：位置连续 3 秒不动就往后再 seek 一下，把播放器从零区里拽出来。
   */
  private checkVodStall(): void {
    if (this.mpvOn || !this.isPlaying || this.durTime <= 0 || this.connecting ||
      this.pendingSeek || this.pendingJumpMs >= 0) {
      this.stallTicks = 0;
      this.stallPos = -1;
      return;
    }
    if (this.curTime !== this.stallPos) {
      this.stallPos = this.curTime;
      this.stallTicks = 0;
      return;
    }
    this.stallTicks++;
    if (this.stallTicks < 6) {
      return;
    }
    this.stallTicks = 0;
    const now: number = Date.now();
    if (now - this.stallTs > 30000) {
      this.stallTs = now;
      this.stallHits = 0;
    }
    this.stallHits++;
    if (this.stallHits > 3) {
      // 连续救不回来：多半是这条线路/这个文件真有问题，别再折腾播放器
      return;
    }
    hilog.warn(DOMAIN, TAG, 'vod stall at %{public}d (try %{public}d)', this.curTime, this.stallHits);
    this.showTip('缓冲中…', 4000);
    this.seekCached(this.curTime + 1000);
  }

  /**
   * 直播僵死监测：只认「播放位置有没有前进」这一条信号。
   *
   * 不用 state / error 判断——真机上流僵死后状态常常还是 playing，
   * 也不报 error，只有 currentTime 停住不动可信。位置一次都没前进过
   * （有些源 currentTime 恒为 0）就不判，宁可漏判也不误伤正常播放。
   */
  private checkLiveStall(): void {
    if (!this.isPlaying || this.connecting) {
      // 起播中 / 已暂停 / 出错：都不属于「播着播着僵死」
      this.liveStallPos = -1;
      this.liveStallTs = 0;
      return;
    }
    if (Date.now() < this.seekBufferUntilTs) {
      return;   // 主动跳转后的预期缓冲，不算僵死
    }
    const now: number = Date.now();
    if (this.liveStallPos < 0) {
      this.liveStallPos = this.curTime;
      this.liveStallTs = now;
      return;
    }
    if (Math.abs(this.curTime - this.liveStallPos) >= 300) {
      this.liveSawProgress = true;
      this.liveStallPos = this.curTime;
      this.liveStallTs = now;
      return;
    }
    if (this.liveSawProgress && this.liveStallTs > 0
      && now - this.liveStallTs >= LIVE_STALL_MS) {
      this.recoverLiveStall(now);
    }
  }

  /**
   * 直播僵死后的自救：按当前线路重新初始化，从直播边缘重新拉流。
   *
   * 重连的是同一条线路（地址本身没坏，多半是这条连接废了），重启通常能续上；
   * 真连不上会落到 onPlayFail 的自动换线。窗口内次数超上限就收手，
   * 把「换频道 / 换线路」的决定权交回用户，避免无限重启。
   */
  private recoverLiveStall(now: number): void {
    this.liveStallTs = now;
    this.liveStallPos = -1;
    if (now - this.lastRecoverTs > LIVE_RECOVER_WINDOW_MS) {
      this.liveRecoveries = 0;
    }
    this.lastRecoverTs = now;
    this.liveRecoveries++;
    if (this.liveRecoveries > LIVE_RECOVER_MAX) {
      hilog.warn(DOMAIN, TAG, 'live stalled %{public}d times, stop auto-recover',
        this.liveRecoveries);
      this.showTip('这条线路反复卡住，返回换个频道或换条线路试试');
      return;
    }
    hilog.warn(DOMAIN, TAG, 'live stalled at %{public}dms, reconnect #%{public}d',
      this.curTime, this.liveRecoveries);
    this.showTip('信号卡住了，正在重连…');
    // manual=true 会清零 autoTried，重连后再失败仍能继续自动换线
    this.restartAt(this.linePos, true, 'error');
  }

  private tryPlay(): void {
    if (this.started || this.mpvOn) {
      return;
    }
    if (!(this.preparedReady && this.surfaceReady && this.player)) {
      return;
    }
    this.started = true;
    this.wantPlaying = true;
    const resume: number = this.savedProgress;
    hilog.info(DOMAIN, TAG, 'tryPlay resume=%{public}d dur=%{public}d', resume, this.durTime);
    const canResume: boolean = !this.isLive && resume > 0 && resume < this.durTime - 3000;
    const resumeByte: number = canResume ? this.byteOf(resume) : 0;
    // 注意：prepared 状态下 seek 会被播放器整个吞掉（实测位置仍是 0），
    // 只能等进了 playing 再落。所以这里只把它排进队列。
    // 续播点往后必须还有一整个预读窗，只判「这个字节在」会让播放器两三秒后撞进零区
    if (canResume && LocalPrefetch.covers(resumeByte, LocalPrefetch.lookahead)) {
      this.curTime = resume;
      this.markUserSeek();
      this.queueJump(resume);
    } else if (canResume && LocalPrefetch.isActive() && resume >= RESUME_MIN_MS) {
      // 续播位置还没轮到下载：先从头放着，同时直接把那一段拉下来，落地了再跳
      LocalPrefetch.jumpTo(resumeByte).then((ok: boolean) => {
        if (ok) {
          this.queueJump(resume);
        } else {
          this.seekCached(resume);
        }
      });
    }
    // 剩下两种情况都从头播：进度太浅（几十秒，不值得为它等一整窗下载），
    // 或者根本没有本地预取（网络直连，播放器自己管缓冲）
    const g: number = this.gen;
    this.player.play().then(() => {
      // play 是异步的：这段 then 执行时用户可能已经点了暂停，
      // 不能在意图已翻转的情况下把 isPlaying 设回 true。
      if (g !== this.gen || !this.wantPlaying) {
        hilog.info(DOMAIN, TAG, 'play settled but wantPlaying=false, keep paused');
        return;
      }
      hilog.info(DOMAIN, TAG, 'play ok, state=%{public}s cur=%{public}d',
        this.player === null ? '?' : this.player.state,
        this.player === null ? -1 : this.player.currentTime);
      this.isPlaying = true;
      this.connecting = false;
      this.clearWatchdog();
      this.rememberLine();
      this.scheduleHide();
    }).catch((e: BusinessError) => {
      // play() 被拒说明这条流压根起不来：以前只打日志，界面就一直停在「已暂停」
      hilog.error(DOMAIN, TAG, 'play failed: %{public}s', e.message);
      this.onPlayFail(this.rawUrl, '无法开始播放：' + e.message, String(e.code));
    });
  }

  // ---------------- 控制栏显隐 ----------------

  private toggleUi(): void {
    this.uiVisible = !this.uiVisible;
    if (this.uiVisible) {
      this.scheduleHide();
    } else {
      this.clearHide();
      // 控制层收起时菜单不能留在屏上（它不随 uiVisible 一起淡出）
      this.menuOn = false;
      this.menuMode = '';
      this.menuHover = '';
      // 控制层藏起来后给出一次引导，否则用户不知道点哪里能唤回
      this.showTip('点屏幕任意位置可显示控制条');
    }
  }

  private scheduleHide(): void {
    this.clearHide();
    if (!this.uiVisible || !this.isPlaying) {
      return;
    }
    this.uiTimer = setTimeout(() => {
      this.uiTimer = -1;
      // 菜单开着时不自动收：用户正在挑镜头，收掉等于白点
      if (this.isPlaying && !this.menuOn) {
        this.uiVisible = false;
      }
    }, UI_HIDE_MS) as number;
  }

  private clearHide(): void {
    if (this.uiTimer !== -1) {
      clearTimeout(this.uiTimer);
      this.uiTimer = -1;
    }
  }

  private showTip(t: string, ms: number = 2500): void {
    this.tipText = t;
    if (this.tipTimer !== -1) {
      clearTimeout(this.tipTimer);
    }
    this.tipTimer = setTimeout(() => {
      this.tipTimer = -1;
      this.tipText = '';
    }, ms) as number;
  }

  /** 收起提示（跳转这种长流程要自己收回，别等超时） */
  private clearTip(): void {
    if (this.tipTimer !== -1) {
      clearTimeout(this.tipTimer);
      this.tipTimer = -1;
    }
    this.tipText = '';
  }

  // ---------------- 播放控制 ----------------

  private togglePlay(): void {
    if (this.mpvOn && this.mpv !== null) {
      if (this.connecting) {
        this.showTip('正在连接，请稍候…');
        return;
      }
      if (this.isPlaying) {
        this.wantPlaying = false;
        this.mpv.pause(true);
        this.isPlaying = false;
        this.clearHide();
        this.uiVisible = true;
        this.showTip('已暂停');
      } else {
        this.wantPlaying = true;
        if (this.mpv.isEof()) {
          // keep-open 停在片尾：再点播放从头开始
          this.mpv.seek(0);
          this.curTime = 0;
          this.bufferedMs = 0;
          this.completedFired = false;
        }
        this.mpv.pause(false);
        this.isPlaying = true;
        this.showTip('继续播放');
        this.scheduleHide();
      }
      return;
    }
    if (!this.player) {
      return;
    }
    if (this.connecting) {
      // 还没播起来时 play() 会被播放器拒绝（state 不是 prepared），给句人话
      this.showTip('正在连接，请稍候…');
      return;
    }
    if (this.isPlaying) {
      // 先翻意图再打 pause：这样先一步落地的 playing 回调会主动回拉暂停，
      // 迟到的 play().then 也不会把 isPlaying 设回去。
      this.wantPlaying = false;
      this.enforcePause(this.gen);
      this.isPlaying = false;
      this.closePauseAudio();
      this.clearHide();
      this.uiVisible = true; // 暂停时保持控制栏可见，方便看清状态
      this.showTip('已暂停');
    } else {
      this.wantPlaying = true;
      const g: number = this.gen;
      this.player.play().then(() => {
        if (g !== this.gen || !this.wantPlaying) {
          return;
        }
        this.isPlaying = true;
        this.showTip('继续播放');
        this.scheduleHide();
      }).catch(() => {});
    }
  }

  /**
   * 把引擎强制拉回暂停，对齐 wantPlaying=false。
   * 用于「用户点了暂停，但引擎正往 playing 走」的竞态：不主动回拉的话，
   * 画面会继续播，界面却显示已暂停。带防重入，连点也不会打多次 pause。
   */
  private enforcePause(g: number): void {
    if (this.pauseEnforceInFlight) {
      return;
    }
    const p: media.AVPlayer | null = this.player;
    if (p === null || g !== this.gen || this.wantPlaying) {
      return;
    }
    this.pauseEnforceInFlight = true;
    try {
      if (p.state === 'playing') {
        p.pause().catch(() => {});
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'enforcePause threw: %{public}s', (e as Error).message);
    } finally {
      this.pauseEnforceInFlight = false;
    }
  }

  /**
   * 暂停收尾。
   *
   * 音画来自同一个播放器实例，暂停播放器就够；留着这个入口是因为
   * 多处状态变化都在调它。
   */
  private closePauseAudio(): void {
  }

  /**
   * 标记「接下来这段缓冲是用户主动跳转引起的」。
   * 放在每一处真正调用 player.seek 的地方；长按连续跳会不断刷新截止时刻，
   * 整段连跳期间都不会误报换线路。不清 bufferStalls —— 之前 30s 窗口里
   * 已经真实发生的卡顿仍然有效，跳转只是让这一次的预期缓冲不参与计数。
   */
  private markUserSeek(): void {
    this.seekBufferUntilTs = Date.now() + SEEK_BUFFER_GRACE_MS;
    // 上次卡顿的 1.5s 去重窗口不该吃掉跳转结束后的第一次真卡顿
    this.lastStallTs = 0;
  }

  private seekBy(delta: number): void {
    if ((!this.player && !this.mpvOn) || this.isLive) {
      return;
    }
    let t = this.curTime + delta;
    if (t < 0) {
      t = 0;
    }
    if (this.durTime > 0 && t > this.durTime) {
      t = this.durTime;
    }
    this.seekCached(t);
  }

  /**
   * 点进度条任意位置 → 直接跳到对应时间点。
   *
   * 原来这里只有一个 Progress（纯展示组件），点它不会 seek，点击还会冒泡到控制层的
   * 「点空白显隐」，表现成"一按控制条就没了"。现在外面套一层可命中的 Stack：
   *   ClickEvent.x = 相对该 Stack 左上角的局部坐标(vp)，barWidth 由 onAreaChange 拿到，
   *   两者相除即目标进度。
   *
   * 两个边界：
   *   1) 控制条隐藏时，点画面（含底部这块）的语义是「唤回控制条」，不能误跳；
   *   2) 这次点击必须标记成"按钮点击"，否则冒泡到 onScreenTap 会把刚跳完的控制条收起来。
   */
  private onBarTap(rawX: number): void {
    if (!this.uiVisible || this.isLive) {
      return;
    }
    const now = Date.now();
    if (now - this.lastBarTapTs < 350) {
      return;
    }
    // 机型差异：click 给组件内局部坐标（vp），touch/mouse 有的给窗口坐标，
    // 还有的给物理像素。这里统一折成「相对进度条左端的 vp」再算比例，
    // 否则越界就直接 return —— 表现就是「点进度条完全没反应」。
    let x: number = rawX;
    const limit: number = this.barWidth + 4;
    if (this.barWidth > 0 && (x < -4 || x > limit)) {
      const globalTry: number = x - this.barGlobalX;
      if (globalTry >= -4 && globalTry <= limit) {
        x = globalTry;                       // 窗口坐标（vp）
      } else {
        x = px2vp(x) - this.barGlobalX;      // 物理像素
      }
    }
    hilog.info(DOMAIN, TAG, 'bar tap raw=%{public}s w=%{public}s gx=%{public}s local=%{public}s',
      rawX.toFixed(1), this.barWidth.toFixed(1), this.barGlobalX.toFixed(1), x.toFixed(1));
    if (x < -4 || (this.barWidth > 0 && x > limit)) {
      return;
    }
    this.lastBarTapTs = now;
    // 借按钮点击的抑制窗口挡住冒泡，避免"跳完控制条立刻消失"
    this.lastBtnTapTs = now;
    if ((!this.player && !this.mpvOn) || this.durTime <= 0 || this.barWidth <= 0) {
      this.showTip('当前片源无法获取时长，暂不能跳转');
      return;
    }
    let ratio: number = x / this.barWidth;
    if (ratio < 0) {
      ratio = 0;
    } else if (ratio > 1) {
      ratio = 1;
    }
    hilog.info(DOMAIN, TAG, 'bar ratio %{public}s (raw %{public}s w %{public}s gx %{public}s local %{public}s)',
      ratio.toFixed(3), rawX.toFixed(1), this.barWidth.toFixed(1),
      this.barGlobalX.toFixed(1), x.toFixed(1));
    // 留 1 秒余量，别让点到最右端时立刻触发播放结束
    const t: number = Math.floor(ratio * Math.max(this.durTime - 1000, 0));
    // 没落地的那段走「正在取这一段…」流程，别让这句把提示顶掉
    if (this.seekCached(t)) {
      this.showTip('跳转至 ' + this.fmt(t));
    }
    if (this.uiVisible) {
      this.scheduleHide();
    }
  }

  /**
   * 按下左右：起手照旧跳一格 60s（短按就只有这一格，反馈即时、也不依赖 Up 能否送到）。
   * 超过 450ms 还没松手 → 转成「预览找点」：此后全程不再 seek，每 300ms 把目标时间
   * 往前推 60s，屏幕中间实时显示目标时间，松手才跳到那个时间。整段长按只有 2 次 seek，
   * 不再像以前那样每 700ms 拉一次流、画面反复卡在重新缓冲上。
   * 真机上按住方向键可能只来一个 Down（无重复事件），所以推进完全靠自己计时。
   */
  private beginSeek(dir: number): void {
    if (this.isLive) {
      return;
    }
    if (this.holdKey === dir) {
      return;   // 防系统重复 Down
    }
    this.cancelSeek();
    this.holdKey = dir;
    this.holdLong = false;
    this.holdTicks = 0;
    this.holdBase = this.curTime;                       // 快照：目标不随播放推进漂移
    // 起手先跳一格：短按的反馈保持和原来一样即时；万一 Up 丢了，这一格也仍然生效，
    // 不会变成「按了没反应」。长按预览的目标就从这个落点继续往前推。
    this.holdTarget = this.clampSeek(this.holdBase + dir * SEEK_BASE);
    // 起手这一格也走 seekTo，落点和预览目标用同一套钳制，避免到片尾时两者差一秒
    this.seekTo(this.holdTarget);
    this.showTip((dir > 0 ? '快进 ' : '快退 ') + Math.floor(SEEK_BASE / 1000) + ' 秒');
    // 超过判定阈值还没松手，才转成「只预览、不真跳」
    this.holdDelayTimer = setTimeout(() => {
      this.holdDelayTimer = -1;
      if (this.holdKey === 0) {
        return;
      }
      this.holdLong = true;
      this.tipText = '';                                // 不要和顶部小提示叠着显示
      this.showSeekPreview();
      this.holdTimer = setInterval(() => {
        const d: number = this.holdKey;
        if (d === 0) {
          return;
        }
        // Up 偶发丢失的兜底：只丢弃预览、不再跳，避免被跳到莫名其妙的位置
        //（起手那一格已经生效，等于一次普通短按）；正常长按 12 秒也早就到片尾了
        if (++this.holdTicks > SEEK_MAX_TICKS) {
          this.cancelSeek();
          return;
        }
        this.holdTarget = this.clampSeek(this.holdTarget + d * SEEK_STEP);
        this.showSeekPreview();
      }, SEEK_TICK_MS) as number;
    }, SEEK_HOLD_MS) as number;
  }

  /** 只清计时器和按住态，不执行跳转（页面退出 / 切集用） */
  private stopHoldTimers(): void {
    if (this.holdDelayTimer !== -1) {
      clearTimeout(this.holdDelayTimer);
      this.holdDelayTimer = -1;
    }
    if (this.holdTimer !== -1) {
      clearInterval(this.holdTimer);
      this.holdTimer = -1;
    }
  }

  private cancelSeek(): void {
    this.stopHoldTimers();
    this.holdKey = 0;
    this.holdLong = false;
    this.hideSeekPreview();
  }

  /** 松手：短按已在起手跳过；长按预览再跳到屏幕中间显示的那个时间（整段共 2 次 seek） */
  private endSeek(): void {
    const dir: number = this.holdKey;
    const wasLong: boolean = this.holdLong;
    const target: number = this.holdTarget;
    this.stopHoldTimers();
    this.holdKey = 0;
    this.holdLong = false;
    if (dir === 0) {
      return;   // touch Up 和 mouse Release 会重复到达，第二次直接忽略
    }
    // 长按结束后紧跟的 onClick 要抑制掉，否则按钮路径会多跳一次
    this.lastSeekEndTs = Date.now();
    if (wasLong) {
      // 刚进预览就松手时目标 == 起手落点，不必再 seek 一次
      if (Math.abs(target - this.curTime) > 1000) {
        this.seekTo(target);
      }
      this.showTip('跳转至 ' + this.fmt(target));
      this.seekPreviewMain = '已跳转  ' + this.fmt(target);
      this.seekPreviewSub = '';
      this.schedulePreviewHide(800);
    }
    // 短按那一格已经在 beginSeek 里跳过了，这里不再重复 seek
    if (this.uiVisible) {
      this.scheduleHide();
    }
  }

  /** 绝对时间跳转：长按松手用；落点计算与点进度条保持一致 */
  private seekTo(t: number): void {
    this.seekCached(t);
  }

  /**
   * 跳转前先保证「那一段已经落地」。
   *
   * 播放器读的是本地文件，未下载区域是全零——直接 seek 过去会被当成坏码流，
   * 报的正是「stream is unsupported」。已落地的区间直接用；没落地的，
   * 不再干等顺序下载追上来（跳几分钟要等几分钟，等于跳不动），
   * 而是让预取直接对目标偏移发 Range 请求把那一窗拉下来。
   */
  private seekCached(t: number): boolean {
    if ((!this.player && !this.mpvOn) || this.isLive) {
      return false;
    }
    const total: number = LocalPrefetch.totalByte();
    if (!LocalPrefetch.isActive() || total <= 0 || this.durTime <= 0) {
      this.doSeek(t);
      return true;
    }
    const byte: number = Math.floor(t / this.durTime * total);
    if (LocalPrefetch.covers(byte, LocalPrefetch.lookahead)) {
      this.doSeek(t);
      return true;
    }
    if (this.pendingSeek) {
      return false;
    }
    this.pendingSeek = true;
    this.isPlaying = false;
    this.showTip('正在取这一段…', 60000);
    const target: number = this.clampSeek(t);
    if (this.mpvOn && this.mpv !== null) {
      // mpv：先停住，窗口落地后直接 seek 回目标位置再恢复播放
      this.mpv.pause(true);
      LocalPrefetch.jumpTo(byte).then((ok: boolean) => {
        this.pendingSeek = false;
        this.clearTip();
        if (!this.mpvOn || this.mpv === null) {
          return;
        }
        let at: number = target;
        if (!ok) {
          at = this.clampSeek(this.durTime * LocalPrefetch.readyByte() / total - 5);
          this.showTip('这一段取不到，先播到能放的位置');
        }
        this.mpv.seek(at);
        this.curTime = at;
        this.bufferedMs = at;
        this.pendingJumpMs = -1;
        this.markUserSeek();
        if (this.wantPlaying) {
          this.mpv.pause(false);
          this.isPlaying = true;
        }
      });
      return false;
    }
    // 这一窗要下十几秒。旧位置继续播的话，播放器很快就会读到「还没下载」的零区：
    // 画面冻在最后一帧、声音却还在走，等下载追上才「突然跳过去」。
    // 所以先停住画面和声音，窗口落地后再在新位置重新起。
    // 标记豁免：这次暂停是内部行为，别让 paused 回调以为是要恢复的意外暂停。
    const avp: media.AVPlayer | null = this.player;
    if (avp === null) {
      return false;
    }
    this.internalPauseUntilTs = Date.now() + 10000;
    avp.pause().catch(() => {});
    this.showTip('正在取这一段…', 60000);
    LocalPrefetch.jumpTo(byte).then((ok: boolean) => {
      this.pendingSeek = false;
      this.clearTip();
      let at: number = target;
      if (!ok) {
        // 那一窗没拉下来（限流/地址过期）：退到已经落地的地方，别让播放器读空区
        at = this.clampSeek(this.durTime * LocalPrefetch.readyByte() / total - 5);
        this.showTip('这一段取不到，先播到能放的位置');
      }
      // **不重建播放器**：实测同一实例 seek 稳定落地（0.5s），
      // 而新建实例后 seek 会被吞掉（落点回 0）。paused 状态下 seek 也不生效，
      // 所以先恢复播放，让 stateChange 的 playing 分支去落 seek。
      const p: media.AVPlayer | null = this.player;
      if (p === null) {
        return;
      }
      this.queueJump(at);
      this.isPlaying = true;
      p.play().catch(() => {
        this.pendingJumpMs = -1;
        this.doSeek(at);
      });
    });
    return false;
  }

  /**
   * 排队一次跳转：**只有在 playing 状态 seek 才落得下去**。
   * prepared / paused 状态下播放器会把 seek 静默丢掉（实测 currentTime 仍是 0），
   * 所以统一走这里：正在播就立刻落，否则留给 stateChange 的 playing 分支。
   */
  private queueJump(targetMs: number): void {
    if (this.mpvOn && this.mpv !== null) {
      if (this.mpvLoaded) {
        this.doSeek(targetMs);
      } else {
        this.pendingJumpMs = targetMs;
      }
      return;
    }
    const p: media.AVPlayer | null = this.player;
    if (p !== null) {
      let st: string = '';
      try {
        st = p.state;
      } catch (e) {
        st = '';
      }
      if (st === 'playing') {
        this.doSeek(targetMs);
        return;
      }
    }
    this.pendingJumpMs = targetMs;
  }

  /** 真正落 seek 的唯一出口：顺带把 curTime 与缓冲豁免一起更新 */
  private doSeek(t: number): void {
    const target: number = this.clampSeek(t);
    if (this.mpvOn && this.mpv !== null) {
      this.mpv.seek(target);
      this.curTime = target;
      this.bufferedMs = target;
      this.markUserSeek();
      hilog.info(DOMAIN, TAG, 'mpv seek req %{public}d', target);
      return;
    }
    const p: media.AVPlayer | null = this.player;
    if (p === null) {
      return;
    }
    try {
      const state: string = p.state;
      hilog.info(DOMAIN, TAG, 'seek req %{public}d (byte %{public}d, state %{public}s)',
        target, this.byteOf(target), state);
      // 这版 SDK 的 seek 返回 void（不是 Promise），只能靠下面的探针确认有没有落地
      p.seek(target, media.SeekMode.SEEK_PREV_SYNC);
      this.curTime = target;
      // 跳转后旧缓冲值作废，灰条收回到落点，等新的 CACHED_DURATION/PERCENT 再涨上去
      this.bufferedMs = target;
      this.markUserSeek();
      // 探针：跳完 2s / 8s 各看一眼位置，确认真的落地了而不是「冻住等很久」
      const probe = (ms: number) => {
        setTimeout(() => {
          if (p !== this.player) {
            return;
          }
          hilog.info(DOMAIN, TAG, 'seek probe +%{public}dms: %{public}d %{public}s',
            ms, p.currentTime, p.state);
        }, ms);
      };
      probe(2000);
      probe(8000);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'seek failed: %{public}s', (e as Error).message);
      this.showTip('跳转失败，可换条线路再试');
    }
  }

  /** 时间点换算成文件字节位置（按平均码率估，只用于判断「这段下到了没有」） */
  private byteOf(sec: number): number {    const total: number = LocalPrefetch.totalByte();
    if (total <= 0 || this.durTime <= 0) {
      return 0;
    }
    return Math.floor(sec / this.durTime * total);
  }

  private clampSeek(t: number): number {    let v: number = t < 0 ? 0 : t;
    // 留 1 秒余量，别让跳到最右端立刻触发播放结束（和点进度条一致）
    if (this.durTime > 1000 && v > this.durTime - 1000) {
      v = this.durTime - 1000;
    }
    return v;
  }

  /** 屏幕中间的实时预览：主行目标时间，副行偏移量 + 是否到边界 */
  private showSeekPreview(): void {
    const d: number = this.holdKey;
    if (d === 0) {
      return;
    }
    const atEdge: boolean = (d > 0 && this.durTime > 1000 && this.holdTarget >= this.durTime - 1000)
      || (d < 0 && this.holdTarget <= 0);
    this.seekPreviewMain = (d > 0 ? '» ' : '« ') + this.fmt(this.holdTarget);
    this.seekPreviewSub = (d > 0 ? '快进 +' : '快退 -')
      + this.fmt(Math.abs(this.holdTarget - this.holdBase))
      + (atEdge ? ' · 已到边界' : ' · 松手跳转');
    this.seekPreviewOn = true;
    // 长按时光标不动，控制条不能按 5 秒自动收起；每走一格重新计时
    if (this.uiVisible) {
      this.scheduleHide();
    }
  }

  private schedulePreviewHide(ms: number): void {
    if (this.previewHideTimer !== -1) {
      clearTimeout(this.previewHideTimer);
    }
    this.previewHideTimer = setTimeout(() => {
      this.previewHideTimer = -1;
      this.seekPreviewOn = false;
    }, ms) as number;
  }

  private hideSeekPreview(): void {
    if (this.previewHideTimer !== -1) {
      clearTimeout(this.previewHideTimer);
      this.previewHideTimer = -1;
    }
    this.seekPreviewOn = false;
  }

  // ---------------- 指针（遥控器光标）交互 ----------------

  /**
   * 点画面空白处：显隐控制层。
   * 三种来源（控制层空白、透明点击层、根容器）都可能触发同一次点击，用时间戳去重；
   * 点在按钮上的那次由 lastBtnTapTs 排除。
   */
  private onScreenTap(): void {
    const now = Date.now();
    if (now - this.lastBtnTapTs < 600) {
      return;
    }
    if (now - this.lastTapTs < 400) {
      return;
    }
    this.lastTapTs = now;
    // 菜单开着时点空白：只收菜单，控制条留着（否则用户还得再点一次才能重新打开菜单）
    if (this.menuOn) {
      this.closeMenu();
      return;
    }
    this.toggleUi();
    // 点画面后把焦点收回按键接收器，避免焦点跑掉导致遥控器失效
    try {
      focusControl.requestFocus('keySink');
    } catch (e) {
      // 忽略
    }
  }

  /** 按钮按下（onTouch Down 或 onMouse Press）：开始一次快进退判定 */
  private pressBegin(dir: number): void {
    if (this.isLive) {
      return;
    }
    // touch 与 mouse 事件在部分机型上会同时到达，只认第一次
    if (this.holdKey === dir) {
      return;
    }
    this.beginSeek(dir);
  }

  /** 按钮松开：短按跳一格，长按预览则跳到目标时间 */
  private pressEnd(): void {
    this.endSeek();
  }

  private changeSpeed(dir: number): void {
    if (this.isLive) {
      return;
    }
    const now = Date.now();
    // 过滤按键重复事件，避免一下跨好几档
    if (now - this.lastSpeedTs < 300) {
      return;
    }
    this.lastSpeedTs = now;
    let i = this.speedIdx + dir;
    if (i < 0) {
      i = SPEEDS.length - 1;
    }
    if (i >= SPEEDS.length) {
      i = 0;
    }
    this.speedIdx = i;
    this.applySpeed();
    this.showTip('倍速 ' + SPEEDS[this.speedIdx] + 'x');
  }

  private applySpeed(): void {
    const s = SPEEDS[this.speedIdx];
    if (this.mpvOn && this.mpv !== null) {
      this.mpv.setSpeed(s);
      return;
    }
    if (!this.player || !this.preparedReady) {
      // prepared 之前调 setSpeed 会抛 5400102，先记下来等 prepared 落地
      this.pendingSpeed = s;
      return;
    }
    let mode: media.PlaybackSpeed = media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    if (s === 1.25) {
      mode = media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    } else if (s === 1.75) {
      mode = media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    } else if (s === 2.0) {
      mode = media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    }
    try {
      this.player.setSpeed(mode);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'setSpeed failed: %{public}s', (e as Error).message);
    }
  }

  // ---------------- OK 键：短按显隐 / 长按暂停 ----------------

  private okDown(): void {
    if (this.okTimer !== -1) {
      return; // 长按过程中的重复事件
    }
    this.okLongFired = false;
    this.okTimer = setTimeout(() => {
      this.okTimer = -1;
      this.okLongFired = true;
      this.togglePlay();
    }, OK_LONG_MS) as number;
  }

  private okUp(): void {
    if (this.okTimer !== -1) {
      clearTimeout(this.okTimer);
      this.okTimer = -1;
      if (!this.okLongFired) {
        this.toggleUi();
      }
    }
    this.okLongFired = false;
  }

  // ---------------- 画面长按：播放 / 暂停 ----------------
  /**
   * 灵犀指向式遥控器在播放页收不到标准 KeyEvent：真机日志里连 OK 键的
   * `key xx DOWN/UP` 都一条没有，所以「长按 OK 暂停」在这台设备上永远触发不了。
   * 触摸事件反而是可靠的（快进按钮、进度条都靠它），改成：
   *   短按画面 = 显隐控制条（原行为）
   *   长按画面 500ms = 播放 / 暂停
   * handleKey 里的 OK 长按逻辑保留，换普通方向键遥控器仍然生效。
   */
  private screenTouchDown(): void {
    if (this.screenHoldTimer !== -1) {
      clearTimeout(this.screenHoldTimer);
    }
    this.screenLongFired = false;
    this.screenHoldTimer = setTimeout(() => {
      this.screenHoldTimer = -1;
      this.screenLongFired = true;
      this.togglePlay();
    }, SCREEN_LONG_MS) as number;
  }

  private screenTouchUp(): void {
    if (this.screenHoldTimer !== -1) {
      clearTimeout(this.screenHoldTimer);
      this.screenHoldTimer = -1;
      this.onScreenTap();   // 没到长按阈值：当作短按，显隐控制条
    }
    // 长按已经切换过播放状态：保持 fired，让随后到达的 onClick 自己复位并跳过
  }

  private screenTouchCancel(): void {
    if (this.screenHoldTimer !== -1) {
      clearTimeout(this.screenHoldTimer);
      this.screenHoldTimer = -1;
    }
    this.screenLongFired = false;
  }

  private saveProgress(): void {
    if (!this.isLive && this.ctx !== null && this.progId) {
      PlayProgress.save(this.ctx, this.progId, this.curTime).catch(() => {});
    }
  }

  private saveAndExit(): void {
    this.saveProgress();
    router.back();
  }

  aboutToDisappear(): void {
    this.saveProgress();
    PosterStore.resume();
    RatingStore.resume();
    this.clearWatchdog();
    this.clearTune();
    this.clearFreeze();
    this.gen++;
    // 离场就停掉后台下载，别让它在后台白跑流量
    LocalPrefetch.cancel();
    // 推送服务是临时开的，离场必须关，否则端口一直占着
    if (this.pushOpen || this.pushTimer !== -1) {
      this.stopSubPush();
    }
    // 退出时只丢弃未松手的预览，不要再跳一次
    this.cancelSeek();
    this.clearHide();
    if (this.tipTimer !== -1) {
      clearTimeout(this.tipTimer);
      this.tipTimer = -1;
    }
    if (this.okTimer !== -1) {
      clearTimeout(this.okTimer);
      this.okTimer = -1;
    }
    if (this.screenHoldTimer !== -1) {
      clearTimeout(this.screenHoldTimer);
      this.screenHoldTimer = -1;
    }
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.stopMpv();
    this.pendingMpvOn = false;
    this.mpvFailed = false;
    if (this.player) {
      this.player.release().catch(() => {});
      this.player = null;
    }
  }

  private fmt(ms: number): string {
    if (ms <= 0) {
      return '00:00';
    }
    const total = Math.floor(ms / 1000);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = total % 60;
    if (h > 0) {
      return h + ':' + (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
    }
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
  }

  private btnLabel(action: string): string {
    if (action === 'toggle') {
      return this.isPlaying ? '❚❚ 暂停' : '▶ 播放';
    }
    if (action === 'back') {
      return '« 60s';
    }
    if (action === 'fwd') {
      return '60s »';
    }
    if (action === 'speed') {
      return '倍速 ' + SPEEDS[this.speedIdx] + 'x';
    }
    if (action === 'line') {
      return '换线路 ' + this.lineNo + '/' + this.lineCount;
    }
    if (action === 'prev') {
      return '⏮ 上集';
    }
    if (action === 'next') {
      return '下集 ⏭';
    }
    if (action === 'size') {
      return this.actualSize ? '⛶ 全屏' : '▣ 实际 100%';
    }
    if (action === 'sub') {
      return '字幕';
    }
    if (action === 'aud') {
      return '音轨';
    }
    return '退出';
  }

  private doAction(action: string): void {
    // 光标点击后重新计时，避免手一动控制条就没了
    if (this.uiVisible) {
      this.scheduleHide();
    }
    if (action === 'back') {
      // 长按刚结束时会紧跟一个 onClick，这里抑制掉，否则会多跳一次
      if (Date.now() - this.lastSeekEndTs < 500) {
        return;
      }
      this.seekBy(-SEEK_BASE);
      this.showTip('快退 ' + Math.floor(SEEK_BASE / 1000) + ' 秒');
    } else if (action === 'fwd') {
      if (Date.now() - this.lastSeekEndTs < 500) {
        return;
      }
      this.seekBy(SEEK_BASE);
      this.showTip('快进 ' + Math.floor(SEEK_BASE / 1000) + ' 秒');
    } else if (action === 'restart') {
      this.doSeek(0);
      this.showTip('从头播放');
    } else if (action === 'subpush') {
      this.startSubPush();
    } else if (action === 'subdrop') {
      this.removeSubFile();
    } else if (action === 'toggle') {
      this.togglePlay();
    } else if (action === 'speed') {
      this.changeSpeed(1);
    } else if (action === 'sub') {
      this.toggleMenu('sub');
    } else if (action === 'aud') {
      this.toggleMenu('aud');
    } else if (action === 'line') {
      this.switchLine();
    } else if (action === 'prev') {
      this.switchEp(-1);
    } else if (action === 'next') {
      this.switchEp(1);
    } else if (action === 'size') {
      if (this.videoW <= 0 || this.videoH <= 0) {
        this.showTip('片源未提供分辨率，无法按实际大小播放');
        return;
      }
      this.actualSize = !this.actualSize;
      this.showTip(this.actualSize
        ? '实际大小 ' + this.videoW + '×' + this.videoH + '（1:1 像素）'
        : '适应屏幕');
      // 等一帧布局完成、surface 尺寸变了之后，再重设缩放类型让播放器按新 surface 重算
      setTimeout(() => {
        this.applyScaleMode();
      }, 80);
    } else if (action === 'exit') {
      this.saveAndExit();
    }
  }

  /**
   * 按钮组之间的留白。
   * Row 的 space 是统一值，没法只把某两处拉宽，所以放一个不可命中的占位撑开：
   * 实际间距 = 18 + 8 + 18 = 44vp，组内仍是 18vp。
   * 只敢留 8vp：电视是 4K/密度 3，即 1280vp 宽，8 个按钮本来就把这一行占得差不多满了。
   */
  @Builder
  gapBtn() {
    Row()
      .width(8)
      .height(1)
      .hitTestBehavior(HitTestMode.None)
  }

  private menuCheck(isSub: boolean, idx: number): string {
    // 「关闭/开启字幕」是开关动作行，文案本身已经说明当前状态，不显示勾
    if (isSub && idx < 0) {
      return '';
    }
    if (isSub && !this.subOn) {
      return '';
    }
    const cur: number = isSub ? this.curSub : this.curAud;
    return cur === idx ? '✓' : '';
  }

  /** 菜单里的动作行（不带勾选）：点了直接执行，用于「手机推送字幕」这类入口 */
  @Builder
  menuActRow(label: string, detail: string, hover: string, act: string) {
    Row() {
      Text('')
        .width(22)
      Text(label)
        .fontSize(16)
        .fontColor('#FFB37A')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (detail.length > 0) {
        Text(detail)
          .fontSize(12)
          .fontColor('#8a8a8a')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(0)
          .margin({ left: 10 })
      }
    }
    .width('100%')
    .height(46)
    .padding({ left: 10, right: 14 })
    .borderRadius(8)
    .backgroundColor(this.menuHover === hover ? '#33FFFFFF' : '#00000000')
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.menuHover = hover;
      } else if (this.menuHover === hover) {
        this.menuHover = '';
      }
    })
    .onClick(() => {
      this.doAction(act);
    })
    .onTouch((ev: TouchEvent) => {
      ev.stopPropagation();
    })
  }

  /**
   * 菜单里的一行轨道。
   * label / detail 是固定的轨道信息，按值传没问题；「勾选」这件事依赖 this.curSub，
   * 必须在 Builder 内部读状态，否则切完轨菜单里的勾不会动。
   */
  @Builder
  menuRow(isSub: boolean, idx: number, label: string, detail: string) {
    Row() {
      Text(this.menuCheck(isSub, idx))
        .width(22)
        .fontSize(16)
        .fontColor('#FF8A3D')
      // 「关闭字幕」那行是可切换的开关：文案在 Builder 里读 this.subOn，
      // 关了之后要变成「开启字幕」，否则点了永远只能再关一次，开不回来。
      Text(isSub && idx < 0 ? (this.subOn ? '关闭字幕' : '开启字幕') : label)
        .fontSize(16)
        .fontColor('#ffffff')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (detail.length > 0) {
        Text(detail)
          .fontSize(12)
          .fontColor('#8a8a8a')
          .margin({ left: 10 })
      }
    }
    .width('100%')
    .height(46)
    .padding({ left: 10, right: 14 })
    .borderRadius(8)
    .backgroundColor(this.menuHover === ((isSub ? 's' : 'a') + idx) ? '#33FFFFFF' : '#00000000')
    .onHover((isHover: boolean) => {
      const k: string = (isSub ? 's' : 'a') + idx;
      if (isHover) {
        this.menuHover = k;
      } else if (this.menuHover === k) {
        this.menuHover = '';
      }
    })
    .onClick(() => {
      this.pickTrack(isSub, idx, label);
    })
    .onTouch((ev: TouchEvent) => {
      // 拦住冒泡：否则点菜单会顺带把控制层收起
      ev.stopPropagation();
    })
  }

  /** 「从头播放」：靠系统符号画圆形箭头，比文字符号 ⟲ 在大屏上干净得多 */
  @Builder
  restartBtn() {
    Button() {
      Row() {
        SymbolGlyph($r('sys.symbol.arrow_counterclockwise'))
          .fontSize(19)
          .fontColor(['#ffffff'])
        Text('从头')
          .fontSize(17)
          .fontColor('#ffffff')
          .margin({ left: 7 })
      }
      .alignItems(VerticalAlign.Center)
    }
    .height(54)
    .padding({ left: 20, right: 20 })
    .borderRadius(27)
    .backgroundColor(this.hoverKey === 'restart' ? '#FF6B00' : '#66000000')
    .focusable(false)
    .onHover((isHover: boolean) => {
      if (isHover) {
        this.hoverKey = 'restart';
      } else if (this.hoverKey === 'restart') {
        this.hoverKey = '';
      }
    })
    .onClick(() => {
      this.lastBtnTapTs = Date.now();
      this.doAction('restart');
    })
    .onTouch((ev: TouchEvent) => {
      ev.stopPropagation();
    })
  }

  @Builder
  ctrlBtn(action: string, pad: number) {
    // 文字必须在 builder 内部读状态：@Builder 传参是按值传递，父状态变化不会重建，
    // 直接把 label 当参数传进来会一直显示旧的「▶ 播放」
    Button(this.btnLabel(action))
      .fontSize(17)
      .fontColor('#ffffff')
      // 光标指到哪个按钮就亮哪个
      .backgroundColor(this.hoverKey === action ? '#FF6B00' : '#66000000')
      .height(54)
      .padding({ left: pad, right: pad })
      .borderRadius(27)
      // 可见按钮不抢焦点：焦点统一由隐藏的「按键接收器」持有，
      // 否则方向键会被系统当成焦点导航，左右键就没法用来快进退
      .focusable(false)
      .onHover((isHover: boolean) => {
        if (isHover) {
          this.hoverKey = action;
        } else if (this.hoverKey === action) {
          this.hoverKey = '';
        }
      })
      .onClick((ev: ClickEvent) => {
        // ClickEvent 没有 stopPropagation，用时间戳让根容器的「点空白收起」忽略这次点击
        this.lastBtnTapTs = Date.now();
        this.doAction(action);
      })
      .onTouch((ev: TouchEvent) => {
        // 所有按钮都拦住冒泡：否则按得久一点会被控制层的「长按画面暂停」抢走
        ev.stopPropagation();
        if (action !== 'back' && action !== 'fwd') {
          return;
        }
        if (ev.type === TouchType.Down) {
          this.pressBegin(action === 'fwd' ? 1 : -1);
        } else if (ev.type === TouchType.Up) {
          this.pressEnd();
        } else if (ev.type === TouchType.Cancel) {
          this.cancelSeek();   // 手势被系统打断：丢弃预览，不跳转
        }
      })
      .onMouse((ev: MouseEvent) => {
        if (action !== 'back' && action !== 'fwd') {
          return;
        }
        if (ev.action === MouseAction.Press) {
          this.pressBegin(action === 'fwd' ? 1 : -1);
        } else if (ev.action === MouseAction.Release) {
          this.pressEnd();
        }
      })
  }

  build() {
    Stack() {
      XComponent({ id: 'video', type: XComponentType.SURFACE, controller: this.xcController })
        .onLoad((surfaceId) => {
          // 优先用控制器取；回调参数在部分机型上会是空串
          let sid: string = String(surfaceId ?? '');
          if (sid.length === 0) {
            sid = this.xcController.getXComponentSurfaceId();
          }
          this.surfaceId = sid;
          this.surfaceReady = sid.length > 0;
          if (this.pendingMpvOn && sid.length > 0) {
            this.pendingMpvOn = false;
            const pt: string = this.pendingMpvTarget;
            const phs: Record<string, string> | null = this.pendingMpvHeaders;
            const psm: number = this.pendingMpvStartMs;
            this.pendingMpvTarget = '';
            this.pendingMpvHeaders = null;
            if (this.startMpv(pt, phs, psm)) {
              return;
            }
            if (this.audioDeadCode.length > 0) {
              this.showAudioWarn(this.audioDeadCode);
            }
            this.initPlayer(pt);
            return;
          }
          this.attachSurfaceAndPrepare();
          if (this.player && this.preparedReady) {
            try {
              this.player.surfaceId = sid;
            } catch (e) {
              // 已在 prepare 前挂好了就忽略
            }
          }
          this.tryPlay();
        })
        .onDestroy(() => {})
        .focusable(false) // 别让画面表面抢走焦点，按键统一交给根容器处理
        // 实际大小：把 surface 缩到片源原始像素，SCALED_ASPECT 在比例相同时即 1:1 不缩放。
        // 必须用 px 字符串，vp 会被屏幕 density 乘一遍，就不是 100% 了。Stack 默认居中，四周露黑底。
        .width(this.actualSize && this.videoW > 0 ? this.videoW + 'px' : '100%')
        .height(this.actualSize && this.videoH > 0 ? this.videoH + 'px' : '100%')

      // 换线路/切集期间盖住最后一帧，避免黑屏；新画面 playing 后撤掉。
      // 不拦截点击，控制层的显隐/按钮照常工作。
      if (this.freezeFrame !== null) {
        Image(this.freezeFrame)
          .width(this.actualSize && this.videoW > 0 ? this.videoW + 'px' : '100%')
          .height(this.actualSize && this.videoH > 0 ? this.videoH + 'px' : '100%')
          .objectFit(ImageFit.ScaleDown)
          .focusable(false)
          .hitTestBehavior(HitTestMode.None)
      }

      // 全局控制层：片名 + 状态 + 进度条 + 按钮
      Column() {
        Row() {
          Text(this.title)
            .fontSize(20).fontColor('#ffffff')
            .textShadow({ radius: 4, color: '#000000' })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.isLive) {
            Text('直播').fontSize(14).fontColor('#ffffff')
              .backgroundColor('#FF3B30')
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(4)
          } else if (this.canSwitchEp()) {
            // 多集时把集数亮出来：控制条上「上集 / 下集」只在有剧集信息时才画，
            // 有了这个角标，一眼能看出当前片子到底有没有分集
            Text('第 ' + (this.epIdx + 1) + '/' + this.epCount + ' 集')
              .fontSize(13)
              .fontColor('#FFD9BC')
              .backgroundColor('#66000000')
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(4)
          }
          if (this.infoText().length > 0) {
            Text(this.infoText())
              .fontSize(14).fontColor('#e0e0e0')
              .textShadow({ radius: 4, color: '#000000' })
              .margin({ left: 16 })
          }
        }
        .width('100%')
        .padding(24)

        if (this.resolving) {
          Column() {
            LoadingProgress().width(50).height(50)
            Text('解析中…').fontColor('#ffffff').fontSize(16).margin({ top: 8 })
          }.margin({ bottom: 140 })
        } else if (this.errMsg) {
          Text(this.errMsg)
            .fontColor('#ff7777')
            .fontSize(15)
            .lineHeight(22)
            .maxLines(6)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .width('80%')
            .padding(14)
            .backgroundColor('#00000088')
            .borderRadius(8)
            .margin({ bottom: 140 })
        } else if (this.connecting && this.showConnecting) {
          // 连接中遮罩延时出现：主动换台时先留着上一帧，不整屏闪一下。
          // 这里以前会落到「已暂停」，看着像自己按错了。
          Column() {
            LoadingProgress().width(50).height(50)
            Text(this.fetchPct >= 0
              ? '正在缓存 ' + this.fetchPct + '%'
              : (this.isLive && this.lineCount > 1
                ? '连接中… 线路 ' + this.lineNo + '/' + this.lineCount
                : '连接中…'))
              .fontColor('#ffffff').fontSize(16).margin({ top: 10 })
            if (this.fetchPct < 0 && this.isLive && this.lineCount > 1) {
              Text('这条放不出来会自动试下一条')
                .fontColor('#bbbbbb').fontSize(13).margin({ top: 6 })
            }
          }.margin({ bottom: 140 })
        } else if (!this.isPlaying && !this.connecting) {
          // connecting 但遮罩还没到点：保持上一帧，别误显示「已暂停」
          Column() {
            Text('❚❚').fontSize(44).fontColor('#ffffff')
            Text('已暂停 · 点下方播放按钮继续').fontColor('#ffffff').fontSize(16)
              .margin({ top: 10 })
          }.margin({ bottom: 140 })
        } else {
          Blank()
        }

        if (!this.isLive) {
          Column() {
            Row() {
              Text(this.fmt(this.curTime)).fontColor('#ffffff').fontSize(14).width(70)
              // Progress 只是展示组件，不会响应点击；外面套一层可命中的 Stack 承担进度条交互
              Stack() {
                // 缓冲灰条：铺在播放进度下面，看出已经拉下来多少
                if (!this.isLive && this.durTime > 0) {
                  Progress({
                    value: Math.min(this.bufferedMs, this.durTime),
                    total: this.durTime,
                    type: ProgressType.Linear
                  })
                    .width('100%')
                    .height(8)
                    .color('#7A7A7A')
                    .backgroundColor('#333333')
                    .hitTestBehavior(HitTestMode.None)
                }
                Progress({
                  value: this.curTime,
                  total: this.durTime > 0 ? this.durTime : 1,
                  type: ProgressType.Linear
                })
                  .width('100%')
                  .height(8)
                  .color('#FF6B00')
                  // 透明轨道，露出下面那条缓冲灰条
                  .backgroundColor('#00000000')
                  // 让点击落到外层 Stack，坐标才是相对整条进度条的
                  .hitTestBehavior(HitTestMode.None)
              }
              // 轨道本身只有几 vp 高，光标很难点中；把命中区扩到 40vp
              .layoutWeight(1)
              .height(40)
              .margin({ left: 12, right: 12 })
              .backgroundColor('#01000000')
              .onAreaChange((_old: Area, area: Area) => {
                const w: number = Number(area.width);
                if (w > 0) {
                  this.barWidth = w;
                }
                const gx: number = Number(area.globalPosition.x);
                if (!Number.isNaN(gx)) {
                  this.barGlobalX = gx;
                }
              })
              .onClick((ev: ClickEvent) => {
                this.onBarTap(ev.x);
              })
              // 灵犀遥控器 OK 是鼠标点击，部分机型只发 touch / mouse 而不合成 click；
              // 三条路径都收，靠 onBarTap 里的 350ms 去重，不会重复 seek
              .onTouch((ev: TouchEvent) => {
                // 别让进度条上的长按冒泡上去被当成「长按画面暂停」
                ev.stopPropagation();
                if (ev.type === TouchType.Up) {
                  const pts = ev.changedTouches.length > 0 ? ev.changedTouches : ev.touches;
                  if (pts.length > 0) {
                    this.onBarTap(pts[0].x);
                  }
                }
              })
              .onMouse((ev: MouseEvent) => {
                if (ev.action === MouseAction.Release) {
                  this.onBarTap(ev.x);
                }
              })
              Text(this.fmt(this.durTime)).fontColor('#ffffff').fontSize(14).width(70)
              Text(SPEEDS[this.speedIdx] + 'x').fontColor('#FFD700').fontSize(14).margin({ left: 14 })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            // 按用途分组排：集数切换 → 快进退 → 播放/暂停 → 其它。
            // 组间留出更大的间距，遥控器光标扫过时不容易点错相邻的按钮。
            Row({ space: 18 }) {
              if (this.canSwitchEp()) {
                this.ctrlBtn('prev', 26)
                this.ctrlBtn('next', 26)
                this.gapBtn()
              }
              this.ctrlBtn('back', 26)
              this.ctrlBtn('fwd', 26)
              this.restartBtn()
              this.gapBtn()
              this.ctrlBtn('toggle', 26)
              this.gapBtn()
              this.ctrlBtn('speed', 26)
              // 字幕、音轨各一个按钮，各开各的菜单。字幕轨存在就一定出现「字幕」，
              // 不会再被音轨顶掉；音轨只有多条时才给（单音轨没得选）。
              // 两个字按钮 padding 收窄，保证 9~10 个按钮也不换行。
              if (this.hasSubs()) {
                this.ctrlBtn('sub', 18)
              }
              if (this.hasAuds()) {
                this.ctrlBtn('aud', 18)
              }
              this.ctrlBtn('exit', 26)
            }
            .margin({ top: 16 })

            Text('长按画面 暂停/继续 · 点画面 显隐控制条 · 点按钮或进度条跳转')
              .fontSize(14).fontColor('#e8e8e8').margin({ top: 12 })
          }
          .width('100%').padding(24).backgroundColor('#000000D9')
        } else {
          Row({ space: 18 }) {
            this.ctrlBtn('toggle', 26)
            if (this.lineCount > 1) {
              this.ctrlBtn('line', 26)
            }
            this.ctrlBtn('exit', 26)
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .padding(16)
          .backgroundColor('#000000D9')
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.SpaceBetween)
      .opacity(this.uiVisible ? 1 : 0)
      // 不加 opacity 动画：4K 大屏上 180ms 的渐隐实际会拖到 1 秒多，
      // 期间按钮半透明很脏，直接硬切更干脆
      // 关键：隐藏时也必须保持可命中（不要把 hitTestBehavior 设成 None），
      // 否则点画面唤不回控制条——它是显隐切换的唯一入口。
      // #01000000 只是让透明区域参与命中测试，肉眼不可见。
      .backgroundColor('#01000000')
      .hitTestBehavior(HitTestMode.Default)
      .onClick(() => {
        // 长按画面已经切换过播放状态，这里别再显隐一次
        if (this.screenLongFired) {
          this.screenLongFired = false;
          return;
        }
        this.onScreenTap();
      })
      // 画面短按显隐 / 长按播放暂停。用 touch 而不是 OK 键：
      // 灵犀遥控器的 KeyEvent 到不了播放页，触摸事件才是这台设备上可靠的输入源。
      .onTouch((ev: TouchEvent) => {
        if (ev.type === TouchType.Down) {
          this.screenTouchDown();
        } else if (ev.type === TouchType.Up) {
          this.screenTouchUp();
        } else if (ev.type === TouchType.Cancel) {
          this.screenTouchCancel();
        }
      })


      // 字幕 / 音轨选择菜单：贴右下角、浮在控制条上方。
      // 点哪个按钮就开哪一栏，标题跟着变，两栏不再挤在同一个菜单里。
      // 外层铺满但 hitTestBehavior=None，点菜单外面能穿透到「点画面」那层，
      // 由 onScreenTap 把菜单收起；菜单本体自己吃点击。
      if (this.menuOn) {
        Column() {
          Column() {
            Text(this.menuMode === 'aud' ? '音轨' : '字幕')
              .fontSize(13).fontColor('#8a8a8a')
              .width('100%')
              .padding({ left: 14, top: 10, bottom: 4 })
            Scroll() {
              Column() {
                if (this.menuMode === 'aud') {
                  ForEach(this.audTracks, (t: TrackItem) => {
                    this.menuRow(false, t.idx, t.label, t.detail)
                  }, (t: TrackItem) => 'aud' + t.idx)
                } else {
                  // 已挂外挂字幕时，入口拆成「卸载」和「更换」两行：
                  // 文件名不写在按钮里——那看起来像个可选的字幕条目，没人会想到点它是卸载。
                  // 卸载按钮直接写明后果（恢复片源字幕）。
                  if (this.subFile.length > 0) {
                    this.menuActRow('卸载外挂字幕', '恢复片源字幕', 'spdrop', 'subdrop')
                    this.menuActRow('更换字幕文件', '手机扫码上传', 'sp', 'subpush')
                  } else {
                    this.menuActRow('手机推送字幕', '手机扫码上传', 'sp', 'subpush')
                  }
                  this.menuRow(true, -1, '关闭字幕', '')
                  // 挂了外挂字幕后画面由自绘层独占，切引擎内置轨看不到效果，
                  // 这种时候别把内置轨摆成点了没反应的死选项。
                  if (this.subFile.length === 0) {
                    ForEach(this.subTracks, (t: TrackItem) => {
                      this.menuRow(true, t.idx, t.label, t.detail)
                    }, (t: TrackItem) => 'sub' + t.idx)
                  }
                }
              }
              .width('100%')
              .padding({ left: 6, right: 6, top: 2, bottom: 8 })
            }
            .width('100%')
            .constraintSize({ maxHeight: 480 })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.None)
          }
          .width(400)
          .backgroundColor('#E6000000')
          .borderRadius(14)
          .border({ width: 1, color: '#33FFFFFF' })
          .clip(true)
          .hitTestBehavior(HitTestMode.Default)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .alignItems(HorizontalAlign.End)
        .padding({ right: 40, bottom: 120 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 手机推送字幕：电视这边只负责把地址摆出来（二维码 + 明文），
      // 手机扫码打开上传页，选完文件就挂上，不用在电视上打字。
      if (this.pushOpen) {
        Column() {
          Stack({ alignContent: Alignment.TopEnd }) {
            Column() {
              Text('手机推送字幕')
                .fontSize(20)
                .fontColor('#ffffff')
                .padding({ left: 44, right: 44 })
              Text(this.pushMsg)
                .fontSize(14)
                .fontColor('#9b9ba3')
                .textAlign(TextAlign.Center)
                .margin({ top: 10 })
              if (this.pushUrl.length > 0) {
                Column() {
                  QrView({ content: this.pushUrl, box: 240 })
                }
                .margin({ top: 18 })
                .padding(12)
                .backgroundColor('#ffffff')
                .borderRadius(12)

                Text(this.pushUrl)
                  .fontSize(15)
                  .fontColor('#FFB37A')
                  .margin({ top: 14 })
                Text('手机与电视要在同一个 Wi-Fi')
                  .fontSize(13)
                  .fontColor('#8a8a8a')
                  .margin({ top: 6 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Center)

            // 关闭按钮放右上角：这个浮层常和画面字幕、底部提示叠在一起，
            // 原来的底部按钮会被字幕压住，点不到。
            Column() {
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(17)
                .fontColor(['#ffffff'])
            }
            .width(40)
            .height(40)
            .borderRadius(20)
            .backgroundColor('#33FFFFFF')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .hitTestBehavior(HitTestMode.Default)
            .onClick(() => {
              this.lastBtnTapTs = Date.now();
              this.stopSubPush();
            })
            .onTouch((ev: TouchEvent) => {
              ev.stopPropagation();
            })
          }
          .width(400)
          .padding(28)
          .backgroundColor('#F0000000')
          .borderRadius(18)
          .border({ width: 1, color: '#33FFFFFF' })
          .hitTestBehavior(HitTestMode.Default)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor('#55000000')
      }

      // 音轨编码提示：只在整片没有一条本机可解的音轨时出现，15 秒后自隐
      if (this.audioWarn.length > 0) {
        Column() {
          Text(this.audioWarn)
            .fontSize(17)
            .fontColor('#FFD3A8')
            .maxLines(2)
            .textAlign(TextAlign.Center)
            .padding({ left: 18, right: 18, top: 9, bottom: 10 })
            .backgroundColor('#E61A0D03')
            .borderRadius(10)
            .border({ width: 1, color: '#66FF8A3D' })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Start)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 36 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 字幕层：贴着画面底部居中。控制条弹出时上移，避免被进度条压住。
      // 不吃事件（hitTestBehavior None），点画面照样能唤出控制条。
      if (this.subText.length > 0) {
        Column() {
          Text(this.subText)
            .fontSize(32)
            .fontColor('#FFFFFF')
            .fontWeight(FontWeight.Medium)
            .textAlign(TextAlign.Center)
            // 双行字幕（ASS 的 \N）以前被 maxLines(1) 截掉，末尾还会补一个省略号
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(44)
            .padding({ left: 18, right: 18, top: 6, bottom: 8 })
            .backgroundColor('#80000000')
            .borderRadius(8)
            .textShadow({ radius: 8, color: '#E6000000', offsetX: 0, offsetY: 2 })
            .constraintSize({ maxWidth: '82%' })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .alignItems(HorizontalAlign.Center)
        // 控制条可见时要让开两行：进度条在 570vp 一线上，字幕底边得压到它上面；
        // 控制条收起时贴回画面下方，别顶着一大块空白
        .padding({ bottom: this.uiVisible ? 176 : 64 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 快进/倍速的即时反馈，控制栏隐藏时也能看到
      if (this.tipText.length > 0) {
        Column() {
          Text(this.tipText)
            .fontSize(20)
            .fontColor('#ffffff')
            .padding({ left: 22, right: 22, top: 12, bottom: 12 })
            .backgroundColor('#CC000000')
            .borderRadius(10)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Start)
        .alignItems(HorizontalAlign.Center)
        // 放在偏上位置：底部是字幕区，提示压上去会挡字幕
        .padding({ top: 240 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 长按快进退：屏幕中间实时显示目标时间，期间不 seek，松手才跳一次
      if (this.seekPreviewOn) {
        Column({ space: 8 }) {
          Text(this.seekPreviewMain)
            .fontSize(52)
            .fontWeight(FontWeight.Bold)
            .fontColor('#ffffff')
          if (this.seekPreviewSub.length > 0) {
            Text(this.seekPreviewSub)
              .fontSize(19)
              .fontColor('#FFC48A')
          }
        }
        .padding({ left: 46, right: 46, top: 22, bottom: 22 })
        .backgroundColor('#D9000000')
        .borderRadius(18)
        .hitTestBehavior(HitTestMode.None)
      }

      // 隐藏的「按键接收器」：遥控器按键只会派发给真正的焦点节点，
      // 只给根 Stack 设 focusable/defaultFocus 是收不到的（实测键次恒为 0）。
      // 这里放一个 1x1 的 Button 拿住焦点，onKeyEvent 返回 false 让事件冒泡到根容器。
      Button('')
        .id('keySink')
        .width(1)
        .height(1)
        .opacity(0.01)
        .position({ x: 0, y: 0 })
        .focusable(true)
        .defaultFocus(true)
        .focusOnTouch(false)
        .onKeyEvent((e: KeyEvent) => {
          // 必须在这里直接处理并消费：Button 对 OK 有默认 click 行为，
          // 返回 false 会被它吃掉，事件冒泡不到根容器，OK 就等于没反应
          return this.handleKey(e);
        })

      // 隐藏的无头 WebView：只在「原始地址是个播放页」时用——那种页面要靠自己的
      // JS 去请求流地址，纯 HTTP 抓 HTML 是抓不到的。解析完会导航到 about:blank 停掉。
      SniffWeb()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
    // 指向式遥控器不需要焦点，但保留 focusable + onKeyEvent：
    // 换成带方向键的普通遥控器时按键逻辑可以立刻生效
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .defaultFocus(true)
    .id('playerRoot')
    .onAppear(() => {
      this.grabFocus(300);
      this.grabFocus(1200);
    })
    // 显隐的唯一入口是上面那层全屏透明点击层：
    // 控制层和根容器都不挂 onClick，否则一次点击会被切换两次（一开一关等于没反应）
    .onKeyEvent((e: KeyEvent) => {
      return this.handleKey(e);
    })
    // 光标一动就重新计时，让控制条不会在用户操作中途消失
    .onMouse((e: MouseEvent) => {
      if (this.uiVisible && e.action === MouseAction.Move) {
        this.scheduleHide();
      }
    })
  }

  private grabFocus(delay: number): void {
    setTimeout(() => {
      try {
        // 焦点固定交给隐藏的按键接收器，方向键才能稳定冒泡到 handleKey
        let ok: boolean = focusControl.requestFocus('keySink');
        if (!ok) {
          ok = focusControl.requestFocus('playerRoot');
        }
        hilog.info(DOMAIN, TAG, 'requestFocus -> %{public}s', String(ok));
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'requestFocus throw: %{public}s', (err as Error).message);
      }
    }, delay);
  }

  private handleKey(e: KeyEvent): boolean {
    const code: number = e.keyCode;
    const down: boolean = e.type === KeyType.Down;
    hilog.info(DOMAIN, TAG, 'key %{public}d %{public}s', code, down ? 'DOWN' : 'UP');

      if (code === KeyCode.KEYCODE_DPAD_LEFT || code === KeyCode.KEYCODE_DPAD_RIGHT) {
        if (down) {
          this.beginSeek(code === KeyCode.KEYCODE_DPAD_RIGHT ? 1 : -1);
        } else {
          this.endSeek();
        }
        return true;
      }
      if (code === KeyCode.KEYCODE_DPAD_CENTER || code === KeyCode.KEYCODE_ENTER
        || code === KeyCode.KEYCODE_NUMPAD_ENTER) {
        if (down) {
          this.okDown();
        } else {
          this.okUp();
        }
        return true;
      }
      if (code === KeyCode.KEYCODE_DPAD_UP) {
        if (down) {
          this.changeSpeed(1);
        }
        return true;
      }
      if (code === KeyCode.KEYCODE_DPAD_DOWN) {
        if (down) {
          this.changeSpeed(-1);
        }
        return true;
      }
      if (code === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE || code === KeyCode.KEYCODE_MEDIA_PLAY
        || code === KeyCode.KEYCODE_MEDIA_PAUSE || code === KeyCode.KEYCODE_PLAYPAUSE) {
        if (down) {
          this.togglePlay();
        }
        return true;
      }
      if (code === KeyCode.KEYCODE_BACK) {
        if (down) {
          // 菜单开着时返回键先收菜单，不要直接退出播放
          if (this.menuOn) {
            this.closeMenu();
            return true;
          }
          this.saveAndExit();
        }
        return true;
      }
    return false;
  }
}
