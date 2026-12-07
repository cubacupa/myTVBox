import { common } from '@kit.AbilityKit';
import { FileStore } from './FileStore';
import { AppState } from './AppState';
import { SiteCfg } from '../model/TvBoxModels';
import { MySitesStore } from './MySitesStore';

/**
 * 番剧站池：type=9 的 Kazumi 规则站单独存一份，不跟着点播配置走。
 *
 * 为什么要单独存：番剧站原本只存在于「当前点播配置的 sites 里」，于是
 *   1. 换一份点播配置（哪怕只是想换个影视源）→ 番剧站全没了；
 *   2. 把一份带规则站的配置设成**直播源** → 里面的 sites 根本没被采用，番剧站也没进来。
 * 番剧和点播是两条独立链路，站点的寿命不该和点播配置绑定。
 *
 * 所以：任何一次载入配置（点播 / 直播 / 多仓 / 手动填规则）解析出的 type=9 站点，
 * 都收进这里并落盘；番剧页、搜索页、设置页的番剧站列表统一读这个池。
 * 池子不会因为换配置而清空，只有用户主动删文件才消失。
 */
const F_BGM: string = 'tvbox_bgm_sites.json';

export class BgmSiteStore {
  private static ctx: common.Context | null = null;

  /** 启动时读盘，灌进 AppState.bgmPool */
  static init(ctx: common.Context): void {
    BgmSiteStore.ctx = ctx;
    AppState.bgmPool = BgmSiteStore.read(ctx);
  }

  /** 把一组站点里的 type=9 收进池子（同一条规则原地换新） */
  static absorb(sites: SiteCfg[]): void {
    if (sites === null || sites === undefined || sites.length === 0) {
      return;
    }
    let touched: boolean = false;
    for (const s of sites) {
      if (s === null || s === undefined || s.type !== 9) {
        continue;
      }
      const id: string = BgmSiteStore.idOf(s);
      if (id.length === 0) {
        continue;
      }
      let hit: number = -1;
      for (let i = 0; i < AppState.bgmPool.length; i++) {
        if (BgmSiteStore.idOf(AppState.bgmPool[i]) === id) {
          hit = i;
          break;
        }
      }
      if (hit >= 0) {
        // 规则 JSON 可能被官方改过，按新内容覆盖
        AppState.bgmPool[hit] = s;
      } else {
        AppState.bgmPool.push(s);
      }
      touched = true;
    }
    if (touched) {
      BgmSiteStore.persist();
    }
  }

  /** 手动载入单个规则站（设置页「载入」按钮） */
  static add(site: SiteCfg): void {
    BgmSiteStore.absorb([site]);
  }

  /** 池子里的站点身份：api 归一化，没有 api 时退回 key */
  static idOf(s: SiteCfg): string {
    const api: string = MySitesStore.normApi(s.api ?? '');
    if (api.length > 0) {
      return api;
    }
    return (s.key ?? '').trim();
  }

  static has(id: string): boolean {
    if (id.length === 0) {
      return false;
    }
    for (const s of AppState.bgmPool) {
      if (BgmSiteStore.idOf(s) === id) {
        return true;
      }
    }
    return false;
  }

  private static persist(): void {
    if (BgmSiteStore.ctx === null) {
      return;
    }
    FileStore.writeText(BgmSiteStore.ctx, F_BGM, JSON.stringify(AppState.bgmPool));
  }

  private static read(ctx: common.Context): SiteCfg[] {
    const txt: string = FileStore.readText(ctx, F_BGM);
    if (!txt) {
      return [];
    }
    const out: SiteCfg[] = [];
    try {
      const arr = JSON.parse(txt) as SiteCfg[];
      if (!Array.isArray(arr)) {
        return [];
      }
      for (const r of arr) {
        if (r === null || r === undefined || r.type !== 9) {
          continue;
        }
        const s = new SiteCfg();
        s.key = r.key ?? '';
        s.name = r.name ?? '';
        s.type = 9;
        s.api = r.api ?? '';
        s.ext = r.ext ?? '';
        s.searchable = r.searchable === undefined ? true : r.searchable;
        s.quickSearch = r.quickSearch === undefined ? true : r.quickSearch;
        s.filterable = r.filterable === undefined ? false : r.filterable;
        s.jar = r.jar ?? '';
        s.playerType = r.playerType ?? 0;
        out.push(s);
      }
    } catch (e) {
      return [];
    }
    return out;
  }
}
