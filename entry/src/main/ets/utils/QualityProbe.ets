import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SiteApi } from './SiteApi';
import { SiteCfg } from '../model/TvBoxModels';
import { VodItem, VodEpisode, VodDetail } from '../model/VodItem';

/**
 * 简化版画质探测：只读 m3u8 文本里的档位声明，不下分片、不解码。
 *
 * 卡片右上角的 4K 原来靠片名/备注/分类里的文字猜，"4K电影"分区其实全是 1080p，
 * 这里改成真去拉一次 m3u8 看 #EXT-X-STREAM-INF:RESOLUTION。拿不到就返回 '?'，
 * 卡片退回文字猜测并加问号，不把没证实的东西说成 4K。
 *
 * 边界：
 * - 只看苹果CMS 接口站（type=1）；规则站要跑网页，探一次太贵。
 * - 每批最多 12 条、3 并发。详情接口 + m3u8 各一次，别把源站打爆。
 * - 多集时只看第一集和最后一集，取最大值：醉影4K 的 HD/4K 是同一线路的两集，
 *   只取第一集会永远显示 1080P。
 * - 结果只在内存里，成功 24 小时、测不出 2 分钟；进程重启重新探。
 */

interface QEntry {
  label: string;
  at: number;
  ok: boolean;
}

interface QTask {
  site: SiteCfg;
  id: string;
  key: string;
  cb: (key: string, label: string) => void;
}

const MAX_PREFIX: number = 64 * 1024;
const OK_TTL: number = 24 * 60 * 60 * 1000;
const FAIL_TTL: number = 2 * 60 * 1000;
const BATCH_LIMIT: number = 12;
const CONCURRENCY: number = 3;
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';

export class QualityProbe {
  private static cache: Map<string, QEntry> = new Map<string, QEntry>();
  private static busy: Set<string> = new Set<string>();
  private static queue: QTask[] = [];
  private static active: number = 0;

  static keyOf(siteKey: string, vodId: string): string {
    return siteKey + ':' + vodId;
  }

  /** 读缓存；过期条目在这里就淘汰，写入路径不会顺带清理 */
  static cached(siteKey: string, vodId: string): string {
    const key: string = QualityProbe.keyOf(siteKey, vodId);
    const e: QEntry | undefined = QualityProbe.cache.get(key);
    if (e === undefined) {
      return '';
    }
    const ttl: number = e.ok ? OK_TTL : FAIL_TTL;
    if (Date.now() - e.at > ttl) {
      QualityProbe.cache.delete(key);
      return '';
    }
    return e.label;
  }

  /** 按站点分组投递，聚合搜索里每个结果的 site_key 不同 */
  static enqueueGroups(sites: SiteCfg[], items: VodItem[],
    cb: (key: string, label: string) => void): void {
    for (const site of sites) {
      if (site.type !== 1) {
        continue;
      }
      const list: VodItem[] = [];
      for (const it of items) {
        const k: string = it.site_key ? it.site_key : '';
        if (k === site.key) {
          list.push(it);
        }
      }
      QualityProbe.enqueue(site, list, cb);
    }
  }

  static enqueue(site: SiteCfg, items: VodItem[],
    cb: (key: string, label: string) => void): void {
    if (site.type !== 1 || site.api.length === 0) {
      return;
    }
    let added: number = 0;
    for (const it of items) {
      if (added >= BATCH_LIMIT) {
        break;
      }
      const id: string = String(it.vod_id);
      if (id.length === 0 || id === '0') {
        continue;
      }
      const key: string = QualityProbe.keyOf(site.key, id);
      if (QualityProbe.cache.has(key) || QualityProbe.busy.has(key)) {
        continue;
      }
      QualityProbe.busy.add(key);
      QualityProbe.queue.push({ site: site, id: id, key: key, cb: cb });
      added++;
    }
    if (added > 0) {
      hilog.info(0x0001, 'TVBOX_QUALITY', 'enqueue %{public}d, queue %{public}d',
        added, QualityProbe.queue.length);
      QualityProbe.pump();
    }
  }

  private static pump(): void {
    while (QualityProbe.active < CONCURRENCY && QualityProbe.queue.length > 0) {
      const t: QTask | undefined = QualityProbe.queue.shift();
      if (t === undefined) {
        break;
      }
      QualityProbe.active++;
      QualityProbe.run(t).then(() => {
        QualityProbe.active--;
        QualityProbe.pump();
      });
    }
  }

  private static async run(t: QTask): Promise<void> {
    let label: string = '?';
    let ok: boolean = false;
    try {
      const h: number = await QualityProbe.probeHeight(t.site, t.id);
      if (h > 0) {
        label = QualityProbe.labelOf(h);
        ok = true;
      }
    } catch (e) {
      label = '?';
    }
    QualityProbe.cache.set(t.key, { label: label, at: Date.now(), ok: ok });
    QualityProbe.busy.delete(t.key);
    hilog.info(0x0001, 'TVBOX_QUALITY', '%{public}s -> %{public}s', t.key, label);
    t.cb(t.key, label);
  }

  private static async probeHeight(site: SiteCfg, id: string): Promise<number> {
    const d: VodDetail | null = await SiteApi.getDetail(site, id);
    if (d === null) {
      return 0;
    }
    const lines = SiteApi.parseLines(d);
    let eps: VodEpisode[] = [];
    for (const line of lines) {
      if (line.episodes.length > 0) {
        eps = line.episodes;
        break;
      }
    }
    const urls: string[] = [];
    for (const e of eps) {
      if (/\.m3u8([?#]|$)/i.test(e.url)) {
        urls.push(e.url);
      }
    }
    if (urls.length === 0) {
      return 0;
    }
    const targets: string[] = urls.length > 1
      ? [urls[0], urls[urls.length - 1]]
      : [urls[0]];
    let best: number = 0;
    for (const u of targets) {
      const text: string = await QualityProbe.getTextPrefix(u, site.api);
      const h: number = QualityProbe.bestHeight(text);
      if (h > best) {
        best = h;
      }
    }
    return best;
  }

  /** 只拉前 64KB。Range 被忽略时源站会回全量，拿回来也只解析前缀 */
  private static getTextPrefix(url: string, refererBase: string): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      const req = http.createHttp();
      const header: Record<string, string> = {
        'User-Agent': UA,
        'Accept': '*/*',
        'Range': 'bytes=0-65535'
      };
      const m: RegExpMatchArray | null = refererBase.match(/^(https?:\/\/[^\/]+)/);
      if (m !== null) {
        header['Referer'] = m[1] + '/';
      }
      req.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 6000,
        readTimeout: 8000,
        expectDataType: http.HttpDataType.STRING,
        header: header
      }).then((resp: http.HttpResponse) => {
        req.destroy();
        if (resp.responseCode === 200 || resp.responseCode === 206) {
          const s: string = typeof resp.result === 'string' ? resp.result : '';
          resolve(s.substring(0, MAX_PREFIX));
        } else {
          reject(new Error('HTTP ' + resp.responseCode));
        }
      }).catch((err: BusinessError) => {
        req.destroy();
        reject(new Error(err.message));
      });
    });
  }

  /** master playlist 里取最高档；RESOLUTION 常把宽高写反，取短边 */
  static bestHeight(text: string): number {
    if (text.indexOf('#EXT-X-STREAM-INF') < 0) {
      return 0;
    }
    let best: number = 0;
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) {
        continue;
      }
      const res: RegExpMatchArray | null = line.match(/RESOLUTION=(\d+)[xX](\d+)/);
      if (res !== null) {
        const shortSide: number = Math.min(parseInt(res[1], 10), parseInt(res[2], 10));
        if (shortSide > best) {
          best = shortSide;
        }
        continue;
      }
      const bw: RegExpMatchArray | null = line.match(/BANDWIDTH=(\d+)/);
      if (bw !== null) {
        const h: number = QualityProbe.heightOfBitrate(parseInt(bw[1], 10));
        if (h > best) {
          best = h;
        }
      }
    }
    return best;
  }

  static heightOfBitrate(bps: number): number {
    if (bps >= 20000000) return 4320;
    if (bps >= 10000000) return 2160;
    if (bps >= 5000000) return 1080;
    if (bps >= 3000000) return 720;
    if (bps >= 1500000) return 540;
    if (bps >= 800000) return 480;
    if (bps >= 400000) return 360;
    return 240;
  }

  static labelOf(h: number): string {
    if (h >= 2000) return '4K';
    if (h >= 1300) return '2K';
    if (h >= 950) return '1080P';
    if (h >= 650) return '720P';
    if (h >= 480) return '540P';
    if (h >= 400) return '480P';
    if (h >= 300) return '360P';
    return String(h) + 'P';
  }
}
