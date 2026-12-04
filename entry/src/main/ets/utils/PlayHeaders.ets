/**
 * 播放器自定义请求头登记表。
 *
 * 网盘直链必须带 Cookie / UA / Referer 才给播，而 PlayUrlResolver.resolve 只返回
 * 一个地址串，没法把请求头一起带出来。这里按地址登记，播放器起播前取出。
 *
 * 地址是唯一的：同一个直链不会同时属于两个请求头组合，所以不怕覆盖。
 */
export class PlayHeaders {
  private static map: Map<string, Record<string, string>> = new Map<string, Record<string, string>>();
  /** 分片流（网盘转码 m3u8）：播放器自己按需取，不要走本地预取 */
  private static streams: Set<string> = new Set<string>();
  /** 起播后要提示一句话（如网盘会员限画质），按地址登记 */
  private static notes: Map<string, string> = new Map<string, string>();

  static put(url: string, h: Record<string, string>): void {
    if (url.length === 0) {
      return;
    }
    PlayHeaders.map.set(url, h);
  }

  static markStream(url: string): void {
    if (url.length > 0) {
      PlayHeaders.streams.add(url);
    }
  }

  static isStream(url: string): boolean {
    return PlayHeaders.streams.has(url);
  }

  /** 起播提示（只给用户看操作/状态，不解释原理） */
  static note(url: string, text: string): void {
    if (url.length > 0 && text.length > 0) {
      PlayHeaders.notes.set(url, text);
    }
  }

  static getNote(url: string): string {
    const t: string | undefined = PlayHeaders.notes.get(url);
    return t === undefined ? '' : t;
  }

  static get(url: string): Record<string, string> | null {
    const h: Record<string, string> | undefined = PlayHeaders.map.get(url);
    return h === undefined ? null : h;
  }

  /** 换片时清一次，避免长期占用 */
  static clear(): void {
    PlayHeaders.map.clear();
    PlayHeaders.streams.clear();
  }
}
