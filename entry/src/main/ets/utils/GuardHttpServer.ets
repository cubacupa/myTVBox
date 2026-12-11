import { socket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { guardLog, guardWarn } from './GuardLog';

/**
 * 回环 HTTP 服务：DRPY 规则在 native 工作线程里同步调用 req()，
 * native 用阻塞 TCP 连到本服务；本服务在 ArkTS 主线程用异步 HttpClient
 * 请求真实地址，再把结果同步写回 native 的 socket。
 *
 * 帧格式：4 字节 big-endian 长度 + JSON{url, options}
 * 响应  ：4 字节 big-endian 长度 + JSON{code, content, headers, url}
 */

/** 写回 native 的响应体 */
interface WireResp {
  code: number;
  content: string;
  headers?: Record<string, string>;
  url?: string;
  error?: string;
}

/** native 发来的请求帧 */
interface WireReq {
  url?: string;
  options?: Record<string, Object>;
}

class GuardHttpServerImpl {
  private server: socket.TCPSocketServer | null = null;
  private clients: Set<socket.TCPSocketConnection> = new Set();
  private port: number = 0;
  private started: boolean = false;
  /**
   * 插件本轮发出的请求按 origin 计数。
   *
   * 用途：有些站（如盘库）把详情页播放地址藏在网页人机验证后面，需要开一个真浏览器
   * 去站点上代过验证，而站点的域名只写在插件字节码里 —— ArkTS 侧拿不到。
   * 插件所有的网络请求都得经过本服务，所以这里顺手记下 origin，取请求最多的那个
   * 就是站点主域（图片 CDN、接口域通常只有零星几条）。
   */
  private origins: Map<string, number> = new Map<string, number>();

  /** 每次解析一个站点前清一次，避免多个站的点数混在一起 */
  resetOrigins(): void {
    this.origins = new Map<string, number>();
  }

  /** 本轮请求最多的 origin；没有请求返回空串 */
  topOrigin(): string {
    let best: string = '';
    let n: number = 0;
    this.origins.forEach((v: number, k: string) => {
      if (v > n) {
        n = v;
        best = k;
      }
    });
    return best;
  }

  private countOrigin(url: string): void {
    const m: RegExpExecArray | null = /^(https?:\/\/[^/?#]+)/i.exec(url);
    if (m === null) {
      return;
    }
    const o: string = m[1].toLowerCase();
    this.origins.set(o, (this.origins.get(o) ?? 0) + 1);
  }

  /**
   * 连不上的 host 冷却表：host → 解封时间戳。
   *
   * 规则脚本搜索时会顺序试好几个路径，其中经常夹着已经挂掉的备用 IP
   * （实测 38.76.197.172:12521 一个站就要等 4 次、每次 5~7 秒才失败）。
   * 一个站 28 秒里有 28 秒花在死地址上，聚合根本跑不动。
   * 这里第一次连不上就把 host 封 30 秒，后续同 host 的请求立刻返回失败，
   * 规则会马上 fallback 到可用的域名。
   */
  private deadHosts: Map<string, number> = new Map<string, number>();
  private static readonly DEAD_MS: number = 30000;

  private hostOf(url: string): string {
    const m: RegExpExecArray | null = /^(https?:\/\/[^/?#]+)/i.exec(url);
    return m === null ? '' : m[1].toLowerCase();
  }

  async start(): Promise<number> {
    if (this.started && this.port > 0) {
      return this.port;
    }
    const srv: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
    this.server = srv;
    srv.on('connect', (conn: socket.TCPSocketConnection) => {
      this.clients.add(conn);
      this.handleConn(conn);
      conn.on('close', () => {
        this.clients.delete(conn);
      });
      conn.on('error', () => {
        this.clients.delete(conn);
      });
    });
    srv.on('error', () => {
      // 单个连接出错不影响服务
    });
    const addr: socket.NetAddress = { address: '127.0.0.1', port: 0, family: 1 };
    await srv.listen(addr);
    const local: socket.NetAddress = await srv.getLocalAddress();
    const got: number | undefined = local.port;
    this.port = got !== undefined && got > 0 ? got : 0;
    this.started = this.port > 0;
    return this.port;
  }

  private handleConn(conn: socket.TCPSocketConnection): void {
    let buffer: number[] = [];
    let expected: number = -1;
    let busy: boolean = false;
    conn.on('message', (info: socket.SocketMessageInfo) => {
      if (busy) {
        return;
      }
      const bytes: Uint8Array = new Uint8Array(info.message);
      for (let i = 0; i < bytes.length; i++) {
        buffer.push(bytes[i]);
      }
      if (expected < 0 && buffer.length >= 4) {
        expected = ((buffer[0] << 24) | (buffer[1] << 16) | (buffer[2] << 8) | buffer[3]) >>> 0;
        if (expected <= 0 || expected > 2 * 1024 * 1024) {
          this.safeClose(conn);
          return;
        }
        buffer = buffer.slice(4);
      }
      if (expected > 0 && buffer.length >= expected) {
        busy = true;
        const payload: number[] = buffer.slice(0, expected);
        buffer = buffer.slice(expected);
        expected = -1;
        this.execute(payload).then((response: Uint8Array): void => {
          const opt: socket.TCPSendOptions = { data: response.buffer as ArrayBuffer };
          conn.send(opt).then(() => {
            busy = false;
          }, () => {
            busy = false;
            this.safeClose(conn);
          });
        }, () => {
          busy = false;
          this.safeClose(conn);
        });
      }
    });
  }

  private encode(obj: WireResp): Uint8Array {
    const enc = new util.TextEncoder();
    const body: Uint8Array = enc.encodeInto(JSON.stringify(obj));
    const out: Uint8Array = new Uint8Array(4 + body.length);
    out[0] = (body.length >>> 24) & 0xff;
    out[1] = (body.length >>> 16) & 0xff;
    out[2] = (body.length >>> 8) & 0xff;
    out[3] = body.length & 0xff;
    out.set(body, 4);
    return out;
  }

  private async execute(payload: number[]): Promise<Uint8Array> {
    const dec = new util.TextDecoder('utf-8', { fatal: false });
    const text: string = dec.decodeToString(new Uint8Array(payload));
    let req: WireReq | null = null;
    try {
      req = JSON.parse(text) as WireReq;
    } catch (e) {
      req = null;
    }
    const url: string = req === null ? '' : (req.url ?? '');
    if (url.length === 0) {
      return this.encode({ code: 0, content: '', error: 'empty_url' });
    }
    const options: Record<string, Object> = req === null ? {} : (req.options ?? {});
    const result: WireResp = await this.http(url, options);
    return this.encode(result);
  }

  private async http(url: string, options: Record<string, Object>): Promise<WireResp> {
    const t0: number = Date.now();
    this.countOrigin(url);
    const host: string = this.hostOf(url);
    if (host.length > 0 && (this.deadHosts.get(host) ?? 0) > Date.now()) {
      guardWarn('GET skip 0ms host_dead ' + url);
      const dead: WireResp = { code: 0, content: '', error: 'http_host_dead', url: url };
      return dead;
    }
    const request = http.createHttp();
    try {
      const methodNum: number = Number(options['method'] ?? 0) as number;
      const method: http.RequestMethod =
        methodNum === 1 ? http.RequestMethod.POST : http.RequestMethod.GET;
      const header: Record<string, string> = {};
      const rawHeader: Object | undefined = options['header'] !== undefined
        ? options['header'] : options['headers'];
      if (rawHeader !== undefined && rawHeader !== null) {
        const h = rawHeader as Record<string, Object>;
        for (const k of Object.keys(h)) {
          header[k] = String(h[k]);
        }
      }
      const rawBody: Object | undefined = options['body'] !== undefined
        ? options['body'] : options['data'];
      const body: string = rawBody !== undefined && rawBody !== null ? String(rawBody) : '';
      let timeout: number = Number(options['timeout'] ?? 15000) as number;
      if (timeout < 1000) {
        timeout = 1000;
      }
      // 上限从 25 秒收到 12 秒：规则里不少站把 timeout 设成 20~25 秒，
      // 撞上不回数据的死地址时一个站就烧掉半分钟。
      if (timeout > 12000) {
        timeout = 12000;
      }
      // 建连和读分开给：连不上的地址 4 秒就放弃，别占着读超时的额度
      const connectTo: number = timeout > 4000 ? 4000 : timeout;
      const opts: http.HttpRequestOptions = {
        method: method,
        header: header,
        connectTimeout: connectTo,
        readTimeout: timeout,
        expectDataType: http.HttpDataType.STRING
      };
      if (method === http.RequestMethod.POST) {
        opts.extraData = body;
      }
      const resp = await request.request(url, opts);
      const code: number = resp.responseCode;
      let content: string = '';
      if (typeof resp.result === 'string') {
        content = resp.result as string;
      } else if (resp.result !== undefined && resp.result !== null) {
        content = JSON.stringify(resp.result);
      }
      const headers: Record<string, string> = {};
      const rh = resp.header as Record<string, string>;
      if (rh !== undefined && rh !== null) {
        for (const k of Object.keys(rh)) {
          headers[k.toLowerCase()] = String(rh[k]);
        }
      }
      const ok: WireResp = { code: code, content: content, headers: headers, url: url };
      guardLog('GET ' + code + ' ' + (Date.now() - t0) + 'ms len=' + content.length + ' ' + url);
      return ok;
    } catch (e) {
      const err = e as BusinessError;
      guardWarn('GET fail ' + (Date.now() - t0) + 'ms code=' + err.code + ' ' + url);
      // 连不上 / 超时：这个 host 先封 30 秒。规则脚本同一站会连试好几个路径，
      // 不封就是每个路径都干等一整个超时；封了之后同 host 后续请求立刻失败，
      // 规则马上 fallback 到能用的域名。
      if (host.length > 0) {
        this.deadHosts.set(host, Date.now() + GuardHttpServerImpl.DEAD_MS);
        guardWarn('host dead 30s: ' + host);
      }
      const bad: WireResp = { code: 0, content: '', error: 'http_' + err.code, url: url };
      return bad;
    } finally {
      request.destroy();
    }
  }

  private safeClose(conn: socket.TCPSocketConnection): void {
    try {
      conn.close().catch((e: BusinessError) => {
        // 连接可能已经被对端关掉，忽略
      });
    } catch (e) {
      // 同上
    }
  }

  stop(): void {
    for (const c of this.clients) {
      this.safeClose(c);
    }
    this.clients.clear();
    if (this.server !== null) {
      try {
        this.server.close();
      } catch (e) {
        // 服务已停
      }
      this.server = null;
    }
    this.started = false;
    this.port = 0;
  }
}

export const guardHttpServer: GuardHttpServerImpl = new GuardHttpServerImpl();
