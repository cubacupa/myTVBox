import { HttpUtil } from './HttpUtil';
import { SiteCfg, PlayLine } from '../model/TvBoxModels';
import { VodItem, VodDetail, VodClass, VodEpisode } from '../model/VodItem';
import { KazumiRuleApi, parseKazumiRule, KazumiListResult, KazumiRule } from './KazumiRuleApi';
import { GuardSite } from './GuardSite';
import { GuardApi, GuardListResult } from './GuardApi';
import { NetDiskResolver, ShareList } from './NetDiskResolver';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 站点协议适配：苹果CMS V10 JSON 接口（TVBox 里绝大多数 http 型站点都是这套）。
 * 约定：api?ac=list 取分类；ac=videolist 取列表；ac=detail 取详情。
 */
interface CmsResp {
  code?: number;
  msg?: string;
  page?: number;
  pagecount?: number;
  total?: number;
  list?: VodItem[];
  class?: VodClass[];
}

/** 网页验证后捞到的一条网盘分享（platform 用作线路名） */
export class SharePick {
  platform: string = '';
  url: string = '';
}

export interface VodListResult {
  items: VodItem[];
  page: number;
  pageCount: number;
  /**
   * 该分类**总共有多少部**（接口的 total 字段）。
   * 必须用这个，不能用 items.length——列表是懒加载的，items 只是已加载的那几页，
   * 界面上写「共 N 部」会随着下拉不断变大，纯属误导。
   * 少数站点不返回 total（为 0），此时界面上不显示数量。
   */
  total: number;
}

export class SiteApi {
  static buildUrl(api: string, query: string): string {
    const base = (api ?? '').trim();
    // api 以 ? 或 & 结尾时直接接参数，避免拼出 "?&ac=list" 这种空参数（部分服务端会回 400）
    if (base.endsWith('?') || base.endsWith('&')) {
      return base + query;
    }
    const sep = base.includes('?') ? '&' : '?';
    return base + sep + query;
  }

  /**
   * type=9：Kazumi 风格 API 规则站（ext 里放规则 JSON）。
   * 这类规则只有「按关键词搜索」和「按 source 取详情」，没有苹果CMS 的分类/list 接口。
   * 造一个虚拟分类「全部番剧」：getList 用空关键词调搜索接口，等于浏览全库。
   */
  /** 是不是 Kazumi 规则站（type=9）：番剧页靠它把动漫站挑出来 */
  static isKazumi(site: SiteCfg): boolean {
    return site.type === 9;
  }

  /** 虚拟分类的 type_id：仅用于让点播页有分类可选，真正请求时忽略 */
  private static readonly KAZUMI_ALL_ID: string = '__kazumi_all__';

  private static ruleOf(site: SiteCfg) {
    return parseKazumiRule(site.ext ?? '');
  }

  /** 给分类浏览这类页面用的公开入口：拿当前站点的规则（非规则站返回 null） */
  static ruleFor(site: SiteCfg): KazumiRule | null {
    if (!SiteApi.isKazumi(site)) {
      return null;
    }
    return SiteApi.ruleOf(site);
  }

  /**
   * 网页（XPath）模式的规则站：搜索、详情都要在隐藏 WebView 里真跑一遍页面，
   * 一次要好几秒。聚合搜索里跳过它们，否则一个站就能把整轮搜索拖到十几秒。
   */
  static isWebRule(site: SiteCfg): boolean {
    if (!SiteApi.isKazumi(site)) {
      return false;
    }
    const r = SiteApi.ruleOf(site);
    // 「慢」是慢在搜索要跑 WebView。混合规则（API 搜索 + XPath 选集，如 LMM）
    // 搜索走的是普通 HTTP 接口，聚合时不该跳过。
    return r !== null && r.searchApi === null && KazumiRuleApi.isXPathRule(r);
  }

  static async getClasses(site: SiteCfg): Promise<VodClass[]> {
    if (GuardSite.isGuard(site)) {
      return await GuardApi.getClasses(site);
    }
    if (SiteApi.isKazumi(site)) {
      const all: VodClass = { type_id: SiteApi.KAZUMI_ALL_ID, type_name: '最新更新' };
      return [all];
    }
    const url = SiteApi.buildUrl(site.api, 'ac=list');
    const data = await HttpUtil.getJson<CmsResp>(url);
    return data.class ?? [];
  }

  // extra 为筛选参数串（area=大陆&year=2026），为空则不带
  static async getList(site: SiteCfg, typeId: string, page: number, extra: string): Promise<VodListResult> {
    if (GuardSite.isGuard(site)) {
      const g: GuardListResult = await GuardApi.getList(site, typeId, page);
      return { items: g.items, page: g.page, pageCount: g.pageCount, total: g.total };
    }
    if (SiteApi.isKazumi(site)) {
      const r = SiteApi.ruleOf(site);
      if (r === null || (!KazumiRuleApi.isApiRule(r) && !KazumiRuleApi.isXPathRule(r))) {
        return { items: [], page: page, pageCount: 1, total: 0 };
      }
      // 网页模式规则没有分类接口。这类站基本都是 macCMS，模板自带
      // index.php/ajax/data（只认 page/limit，回全库按更新时间倒序），
      // 优先用它做全库浏览；接口关掉时才退回「空关键词搜一次」的老办法。
      if (!KazumiRuleApi.isApiRule(r)) {
        const cms: KazumiListResult | null = await KazumiRuleApi.browseCms(r, page);
        if (cms !== null) {
          return {
            items: cms.items,
            page: page,
            pageCount: cms.pageCount ?? 1,
            total: cms.total
          };
        }
        if (page > 1) {
          return { items: [], page: page, pageCount: 1, total: 0 };
        }
      }
      const got = await KazumiRuleApi.search(r, '', page);
      if (!KazumiRuleApi.isApiRule(r)) {
        return { items: got.items, page: 1, pageCount: 1, total: got.items.length };
      }
      const q: Record<string, Object> = r.searchApi === null ? {} : (r.searchApi.query ?? {});
      const limit: number = Number(q['limit'] ?? 24) || 24;
      const pageCount: number = got.total > 0 ? Math.ceil(got.total / limit) : 1;
      return { items: got.items, page: page, pageCount: pageCount, total: got.total };
    }
    let q = typeId
      ? ('ac=videolist&t=' + typeId + '&pg=' + page)
      : ('ac=videolist&pg=' + page);
    if (extra) {
      q = q + '&' + extra;
    }
    const data = await HttpUtil.getJson<CmsResp>(SiteApi.buildUrl(site.api, q));
    const r: VodListResult = {
      items: data.list ?? [],
      page: page,
      pageCount: data.pagecount ?? 1,
      total: data.total ?? 0
    };
    return r;
  }

  static async search(site: SiteCfg, wd: string, page: number): Promise<VodListResult> {
    if (GuardSite.isGuard(site)) {
      const g: GuardListResult = await GuardApi.search(site, wd, page);
      return { items: g.items, page: g.page, pageCount: g.pageCount, total: g.total };
    }
    if (SiteApi.isKazumi(site)) {
      const r = SiteApi.ruleOf(site);
      if (r === null || (!KazumiRuleApi.isApiRule(r) && !KazumiRuleApi.isXPathRule(r))) {
        return { items: [], page: page, pageCount: 1, total: 0 };
      }
      const got = await KazumiRuleApi.search(r, wd, page);
      return { items: got.items, page: page, pageCount: 1, total: got.total };
    }
    const q = 'ac=videolist&wd=' + encodeURIComponent(wd) + '&pg=' + page;
    const data = await HttpUtil.getJson<CmsResp>(SiteApi.buildUrl(site.api, q));
    const r: VodListResult = {
      items: data.list ?? [],
      page: page,
      pageCount: data.pagecount ?? 1,
      total: data.total ?? 0
    };
    return r;
  }

  static async getDetail(site: SiteCfg, ids: string): Promise<VodDetail | null> {
    const d: VodDetail | null = await SiteApi.fetchDetail(site, ids);
    if (d !== null) {
      // 必须在展开之前记：展开会把失效线路从 play_url 里删掉，
      // 删完就分不清「站点没给地址」和「给了但全失效」了
      d.playRawEmpty = (d.vod_play_url ?? '').trim().length === 0;
      // 网盘类站点常把一整季塞进一条分享链，集数在网盘目录里而不在 play_url 里
      await SiteApi.expandShareLines(d);
    }
    return d;
  }

  /**
   * 把「网页验证后拿到的网盘分享链」写成线路再展开。
   *
   * 有些盘站把播放地址藏在站点网页的人机验证后面（插件只能读到空 play_url），
   * 详情页会开一个真浏览器代过验证，把分享链捞回来交给这里。
   * 每条链先当一集「正片」，expandShareLines 再按网盘目录摊成真正的分集。
   */
  static async applyShareLinks(d: VodDetail, links: SharePick[]): Promise<void> {
    if (links.length === 0) {
      return;
    }
    const froms: string[] = [];
    const urls: string[] = [];
    for (const l of links) {
      froms.push(l.platform.length > 0 ? l.platform : '网盘');
      const u: string = (l.url ?? '').trim();
      // 迅雷这类还没做的盘：标成暂不支持，详情页灰显，别做成点了报错的假线路
      const mark: string = NetDiskResolver.isUnsupportedCloud(u) ? NetDiskResolver.unsupportedMark : '';
      urls.push('正片$' + mark + u);
    }
    d.vod_play_from = froms.join('$$$');
    d.vod_play_url = urls.join('$$$');
    await SiteApi.expandShareLines(d);
  }

  private static async fetchDetail(site: SiteCfg, ids: string): Promise<VodDetail | null> {
    if (GuardSite.isGuard(site)) {
      return await GuardApi.getDetail(site, ids);
    }
    if (SiteApi.isKazumi(site)) {
      const r = SiteApi.ruleOf(site);
      if (r === null || (!KazumiRuleApi.isApiRule(r) && !KazumiRuleApi.isXPathRule(r))) {
        return null;
      }
      return await KazumiRuleApi.getDetail(r, ids);
    }
    const url = SiteApi.buildUrl(site.api, 'ac=detail&ids=' + ids);
    const data = await HttpUtil.getJson<CmsResp>(url);
    if (data.list && data.list.length > 0) {
      return data.list[0];
    }
    return null;
  }

  /** 分享链展开结果缓存：同一条链反复进详情不该反复打网盘接口 */
  private static shareCache: Map<string, ShareList> = new Map<string, ShareList>();

  /**
   * 把「一条分享链 = 一集」的线路摊成真正的分集，顺手扔掉废线路。
   *
   * 只处理「该线路只有 1 集、且地址是网盘分享链」的情况：
   * 集数多于 1 说明站点已经给了分集，不必再猜。
   * 分享目录读成功但里面一个视频都没有（分享被清空 / 本来就是空链），
   * 这条线路留着也只会报「分享里没找到视频文件」，直接从线路列表里去掉。
   * 服务端明确回「分享已失效 / 已取消 / 违规」（如夸克 41011）同样删掉。
   * 读失败（网络、风控）则保留，集名改成「点击加载」，让用户还能重试。
   * 展开后的地址带 ?tvbox_fi=<序号>，播放时按它挑网盘里第几个文件。
   */
  private static async expandShareLines(d: VodDetail): Promise<void> {
    const raw: string = d.vod_play_url ?? '';
    if (raw.length === 0 || raw.indexOf('$') < 0) {
      return;
    }
    // 上一次展开的失败原因不能带过来，否则「线路全失效」会显示上一部片的理由
    NetDiskResolver.resetWhy();
    const groups: string[] = raw.split('$$$');
    const froms: string[] = (d.vod_play_from ?? '').split('$$$');
    const keptFroms: string[] = [];
    const keptUrls: string[] = [];
    let changed: boolean = false;
    for (let i = 0; i < groups.length; i++) {
      const name: string = i < froms.length && froms[i].length > 0 ? froms[i] : '线路' + (i + 1);
      let group: string = groups[i];
      const eps: string[] = group.split('#');
      hilog.info(0x0000, 'TVBOX_PAN', '%{public}s', '线路[' + i + '] ' + name +
        ' 段数=' + eps.length + ' ' + group.slice(0, 120));
      if (eps.length === 1) {
        const one: string = eps[0].trim();
        const at: number = one.lastIndexOf('$');
        const url: string = (at >= 0 ? one.substring(at + 1) : one).trim();
        if (one.length > 0 && NetDiskResolver.isShare(url)) {
          let got: ShareList | undefined = SiteApi.shareCache.get(url);
          if (got === undefined) {
            got = await NetDiskResolver.expandInfo(url);
            if (got.ok) {
              SiteApi.shareCache.set(url, got);
            }
          }
          if (got.ok && got.names.length === 0) {
            hilog.info(0x0000, 'TVBOX_PAN', '%{public}s', '丢弃线路 ' + name + '：目录能开但里面没有视频');
            changed = true;
            continue;
          }
          // 服务端明说分享已失效 / 已取消 / 违规：这条线路永远打不开，删掉
          if (!got.ok && got.dead) {
            hilog.info(0x0000, 'TVBOX_PAN', '%{public}s', '丢弃线路 ' + name + '：' + got.why);
            changed = true;
            continue;
          }
          if (!got.ok) {
            // 临时失败（网络/风控）：线路留着让用户重试，但集名别显示站点的
            // 「复制链接」——那是分享按钮的文案，不是内容，看着像坏了
            hilog.info(0x0000, 'TVBOX_PAN', '%{public}s', '线路暂时没展开 ' + name + '：' + got.why);
            group = '点击加载$' + url;
            changed = true;
          }
          if (got.names.length > 0) {
            const titles: string[] = SiteApi.epNames(got.names);
            const parts: string[] = [];
            for (let k = 0; k < titles.length && k < 300; k++) {
              parts.push(titles[k] + '$' + NetDiskResolver.markIndex(url, k));
            }
            group = parts.join('#');
            changed = true;
          }
        }
      }
      keptFroms.push(name);
      keptUrls.push(group);
    }
    if (changed) {
      d.vod_play_from = keptFroms.join('$$$');
      d.vod_play_url = keptUrls.join('$$$');
    }
  }

  /** 文件名的扩展名去掉，当集名用 */
  private static epTitle(fileName: string): string {
    const dot: number = fileName.lastIndexOf('.');
    return dot > 4 ? fileName.substring(0, dot) : fileName;
  }

  /** 像画质标记的短词：4K / 1080P / 蓝光 / 高清… */
  private static isQuality(s: string): boolean {
    const t: string = s.trim();
    if (t.length === 0 || t.length > 8) {
      return false;
    }
    if (/^\d{3,4}[pPiI]$/.test(t)) {
      return true;
    }
    return /^(4k|2k|8k|uhd|hdr|sdr|蓝光|原盘|原画|超清|高清|标清|流畅|杜比)$/i.test(t);
  }

  /** 分辨率：2160p → 4K，其余按原样（1080p / 720p / 480p） */
  private static resWord(f: string): string {
    const m: RegExpMatchArray | null = f.match(/(\d{3,4})\s*[pPiI]/);
    if (m === null) {
      return /\b(4k|uhd)\b/i.test(f) ? '4K' : '';
    }
    const n: string = m[1];
    if (n === '2160') {
      return '4K';
    }
    return n + 'p';
  }

  /** 色彩：杜比视界 → DV，普通 HDR → HDR，SDR → SDR */
  private static hdrWord(f: string): string {
    if (/\bdv\b|dovi|dolby\s*vision/i.test(f)) {
      return 'DV';
    }
    if (/\bhdr10\b|\bhdr\b/i.test(f)) {
      return 'HDR';
    }
    if (/\bsdr\b/i.test(f)) {
      return 'SDR';
    }
    return '';
  }

  /** 版本标签：分辨率 + 色彩，例如「4K DV」；抽不出来返回空串 */
  private static verBase(f: string): string {
    const res: string = SiteApi.resWord(f);
    const hdr: string = SiteApi.hdrWord(f);
    if (res.length === 0 && hdr.length === 0) {
      return '';
    }
    if (res.length === 0) {
      return hdr;
    }
    return hdr.length === 0 ? res : res + ' ' + hdr;
  }

  /** 补充区分度：官中字幕 / 压制组 / 片源，同画质多版本时用得上 */
  private static verTag(f: string): string {
    const name: string = SiteApi.epTitle(f);
    if (/oc-chs|\bchs\b|\bcht\b|官中|中字|简中|繁中/i.test(name)) {
      return '官中';
    }
    const g: RegExpMatchArray | null = name.match(/-([A-Za-z0-9\u4e00-\u9fa5]{2,10})$/);
    if (g !== null) {
      return g[1];
    }
    if (/netflix|\bnf\b/i.test(name)) {
      return 'NF';
    }
    if (/blu-?ray|bdrip|remux/i.test(name)) {
      return '蓝光';
    }
    if (/\bh\.?264\b|avc/i.test(name)) {
      return 'H264';
    }
    return '';
  }

  /** 文件名里的年份：`Dragon.2010.BluRay` / `(2019)` / `2014 BluRay` */
  private static yearOf(f: string): string {
    const m: RegExpExecArray | null =
      /(?:^|[.\s_\-\(\[])((?:19|20)\d{2})(?:[.\s_\-\)\]]|$)/.exec(f);
    return m === null ? '' : m[1];
  }

  /**
   * 同一个分享里塞了整个系列（驯龙高手 2010 / 2014 / 2019）→ 用年份区分。
   *
   * 这种情况 verNames 会失效：三部都是 2160p、都是同一个压制组，画质标签全撞车，
   * 撞到最后只能退回原文件名，界面上就变成三个一模一样的片名前缀。
   * 年份全不相同就说明是不同作品，年份是最有区分度的文字。
   */
  private static yearNames(files: string[]): string[] {
    const ys: string[] = [];
    for (const f of files) {
      const y: string = SiteApi.yearOf(f);
      if (y.length === 0) {
        return [];
      }
      ys.push(y);
    }
    const seen: Set<string> = new Set<string>();
    for (const y of ys) {
      if (seen.has(y)) {
        return [];
      }
      seen.add(y);
    }
    return ys;
  }

  /**
   * 同一部片的多个版本 → 每个 chip 用「有区分度的格式文字」。
   * 例如四个文件分别是 1080p Netflix / 2160p DV-年糕 / 2160p SDR-年糕 / 2160p H265，
   * 出「1080p」「4K DV·年糕」「4K SDR·年糕」「4K」。
   * 判断不成立（剧集、序号命名、标签撞车）时返回空数组，交给调用方退回原文件名。
   */
  private static verNames(files: string[]): string[] {
    const bases: string[] = [];
    const tags: string[] = [];
    for (const f of files) {
      const b: string = SiteApi.verBase(f);
      if (b.length === 0) {
        return [];
      }
      bases.push(b);
      tags.push(SiteApi.verTag(f));
    }
    const seenBase: Map<string, number> = new Map<string, number>();
    for (const b of bases) {
      seenBase.set(b, (seenBase.get(b) ?? 0) + 1);
    }
    const round1: string[] = [];
    for (let i = 0; i < files.length; i++) {
      const dup: boolean = (seenBase.get(bases[i]) ?? 0) > 1;
      round1.push(dup && tags[i].length > 0 ? bases[i] + '·' + tags[i] : bases[i]);
    }
    const seen: Set<string> = new Set<string>();
    for (const s of round1) {
      if (seen.has(s.toUpperCase())) {
        return [];
      }
      seen.add(s.toUpperCase());
    }
    // 全部一样（例如剧集每集都是 1080p）→ 不是多版本，退回原文件名
    if (seen.size === 1) {
      return [];
    }
    return round1;
  }

  /**
   * 把「一条分享里的文件名」翻译成集名。
   *
   * 三个诉求：
   *   1) 电影只有一份文件 → 叫「正片」，别显示「片名 - 片名」；
   *   2) 同一部片有 4K / 1080P 多个版本 → 每个叫「4K DV」「4K SDR」「1080p 官中」，不重复片名；
   *   3) 剧集 → 保留原文件名（01 4K / S01E02 这种自带区分度）。
   *
   * 先试「多版本标签」；判断不成立再退回公共前缀裁剪那套。
   */
  private static epNames(files: string[]): string[] {
    const out: string[] = [];
    if (files.length === 0) {
      return out;
    }
    if (files.length === 1) {
      out.push('正片');
      return out;
    }
    // 年份全不同 = 一个分享里放了整个系列，年份比画质更容易认
    const years: string[] = SiteApi.yearNames(files);
    if (years.length === files.length) {
      return years;
    }
    const vers: string[] = SiteApi.verNames(files);
    if (vers.length === files.length) {
      return vers;
    }
    let pre: string = files[0];
    for (const f of files) {
      while (pre.length > 0 && !f.startsWith(pre)) {
        pre = pre.substring(0, pre.length - 1);
      }
    }
    const cut: number = pre.replace(/[\s\-_·.]+$/, '').length;
    const heads: string[] = [];
    let qualityOnly: boolean = cut > 0;
    for (const f of files) {
      const t: string = SiteApi.epTitle(f.substring(cut).replace(/^[\s\-_·.]+/, ''));
      if (!SiteApi.isQuality(t)) {
        qualityOnly = false;
        break;
      }
      heads.push(t);
    }
    if (qualityOnly) {
      const seen: Set<string> = new Set<string>();
      let unique: boolean = true;
      for (const h of heads) {
        if (seen.has(h.toUpperCase())) {
          unique = false;
        }
        seen.add(h.toUpperCase());
      }
      if (unique) {
        return heads;
      }
    }
    for (const f of files) {
      out.push(SiteApi.epTitle(f));
    }
    return out;
  }

  /** 「夸克网盘 1」→「夸克网盘」；判断同族是否还有别的编号 */
  private static baseName(name: string): string {
    const m: RegExpMatchArray | null = name.match(/^(.*[^\d\s])\s*\d+$/);
    return m === null ? '' : m[1].trim();
  }

  // vod_play_from / vod_play_url 都是 $$$ 分线路，线路内 # 分集、$ 分"集名/地址"
  static parseLines(d: VodDetail): PlayLine[] {
    const froms: string[] = (d.vod_play_from ?? '').split('$$$');
    const urls: string[] = (d.vod_play_url ?? '').split('$$$');
    const lines: PlayLine[] = [];
    for (let i = 0; i < urls.length; i++) {
      const line = new PlayLine();
      if (i < froms.length && froms[i]) {
        line.name = froms[i];
      } else {
        line.name = '线路' + (i + 1);
      }
      line.episodes = SiteApi.parseEpisodes(urls[i]);
      // 暂不支持的网盘（迅雷等）：线路留着灰显，但不参与选线、不解析
      if (line.episodes.length > 0 && NetDiskResolver.isUnsupported(line.episodes[0].url)) {
        line.unsupported = true;
        line.episodes = [];   // 没有可播地址，免得被当成「点了能加载」的线路
      }
      if (line.episodes.length > 0 || line.unsupported) {
        lines.push(line);
      }
    }
    // 「夸克网盘 1 / 夸克网盘 2」这种编号：同族只剩一条时编号没有意义，去掉
    const counts: Map<string, number> = new Map<string, number>();
    for (const l of lines) {
      const b: string = SiteApi.baseName(l.name);
      if (b.length > 0) {
        counts.set(b, (counts.get(b) ?? 0) + 1);
      }
    }
    const vodName: string = (d.vod_name ?? '').trim();
    for (const l of lines) {
      const b: string = SiteApi.baseName(l.name);
      if (b.length > 0 && (counts.get(b) ?? 0) <= 1) {
        l.name = b;
      }
      // 电影只有一集：站点给的集名常是「片名 - 片名」，直接叫「正片」
      if (l.episodes.length === 1 && vodName.length > 0) {
        const nm: string = l.episodes[0].name;
        if (nm === vodName || nm.split(vodName).length >= 3) {
          l.episodes[0].name = '正片';
        }
      }
    }
    return lines;
  }

  static parseEpisodes(raw: string): VodEpisode[] {
    const eps: VodEpisode[] = [];
    if (!raw) {
      return eps;
    }
    for (const p of raw.split('#')) {
      if (!p) {
        continue;
      }
      const i = p.indexOf('$');
      if (i > 0) {
        const ep: VodEpisode = { name: p.substring(0, i), url: p.substring(i + 1) };
        eps.push(ep);
      } else {
        const ep: VodEpisode = { name: p, url: p };
        eps.push(ep);
      }
    }
    return eps;
  }
}
