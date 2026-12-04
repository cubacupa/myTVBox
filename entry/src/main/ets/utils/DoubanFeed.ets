import { common } from '@kit.AbilityKit';
import { HttpUtil } from './HttpUtil';
import { FileStore } from './FileStore';

/**
 * 首页推荐的数据源：豆瓣榜单，跟站点完全解耦。
 *
 * 为什么不用站点：抽一屏 20 部要连拉三个分类页，每个 3 秒上下，
 * 而且都在 Guard native 的单条 JS 链上串行 —— 站点慢一点首页就白着。
 * 豆瓣榜单一次请求 300ms 就有 20 部带评分、带简介、带年份的片子，
 * 站点只在用户点「详情」时才被搜索一次。
 *
 * 接口是 rexxar v2 的 subject_collection（与项目里取剧照/评分同一套），
 * 带 Referer 就能用，不需要 Cookie；有 Cookie 时 HttpUtil 会自动带上。
 */

const REFERER: string = 'https://m.douban.com/movie/';
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

/** 落盘缓存：冷启动直接读，一次网络都不用发 */
const FILE: string = 'douban_feed.json';
/** 榜单变化很慢，3 小时够了；过期也只是先上屏旧的、后台换新 */
const TTL: number = 3 * 60 * 60 * 1000;

const COLL_MOVIE: string = 'movie_hot_gaia';
const COLL_TV: string = 'tv_hot';
/** 两个榜各取一半，交替排，避免整屏都是电影或都是剧 */
const HALF: number = 10;

// ---------------- 接口返回的最小字段集 ----------------

interface DbCover {
  url?: string;
}

interface DbPic {
  large?: string;
  normal?: string;
}

interface DbRating {
  value?: number;
  count?: number;
}

interface DbItem {
  id?: string;
  title?: string;
  type?: string;
  year?: string;
  cover?: DbCover;
  pic?: DbPic;
  rating?: DbRating;
  card_subtitle?: string;
  comment?: string;
  description?: string;
  intro?: string;
  episodes_info?: string;
}

interface DbResp {
  total?: number;
  subject_collection_items?: DbItem[];
}

/** 落盘信封 */
class FeedFile {
  ts: number = 0;
  start: number = 0;
  items: FeedItem[] = [];
}

/** 一张首页卡片的数据 */
export class FeedItem {
  doubanId: string = '';
  title: string = '';
  pic: string = '';
  year: string = '';
  /** 评分文本，空串表示没开分 */
  score: string = '';
  /** 电影 / 剧集 */
  typeName: string = '';
  /** 2026 / 韩国 / 剧情 爱情 / 李沧东 */
  subtitle: string = '';
  area: string = '';
  intro: string = '';
  /** 剧集的「26集全」之类 */
  remarks: string = '';
  badge: string = '';
}

export class DoubanFeed {
  /** 磁盘里那一批，不看保鲜期（首页兜底用，先上屏再刷新） */
  static cached(ctx: common.Context): FeedItem[] {
    return DoubanFeed.read(ctx).items;
  }

  /** 磁盘里还在保鲜期内的一批 */
  static fresh(ctx: common.Context): FeedItem[] {
    const f: FeedFile = DoubanFeed.read(ctx);
    if (f.items.length === 0) {
      return [];
    }
    if (f.ts > 0 && Date.now() - f.ts > TTL) {
      return [];
    }
    return f.items;
  }

  /**
   * 拉一批新的。start 是榜单偏移量：0 是「最热那一屏」，
   * 换一批时往后挪，避免每次都推同样的 20 部。
   */
  static async fetch(ctx: common.Context, start: number): Promise<FeedItem[]> {
    const results: FeedItem[][] = await Promise.all([
      DoubanFeed.coll(COLL_MOVIE, start, HALF, '电影'),
      DoubanFeed.coll(COLL_TV, start, HALF, '剧集')
    ]);
    const out: FeedItem[] = DoubanFeed.interleave(results[0], results[1]);
    if (out.length === 0) {
      return [];
    }
    const f: FeedFile = new FeedFile();
    f.ts = Date.now();
    f.start = start;
    f.items = out;
    FileStore.writeText(ctx, FILE, JSON.stringify(f));
    return out;
  }

  /** 上一个 start，用来算「换一批」往后挪多少 */
  static lastStart(ctx: common.Context): number {
    return DoubanFeed.read(ctx).start;
  }

  private static read(ctx: common.Context): FeedFile {
    const txt: string = FileStore.readText(ctx, FILE);
    if (txt.length === 0) {
      return new FeedFile();
    }
    try {
      const f = JSON.parse(txt) as FeedFile;
      if (f === null || f.items === undefined || !Array.isArray(f.items)) {
        return new FeedFile();
      }
      return f;
    } catch (e) {
      return new FeedFile();
    }
  }

  /** 两榜交替：电影1 剧集1 电影2 剧集2 …，一榜不够就由另一榜补齐 */
  private static interleave(a: FeedItem[], b: FeedItem[]): FeedItem[] {
    const seen: Set<string> = new Set<string>();
    const out: FeedItem[] = [];
    const max: number = Math.max(a.length, b.length);
    for (let i = 0; i < max; i++) {
      if (i < a.length && !seen.has(a[i].title)) {
        seen.add(a[i].title);
        out.push(a[i]);
      }
      if (i < b.length && !seen.has(b[i].title)) {
        seen.add(b[i].title);
        out.push(b[i]);
      }
    }
    return out;
  }

  private static async coll(coll: string, start: number, count: number,
    label: string): Promise<FeedItem[]> {
    const url: string = 'https://m.douban.com/rexxar/api/v2/subject_collection/' + coll +
      '/items?start=' + start.toString() + '&count=' + count.toString() + '&items_only=1';
    let text: string = '';
    try {
      text = await HttpUtil.getTextWith(url, REFERER, UA);
    } catch (e) {
      return [];
    }
    const s: string = text.trim();
    if (s.length === 0 || s.charAt(0) !== '{') {
      return [];
    }
    let d: DbResp;
    try {
      d = JSON.parse(s) as DbResp;
    } catch (e) {
      return [];
    }
    const raw: DbItem[] = d.subject_collection_items === undefined
      ? [] : d.subject_collection_items;
    const out: FeedItem[] = [];
    for (const it of raw) {
      const f: FeedItem = DoubanFeed.toItem(it, label);
      if (f.title.length > 0) {
        out.push(f);
      }
    }
    return out;
  }

  private static toItem(it: DbItem, label: string): FeedItem {
    const f: FeedItem = new FeedItem();
    f.doubanId = (it.id === undefined ? '' : it.id).trim();
    f.title = (it.title === undefined ? '' : it.title).trim();
    f.year = (it.year === undefined ? '' : it.year).trim();
    f.subtitle = (it.card_subtitle === undefined ? '' : it.card_subtitle).trim();
    f.intro = DoubanFeed.clean(it.comment ?? it.description ?? it.intro ?? '');
    f.remarks = (it.episodes_info === undefined ? '' : it.episodes_info).trim();
    f.typeName = label;
    f.badge = '豆瓣 · 热门' + label;
    // 电影榜给 cover，剧集榜给 pic，两套都要认
    let pic: string = '';
    if (it.cover !== undefined && it.cover.url !== undefined) {
      pic = it.cover.url.trim();
    } else if (it.pic !== undefined) {
      pic = (it.pic.large ?? it.pic.normal ?? '').trim();
    }
    f.pic = pic;
    if (it.rating !== undefined) {
      const v: number = it.rating.value === undefined ? 0 : it.rating.value;
      if (v > 0) {
        f.score = v.toFixed(1);
      }
    }
    // card_subtitle 形如「2026 / 韩国 / 剧情 爱情 / 李沧东 / 全度妍 薛景求」，取国家那一段
    const parts: string[] = f.subtitle.split('/');
    if (parts.length >= 2) {
      f.area = parts[1].trim();
    }
    return f;
  }

  private static clean(s: string): string {
    return s.replace(/<[^>]+>/g, '').replace(/\s+/g, ' ').trim();
  }
}
