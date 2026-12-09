import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { media } from '@kit.MediaKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HttpUtil } from './HttpUtil';

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBoxSub';

/**
 * 外挂字幕：选文件 / 下载 / 挂到播放器。
 *
 * 系统只提供 addSubtitleFromFd / addSubtitleFromUrl，且都要求视频已经用 fdSrc 加载
 * （我们播的正是本地预取文件，条件天然满足）。挂上之后引擎照旧抛 subtitleUpdate，
 * 播放页那套自己画字幕的链路不用改。
 */
export class SubFetch {
  /** 字幕文件只认这几种后缀，别的引擎也解不了 */
  static readonly EXTS: string[] = ['srt', 'ass', 'ssa', 'vtt'];

  static dir(ctx: common.UIAbilityContext): string {
    const d: string = ctx.filesDir + '/subs';
    try {
      if (!fs.accessSync(d)) {
        fs.mkdirSync(d);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mkdir subs failed: %{public}s', (e as Error).message);
    }
    return d;
  }

  /** 这一片已保存的外挂字幕路径；没有返回空串 */
  static cached(ctx: common.UIAbilityContext, key: string): string {
    const d: string = SubFetch.dir(ctx);
    for (let i = 0; i < SubFetch.EXTS.length; i++) {
      const p: string = d + '/' + key + '.' + SubFetch.EXTS[i];
      try {
        if (fs.accessSync(p)) {
          return p;
        }
      } catch (e) {
        // 不存在就试下一个后缀
      }
    }
    return '';
  }

  static remove(ctx: common.UIAbilityContext, key: string): void {
    const d: string = SubFetch.dir(ctx);
    for (let i = 0; i < SubFetch.EXTS.length; i++) {
      const p: string = d + '/' + key + '.' + SubFetch.EXTS[i];
      try {
        if (fs.accessSync(p)) {
          fs.unlinkSync(p);
        }
      } catch (e) {
        // 忽略
      }
    }
  }

  /**
   * 把手机推上来的字节存成这一片的字幕文件（同名旧文件先删，避免多个后缀互相打架）。
   * 返回沙箱路径，后缀不认识返回空串。
   */
  static saveBytes(ctx: common.UIAbilityContext, key: string, fileName: string,
    data: ArrayBuffer): string {
    const ext: string = SubFetch.extOf(fileName);
    if (ext.length === 0) {
      return '';
    }
    SubFetch.remove(ctx, key);
    const dest: string = SubFetch.dir(ctx) + '/' + key + '.' + ext;
    let f: fs.File | null = null;
    try {
      f = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, data);
      return dest;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'save sub failed: %{public}s', (e as Error).message);
      return '';
    } finally {
      if (f !== null) {
        try {
          fs.closeSync(f);
        } catch (e) {
          // 已经关了
        }
      }
    }
  }

  /**
   * 弹系统文件选择器。返回已复制进沙箱的路径，取消或失败返回空串。
   * 电视上不一定有文件管理器 UI，调用方要能接受「弹不出来」。
   */
  static async pick(ctx: common.UIAbilityContext, key: string): Promise<string> {
    const opt = new picker.DocumentSelectOptions();
    opt.maxSelectNumber = 1;
    opt.fileSuffixFilters = ['字幕文件|.srt,.ass,.ssa,.vtt'];
    const dvp = new picker.DocumentViewPicker(ctx);
    let uris: string[] = [];
    try {
      uris = await dvp.select(opt);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'picker failed: %{public}s', (e as Error).message);
      return '';
    }
    if (uris.length === 0) {
      return '';
    }
    const uri: string = uris[0];
    const ext: string = SubFetch.extOf(uri);
    if (ext.length === 0) {
      return '';
    }
    const dest: string = SubFetch.dir(ctx) + '/' + key + '.' + ext;
    try {
      const src: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      fs.copyFileSync(src.fd, dest);
      fs.closeSync(src);
      return dest;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'copy sub failed: %{public}s', (e as Error).message);
      return '';
    }
  }

  /**
   * 从地址取字幕：http(s) 直接下，file:// 与 /开头的绝对路径按本地文件复制。
   * 返回沙箱内路径，失败返回空串。
   */
  static async fromUrl(ctx: common.UIAbilityContext, key: string, url: string): Promise<string> {
    let u: string = url.trim();
    if (u.length === 0) {
      return '';
    }
    const ext: string = SubFetch.extOf(u);
    if (ext.length === 0) {
      return '';
    }
    const dest: string = SubFetch.dir(ctx) + '/' + key + '.' + ext;
    if (u.indexOf('http://') === 0 || u.indexOf('https://') === 0) {
      // 字幕站大多要 Referer，抓不到就直接按裸地址再试一次
      let n: number = 0;
      try {
        n = await HttpUtil.downloadTo(u, '', '', dest);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'download sub failed: %{public}s', (e as Error).message);
      }
      if (n > 0) {
        return dest;
      }
      const n2: number = await HttpUtil.downloadTo(u, u, '', dest);
      return n2 > 0 ? dest : '';
    }
    let src: string = u;
    if (src.indexOf('file://') === 0) {
      src = src.substring(7);
    }
    try {
      const f: fs.File = fs.openSync(src, fs.OpenMode.READ_ONLY);
      fs.copyFileSync(f.fd, dest);
      fs.closeSync(f);
      return dest;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'copy local sub failed: %{public}s', (e as Error).message);
      return '';
    }
  }

  /**
   * 把字幕文件挂到播放器上。返回空串表示成功，否则是给用户看的原因。
   * 调用前播放器必须已经设过 fdSrc（prepared 之后都可以）。
   */
  static async attach(p: media.AVPlayer, path: string): Promise<string> {
    let f: fs.File | null = null;
    try {
      f = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const size: number = fs.statSync(path).size;
      await p.addSubtitleFromFd(f.fd, 0, size);
      hilog.info(DOMAIN, TAG, 'subtitle attached: %{public}s (%{public}d bytes)', path, size);
      return '';
    } catch (e) {
      const be = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'attach failed: %{public}s / %{public}d', be.message, be.code);
      return be.code === undefined ? '这个字幕文件读不了' : '这个字幕挂不上（' + be.code + '）';
    } finally {
      // fd 交给引擎自己持有，这里不能关
      if (f === null) {
        hilog.warn(DOMAIN, TAG, 'open sub returned null');
      }
    }
  }

  /** 路径里的后缀（小写、只允许 EXTS 里的），不是就返回空串 */
  static extOf(path: string): string {
    const q: number = path.indexOf('?');
    const s: string = q >= 0 ? path.substring(0, q) : path;
    const dot: number = s.lastIndexOf('.');
    if (dot < 0) {
      return '';
    }
    const e: string = s.substring(dot + 1).toLowerCase();
    for (let i = 0; i < SubFetch.EXTS.length; i++) {
      if (SubFetch.EXTS[i] === e) {
        return e;
      }
    }
    return '';
  }
}
