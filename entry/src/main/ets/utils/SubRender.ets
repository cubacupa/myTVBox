import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBoxSub';

/**
 * 自绘外挂字幕：把 srt / vtt / ass 解析成一条条带时间轴的文本，由播放页按
 * currentTime 取当前该显示的那条，画在自己的字幕层上。
 *
 * 为什么不等引擎的 addSubtitleFromFd：MateTV 上实测引擎既不把外挂字幕加进
 * getTrackDescription()，subtitleUpdate 也继续推片源内置轨，selectTrack 无从下手。
 * 自己读文件画，跟引擎轨道完全解耦，挂上立即可见，关掉/移除也立即消失。
 */

/** 一条字幕 */
export interface SubCue {
  start: number; // 毫秒
  end: number;   // 毫秒
  text: string;
}

export class SubRender {
  /** 读文件并解析。返回 0 条 = 不支持的格式或空文件 */
  static parse(path: string): SubCue[] {
    let raw: string = '';
    try {
      raw = fs.readTextSync(path);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'read sub failed: %{public}s', (e as Error).message);
      return [];
    }
    // 去掉 UTF-8 BOM，否则第一条序号解析不出来
    if (raw.length > 0 && raw.charCodeAt(0) === 0xFEFF) {
      raw = raw.substring(1);
    }
    const lower: string = path.toLowerCase();
    let cues: SubCue[] = [];
    if (lower.endsWith('.ass') || lower.endsWith('.ssa')) {
      cues = SubRender.parseAss(raw);
    } else {
      cues = SubRender.parseSrt(raw);
    }
    hilog.info(DOMAIN, TAG, 'sub parsed: %{public}d cues from %{public}s', cues.length, path);
    return cues;
  }

  /** srt / vtt：序号行 + "00:00:01,000 --> 00:00:03,000" + 文本（可多行），空行分隔 */
  private static parseSrt(raw: string): SubCue[] {
    const out: SubCue[] = [];
    const lines: string[] = raw.split(/\r?\n/);
    let i: number = 0;
    while (i < lines.length) {
      // 跳空行
      if (lines[i].trim().length === 0) {
        i++;
        continue;
      }
      // 找时间轴行（也容忍前面没有序号行，vtt 常见）
      let ti: number = i;
      let start: number = -1;
      let end: number = -1;
      for (let k = i; k < Math.min(i + 4, lines.length); k++) {
        const t: number[] = SubRender.timeRange(lines[k]);
        if (t.length === 2) {
          start = t[0];
          end = t[1];
          ti = k;
          break;
        }
      }
      if (start < 0) {
        i++;
        continue;
      }
      i = ti + 1;
      const buf: string[] = [];
      while (i < lines.length && lines[i].trim().length > 0) {
        buf.push(lines[i].trim());
        i++;
      }
      const text: string = SubRender.clean(buf.join(' '));
      if (text.length > 0 && end > start) {
        out.push({ start: start, end: end, text: text });
      }
    }
    return out;
  }

  /** ass / ssa：Dialogue: 9,0:00:01.00,0:00:03.00,Default,,0,0,0,,文本 */
  private static parseAss(raw: string): SubCue[] {
    const out: SubCue[] = [];
    const lines: string[] = raw.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      const line: string = lines[i];
      if (!line.startsWith('Dialogue:')) {
        continue;
      }
      // comma 可能在文本里，按前 9 个字段切
      const parts: string[] = SubRender.splitAss(line.substring(9), 9);
      if (parts.length < 10) {
        continue;
      }
      const start: number = SubRender.assTime(parts[1]);
      const end: number = SubRender.assTime(parts[2]);
      const text: string = SubRender.clean(parts[9]);
      if (text.length > 0 && end > start) {
        out.push({ start: start, end: end, text: text });
      }
    }
    return out;
  }

  /** 按逗号切前 n 个字段，剩下的全部并回最后一个（文本里可能有逗号） */
  private static splitAss(s: string, n: number): string[] {
    const out: string[] = [];
    let from: number = 0;
    for (let i = 0; i < s.length && out.length < n; i++) {
      if (s.charAt(i) === ',') {
        out.push(s.substring(from, i));
        from = i + 1;
      }
    }
    out.push(s.substring(from));
    return out;
  }

  /** 解析 "0:00:01.00" / "0:01:02.345" */
  private static assTime(s: string): number {
    const p: string[] = s.trim().split(':');
    if (p.length < 3) {
      return -1;
    }
    const h: number = Number(p[0]);
    const m: number = Number(p[1]);
    const sec: number = Number(p[2]);
    if (!isFinite(h) || !isFinite(m) || !isFinite(sec)) {
      return -1;
    }
    return Math.round((h * 3600 + m * 60 + sec) * 1000);
  }

  /** 解析时间轴行，返回 [start, end] 毫秒，失败返回空 */
  private static timeRange(line: string): number[] {
    const at: number = line.indexOf('-->');
    if (at < 0) {
      return [];
    }
    const a: number = SubRender.stamp(line.substring(0, at).trim());
    const b: number = SubRender.stamp(line.substring(at + 3).trim().split(' ')[0]);
    if (a < 0 || b < 0) {
      return [];
    }
    return [a, b];
  }

  /** "00:00:01,000" / "00:00:01.000" / "0:01:02.3" → 毫秒 */
  private static stamp(s: string): number {
    const p: string[] = s.split(':');
    if (p.length < 2) {
      return -1;
    }
    const h: number = p.length >= 3 ? Number(p[0]) : 0;
    const m: number = p.length >= 3 ? Number(p[1]) : Number(p[0]);
    const secPart: string = p[p.length - 1].replace(',', '.');
    const sec: number = Number(secPart);
    if (!isFinite(h) || !isFinite(m) || !isFinite(sec)) {
      return -1;
    }
    return Math.round((h * 3600 + m * 60 + sec) * 1000);
  }

  /** 去样式标签、ASS 换行符，压缩空白 */
  private static clean(s: string): string {
    let t: string = s;
    // ASS 内联样式 {\an8}{\i1} 之类
    while (true) {
      const a: number = t.indexOf('{');
      if (a < 0) {
        break;
      }
      const b: number = t.indexOf('}', a);
      if (b < 0) {
        break;
      }
      t = t.substring(0, a) + t.substring(b + 1);
    }
    t = t.replace(/\\N/g, ' ').replace(/\\n/g, ' ').replace(/\\h/g, ' ');
    t = t.replace(/<[^>]*>/g, ''); // vtt 的 <c> <v> 标签
    t = t.replace(/\s+/g, ' ').trim();
    return t;
  }

  /** 取当前时间该显示的文本；没有就返回空串 */
  static pick(cues: SubCue[], ms: number): string {
    for (let i = 0; i < cues.length; i++) {
      const c: SubCue = cues[i];
      if (ms >= c.start && ms < c.end) {
        return c.text;
      }
      if (c.start > ms) {
        break; // 按时间排好序，后面的不用看了
      }
    }
    return '';
  }
}
