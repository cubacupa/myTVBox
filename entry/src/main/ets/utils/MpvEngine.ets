import mpv from 'libtvboxmpv.so';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBoxMpv';

/**
 * libmpv 播放内核的 ArkTS 包装（双引擎兜底用）。
 *
 * 只在片源音轨是本机 AVPlayer 解不了的（E-AC3 / DTS / TrueHD）时才启用：
 * 画面直接画进播放页现有的 XComponent surface，音频由 libmpv（FFmpeg + OHAudio）
 * 解出并输出，音画同一个主时钟。
 */
export class MpvEngine {
  private alive: boolean = false;

  /** 建 mpv 实例并绑定 surface；成功后 mpv 就绪，可以去 load */
  start(sid: string, w: number, h: number): boolean {
    this.destroy();
    let r: number = -1;
    try {
      r = mpv.init();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'init threw: %{public}s', (e as Error).message);
      return false;
    }
    if (r !== 0) {
      hilog.error(DOMAIN, TAG, 'init failed rc=%{public}d', r);
      return false;
    }
    try {
      r = mpv.attach(sid, w, h);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'attach threw: %{public}s', (e as Error).message);
      mpv.destroy();
      return false;
    }
    if (r !== 0) {
      hilog.error(DOMAIN, TAG, 'attach failed rc=%{public}d sid=%{public}s', r, sid);
      mpv.destroy();
      return false;
    }
    this.alive = true;
    hilog.info(DOMAIN, TAG, 'mpv ready sid=%{public}s %{public}dx%{public}d', sid, w, h);
    return true;
  }

  setOption(name: string, value: string): void {
    if (!this.alive) {
      return;
    }
    mpv.setOption(name, value);
  }

  /** headers 为空对象表示直接请求 */
  load(url: string, headers: Record<string, string> | null): void {
    if (!this.alive) {
      return;
    }
    let hs: string = '';
    if (headers !== null) {
      const keys: string[] = Object.keys(headers);
      for (let i = 0; i < keys.length; i++) {
        const k: string = keys[i];
        const v: string = headers[k];
        if (k.length > 0 && v.length > 0) {
          hs += k + ': ' + v + '\n';
        }
      }
    }
    mpv.load(url, hs);
  }

  pause(paused: boolean): void {
    if (this.alive) {
      mpv.pause(paused);
    }
  }

  /** 绝对跳转（毫秒） */
  seek(ms: number): void {
    if (this.alive) {
      mpv.seek(ms / 1000);
    }
  }

  setSpeed(speed: number): void {
    if (this.alive) {
      mpv.setOption('speed', speed.toFixed(2));
    }
  }

  timePosMs(): number {
    if (!this.alive) {
      return 0;
    }
    const v: number = mpv.getNumber('time-pos');
    return Number.isFinite(v) && v > 0 ? Math.round(v * 1000) : 0;
  }

  durationMs(): number {
    if (!this.alive) {
      return 0;
    }
    const v: number = mpv.getNumber('duration');
    return Number.isFinite(v) && v > 0 ? Math.round(v * 1000) : 0;
  }

  isEof(): boolean {
    if (!this.alive) {
      return false;
    }
    const v: number = mpv.getNumber('eof-reached');
    return Number.isFinite(v) && v > 0.5;
  }

  endReason(): number {
    if (!this.alive) {
      return -1;
    }
    return mpv.endReason();
  }

  prop(name: string): string {
    if (!this.alive) {
      return '';
    }
    try {
      return mpv.getString(name);
    } catch (e) {
      return '';
    }
  }

  destroy(): void {
    if (!this.alive) {
      // 可能上次 init 半路失败；兜底再清一次
      try {
        mpv.destroy();
      } catch (e) {
      }
      return;
    }
    this.alive = false;
    try {
      mpv.destroy();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'destroy threw: %{public}s', (e as Error).message);
    }
  }
}
