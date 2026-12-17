import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HttpUtil } from './HttpUtil';
import { FileStore } from './FileStore';

/**
 * 网络电台库。
 *
 * 电台表不随安装包内置：用户在设置页「电台源」填一个地址，App 拉下来解析、落盘缓存 7 天，
 * 之后进页面只读本地文件，不再等网络。
 *
 * 认四种格式：
 *   · JSON —— {"stations":[...]}（radio/stations.json 的格式）；也认裸数组，
 *            以及 {"data":[...]} 这种 stream_url 用分号拼多条线路的总表
 *   · M3U / M3U8 —— #EXTINF 的 group-title 当分类、tvg-logo 当台标，同名多行合并成多条线路
 *   · PLS —— [playlist] 的 FileN / TitleN
 *   · txt —— 「名称,地址」，地址可用 # 拼多条；#genre# 行切分类（和直播源那套 txt 一样）
 */

const F_CACHE: string = 'tvbox_radio.json';
const F_SRC: string = 'tvbox_radio_src.json';
/** 电台表变化不快，7 天足够；过期了先用旧的，后台再换新的 */
const FRESH_MS: number = 7 * 24 * 3600000;
/** 拉表用浏览器的 UA 稳妥些，有些站点对默认 UA 直接 403 */
const UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36';

export interface RadioStation {
  /** 台 id，收藏/最近播放都按它记 */
  sid: string;
  name: string;
  /** 原始细分类（中文流行 / 交通 / 综合…） */
  cat: string;
  /** 地区（北京 / 国家台 / 空） */
  loc: string;
  country: string;
  logo: string;
  /** 直播流，按顺序试；可能一至多条 */
  streams: string[];
}

interface RawShazam {
  stream?: string;
}

interface RawStation {
  sid?: string;
  name?: string;
  category?: string;
  cat?: string;
  loc?: string;
  location?: string;
  country?: string;
  logo?: string;
  stream_url?: string;
  streams?: string[];
  shazam?: RawShazam;
}

interface RawPack {
  stations?: RawStation[];
  data?: RawStation[];
}

interface SrcPack {
  url: string;
}

interface CachePack {
  at: number;
  src: string;
  epg: string;
  list: RadioStation[];
}

interface EpgField {
  epg?: string;
}

export class RadioApi {
  /** 总表：电台源解析出来的台 */
  private static arr: RadioStation[] = [];
  /** 电台源解析出来的那部分：写缓存时只存它，日本台来自包内，存进去下次会重复 */
  private static base: RadioStation[] = [];
  private static loadedAt: number = 0;
  private static inited: boolean = false;
  private static loading: boolean = false;
  /** 设置页填的电台源地址；空串 = 没设置 */
  private static src: string = '';
  /** JSON 源顶层可选带的节目单地址；空串 = 没有节目单 */
  private static epg: string = '';

  /** 内存里留一份：两千多条，翻分类/切 tab 不该反复读文件 */
  static init(ctx: common.Context): void {
    if (RadioApi.inited) {
      return;
    }
    RadioApi.inited = true;
    RadioApi.src = RadioApi.readSrc(ctx);
    const txt: string = FileStore.readText(ctx, F_CACHE);
    if (txt.length > 0) {
      try {
        const pack = JSON.parse(txt) as CachePack;
        // 缓存只对当初那个电台源有效，换了源就是旧表，不能用
        if (pack !== null && pack.src === RadioApi.src && Array.isArray(pack.list) && pack.list.length > 0) {
          RadioApi.base = pack.list;
          RadioApi.loadedAt = (typeof pack.at === 'number') ? pack.at : 0;
          RadioApi.epg = (typeof pack.epg === 'string') ? pack.epg : '';
        }
      } catch (e) {
        // 缓存坏了就当没有，下次 load() 会重下
      }
    }
    RadioApi.rebuild();
  }

  private static readSrc(ctx: common.Context): string {
    const t: string = FileStore.readText(ctx, F_SRC);
    if (t.length === 0) {
      return '';
    }
    try {
      const p = JSON.parse(t) as SrcPack;
      return (p !== null && typeof p.url === 'string') ? p.url.trim() : '';
    } catch (e) {
      return '';
    }
  }

  static sourceUrl(): string {
    return RadioApi.src;
  }

  /** 节目单地址：电台源 JSON 顶层的 epg 字段，没写就没有 */
  static epgUrl(): string {
    return RadioApi.epg;
  }

  /**
   * 设置电台源并立刻拉一次。返回空串表示成功，否则是给界面看的错误文案。
   * url 为空等于清空电台源。
   */
  static async setSource(ctx: common.Context, url: string): Promise<string> {
    const u: string = (url ?? '').trim();
    RadioApi.src = u;
    FileStore.writeText(ctx, F_SRC, JSON.stringify({ url: u } as SrcPack));
    RadioApi.base = [];
    RadioApi.loadedAt = 0;
    RadioApi.epg = '';
    RadioApi.rebuild();
    if (u.length === 0) {
      return '';
    }
    return await RadioApi.load(ctx, true);
  }

  /** 清空电台源（不联网） */
  static clearSource(ctx: common.Context): void {
    RadioApi.src = '';
    FileStore.writeText(ctx, F_SRC, JSON.stringify({ url: '' } as SrcPack));
    RadioApi.base = [];
    RadioApi.loadedAt = 0;
    RadioApi.epg = '';
    RadioApi.rebuild();
  }

  /** 总表就是电台源解析出来的台；没设置源时为空 */
  private static rebuild(): void {
    RadioApi.arr = RadioApi.base;
    hilog.info(0x0000, 'TVBOX_RADIO', 'radio list rebuilt: base=%{public}d', RadioApi.base.length);
  }

  static has(): boolean {
    return RadioApi.arr.length > 0;
  }

  static list(): RadioStation[] {
    return RadioApi.arr;
  }

  static count(): number {
    return RadioApi.arr.length;
  }

  /** 电台源自身解析出多少个台（不含内置日本台） */
  static sourceCount(): number {
    return RadioApi.base.length;
  }

  static ageText(): string {
    if (RadioApi.loadedAt <= 0) {
      return '';
    }
    const h: number = Math.floor((Date.now() - RadioApi.loadedAt) / 3600000);
    if (h < 1) {
      return '刚刚更新';
    }
    if (h < 24) {
      return h + ' 小时前更新';
    }
    return Math.floor(h / 24) + ' 天前更新';
  }

  static isFresh(): boolean {
    return RadioApi.loadedAt > 0 && (Date.now() - RadioApi.loadedAt) < FRESH_MS;
  }

  /**
   * 拉电台源并落盘。返回空串表示成功，否则是给界面看的错误文案。
   * force=false 时，缓存还新鲜就直接跳过（不打扰用户）。
   */
  static async load(ctx: common.Context, force: boolean): Promise<string> {
    if (RadioApi.loading) {
      return '';
    }
    const src: string = RadioApi.src;
    if (src.length === 0) {
      return '还没有设置电台源';
    }
    if (!force && RadioApi.base.length > 0 && RadioApi.isFresh()) {
      return '';
    }
    RadioApi.loading = true;
    try {
      const text: string = await HttpUtil.getTextWith(src, '', UA);
      const list: RadioStation[] = RadioApi.parse(text);
      if (list.length === 0) {
        return '电台源里没有可用的台';
      }
      RadioApi.base = list;
      RadioApi.loadedAt = Date.now();
      RadioApi.epg = RadioApi.readEpg(text);
      RadioApi.rebuild();
      const pack: CachePack = { at: RadioApi.loadedAt, src: src, epg: RadioApi.epg, list: list };
      FileStore.writeText(ctx, F_CACHE, JSON.stringify(pack));
      hilog.info(0x0000, 'TVBOX_RADIO', 'radio source loaded: %{public}d stations', list.length);
      return '';
    } catch (e) {
      return (e as Error).message;
    } finally {
      RadioApi.loading = false;
    }
  }

  // ---------------- 解析 ----------------

  static parse(text: string): RadioStation[] {
    let t: string = text ?? '';
    if (t.length > 0 && t.charCodeAt(0) === 0xFEFF) {
      t = t.substring(1);
    }
    const head: string = t.trim();
    if (head.length === 0) {
      return [];
    }
    let list: RadioStation[] = [];
    if (head.startsWith('{') || head.startsWith('[')) {
      list = RadioApi.parseJson(head);
    }
    if (list.length === 0 && (head.startsWith('#EXTM3U') || head.indexOf('#EXTINF') >= 0)) {
      list = RadioApi.parseM3u(head);
    }
    if (list.length === 0 && head.toLowerCase().indexOf('[playlist]') >= 0) {
      list = RadioApi.parsePls(head);
    }
    if (list.length === 0) {
      list = RadioApi.parseTxt(head);
    }
    return list;
  }

  /** 节目单地址只从 JSON 顶层 epg 字段来，别的格式没有就是没有 */
  private static readEpg(text: string): string {
    const t: string = text.trim();
    if (!t.startsWith('{')) {
      return '';
    }
    try {
      const o = JSON.parse(t) as EpgField;
      return (o !== null && typeof o.epg === 'string') ? o.epg.trim() : '';
    } catch (e) {
      return '';
    }
  }

  private static parseJson(text: string): RadioStation[] {
    let parsed: Object | null = null;
    try {
      parsed = JSON.parse(text) as Object;
    } catch (e) {
      return [];
    }
    if (parsed === null) {
      return [];
    }
    const out: RadioStation[] = [];
    const index: Map<string, RadioStation> = new Map<string, RadioStation>();
    if (Array.isArray(parsed)) {
      RadioApi.fromRaw(out, index, parsed as RawStation[]);
      return out;
    }
    const pack = parsed as RawPack;
    if (Array.isArray(pack.stations)) {
      RadioApi.fromRaw(out, index, pack.stations);
    } else if (Array.isArray(pack.data)) {
      RadioApi.fromRaw(out, index, pack.data);
    }
    return out;
  }

  private static fromRaw(out: RadioStation[], index: Map<string, RadioStation>, items: RawStation[]): void {
    for (const r of items) {
      if (r === null || r === undefined) {
        continue;
      }
      const name: string = (r.name ?? '').trim();
      if (name.length === 0) {
        continue;
      }
      const sid: string = (r.sid ?? '').trim();
      const cat: string = (r.cat ?? r.category ?? '').trim();
      const loc: string = (r.loc ?? r.location ?? '').trim();
      const streams: string[] = [];
      const alt: string = (r.shazam !== undefined ? (r.shazam.stream ?? '') : '').trim();
      if (alt.length > 0) {
        streams.push(alt);
      }
      if (Array.isArray(r.streams)) {
        for (const u of r.streams) {
          streams.push(u);
        }
      }
      const raw: string = (r.stream_url ?? '');
      if (raw.length > 0) {
        for (const one of raw.split(';')) {
          streams.push(one);
        }
      }
      RadioApi.merge(out, index, sid, name, cat, loc, (r.country ?? '').trim(),
        (r.logo ?? '').trim(), streams);
    }
  }

  private static parseM3u(text: string): RadioStation[] {
    const out: RadioStation[] = [];
    const index: Map<string, RadioStation> = new Map<string, RadioStation>();
    let name: string = '';
    let group: string = '';
    let logo: string = '';
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith('#EXTINF')) {
        const comma: number = line.lastIndexOf(',');
        name = comma >= 0 ? line.substring(comma + 1).trim() : '';
        group = RadioApi.attr(line, 'group-title');
        logo = RadioApi.attr(line, 'tvg-logo');
        continue;
      }
      if (line.startsWith('#EXTGRP:')) {
        group = line.substring('#EXTGRP:'.length).trim();
        continue;
      }
      if (line.startsWith('#')) {
        continue;
      }
      if (!/^https?:\/\//i.test(line)) {
        continue;
      }
      const nm: string = name.length > 0 ? name : '电台';
      RadioApi.merge(out, index, '', nm, group, '', '', logo, [line]);
      name = '';
      logo = '';
    }
    return out;
  }

  private static parsePls(text: string): RadioStation[] {
    const titles: Map<string, string> = new Map<string, string>();
    const files: Map<string, string> = new Map<string, string>();
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      const eq: number = line.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const k: string = line.substring(0, eq).trim().toLowerCase();
      const v: string = line.substring(eq + 1).trim();
      if (k.startsWith('title')) {
        titles.set(k.substring('title'.length), v);
      } else if (k.startsWith('file')) {
        files.set(k.substring('file'.length), v);
      }
    }
    const out: RadioStation[] = [];
    const index: Map<string, RadioStation> = new Map<string, RadioStation>();
    files.forEach((url: string, n: string) => {
      const title: string = titles.get(n) ?? '';
      const nm: string = title.length > 0 ? title : ('电台 ' + n);
      RadioApi.merge(out, index, '', nm, '', '', '', '', [url]);
    });
    return out;
  }

  private static parseTxt(text: string): RadioStation[] {
    const out: RadioStation[] = [];
    const index: Map<string, RadioStation> = new Map<string, RadioStation>();
    let group: string = '';
    for (const raw of text.split('\n')) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('//')) {
        continue;
      }
      if (line.indexOf('#genre#') >= 0) {
        group = line.split(',')[0].replace('#genre#', '').trim();
        continue;
      }
      if (line.startsWith('#')) {
        continue;
      }
      const comma: number = line.indexOf(',');
      if (comma <= 0) {
        continue;
      }
      const name: string = line.substring(0, comma).trim();
      if (name.length === 0) {
        continue;
      }
      const urls: string[] = line.substring(comma + 1).split('#');
      RadioApi.merge(out, index, '', name, group, '', '', '', urls);
    }
    return out;
  }

  /** 取 #EXTINF 里的 key="value" 属性 */
  private static attr(line: string, key: string): string {
    const k: string = key + '="';
    const i: number = line.indexOf(k);
    if (i < 0) {
      return '';
    }
    const j: number = line.indexOf('"', i + k.length);
    return j > i ? line.substring(i + k.length, j) : '';
  }

  /**
   * 合并进结果：同一台（同 sid；没 sid 就按台名）重复出现时并流，
   * 只有一条线路能连是常态，多一条就多一次成功机会。没有 http 流的台直接丢。
   */
  private static merge(out: RadioStation[], index: Map<string, RadioStation>, sid: string, name: string,
    cat: string, loc: string, country: string, logo: string, streams: string[]): void {
    const good: string[] = [];
    for (const u of streams) {
      const c: string = (u ?? '').trim();
      if (/^https?:\/\//i.test(c) && good.indexOf(c) < 0) {
        good.push(c);
      }
    }
    if (good.length === 0) {
      return;
    }
    const key: string = sid.length > 0 ? sid : 'name:' + name;
    const hit: RadioStation | undefined = index.get(key);
    if (hit !== undefined) {
      for (const u of good) {
        if (hit.streams.indexOf(u) < 0) {
          hit.streams.push(u);
        }
      }
      if (hit.logo.length === 0 && logo.length > 0) {
        hit.logo = logo;
      }
      if (hit.cat.length === 0 && cat.length > 0) {
        hit.cat = cat;
      }
      return;
    }
    const st: RadioStation = {
      sid: key,
      name: name,
      cat: cat,
      loc: loc,
      country: country,
      logo: logo,
      streams: good
    };
    index.set(key, st);
    out.push(st);
  }

  /**
   * 界面上的六个大类。原始分类是几十种细分类（中文流行 / 怀旧金曲 / 电子舞曲…），
   * 直接铺给用户选会变成一堵墙。归并规则宁粗不细：宁可少一个分类，也不要十个冷门类。
   */
  static groupOf(s: RadioStation): string {
    if (s.country.length > 0 && s.country !== '中国') {
      return '国外';
    }
    const c: string = s.cat;
    if (c.indexOf('交通') >= 0) {
      return '交通';
    }
    if (c.indexOf('音乐') >= 0 || c.indexOf('流行') >= 0 || c.indexOf('古典') >= 0
      || c.indexOf('爵士') >= 0 || c.indexOf('摇滚') >= 0 || c.indexOf('金曲') >= 0
      || c.indexOf('舞曲') >= 0 || c.indexOf('乡村') >= 0 || c.indexOf('嘻哈') >= 0) {
      return '音乐';
    }
    if (c.indexOf('综合') >= 0 || c.indexOf('网络') >= 0 || c.indexOf('电视') >= 0) {
      return '综合';
    }
    return '其他';
  }

  /** 分类下拉里的条目，顺序即展示顺序 */
  static groups(): string[] {
    return ['全部电台', '音乐', '交通', '综合', '国外', '其他'];
  }

  static countOf(group: string): number {
    if (group === '全部电台') {
      return RadioApi.arr.length;
    }
    let n: number = 0;
    for (const s of RadioApi.arr) {
      if (RadioApi.groupOf(s) === group) {
        n++;
      }
    }
    return n;
  }

  static find(sid: string): RadioStation | null {
    for (const s of RadioApi.arr) {
      if (s.sid === sid) {
        return s;
      }
    }
    return null;
  }

  /**
   * 精选六格。
   *
   * 不用「排行榜」——那种数据每天都在变，昨晚的第六名今天可能是个没人听的小台，
   * 而这几格是给用户当快捷键用的，稳定比新鲜重要。按名字挑，挑不到就顺位补。
   */
  private static readonly PRESET_NAMES: string[] = [
    '中国之声', '音乐之声', '经济之声', '环球资讯广播', '华语环球广播',
    '北京交通广播', '北京音乐广播', '北京新闻广播', '上海新闻广播', '上海交通广播',
    '第一财经广播', '动感101', '长三角之声', '经典947', 'BBC World Service'
  ];
  /** 精选格数：3 行 × 5 列 */
  private static readonly PRESET_N: number = 15;

  static presets(): RadioStation[] {
    const out: RadioStation[] = [];
    const used: Set<string> = new Set<string>();
    for (const want of RadioApi.PRESET_NAMES) {
      const hit: RadioStation | null = RadioApi.matchName(want);
      if (hit !== null && !used.has(hit.sid)) {
        out.push(hit);
        used.add(hit.sid);
      }
    }
    if (out.length < RadioApi.PRESET_N) {
      // 兜底一：优先有台标的，格子好看
      for (const s of RadioApi.arr) {
        if (out.length >= RadioApi.PRESET_N) {
          break;
        }
        if (!used.has(s.sid) && s.logo.length > 0) {
          out.push(s);
          used.add(s.sid);
        }
      }
    }
    if (out.length < RadioApi.PRESET_N) {
      // 兜底二：自定义源多半没有台标，有台就填，保证格子不空
      for (const s of RadioApi.arr) {
        if (out.length >= RadioApi.PRESET_N) {
          break;
        }
        if (!used.has(s.sid)) {
          out.push(s);
          used.add(s.sid);
        }
      }
    }
    return out;
  }

  /** 名字匹配：先全等，再包含（「北京交通广播」vs「北京交通广播 FM103.9」） */
  private static matchName(want: string): RadioStation | null {
    for (const s of RadioApi.arr) {
      if (s.name === want) {
        return s;
      }
    }
    for (const s of RadioApi.arr) {
      if (s.name.indexOf(want) >= 0 || want.indexOf(s.name) >= 0) {
        return s;
      }
    }
    return null;
  }
}
