import { common } from '@kit.AbilityKit';
import { FileStore } from './FileStore';
import { BuiltinConfig } from './BuiltinConfig';
import { AppState } from './AppState';
import { SiteCfg } from '../model/TvBoxModels';

/**
 * 「自己的 Default」：把从别的接口里试出来能出内容的站点，一个个收进内置 Default。
 *
 * 背景：内置 Default 原本是代码里写死的一条采集站。用户导入第三方配置 → 试出
 * 能播的站 → 想把这条留下来，但第三方接口会失效、会被换掉。所以这里单独存一份
 * 用户收集的站点清单（私有目录 tvbox_my_sites.json），BuiltinConfig.text() 会把它
 * 和内置站拼成同一份配置文本；之后在地址簿里点「Default」就能看到全部成果。
 *
 * 设计取舍：
 * - 收的是站点本身（key/name/type/api/ext…），不是配置地址，所以源接口挂了也不影响；
 * - 按 api 去重（大小写、结尾斜杠不敏感），同一条站从两个接口里试到也只留一份；
 * - 只收 AppState.isUsable 的站点（type 0/1 + http api），spider 站收进来也跑不了；
 * - 内置 bfzy 视为「本来就在 Default」，不允许移出；
 * - 这个文件不参与 ConfigStore.clearAll：清空配置是重置接口，不该把慢慢收集的成果抹掉。
 */

const F_MY: string = 'tvbox_my_sites.json';
/** 用户从 Default 移除的内置站 api（内置站写死在代码里，光删收集清单没用） */
const F_REMOVED: string = 'tvbox_removed_builtin.json';

/**
 * 首启预置：原版（com.moviebox.tv）里已经收进 Default 的 6 个站点。
 * 现代版是独立包名，沙箱按应用隔离，读不到原版那份 tvbox_my_sites.json，
 * 所以这里把清单原样带过来；只在文件不存在时写一次，用户之后自己删光了也不会再冒出来。
 */
const SEED_SITES: string = '[{"key":"虎牙","name":"🐯虎牙采集","type":1,' +
  '"api":"https://www.huyaapi.com/api.php/provide/vod/from/hym3u8",' +
  '"searchable":true,"quickSearch":true,"filterable":false},' +
  '{"key":"百度","name":"🎏百度┃采集","type":1,' +
  '"api":"https://api.apibdzy.com/api.php/provide/vod/?ac=list",' +
  '"searchable":true,"quickSearch":true,"filterable":false},' +
  '{"key":"source_1016684692","name":"📡 速博","type":1,' +
  '"api":"https://ys.cxkjg.cn/api/provide/vod?source=1016684692",' +
  '"searchable":true,"quickSearch":true,"filterable":true},' +
  '{"key":"source_1208629981","name":"📡 HD(SN)","type":1,' +
  '"api":"https://ys.cxkjg.cn/api/provide/vod?source=1208629981",' +
  '"searchable":true,"quickSearch":true,"filterable":true},' +
  '{"key":"source_4194624554","name":"📡 U酷","type":1,' +
  '"api":"https://ys.cxkjg.cn/api/provide/vod?source=4194624554",' +
  '"searchable":true,"quickSearch":true,"filterable":true},' +
  '{"key":"source_531717376","name":"📡 樱花","type":1,' +
  '"api":"https://ys.cxkjg.cn/api/provide/vod?source=531717376",' +
  '"searchable":true,"quickSearch":true,"filterable":true}]';

/** 落盘结构：字段与配置 JSON 里的 sites 元素完全一致，可直接拼回配置文本 */
interface MySiteRec {
  key?: string;
  name?: string;
  type?: number;
  api?: string;
  ext?: string;
  searchable?: boolean;
  quickSearch?: boolean;
  filterable?: boolean;
  jar?: string;
  playerType?: number;
}

export class MySitesStore {
  /** 启动时读盘并同步给 BuiltinConfig，之后所有取内置文本的地方都能带上收集成果 */
  static init(ctx: common.Context): void {
    if (!FileStore.exists(ctx, F_MY) && SEED_SITES.length > 2) {
      FileStore.writeText(ctx, F_MY, SEED_SITES);
    }
    BuiltinConfig.setRemovedApis(MySitesStore.readRemoved(ctx));
    MySitesStore.sync(MySitesStore.read(ctx));
  }

  /** 读取被移除的内置站 api（已归一化） */
  private static readRemoved(ctx: common.Context): string[] {
    const txt: string = FileStore.readText(ctx, F_REMOVED);
    if (!txt) {
      return [];
    }
    try {
      const arr = JSON.parse(txt) as string[];
      if (!Array.isArray(arr)) {
        return [];
      }
      const out: string[] = [];
      for (const a of arr) {
        if (typeof a === 'string' && a.length > 0) {
          const key: string = MySitesStore.normApi(a);
          if (out.indexOf(key) < 0) {
            out.push(key);
          }
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  private static writeRemoved(ctx: common.Context, arr: string[]): boolean {
    return FileStore.writeText(ctx, F_REMOVED, JSON.stringify(arr));
  }

  /** 恢复全部内置站（清空移除清单），返回可直接显示的提示 */
  static restoreBuiltins(ctx: common.Context): string {
    if (!MySitesStore.writeRemoved(ctx, [])) {
      return '保存失败：本地文件写不进去';
    }
    BuiltinConfig.setRemovedApis([]);
    return '已恢复全部内置资源站';
  }

  /** 还有几个内置站被移除（UI 用它决定显不显示「恢复」按钮） */
  static removedBuiltinCount(ctx: common.Context): number {
    return MySitesStore.readRemoved(ctx).length;
  }

  static count(ctx: common.Context): number {
    return MySitesStore.read(ctx).length;
  }

  /** 内置站数量：Default 里这几条不落盘、也删不掉，所有计数都要带上 */
  static builtinCount(): number {
    return BuiltinConfig.BUILTIN_APIS.length;
  }

  /** 这条 api 是不是 Default 自带的内置站（暴风 / 醉影4K） */
  static isBuiltin(api: string): boolean {
    const key: string = MySitesStore.normApi(api);
    if (key.length === 0) {
      return false;
    }
    for (const a of BuiltinConfig.BUILTIN_APIS) {
      if (key === MySitesStore.normApi(a)) {
        return true;
      }
    }
    return false;
  }

  /** 已收站点的规范化 api（含内置站），UI 用它判断「✓ 已收」 */
  static apis(ctx: common.Context): string[] {
    const out: string[] = [];
    for (const a of BuiltinConfig.BUILTIN_APIS) {
      out.push(MySitesStore.normApi(a));
    }
    for (const r of MySitesStore.read(ctx)) {
      out.push(MySitesStore.normApi(r.api ?? ''));
    }
    return out;
  }

  static contains(ctx: common.Context, api: string): boolean {
    const key: string = MySitesStore.normApi(api);
    if (key.length === 0) {
      return false;
    }
    if (MySitesStore.isBuiltin(key)) {
      return true;
    }
    for (const r of MySitesStore.read(ctx)) {
      if (MySitesStore.normApi(r.api ?? '') === key) {
        return true;
      }
    }
    return false;
  }

  /** 点一下加入，再点一下移出；返回可直接显示给用户的提示 */
  static toggle(ctx: common.Context, s: SiteCfg): string {
    if (!AppState.isUsable(s)) {
      return '这个站点需要 spider 引擎，收进 Default 也播不了';
    }
    const api: string = (s.api ?? '').trim();
    const key: string = MySitesStore.siteId(s);
    if (key.length === 0) {
      return '这个站点没有 api 地址，无法收藏';
    }
    if (MySitesStore.isBuiltin(key)) {
      return '这是 Default 自带的内置站点，不用收';
    }
    const arr: MySiteRec[] = MySitesStore.read(ctx);
    let hit: number = -1;
    for (let i = 0; i < arr.length; i++) {
      if (MySitesStore.siteIdRec(arr[i]) === key) {
        hit = i;
        break;
      }
    }
    let msg: string;
    let next: MySiteRec[];
    if (hit >= 0) {
      const nm: string = (arr[hit].name ?? '').trim();
      next = [];
      for (let i = 0; i < arr.length; i++) {
        if (i !== hit) {
          next.push(arr[i]);
        }
      }
      msg = '已从 Default 移出「' + (nm.length > 0 ? nm : '站点') + '」';
    } else {
      const rec: MySiteRec = {
        key: s.key,
        name: s.name,
        type: s.type,
        api: api,
        searchable: s.searchable,
        quickSearch: s.quickSearch,
        filterable: s.filterable
      };
      if ((s.ext ?? '').length > 0) {
        rec.ext = s.ext;
      }
      if ((s.jar ?? '').length > 0) {
        rec.jar = s.jar;
      }
      if (s.playerType !== 0) {
        rec.playerType = s.playerType;
      }
      next = [];
      for (const r of arr) {
        next.push(r);
      }
      next.push(rec);
      const nm: string = (s.name ?? '').trim();
      msg = '已收进 Default：' + (nm.length > 0 ? nm : api);
    }
    if (!MySitesStore.write(ctx, next)) {
      return '保存失败：本地文件写不进去';
    }
    return msg + '（Default 现在共 ' + (next.length + MySitesStore.builtinCount()) + ' 个站点）';
  }

  /** 站点身份键：按 api 归一化 */
  static siteId(s: SiteCfg): string {
    return MySitesStore.normApi(s.api ?? '');
  }

  /** 落盘记录的身份键（ArkTS 不做结构化类型，单独开一个入口） */
  static siteIdRec(r: MySiteRec): string {
    return MySitesStore.normApi(r.api ?? '');
  }

  /** 按站点身份键删：内置站写进移除清单，用户收集站从收集清单里删 */
  static removeSite(ctx: common.Context, s: SiteCfg): string {
    const key: string = MySitesStore.siteId(s);
    if (key.length === 0) {
      return '这个站点没有 api 地址，删不了';
    }
    // 内置站写死在 BuiltinConfig 里，不在收集清单中；只能记进移除清单让 text() 跳过
    if (MySitesStore.isBuiltin(s.api ?? '')) {
      const removed: string[] = MySitesStore.readRemoved(ctx);
      if (removed.indexOf(key) < 0) {
        removed.push(key);
      }
      if (!MySitesStore.writeRemoved(ctx, removed)) {
        return '保存失败：本地文件写不进去';
      }
      BuiltinConfig.setRemovedApis(removed);
      return '已移除内置站点「' + ((s.name ?? '').trim() || '站点') + '」，可在资源站处恢复';
    }
    const arr: MySiteRec[] = MySitesStore.read(ctx);
    const next: MySiteRec[] = [];
    let name: string = '';
    let hit: boolean = false;
    for (const r of arr) {
      if (MySitesStore.siteIdRec(r) === key) {
        hit = true;
        name = (r.name ?? '').trim();
      } else {
        next.push(r);
      }
    }
    if (!hit) {
      return '这条站点不在你收集的 Default 清单里，不能删';
    }
    if (!MySitesStore.write(ctx, next)) {
      return '保存失败：本地文件写不进去';
    }
    return '已从 Default 删除「' + (name.length > 0 ? name : '站点') + '」';
  }

  /**
   * 载入 Kazumi 规则时用：按 api 归一化后对照，
   * 已有同一条就原地换新（规则内容可能被官方改过），没有就追加。
   * 与 toggle 的区别在于不会把已存在的站点删掉。
   */
  static save(ctx: common.Context, s: SiteCfg): string {
    if (!AppState.isUsable(s)) {
      return '这个站点需要 spider 引擎，收进 Default 也播不了';
    }
    const api: string = (s.api ?? '').trim();
    const key: string = MySitesStore.siteId(s);
    if (key.length === 0) {
      return '这个站点没有 api 地址，无法收进 Default';
    }
    if (MySitesStore.isBuiltin(api)) {
      return '这是 Default 自带的内置站点，不用再收';
    }
    const rec: MySiteRec = MySitesStore.recOf(s);
    const arr: MySiteRec[] = MySitesStore.read(ctx);
    const next: MySiteRec[] = [];
    let hit: boolean = false;
    for (const r of arr) {
      if (!hit && MySitesStore.siteIdRec(r) === key) {
        next.push(rec);
        hit = true;
      } else {
        next.push(r);
      }
    }
    if (!hit) {
      next.push(rec);
    }
    if (!MySitesStore.write(ctx, next)) {
      return '保存失败：本地文件写不进去';
    }
    const nm: string = (s.name ?? '').trim();
    return (hit ? '已更新：' : '已加入 Default：') + (nm.length > 0 ? nm : api);
  }

  /** 站点对象 → 落盘记录（save / toggle 共用） */
  private static recOf(s: SiteCfg): MySiteRec {
    const rec: MySiteRec = {
      key: s.key,
      name: s.name,
      type: s.type,
      api: (s.api ?? '').trim(),
      searchable: s.searchable,
      quickSearch: s.quickSearch,
      filterable: s.filterable
    };
    if ((s.ext ?? '').length > 0) {
      rec.ext = s.ext;
    }
    if ((s.jar ?? '').length > 0) {
      rec.jar = s.jar;
    }
    if (s.playerType !== 0) {
      rec.playerType = s.playerType;
    }
    return rec;
  }

  private static read(ctx: common.Context): MySiteRec[] {
    const txt: string = FileStore.readText(ctx, F_MY);
    if (!txt) {
      return [];
    }
    try {
      const arr = JSON.parse(txt) as MySiteRec[];
      if (!Array.isArray(arr)) {
        return [];
      }
      const out: MySiteRec[] = [];
      for (const r of arr) {
        if (r !== null && typeof r === 'object' && ((r.api ?? '').trim().length > 0)) {
          out.push(r);
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  private static write(ctx: common.Context, arr: MySiteRec[]): boolean {
    const ok: boolean = FileStore.writeText(ctx, F_MY, JSON.stringify(arr));
    // 写盘失败也要更新内存，至少本次运行内切回 Default 能看到
    MySitesStore.sync(arr);
    return ok;
  }

  /** 把清单同步成 BuiltinConfig 可以直接拼接的站点 JSON 片段 */
  private static sync(arr: MySiteRec[]): void {
    const parts: string[] = [];
    for (const r of arr) {
      parts.push(JSON.stringify(r));
    }
    BuiltinConfig.setExtras(parts);
  }

  /** api 归一化：忽略大小写与结尾斜杠，避免同一条站被收两次（设置页也要用） */
  static normApi(api: string): string {
    let s: string = (api ?? '').trim().toLowerCase();
    while (s.length > 0 && s.charAt(s.length - 1) === '/') {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }
}
