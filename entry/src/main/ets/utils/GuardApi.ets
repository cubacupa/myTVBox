import { SiteCfg } from '../model/TvBoxModels';
import { VodItem, VodDetail, VodClass } from '../model/VodItem';
import { GuardSite, GuardRule } from './GuardSite';
import { guardNative } from './GuardNative';
import { guardHttpServer } from './GuardHttpServer';
import { guardLog, guardWarn } from './GuardLog';

/**
 * Guard 站点（type=3 + 加壳插件）的数据适配层。
 *
 * 规则来自 GuardSite（插件静态解包），执行在 native QuickJS 里。
 * 这里只做两件事：把参数按 DRPY 约定摆好，把返回的 JSON 归一成现有模型。
 */

interface GuardClassRaw {
  type_id?: string;
  type_name?: string;
}

interface GuardItemRaw {
  vod_id?: string;
  vod_name?: string;
  vod_pic?: string;
  vod_remarks?: string;
  type_name?: string;
}

interface GuardListRaw {
  page?: number;
  pagecount?: number;
  total?: number;
  list?: GuardItemRaw[];
}

interface GuardDetailRaw {
  vod_id?: string;
  vod_name?: string;
  vod_pic?: string;
  vod_remarks?: string;
  type_name?: string;
  vod_content?: string;
  vod_play_from?: string;
  vod_play_url?: string;
}

interface GuardDetailWrapRaw {
  list?: GuardDetailRaw[];
}

interface GuardPlayRaw {
  parse?: number;
  url?: string;
}

export interface GuardListResult {
  items: VodItem[];
  page: number;
  pageCount: number;
  total: number;
}

export class GuardApi {
  /**
   * 最近一次 getDetail 里插件请求最多的 origin。
   * 站点域名只存在于插件字节码中，ArkTS 侧唯一的获取途径就是这个观测值。
   */
  static lastOrigin: string = '';

  /** 取规则并准备执行环境；失败返回 false，调用方当作空结果 */
  private static async ready(site: SiteCfg): Promise<boolean> {
    try {
      const rule: GuardRule | null = await GuardSite.ruleOf(site);
      if (rule === null) {
        guardWarn('rule missing: ' + site.name);
        return false;
      }
      await guardNative.prepare(rule.rule);
      guardLog('ready: ' + site.name);
      return true;
    } catch (e) {
      const err = e as Error;
      guardWarn('ready failed: ' + site.name + ' / ' + String(err.message));
      return false;
    }
  }

  /** 执行一次规则方法，出错返回空串（调用方一律当空结果处理） */
  private static async invoke(method: string, args: Object[]): Promise<string> {
    try {
      return await guardNative.call(method, args);
    } catch (e) {
      const err = e as Error;
      guardWarn(method + ' failed: ' + String(err.message).slice(0, 1000));
      return '';
    }
  }

  /**
   * 规则方法可能返回对象、也可能返回 JSON 字符串，且偶尔被多包一层引号。
   * 这里统一剥到「以 { 或 [ 开头的 JSON 文本」。
   */
  private static unwrap(raw: string): string {
    if (raw.length === 0) {
      return '';
    }
    const head: string = raw.charAt(0);
    if (head === '{' || head === '[') {
      return raw;
    }
    try {
      const v: Object = JSON.parse(raw) as Object;
      if (typeof v === 'string') {
        return v as string;
      }
    } catch (e) {
      // 不是 JSON，原样返回
    }
    return raw;
  }

  static async getClasses(site: SiteCfg): Promise<VodClass[]> {
    if (!await GuardApi.ready(site)) {
      return [];
    }
    const raw: string = GuardApi.unwrap(await GuardApi.invoke('home', [true]));
    if (raw.length === 0) {
      return [];
    }
    let home: Record<string, Object> | null = null;
    try {
      home = JSON.parse(raw) as Record<string, Object>;
    } catch (e) {
      guardWarn('home not json');
      return [];
    }
    // 'class' 是保留字，只能走 Record 下标
    const rawCls: Object | undefined = home === null ? undefined : home['class'];
    const src: GuardClassRaw[] = rawCls === undefined ? [] : (rawCls as GuardClassRaw[]);
    const out: VodClass[] = [];
    for (const c of src) {
      const id: string = c.type_id ?? '';
      const name: string = c.type_name ?? '';
      if (id.length === 0 || name.length === 0) {
        continue;
      }
      out.push({ type_id: id, type_name: name });
    }
    guardLog('classes: ' + out.length);
    return out;
  }

  static async getList(site: SiteCfg, typeId: string, page: number): Promise<GuardListResult> {
    const empty: GuardListResult = { items: [], page: page, pageCount: 1, total: 0 };
    if (!await GuardApi.ready(site)) {
      return empty;
    }
    const filter: Record<string, Object> = {};
    const args: Object[] = [typeId, page, true, filter];
    const raw: string = GuardApi.unwrap(await GuardApi.invoke('category', args));
    if (raw.length === 0) {
      return empty;
    }
    return GuardApi.toList(raw, page);
  }

  static async search(site: SiteCfg, wd: string, page: number): Promise<GuardListResult> {
    const empty: GuardListResult = { items: [], page: page, pageCount: 1, total: 0 };
    if (!await GuardApi.ready(site)) {
      return empty;
    }
    const args: Object[] = [wd, false, page];
    const raw: string = GuardApi.unwrap(await GuardApi.invoke('search', args));
    if (raw.length === 0) {
      return empty;
    }
    return GuardApi.toList(raw, page);
  }

  private static toList(raw: string, page: number): GuardListResult {
    let data: GuardListRaw | null = null;
    try {
      data = JSON.parse(raw) as GuardListRaw;
    } catch (e) {
      guardWarn('list not json');
      return { items: [], page: page, pageCount: 1, total: 0 };
    }
    const src: GuardItemRaw[] = data === null ? [] : (data.list ?? []);
    const items: VodItem[] = [];
    for (const it of src) {
      const id: string = it.vod_id ?? '';
      if (id.length === 0) {
        continue;
      }
      const item: VodItem = {
        vod_id: id,
        vod_name: it.vod_name ?? '',
        vod_pic: it.vod_pic ?? '',
        vod_remarks: it.vod_remarks ?? ''
      };
      if (it.type_name !== undefined) {
        item.type_name = it.type_name;
      }
      items.push(item);
    }
    guardLog('list: ' + items.length + ' items');
    return {
      items: items,
      page: data === null ? page : (data.page ?? page),
      pageCount: data === null ? 1 : (data.pagecount ?? 1),
      total: data === null ? items.length : (data.total ?? items.length)
    };
  }

  static async getDetail(site: SiteCfg, ids: string): Promise<VodDetail | null> {
    if (!await GuardApi.ready(site)) {
      return null;
    }
    // 插件请求的 origin 只有它自己知道（域名写在字节码里）。详情这一轮开始清点，
    // 结束后取请求最多的那个 —— 需要开浏览器代过验证时用它拼站点页面地址。
    guardHttpServer.resetOrigins();
    const raw: string = GuardApi.unwrap(await GuardApi.invoke('detail', [ids]));
    GuardApi.lastOrigin = guardHttpServer.topOrigin();
    if (raw.length === 0) {
      return null;
    }
    let wrap: GuardDetailWrapRaw | null = null;
    try {
      wrap = JSON.parse(raw) as GuardDetailWrapRaw;
    } catch (e) {
      guardWarn('detail not json');
      return null;
    }
    const list: GuardDetailRaw[] = wrap === null ? [] : (wrap.list ?? []);
    if (list.length === 0) {
      return null;
    }
    const d: GuardDetailRaw = list[0];
    const out: VodDetail = {
      vod_id: d.vod_id ?? ids,
      vod_name: d.vod_name ?? '',
      vod_pic: d.vod_pic ?? '',
      vod_remarks: d.vod_remarks ?? '',
      vod_content: d.vod_content ?? '',
      vod_play_from: d.vod_play_from ?? '',
      vod_play_url: d.vod_play_url ?? ''
    };
    if (d.type_name !== undefined) {
      out.type_name = d.type_name;
    }
    guardLog('detail: ' + out.vod_name + ' from=' + out.vod_play_from);
    return out;
  }

  /**
   * 把一集解析成可直接播放的地址。
   * 网盘分享链（mmshare://）与本身就是直链的情况原样返回，交给调用方判断。
   */
  static async play(site: SiteCfg, flag: string, id: string): Promise<string> {
    if (!await GuardApi.ready(site)) {
      return '';
    }
    const raw: string = GuardApi.unwrap(await GuardApi.invoke('play', [flag, id, []]));
    if (raw.length === 0) {
      return '';
    }
    let got: GuardPlayRaw | null = null;
    try {
      got = JSON.parse(raw) as GuardPlayRaw;
    } catch (e) {
      guardWarn('play not json');
      return '';
    }
    return got === null ? '' : (got.url ?? '');
  }
}
