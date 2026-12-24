import { hilog } from '@kit.PerformanceAnalysisKit';
import { HttpUtil } from './HttpUtil';

/**
 * Bangumi 每日放送（番剧周历）。
 *
 * 网络现实（2026-12-07 在 MateTV 与 Mac 上实测）：bgm.tv 名下所有域名
 * （api.bgm.tv / bangumi.tv / next.bgm.tv / lain.bgm.tv 图片床）都被 DNS 污染到
 * Facebook 的 IP 段（face:b00c），直连必然失败，所以默认走 Kazumi 的镜像。
 * 镜像 api.kazumi.fyi 在 Cloudflare 上正常可达，且只有 POST /v0/search 与评论类
 * 路径要做签名，读日历不需要。
 *
 * 结构：镜像的返回格式没有公开文档，官方 /calendar 的格式是
 *   [{ weekday: { en, cn, ja, id }, items: [subject...] }, ...]
 * 镜像可能是扁平列表或包一层 data，所以这里做宽容解析：
 * 先找数组，再逐条判断是"星期容器"还是"单条番剧"，单条按 air_weekday 归组。
 *
 * 封面统一走 wsrv.nl 代理（Kazumi 同款做法）：lain.bgm.tv 直连拉不到图。
 */

const TAG: string = 'TVBOX_BGM';
const DOMAIN: number = 0x0000;

/**
 * 接口候选，按顺序试。
 *
 * 镜像的季度接口必须带 start/end（实测缺一个就回
 * {"error":{"code":"invalid_request","message":"invalid season start date"}}），
 * 返回的是「整季按星期分组」的 {"1":[{subject:{...}}], .. "7":[...]}。
 * 官方两个是「本周七天」，DNS 被污染时不可用，留作备用。
 */
function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

/** 当前季度（1-3 / 4-6 / 7-9 / 10-12）的起止日期 */
function seasonQuery(): string {
  const now: Date = new Date();
  const y: number = now.getFullYear();
  const qStart: number = Math.floor(now.getMonth() / 3) * 3;
  const start: Date = new Date(y, qStart, 1);
  const end: Date = new Date(y, qStart + 3, 0);
  return '?start=' + start.getFullYear().toString() + '-' + pad2(start.getMonth() + 1) + '-' + pad2(start.getDate())
    + '&end=' + end.getFullYear().toString() + '-' + pad2(end.getMonth() + 1) + '-' + pad2(end.getDate());
}

function sources(): string[] {
  return [
    'https://api.kazumi.fyi/kazumi/v1/calendar/season' + seasonQuery(),
    'https://api.bgm.tv/calendar',
    'https://next.bgm.tv/p1/calendar'
  ];
}

/** 封面代理：只传 host+path，不带协议头（wsrv.nl 的约定） */
const IMG_PROXY: string = 'https://wsrv.nl/?url=';

/** 请求镜像用的 UA（Cloudflare 对空 UA 更挑剔） */
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
  + '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

/** 一周七天的中文短名，索引 0 对应周一 */
const WEEK_CN: string[] = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

export interface BgmItem {
  id: number;
  /** 显示名：有中文名优先用中文名 */
  name: string;
  /** 原名（日文/罗马字），搜不到中文名时给搜索用 */
  original: string;
  cover: string;
  score: number;
  eps: number;
  summary: string;
  /** 放送星期：1 = 周一 … 7 = 周日 */
  weekday: number;
  airDate: string;
}

export interface BgmDay {
  /** 1..7 */
  weekday: number;
  label: string;
  items: BgmItem[];
}

// ---------- 宽容取值：JSON 里的字段类型不可信，全部先判类型再转 ----------

function asStr(o: Object | undefined): string {
  return typeof o === 'string' ? (o as string) : '';
}

function asNum(o: Object | undefined): number {
  if (typeof o === 'number') {
    const n: number = o as number;
    return isNaN(n) ? 0 : n;
  }
  if (typeof o === 'string') {
    const n: number = Number(o as string);
    return isNaN(n) ? 0 : n;
  }
  return 0;
}

function asArr(o: Object | undefined): Object[] {
  return Array.isArray(o) ? (o as Object[]) : [];
}

function asRec(o: Object | undefined): Record<string, Object> | null {
  if (o === undefined || o === null || Array.isArray(o)) {
    return null;
  }
  if (typeof o !== 'object') {
    return null;
  }
  return o as Record<string, Object>;
}

export class BangumiApi {
  /** 今天是一周的第几天（1 = 周一 … 7 = 周日）。JS 的 getDay() 里周日是 0。 */
  static todayWeekday(): number {
    return ((new Date().getDay() + 6) % 7) + 1;
  }

  static labelOf(weekday: number): string {
    const i: number = weekday - 1;
    return (i >= 0 && i < WEEK_CN.length) ? WEEK_CN[i] : '';
  }

  /** lain.bgm.tv 的图换成 wsrv.nl 代理，顺带缩到 400 宽 */
  private static rewriteCover(u: string): string {
    if (u.length === 0) {
      return '';
    }
    if (u.startsWith(IMG_PROXY)) {
      return u;
    }
    const bare: string = u.replace('https://', '').replace('http://', '');
    return IMG_PROXY + encodeURIComponent(bare) + '&w=400&output=jpg';
  }

  private static toItem(o: Object, fallbackWeekday: number): BgmItem | null {
    const r: Record<string, Object> | null = asRec(o);
    if (r === null) {
      return null;
    }
    const id: number = asNum(r['id']);
    if (id <= 0) {
      return null;
    }
    const images: Record<string, Object> | null = asRec(r['images']);
    let cover: string = '';
    if (images !== null) {
      cover = asStr(images['large']);
      if (cover.length === 0) {
        cover = asStr(images['common']);
      }
      if (cover.length === 0) {
        cover = asStr(images['medium']);
      }
      if (cover.length === 0) {
        cover = asStr(images['grid']);
      }
    }
    if (cover.length === 0) {
      cover = asStr(r['image']);
    }
    const rating: Record<string, Object> | null = asRec(r['rating']);
    const score: number = rating !== null ? asNum(rating['score']) : asNum(r['score']);
    let weekday: number = asNum(r['air_weekday']);
    if (weekday <= 0 || weekday > 7) {
      weekday = fallbackWeekday;
    }
    let nameCn: string = asStr(r['name_cn']);
    if (nameCn.length === 0) {
      nameCn = asStr(r['nameCN']);
    }
    const name: string = asStr(r['name']);
    return {
      id: id,
      name: nameCn.length > 0 ? nameCn : name,
      original: name,
      cover: BangumiApi.rewriteCover(cover),
      score: score,
      eps: asNum(r['eps']) > 0 ? asNum(r['eps']) : asNum(r['total_episodes']),
      summary: asStr(r['summary']),
      weekday: weekday,
      airDate: asStr(r['air_date'])
    };
  }

  /** 把任意一层数组拆成「星期 → 番剧列表」 */
  private static collect(list: Object[]): Map<number, BgmItem[]> {
    const buckets: Map<number, BgmItem[]> = new Map<number, BgmItem[]>();
    for (let w: number = 1; w <= 7; w++) {
      buckets.set(w, []);
    }
    for (const o of list) {
      const r: Record<string, Object> | null = asRec(o);
      if (r === null) {
        continue;
      }
      // 形态一：{ weekday: { id, cn }, items: [...] }
      const wdRaw: Object | undefined = r['weekday'];
      let wd: number = 0;
      if (typeof wdRaw === 'number') {
        wd = asNum(wdRaw);
      } else {
        const wdRec: Record<string, Object> | null = asRec(wdRaw);
        if (wdRec !== null) {
          wd = asNum(wdRec['id']);
        }
      }
      let children: Object[] = asArr(r['items']);
      if (children.length === 0) {
        children = asArr(r['subjects']);
      }
      if (children.length === 0) {
        children = asArr(r['list']);
      }
      if (children.length === 0) {
        children = asArr(r['data']);
      }
      if (children.length > 0) {
        const arr: BgmItem[] = buckets.get(wd >= 1 && wd <= 7 ? wd : 1) as BgmItem[];
        for (const c of children) {
          // 镜像季节接口的元素是 { subject: {...} }，把里层掏出来
          const cr: Record<string, Object> | null = asRec(c);
          const inner: Record<string, Object> | null = cr !== null ? asRec(cr['subject']) : null;
          const it: BgmItem | null = BangumiApi.toItem(inner !== null ? (inner as Object) : c, wd);
          if (it !== null) {
            arr.push(it);
          }
        }
        continue;
      }
      // 形态二：数组本身就是番剧（扁平），按 air_weekday 归组
      const single: BgmItem | null = BangumiApi.toItem(o, 1);
      if (single !== null) {
        const arr: BgmItem[] = buckets.get(single.weekday) as BgmItem[];
        arr.push(single);
      }
    }
    return buckets;
  }

  private static parse(text: string): BgmDay[] {
    const root: Object = JSON.parse(text) as Object;
    let list: Object[] = [];
    const rec: Record<string, Object> | null = asRec(root);
    if (Array.isArray(root)) {
      list = root as Object[];
    } else {
      if (rec !== null) {
        list = asArr(rec['data']);
        if (list.length === 0) {
          list = asArr(rec['calendar']);
        }
        if (list.length === 0) {
          list = asArr(rec['days']);
        }
        if (list.length === 0) {
          list = asArr(rec['subjects']);
        }
        if (list.length === 0) {
          list = asArr(rec['items']);
        }
      }
    }
    let buckets: Map<number, BgmItem[]> = BangumiApi.collect(list);

    // 镜像季节接口：顶层不是数组，而是 {"1": [...], "2": [...]} 的星期键对象
    if (list.length === 0) {
      const byWeek: Map<number, BgmItem[]> = new Map<number, BgmItem[]>();
      for (let w: number = 1; w <= 7; w++) {
        byWeek.set(w, []);
      }
      let any: boolean = false;
      const keys: string[] = rec !== null ? Object.keys(rec) : [];
      for (const k of keys) {
        const wd: number = Number(k);
        if (isNaN(wd) || wd < 1 || wd > 7) {
          continue;
        }
        const arr: Object[] = asArr((rec as Record<string, Object>)[k]);
        if (arr.length === 0) {
          continue;
        }
        any = true;
        const bucket: BgmItem[] = byWeek.get(wd) as BgmItem[];
        for (const o of arr) {
          const or: Record<string, Object> | null = asRec(o);
          const inner: Record<string, Object> | null = or !== null ? asRec(or['subject']) : null;
          const it: BgmItem | null = BangumiApi.toItem(inner !== null ? (inner as Object) : o, wd);
          if (it !== null) {
            bucket.push(it);
          }
        }
      }
      if (any) {
        buckets = byWeek;
      }
    }
    const out: BgmDay[] = [];
    for (let w: number = 1; w <= 7; w++) {
      const items: BgmItem[] = buckets.get(w) as BgmItem[];
      // 同一天里按 Bangumi 排序号/评分给个稳定次序：有评分的高分在前，没评分的按 id
      items.sort((a: BgmItem, b: BgmItem) => {
        if (a.score !== b.score) {
          return b.score - a.score;
        }
        return a.id - b.id;
      });
      out.push({ weekday: w, label: BangumiApi.labelOf(w), items: items });
    }
    return out;
  }

  /**
   * 拉一周放送表。失败时抛出带原因的错误，页面显示在界面上。
   * 只有全部源都失败才抛；成功返回七天，没数据的那天 items 为空。
   */
  static async getWeek(): Promise<BgmDay[]> {
    // 镜像跑在 Cloudflare 上，http 一律 301；提前记住，免得每次先等一次 http 超时
    HttpUtil.preferHttps('api.kazumi.fyi');
    let lastErr: string = '';
    for (const url of sources()) {
      // 镜像在国内线路上的耗时很不稳：TLS 握手 0.5~13 秒，整包 160KB 十几秒到一分钟都出现过。
      // 默认 15 秒读超时必掐断，这里放宽到 45 秒并重试一次。
      // 两个官方源被 DNS 污染，给 6 秒快速判死，别让用户白等 30 秒。
      const mirror: boolean = url.indexOf('api.kazumi.fyi') >= 0;
      const tries: number = mirror ? 2 : 1;
      const connect: number = mirror ? 15000 : 6000;
      const read: number = mirror ? 45000 : 6000;
      for (let i = 0; i < tries; i++) {
        try {
          const t0: number = Date.now();
          const text: string = await HttpUtil.getTextWithTimeout(url, 'https://kazumi.fyi/', UA, connect, read);
          const head: string = text.length > 160 ? text.substring(0, 160) : text;
          hilog.info(DOMAIN, TAG, 'source ok %{public}s len=%{public}d ms=%{public}d head=%{public}s',
            url, text.length, Date.now() - t0, head);
          const days: BgmDay[] = BangumiApi.parse(text);
          let total: number = 0;
          for (const d of days) {
            total += d.items.length;
          }
          if (total === 0) {
            lastErr = '解析后没有任何条目（结构不认识）';
            break;
          }
          hilog.info(DOMAIN, TAG, 'parsed %{public}d items from %{public}s', total, url);
          return days;
        } catch (e) {
          lastErr = (e as Error).message;
          hilog.error(DOMAIN, TAG, 'source fail %{public}s: %{public}s (try %{public}d)',
            url, lastErr, i + 1);
        }
      }
    }
    throw new Error(lastErr.length > 0 ? lastErr : '所有源都失败');
  }
}
