import { common } from '@kit.AbilityKit';
import { FileStore } from './FileStore';

/**
 * 收藏 / 播放历史。
 * 都用应用私有目录下的 JSON 文件存，历史按时间倒序、同一影片去重、最多 100 条。
 */

/** 条目来源：站点采集 / 豆瓣榜单 / Bangumi 周历 */
export const PROVIDER_SITE: string = 'site';
export const PROVIDER_DB: string = 'db';
export const PROVIDER_BGM: string = 'bgm';

export interface VodMark {
  siteKey: string;
  vodId: string;
  name: string;
  pic: string;
  remarks: string;
  time: number;
  /**
   * 影片所属分类名（详情页 d.type_name）。历史页靠它判断是不是敏感词分类下的片子。
   * 可选：升级前的老记录没有这个字段，历史页会退回按片名兜底。
   */
  typeName?: string;
  /**
   * 条目来源，取值见上面的 PROVIDER_*。
   * 可选：升级前的记录没有这个字段，读取时按 siteKey 前缀推断（@db / @bgm / 其它=site），
   * 并在第一次读到老数据时补写回文件。站点 id 放在 siteKey/vodId 里没有变，
   * 所以去重比较仍然只看这两个字段，不受 provider 影响。
   */
  provider?: string;
}

const F_FAV: string = 'tvbox_fav.json';
const F_HIS: string = 'tvbox_history.json';
const HIS_MAX: number = 100;

export class MarkStore {
  /**
   * 从 siteKey 推断来源。豆瓣榜单卡片是 '@db'，Bangumi 周历是 '@bgm'，
   * 其余全是真实站点 key。
   */
  static providerOf(siteKey: string): string {
    if (siteKey === '@db' || siteKey.startsWith('@db')) {
      return PROVIDER_DB;
    }
    if (siteKey === '@bgm' || siteKey.startsWith('@bgm')) {
      return PROVIDER_BGM;
    }
    return PROVIDER_SITE;
  }

  /** 补齐单条记录的 provider（原地改，返回是否动过） */
  private static ensureProvider(m: VodMark): boolean {
    if (m.provider !== undefined && m.provider.length > 0) {
      return false;
    }
    m.provider = MarkStore.providerOf(m.siteKey);
    return true;
  }

  private static read(ctx: common.Context, name: string): VodMark[] {
    const text = FileStore.readText(ctx, name);
    if (!text) {
      return [];
    }
    let list: VodMark[] = [];
    try {
      list = JSON.parse(text) as VodMark[];
    } catch (e) {
      return [];
    }
    if (list === null || list === undefined) {
      return [];
    }
    // 老文件没有 provider：补在内存里，顺手回写一次，免得以后每读一次都要推
    let dirty: boolean = false;
    for (const m of list) {
      if (MarkStore.ensureProvider(m)) {
        dirty = true;
      }
    }
    if (dirty) {
      MarkStore.write(ctx, name, list);
    }
    return list;
  }

  private static write(ctx: common.Context, name: string, list: VodMark[]): void {
    FileStore.writeText(ctx, name, JSON.stringify(list));
  }

  // ---------- 收藏 ----------
  static listFav(ctx: common.Context): VodMark[] {
    return MarkStore.read(ctx, F_FAV);
  }

  static isFav(ctx: common.Context, siteKey: string, vodId: string): boolean {
    for (const m of MarkStore.read(ctx, F_FAV)) {
      if (m.siteKey === siteKey && m.vodId === vodId) {
        return true;
      }
    }
    return false;
  }

  // 返回切换后的状态：true = 已收藏
  static toggleFav(ctx: common.Context, mark: VodMark): boolean {
    MarkStore.ensureProvider(mark);
    const list = MarkStore.read(ctx, F_FAV);
    const out: VodMark[] = [];
    let removed = false;
    for (const m of list) {
      if (m.siteKey === mark.siteKey && m.vodId === mark.vodId) {
        removed = true;
        continue;
      }
      out.push(m);
    }
    if (!removed) {
      out.unshift(mark);
    }
    MarkStore.write(ctx, F_FAV, out);
    return !removed;
  }

  static removeFav(ctx: common.Context, siteKey: string, vodId: string): void {
    const out: VodMark[] = [];
    for (const m of MarkStore.read(ctx, F_FAV)) {
      if (m.siteKey === siteKey && m.vodId === vodId) {
        continue;
      }
      out.push(m);
    }
    MarkStore.write(ctx, F_FAV, out);
  }

  static clearFav(ctx: common.Context): void {
    MarkStore.write(ctx, F_FAV, []);
  }

  // ---------- 历史 ----------
  static listHistory(ctx: common.Context): VodMark[] {
    return MarkStore.read(ctx, F_HIS);
  }

  static addHistory(ctx: common.Context, mark: VodMark): void {
    MarkStore.ensureProvider(mark);
    const list = MarkStore.read(ctx, F_HIS);
    const out: VodMark[] = [mark];
    for (const m of list) {
      if (m.siteKey === mark.siteKey && m.vodId === mark.vodId) {
        continue;
      }
      out.push(m);
    }
    while (out.length > HIS_MAX) {
      out.pop();
    }
    MarkStore.write(ctx, F_HIS, out);
  }

  static removeHistory(ctx: common.Context, siteKey: string, vodId: string): void {
    const out: VodMark[] = [];
    for (const m of MarkStore.read(ctx, F_HIS)) {
      if (m.siteKey === siteKey && m.vodId === vodId) {
        continue;
      }
      out.push(m);
    }
    MarkStore.write(ctx, F_HIS, out);
  }

  static clearHistory(ctx: common.Context): void {
    MarkStore.write(ctx, F_HIS, []);
  }

  /**
   * 用详情页取到的最新海报地址修正历史 / 收藏里的旧值。
   * 图床域名会失效（img.pan.kg 之类），老记录存的地址早就打不开了；
   * 详情页每打开一次就顺手刷新，列表页才不会一直守着死链显示空框。
   * 只改 pic 字段，不动 time / 不重排，点开看一眼不会把记录顶到最前。
   */
  static patchPic(ctx: common.Context, siteKey: string, vodId: string, pic: string): void {
    if (pic.length === 0 || (!pic.startsWith('http') && !pic.startsWith('file'))) {
      return;
    }
    const names: string[] = [F_HIS, F_FAV];
    for (let i = 0; i < names.length; i++) {
      const list: VodMark[] = MarkStore.read(ctx, names[i]);
      let changed: boolean = false;
      for (const m of list) {
        if (m.siteKey === siteKey && m.vodId === vodId && m.pic !== pic) {
          m.pic = pic;
          changed = true;
        }
      }
      if (changed) {
        MarkStore.write(ctx, names[i], list);
      }
    }
  }

  /**
   * 给老历史记录补分类名：详情页打开旧片子时顺手补上，历史页就能精确隐藏敏感分类。
   * 只改字段，不动 time、不重排，所以「点开看一眼」不会把旧记录顶到列表最前。
   */
  static patchHistoryType(ctx: common.Context, siteKey: string, vodId: string, typeName: string): void {
    const list = MarkStore.read(ctx, F_HIS);
    let changed: boolean = false;
    for (const m of list) {
      if (m.siteKey === siteKey && m.vodId === vodId && m.typeName !== typeName) {
        m.typeName = typeName;
        changed = true;
      }
    }
    if (changed) {
      MarkStore.write(ctx, F_HIS, list);
    }
  }
}
