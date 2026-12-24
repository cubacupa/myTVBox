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
   * 这类规则只有「按关键词搜索」和「按 source 取详情」，没有苹果CMS 的分类/list 接口；
   * 番剧库要浏览全库时，getList 用空关键词调搜索接口，等于按更新时间翻全库。
   */
  /** 是不是 Kazumi 规则站（type=9）：番剧页靠它把动漫站挑出来 */
  static isKazumi(site: SiteCfg): boolean {
    return site.type === 9;
  }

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

  /**
   * 规则站（订阅里的 App 类站，「秒播」那批）分集给的是站内 id，不是地址。
   * 起播前必须回规则里过一遍 play 才能换成真实播放地址。
   */
  static async play(site: SiteCfg | null, flag: string, id: string): Promise<string> {
    if (site === null || !GuardSite.isGuard(site)) {
      return '';
    }
    return SiteApi.unwrapProxyForm(await GuardApi.play(site, flag, id));
  }

  /**
   * 规则里的播放地址可能被拼成「&url=<编码>」这种残形：适配器用 getProxy() 兜一个
   * 本地代理前缀，而本机没有这个代理（返回空串），拼出来就只剩参数段。
   * 单文件直链能直接还原；多段拼接（带 fmt/dur）没有代理就拼不出可播的清单，
   * 这里给空串，让播放页照实说「换条线路」，别在错误地址上白等几十秒。
   */
  private static unwrapProxyForm(u: string): string {
    const s: string = (u ?? '').trim();
    if (!s.startsWith('&')) {
      return s;
    }
    const q: string = s.substring(1);
    if (/(?:^|&)fmt=/.test(q)) {
      return '';
    }
    const m: RegExpExecArray | null = /(?:^|&)url=([^&]+)/.exec(q);
    if (m === null) {
      return s;
    }
    try {
      return decodeURIComponent(m[1]);
    } catch (e) {
      return s;
    }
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

  /**
   * 网盘文件名 → 选集胶囊文案。
   *
   * 认得出集号的只留集号（S01E01 / 第3集），长串的发布组/画质/音轨后缀在选集里
   * 没有辨识价值只会把格子撑爆；认不出集号的（正片 / 电影名）仍原样显示全名。
   */
  private static epNames(files: string[]): string[] {
    const out: string[] = [];
    for (const f of files) {
      out.push(SiteApi.epLabel(f));
    }
    return out;
  }

  private static epLabel(nm: string): string {
    const src: string = nm ?? '';
    if (src.length === 0) {
      return src;
    }
    const slash: number = Math.max(src.lastIndexOf('/'), src.lastIndexOf('\\'));
    const base: string = slash >= 0 ? src.substring(slash + 1) : src;
    // 第3集 / 第三集 / 第 12 话
    const cn: RegExpExecArray | null = /第\s*[\d一二三四五六七八九十百零〇]+\s*[集话話期回部]/.exec(base);
    if (cn !== null) {
      return cn[0].replace(/\s+/g, '');
    }
    // S01E01
    const se: RegExpExecArray | null = /[Ss]\d{1,2}\s*[Ee]\d{1,4}/.exec(base);
    if (se !== null) {
      return se[0].replace(/\s+/g, '').toUpperCase();
    }
    // EP01 / E01（前面不能紧贴字母数字，免得误吞片名或编码里的字符）
    const ep: RegExpExecArray | null = /(?:^|[^A-Za-z0-9])(EP?\d{1,4})(?![0-9])/i.exec(base);
    if (ep !== null) {
      return ep[1].toUpperCase();
    }
    // 纯数字文件名：01.mkv / 3.mp4
    const dot: number = base.lastIndexOf('.');
    const hasExt: boolean = dot > 0 && base.length - dot <= 5;
    const stem: string = hasExt ? base.substring(0, dot) : base;
    if (/^\d{1,3}$/.test(stem)) {
      return '第' + parseInt(stem, 10).toString() + '集';
    }
    return src;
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
