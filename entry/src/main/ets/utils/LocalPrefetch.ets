import { http } from '@kit.NetworkKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PlayHeaders } from './PlayHeaders';

/**
 * 直链 mp4 的本地预取。
 *
 * 起因：天翼云这类签名直链的 CDN 对**同一个签名地址的请求次数**有硬限制
 * （实测 60 秒窗口内十几次，超出就 403，等一分钟才恢复；但一次请求要 45MB 完全正常，
 * 均速 3.4MB/s）。AVPlayer 是按小块 Range 边播边取的，一分钟能发十几二十次，
 * 播到一两分钟必然撞上限流 → 拿不到数据 → 每帧报 stream is unsupported → 5411006。
 *
 * 所以直链不走播放器自己的取流：App 用少数几次大块请求把整集拉到本地，
 * 播放器只读本地文件。130MB 的片子 6 次请求就下完，离限流阈值很远，
 * 而且本地文件拖动进度条是秒响应。
 *
 * 起播不等整集：首块下完（约 30MB，够播一分半）就交给播放器，剩下的后台继续。
 */

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBoxPrefetch';

/**
 * 首块：下完这块就起播。
 * 这个值不能太小。本地文件是「先按总长度撑开、未下载区全零」的稀疏文件，
 * 播放器一旦读到零区就把「读不动」当成文件结束（实测首块 10MB 时，
 * 播到第 17 秒直接报 completed，而片子有 21.8 分钟）。
 * AVPlayer 的 preferredBufferDuration 设的是 20 秒，码率 1.96MB/s，
 * 也就是它要预读约 40MB —— 起播缓冲必须 ≥ 预读量才安全，否则必踩零区。
 */
const BOOT_BYTES: number = 40 * 1024 * 1024;
/** 首块分几趟拉：每趟一个请求，进度条才有变化（请求数多一个也远不到限流阈值） */
const BOOT_STEP: number = 10 * 1024 * 1024;
/**
 * 首趟探测只拉这么多：够看清头 4 字节（HLS 清单 / MKV / MP4）就行。
 * 原来第一趟就拉 10MB，慢速网盘（实测 260KB/s）要白等 38 秒才发现
 * 拿来的是 m3u8 清单，纯属浪费。
 */
const PROBE_BYTES: number = 512 * 1024;
/** 后续每块：块越大请求次数越少，越不容易撞 CDN 的请求次数限制 */
const CHUNK_BYTES: number = 24 * 1024 * 1024;
/**
 * 文件尾块。非 faststart 封装的 mp4 把 moov（容器索引）压在文件末尾
 * （典型：ftyp + free + 巨大 mdat + moov），不下这一块播放器就解析不了容器，
 * 报 5400106 CONTAINER_ERR unsupport container format type。8MB 覆盖常见 moov。
 */
const TAIL_BYTES: number = 8 * 1024 * 1024;
/** 缓存目录最多留几个文件 */
const KEEP_FILES: number = 2;
/**
 * 大跨度跳转时，起跳点要往目标前面再退这么多。
 * 播放器 seek 用的是 SEEK_PREV_SYNC（回退到前一个关键帧），4K 片源两个关键帧之间
 * 可能有十几 MB；起跳点正好落在目标上就会读不到那个关键帧。
 */
const SEEK_MARGIN: number = 20 * 1024 * 1024;
/**
 * 跳转窗口在目标之后要盖住这么多：播放器 seek 落地后要预读十几秒，
 * 4K 片源码率约 2MB/s，40MB ≈ 20 秒播放量，够预读 + 后台续填追上。
 * 原来给 64MB，窗口总量 84MB，实测要等十几秒才起播；缩到 40MB 后总量 60MB。
 */
const JUMP_AHEAD: number = 40 * 1024 * 1024;
/** 单块失败后的重试次数（CDN 限流时等窗口过去再要） */
const CHUNK_RETRY: number = 4;

class PrefetchTask {
  url: string = '';
  path: string = '';
  /** 尾块起始偏移与长度，-1 表示没拉尾块（moov 在文件头部或文件太小） */
  tailStart: number = -1;
  tailLen: number = 0;
  /** 文件总字节数，0 表示还没问出来 */
  total: number = 0;
  /** 已连续下载到的位置（「可读区间」的上界）；跳转过之后不再是「从 0 起」 */
  done: number = 0;
  /** 可读区间的下界：0 或上次跳转的起点。seek 落在 [floor, done] 里才是现成的 */
  floor: number = 0;
  /** 下载代次：跳转会 +1，让还在飞的顺序下载收尾时别写 done */
  gen: number = 0;
  cancelled: boolean = false;
  fd: number = -1;
  failed: boolean = false;
}

export class LocalPrefetch {
  private static task: PrefetchTask | null = null;

  /** 这条地址能不能预取：http(s) 且不是分片/流式容器 */
  static canPrefetch(url: string): boolean {
    if (url.length === 0) {
      return false;
    }
    const lower: string = url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return false;
    }
    // 只看路径部分：query 里常带 .mp4 之类的参数名，别被它带跑；
    // 也兼容上游把 ? 写成 & 的脏地址（.m3u8&t=hls）
    let cut: number = lower.length;
    const cutQ: number = lower.indexOf('?');
    const cutA: number = lower.indexOf('&');
    if (cutQ >= 0 && cutQ < cut) {
      cut = cutQ;
    }
    if (cutA >= 0 && cutA < cut) {
      cut = cutA;
    }
    const base: string = lower.substring(0, cut);
    // 分片流由播放器自己按需取，不归这里管
    if (base.endsWith('.m3u8') || base.endsWith('.m3u') || base.endsWith('.flv')
      || base.endsWith('.ts') || base.endsWith('.mpd')) {
      return false;
    }
    return true;
  }

  /** 首块下载完成、可以起播时返回本地路径；失败抛异常，调用方回落到网络直连 */
  static async begin(context: common.Context, url: string,
    onBoot: (done: number, total: number) => void): Promise<string> {
    LocalPrefetch.cancel();
    const t: PrefetchTask = new PrefetchTask();
    t.url = url;
    LocalPrefetch.task = t;

    const dir: string = context.filesDir + '/prefetch';
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mkdir failed: %{public}s', (e as Error).message);
    }
    // 缓存文件名只按「去掉查询参数」的地址算：网盘的签名（sign / X-Amz-* / token）
    // 每次取流都会变，用完整 URL 当键的话同一集每次进来都是新文件、从零重下。
    t.path = dir + '/' + LocalPrefetch.hashOf(url.split('?')[0]) + '.mp4';
    // 同一集看过一遍就直读，不再发请求
    if (LocalPrefetch.isComplete(t.path)) {
      const size: number = fs.statSync(t.path).size;
      t.total = size;
      t.done = size;
      hilog.info(DOMAIN, TAG, 'cache hit, %{public}d bytes', size);
      // 老版本缓存（含设备上已下完的那份）里 hev1 没改过，这里补一刀；
      // 已经是 hvc1 的话 findAscii 找不到 hev1，直接跳过。
      if (size > TAIL_BYTES * 2) {
        t.fd = fs.openSync(t.path, fs.OpenMode.READ_WRITE).fd;
        t.tailStart = size - TAIL_BYTES;
        t.tailLen = TAIL_BYTES;
        LocalPrefetch.patchHevcTag(t);
        LocalPrefetch.closeFd(t);
        t.tailStart = -1;
        t.tailLen = 0;
      }
      onBoot(size, size);
      return t.path;
    }

    // 不再单独探测：直接拉第一块，总长度从它的 Content-Range 里读。
    // HEAD 在这条链路上被拒（403），maxRedirects: 0 又会直接抛「重定向次数超限」，
    // 两条路都不通，只有带 Range 的 GET 是稳的。

    // fd 要先开好：首块在 pull 里就直接写盘，不留一份 30MB 的内存副本
    t.fd = fs.openSync(t.path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC).fd;

    const head: number = await LocalPrefetch.pull(t, 0, PROBE_BYTES);
    if (t.cancelled) {
      LocalPrefetch.closeFd(t);
      throw new Error('cancelled');
    }
    if (head <= 0) {
      LocalPrefetch.closeFd(t);
      LocalPrefetch.task = null;
      throw new Error('range not supported');
    }
    // 有些地址从字符串上看不出是 HLS（后缀被站点改写、或者 302 到一个清单）：
    // 首块落地后验一眼头 4 字节，是 #EXT 文本清单就立刻放弃，把地址交回播放器。
    // 否则会拿一个几 KB 的清单当视频，还白等几十秒重试。
    if (LocalPrefetch.isPlaylist(t)) {
      LocalPrefetch.closeFd(t);
      LocalPrefetch.dropFile(t.path);
      LocalPrefetch.task = null;
      throw new Error('hls playlist, not a video file');
    }
    // MKV（EBML）没有 moov，但它的 **Cues（时间索引）通常压在文件末尾**。
    // 之前这里写着「MKV 尾块没用」，直接跳过——结果 4K MKV 的 Cues 从来没下过，
    // 播放器读不到索引，大跨度 seek 只能线性扫描，一撞到未下载的零区就放弃回 0，
    // 表现就是「跳几分钟跳不动 / 跳完从头开始播」。
    const matroska: boolean = LocalPrefetch.isMatroska(t);
    if (t.total <= 0) {
      // 服务器没给 Content-Range：这一块就是全部，或者根本不知道有多长
      t.total = head;
    }
    if (t.total > head) {
      // 按总长度把文件撑到位，播放器 stat 到的就是完整大小；
      // 未下载区域是全零，正常顺序播放永远到不了那里（下载比播放快得多）
      fs.writeSync(t.fd, new ArrayBuffer(1), { offset: t.total - 1 });
    }

    // 首块剩下的部分分趟拉，进度条才有东西可显示
    let first: number = head;
    const bootCap: number = Math.min(BOOT_BYTES, t.total);
    while (first < bootCap && !t.cancelled) {
      const want: number = Math.min(BOOT_STEP, bootCap - first);
      const got: number = await LocalPrefetch.pull(t, first, want);
      if (got <= 0) {
        break;
      }
      first += got;
      onBoot(first, t.total);
    }
    if (t.cancelled) {
      LocalPrefetch.closeFd(t);
      throw new Error('cancelled');
    }

    // 尾块放在首块之后：mp4 的 moov、MKV 的 Cues 都在文件末尾，
    // 不下这块的话 mp4 报 5400106 CONTAINER_ERR，MKV 则是 seek 跳不动、跳完回 0。
    // 但要放在起播之后——慢速网盘上 8MB 能等半分钟，不能让它拖住起播。
    if (t.total > TAIL_BYTES * 2) {
      const tailStart: number = t.total - TAIL_BYTES;
      const tailGot: number = await LocalPrefetch.pull(t, tailStart, TAIL_BYTES);
      if (tailGot > 0) {
        t.tailStart = tailStart;
        t.tailLen = tailGot;
        hilog.info(DOMAIN, TAG, 'tail ready at %{public}d (%{public}d bytes, %{public}s)',
          tailStart, tailGot, matroska ? 'cues' : 'moov');
        // hev1 → hvc1：某些播放器只认 hvc1，否则报 5400106 不支持的容器
        if (!matroska) {
          LocalPrefetch.patchHevcTag(t);
        }
      } else {
        hilog.warn(DOMAIN, TAG, 'tail chunk failed, index may be missing');
      }
    }

    if (first <= 0) {
      LocalPrefetch.closeFd(t);
      throw new Error('first chunk failed');
    }
    t.done = first;
    if (t.done >= t.total) {
      // 整部就在首块里，直接当完成处理
      LocalPrefetch.markDone(t);
      LocalPrefetch.closeFd(t);
      return t.path;
    }
    onBoot(t.done, t.total);
    // 剩下的后台接着拉，不挡起播
    LocalPrefetch.rest(t).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'background fill stopped: %{public}s', e.message);
    });
    return t.path;
  }

  /** 已下载到的字节位置（seek 判断用） */
  static readyByte(): number {
    return LocalPrefetch.task === null ? 0 : LocalPrefetch.task.done;
  }

  static totalByte(): number {
    return LocalPrefetch.task === null ? 0 : LocalPrefetch.task.total;
  }

  static isActive(): boolean {
    return LocalPrefetch.task !== null && !LocalPrefetch.task.cancelled;
  }

  /**
   * 续播/跳转前要往后留够的预读量。
   * AVPlayer 的 preferredBufferDuration 是 20 秒，4K 片源码率约 2MB/s，
   * 也就是它一落地就要往后读约 40MB。只判「这个字节已经下载」不够：
   * 目标落在已下载区的尾部时，播两三秒就撞进全零的未下载区，画面直接冻住
   * （实测续播 18.8s、首块 40MB 下完，跳到 21.4s 卡死）。
   */
  static readonly lookahead: number = 40 * 1024 * 1024;

  /**
   * [pos, pos+ahead) 这一段是不是都已经落地。
   * ahead = 0 时退化成「这个字节在不在」。
   */
  static covers(pos: number, ahead: number = 0): boolean {
    const t: PrefetchTask | null = LocalPrefetch.task;
    if (t === null || t.total <= 0) {
      return true;
    }
    if (pos < t.floor) {
      return false;
    }
    const end: number = Math.min(t.total, pos + ahead);
    if (end <= t.done) {
      return true;
    }
    if (t.tailLen > 0) {
      const tailEnd: number = t.tailStart + t.tailLen;
      // 目标整个落在尾块里，或者区间正好收在文件尾且尾块已到位
      if (pos >= t.tailStart && end <= tailEnd) {
        return true;
      }
      if (end >= tailEnd && end <= t.done) {
        return true;
      }
    }
    return false;
  }

  /**
   * 跳到还没下载的位置。
   *
   * 顺序预取是从 0 往后填的，跳到一分钟以外根本追不上——等顺序下载追到目标
   * 要几分钟，等于「跳不动」。这里改成：放弃当前顺序进度，直接对目标偏移发
   * Range 请求，把「目标前 SEEK_MARGIN + 目标后 JUMP_AHEAD」这一窗拉下来，
   * 然后从窗口尾部继续顺序填。文件是稀疏的，中间没下的那段就是个洞，
   * 用户往回跳时再跳一次填上就行。
   *
   * 返回 true 表示窗口已落地，可以放心 seek。
   */
  static async jumpTo(byte: number): Promise<boolean> {
    const t: PrefetchTask | null = LocalPrefetch.task;
    if (t === null || t.cancelled || t.total <= 0) {
      return false;
    }
    const target: number = Math.max(0, Math.min(byte, t.total - 1));
    if (LocalPrefetch.covers(target, LocalPrefetch.lookahead)) {
      return true;
    }
    const start: number = Math.max(0, target - SEEK_MARGIN);
    const end: number = Math.min(t.total, target + JUMP_AHEAD);
    // 让还在飞的顺序下载收尾后自己退出，别再改 done
    t.gen++;
    const gen: number = t.gen;
    if (t.fd < 0) {
      try {
        t.fd = fs.openSync(t.path, fs.OpenMode.READ_WRITE).fd;
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'jump open failed: %{public}s', (e as Error).message);
        return false;
      }
    }
    hilog.info(DOMAIN, TAG, 'jump to %{public}d (window %{public}d-%{public}d)',
      target, start, end);
    let got: number = 0;
    while (start + got < end && !t.cancelled && gen === t.gen) {
      const want: number = Math.min(CHUNK_BYTES, end - start - got);
      const g: number = await LocalPrefetch.pull(t, start + got, want);
      if (gen !== t.gen) {
        // 又被别的跳转接管了，这一窗作废
        return false;
      }
      if (g <= 0) {
        break;
      }
      got += g;
      hilog.info(DOMAIN, TAG, 'jump filled %{public}d / %{public}d', start + got, end);
    }
    if (got <= 0) {
      hilog.error(DOMAIN, TAG, 'jump window failed at %{public}d', start);
      return false;
    }
    t.floor = start;
    t.done = start + got;
    // 窗口够了就先播，剩下的从窗口尾部接着顺序填
    LocalPrefetch.rest(t).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'background fill stopped: %{public}s', e.message);
    });
    return true;
  }

  static cancel(): void {
    const t: PrefetchTask | null = LocalPrefetch.task;
    if (t !== null) {
      t.cancelled = true;
      LocalPrefetch.closeFd(t);
    }
    LocalPrefetch.task = null;
  }

  // ---------------- 内部 ----------------

  private static closeFd(t: PrefetchTask): void {
    if (t.fd >= 0) {
      try {
        fs.closeSync(t.fd);
      } catch (e) {
        // 已关闭
      }
      t.fd = -1;
    }
  }

  /** 顺序把剩余部分拉完 */
  private static async rest(t: PrefetchTask): Promise<void> {
    // 尾块已经单独下好（t.tailStart 之后），中间的正文只需填到 tailStart 就够；
    // 再填一遍尾块既费流量，还会把改好的 hvc1 tag 覆盖回去。
    const fillEnd: number = t.tailStart > 0 ? t.tailStart : t.total;
    // 跳转会 +gen：这一轮在飞的那次请求回来时不能再改 done（那一片已经不是它的了）
    const gen: number = t.gen;
    let guard: number = 0;
    while (!t.cancelled && t.done < fillEnd && guard < 400) {
      if (gen !== t.gen) {
        return;
      }
      guard++;
      const want: number = Math.min(CHUNK_BYTES, fillEnd - t.done);
      const got: number = await LocalPrefetch.pull(t, t.done, want);
      if (gen !== t.gen) {
        return;
      }
      if (t.cancelled) {
        break;
      }
      if (got <= 0) {
        t.failed = true;
        throw new Error('chunk stalled at ' + t.done);
      }
      t.done += got;
      hilog.info(DOMAIN, TAG, 'filled %{public}d / %{public}d', t.done, t.total);
    }
    if (gen !== t.gen) {
      return;
    }
    if (t.tailStart > 0 && t.done >= fillEnd) {
      // 尾块已有数据：done 直接算到文件末尾，seek 到尾部的判断才不会误等
      t.done = t.total;
    }
    LocalPrefetch.closeFd(t);
    // 跳转过的文件中间有洞（[0, floor) 没下），别盖「已下完」的章，
    // 否则下次进来直接读这份稀疏文件，片头全是零
    if (t.done >= t.total && t.floor <= 0) {
      hilog.info(DOMAIN, TAG, 'prefetch complete');
      LocalPrefetch.markDone(t);
      LocalPrefetch.prune(t.path, KEEP_FILES);
    }
  }

  /** 头 4 字节是不是 "#EXT"：是就说明拉回来的是 HLS 文本清单，不是视频 */
  private static isPlaylist(t: PrefetchTask): boolean {
    if (t.fd < 0) {
      return false;
    }
    try {
      const b: ArrayBuffer = new ArrayBuffer(8);
      const n: number = fs.readSync(t.fd, b, { offset: 0, length: 8 });
      if (n < 4) {
        return false;
      }
      const v: Uint8Array = new Uint8Array(b);
      return v[0] === 0x23 && v[1] === 0x45 && v[2] === 0x58 && v[3] === 0x54;
    } catch (e) {
      return false;
    }
  }

  /** 头 4 字节是 EBML 魔数（1A 45 DF A3）：MKV / WebM，没有 moov，不需要尾块 */
  private static isMatroska(t: PrefetchTask): boolean {
    if (t.fd < 0) {
      return false;
    }
    try {
      const b: ArrayBuffer = new ArrayBuffer(4);
      const n: number = fs.readSync(t.fd, b, { offset: 0, length: 4 });
      if (n < 4) {
        return false;
      }
      const v: Uint8Array = new Uint8Array(b);
      return v[0] === 0x1a && v[1] === 0x45 && v[2] === 0xdf && v[3] === 0xa3;
    } catch (e) {
      return false;
    }
  }

  /** 作废的缓存文件要删掉，否则下次还会被当成半成品接着下 */
  private static dropFile(path: string): void {
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'drop failed: %{public}s', (e as Error).message);
    }
  }

  /** 收尾标记：下次同一集直接读本地，不再发请求 */
  private static markDone(t: PrefetchTask): void {
    try {
      const ok: fs.File = fs.openSync(t.path + '.ok',
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(ok);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'touch ok failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 把 stsd 里的 hev1 改成 hvc1。
   *
   * hev1 / hvc1 都是 HEVC，但参数集放法不同：hvc1 要求 VPS/SPS/PPS 全写在
   * sample entry 的 hvcC 里，hev1 允许随帧携带。部分播放器（含本机实测的
   * AVPlayer）只认 hvc1，遇到 hev1 直接报 5400106 unsupport container format type。
   * 这个文件的 hvcC 里三个参数集齐全，改成 hvc1 是语义等价的。
   *
   * 只改尾块内存里的那 4 个字节再写回，不动别处。
   */
  private static patchHevcTag(t: PrefetchTask): void {
    if (t.tailStart < 0 || t.tailLen <= 0 || t.fd < 0) {
      return;
    }
    try {
      const buf: ArrayBuffer = new ArrayBuffer(t.tailLen);
      const n: number = fs.readSync(t.fd, buf, { offset: t.tailStart, length: t.tailLen });
      if (n <= 0) {
        return;
      }
      const v: Uint8Array = new Uint8Array(buf);
      // 从 moov 里找 stsd → 第一个 sample entry 的 4 字节类型
      const moovAt: number = LocalPrefetch.findAscii(v, 'moov', 0, n);
      if (moovAt < 0) {
        return;
      }
      const stsdAt: number = LocalPrefetch.findAscii(v, 'stsd', moovAt, n);
      if (stsdAt < 0) {
        return;
      }
      const hevAt: number = LocalPrefetch.findAscii(v, 'hev1', stsdAt, n);
      if (hevAt < 0) {
        return;
      }
      // 只认紧跟在 stsd 之后的第一个 entry（后面还可能跟 mp4a 音轨，无需动）
      v[hevAt] = 0x68;      // h
      v[hevAt + 1] = 0x76;  // v
      v[hevAt + 2] = 0x63;  // c
      v[hevAt + 3] = 0x31;  // 1
      fs.writeSync(t.fd, buf, { offset: t.tailStart, length: n });
      hilog.info(DOMAIN, TAG, 'patch hev1 -> hvc1 at %{public}d', t.tailStart + hevAt);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'patch tag failed: %{public}s', (e as Error).message);
    }
  }

  /** 在字节数组的 [from, to) 里找 4 字节 ASCII 标记，返回相对偏移 */
  private static findAscii(v: Uint8Array, tag: string, from: number, to: number): number {
    const c0: number = tag.charCodeAt(0);
    const c1: number = tag.charCodeAt(1);
    const c2: number = tag.charCodeAt(2);
    const c3: number = tag.charCodeAt(3);
    const end: number = Math.min(to, v.length) - 4;
    for (let i = Math.max(0, from); i <= end; i++) {
      if (v[i] === c0 && v[i + 1] === c1 && v[i + 2] === c2 && v[i + 3] === c3) {
        return i;
      }
    }
    return -1;
  }

  /**
   * 取一段并写盘，返回实际拿到的字节数。
   */
  private static async pull(t: PrefetchTask, start: number, want: number): Promise<number> {
    let lastErr: string = '';
    for (let attempt = 0; attempt <= CHUNK_RETRY; attempt++) {
      if (t.cancelled) {
        return 0;
      }
      if (attempt > 0) {
        // CDN 限流是按时间窗口放开的，退避比立刻重试有用
        const wait: number = 3000 * attempt;
        hilog.warn(DOMAIN, TAG, 'retry %{public}d after %{public}dms (%{public}s)',
          attempt, wait, lastErr);
        await new Promise<void>((r: () => void) => {
          setTimeout(r, wait);
        });
        if (t.cancelled) {
          return 0;
        }
      }
      const req: http.HttpRequest = http.createHttp();
      try {
        const end: number = start + want - 1;
        const hdr: Record<string, string> = { 'Range': 'bytes=' + start + '-' + end };
        // 网盘直链认 UA / Cookie / Referer，缺一个就是 403，跟限流长得一样
        const extra: Record<string, string> | null = PlayHeaders.get(t.url);
        if (extra !== null) {
          const keys: string[] = Object.keys(extra);
          for (const k of keys) {
            hdr[k] = extra[k];
          }
        }
        const opt: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          header: hdr,
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          usingCache: false,
          connectTimeout: 20000,
          readTimeout: 150000
        };
        const resp: http.HttpResponse = await req.request(t.url, opt);
        if (resp.responseCode !== 206 && resp.responseCode !== 200) {
          lastErr = 'HTTP ' + resp.responseCode;
          // 地址本身就不存在（404/410）：重试再多次也一样，早点交回播放器，
          // 别让用户对着棋盘格等一分半。403 是限流，必须重试。
          if (resp.responseCode === 404 || resp.responseCode === 410) {
            break;
          }
          continue;
        }
        const buf: ArrayBuffer = resp.result as ArrayBuffer;
        if (buf === undefined || buf === null || buf.byteLength === 0) {
          lastErr = 'empty body';
          continue;
        }
        if (resp.responseCode === 200 && start > 0) {
          // 服务器把 Range 忽略了，回来的可能是整个文件，不能按偏移写
          lastErr = 'range ignored at ' + start;
          continue;
        }
        if (t.total <= 0) {
          // 总长度只信 Content-Range（206 时的 Content-Length 是这一块的，不是全长）
          const cr: string = LocalPrefetch.headerOf(resp, 'content-range');
          let got: number = 0;
          if (cr.length > 0) {
            const slash: number = cr.lastIndexOf('/');
            if (slash > 0) {
              got = parseInt(cr.substring(slash + 1), 10);
            }
          } else if (resp.responseCode === 200) {
            got = parseInt(LocalPrefetch.headerOf(resp, 'content-length'), 10);
          }
          if (!isNaN(got) && got > 0) {
            t.total = got;
          }
        }
        if (t.fd >= 0) {
          const room: number = t.total > 0 ? t.total - start : buf.byteLength;
          const use: number = Math.min(buf.byteLength, room);
          fs.writeSync(t.fd, buf, { offset: start, length: use });
          return use;
        }
        return buf.byteLength;
      } catch (e) {
        lastErr = (e as Error).message;
      } finally {
        req.destroy();
      }
    }
    hilog.error(DOMAIN, TAG, 'pull failed at %{public}d: %{public}s', start, lastErr);
    return 0;
  }

  /** 总长度：Content-Range 的 /total 优先，其次 Content-Length 与 URL 里的 x-amz-FSIZE */
  private static totalOf(resp: http.HttpResponse, url: string): number {
    const cr: string = LocalPrefetch.headerOf(resp, 'content-range');
    if (cr.length > 0) {
      const slash: number = cr.lastIndexOf('/');
      if (slash > 0) {
        const n: number = parseInt(cr.substring(slash + 1), 10);
        if (!isNaN(n) && n > 0) {
          return n;
        }
      }
    }
    const cl: number = parseInt(LocalPrefetch.headerOf(resp, 'content-length'), 10);
    if (!isNaN(cl) && cl > 0) {
      return cl;
    }
    const m: string[] = url.split('x-amz-FSIZE=');
    if (m.length > 1) {
      const n: number = parseInt(m[1].split('&')[0], 10);
      if (!isNaN(n) && n > 0) {
        return n;
      }
    }
    return 0;
  }

  /** 头字段大小写不统一，统一小写比较 */
  private static headerOf(resp: http.HttpResponse, name: string): string {
    const h: Record<string, string> = resp.header as Record<string, string>;
    if (h === undefined || h === null) {
      return '';
    }
    const keys: string[] = Object.keys(h);
    for (let i = 0; i < keys.length; i++) {
      if (keys[i].toLowerCase() === name) {
        return h[keys[i]];
      }
    }
    return '';
  }

  /** 上次已经下完整了就直接播本地 */
  private static isComplete(path: string): boolean {
    try {
      if (!fs.accessSync(path)) {
        return false;
      }
      const st: fs.Stat = fs.statSync(path);
      if (st.size <= 0) {
        return false;
      }
      // 收尾标记：下完时写一个 .ok 文件，避免把下了一半的当成完整的
      return fs.accessSync(path + '.ok');
    } catch (e) {
      return false;
    }
  }

  /** 只留最近 KEEP_FILES 个缓存文件 */
  private static prune(keepPath: string, keep: number): void {
    try {
      const dir: string = keepPath.substring(0, keepPath.lastIndexOf('/'));
      const names: string[] = fs.listFileSync(dir);
      const files: string[] = [];
      for (let i = 0; i < names.length; i++) {
        if (names[i].endsWith('.mp4')) {
          files.push(names[i]);
        }
      }
      if (files.length <= keep) {
        return;
      }
      const pathOf: (n: string) => string = (n: string) => dir + '/' + n;
      files.sort((a: string, b: string) => {
        const ta: number = fs.statSync(pathOf(a)).mtime;
        const tb: number = fs.statSync(pathOf(b)).mtime;
        return ta - tb;
      });
      const drop: number = files.length - keep;
      for (let i = 0; i < drop; i++) {
        const p: string = pathOf(files[i]);
        if (p === keepPath) {
          continue;
        }
        fs.unlinkSync(p);
        if (fs.accessSync(p + '.ok')) {
          fs.unlinkSync(p + '.ok');
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'prune failed: %{public}s', (e as Error).message);
    }
  }

  /** 文件名用地址的短哈希：签名地址老变，但同一集内容相同，按地址区分够用 */
  private static hashOf(s: string): string {
    let h: number = 5381;
    for (let i = 0; i < s.length; i++) {
      h = (h * 33 + s.charCodeAt(i)) | 0;
    }
    const a: number = h >>> 0;
    return 'v' + a.toString(16);
  }
}
