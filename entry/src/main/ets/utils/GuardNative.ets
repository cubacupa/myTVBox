import { util } from '@kit.ArkTS';
import { guardSetHttpPort, guardRun } from 'libentry.so';
import { guardHttpServer } from './GuardHttpServer';
import { guardLog, guardWarn } from './GuardLog';

/**
 * Guard 站点 DRPY 引擎的 ArkTS 门面。
 *
 * 执行模型：JS 规则在 native 工作线程跑（QuickJS），req() 通过回环 TCP
 * 把 HTTP 请求交给主线程的 guardHttpServer，用异步 HttpClient 取回后写回。
 *
 * 主线程永不阻塞：DRPY 运行时 1.4MB + 提取器资产 1.4MB，在 UI 线程编译会
 * 卡满 3~6 秒触发 THREAD_BLOCK 被系统杀进程，所以连「注入运行时」「装规则」
 * 「解包插件」也全部走 native 工作线程。
 *
 * 所有 native 调用都串到同一条 Promise 链上：native 只有一个 JS 上下文，
 * 规则、资产、执行不能交错。
 */
class GuardNativeImpl {
  private ready: boolean = false;
  private initTask: Promise<void> | null = null;
  private rule: string = '';
  private chain: Promise<void> = Promise.resolve();

  /** DRPY 提取器所需的 rawfile 清单（bootstrap 时按需 require） */
  private static readonly ASSETS: string[] = [
    'drpy-guard-extractor.cjs',
    'drpy-wex-extractor.cjs',
    'drpy-fty-extractor.cjs',
    'drpy-t4-extractor.cjs',
    'drpy-apptt-extractor.cjs',
    'drpy-fy-extractor.cjs',
    'drpy-encoding.cjs',
    'drpy-rsa.cjs',
    'drpy-schema.cjs',
    'drpy-http.cjs',
    'drpy-wex-vod-adapter.cjs',
    'drpy-wex-pan-adapter.cjs',
    'drpy-fty-vod-adapter.cjs',
    'drpy-fty-live-adapter.cjs',
    'drpy-fty-pan-adapter.cjs',
    'drpy-dm84-adapter.cjs',
    'drpy-auete-adapter.cjs',
    'drpy-bttwoo-adapter.cjs',
    'drpy-appgz-adapter.cjs',
    'drpy-t4-adapter.cjs',
    'drpy-apptt-adapter.cjs',
    'drpy-fy-adapter.cjs',
    'drpy-bootstrap-worker.cjs'
  ];

  /** 异步读 rawfile，避免主线程做文件 IO */
  private async readRaw(name: string): Promise<string> {
    const data: Uint8Array =
      await getContext().resourceManager.getRawFileContent('catpaw/' + name);
    const dec = new util.TextDecoder('utf-8', { fatal: false });
    return dec.decodeToString(data);
  }

  /** 把一次操作排到串行链上；前一个失败不影响后一个 */
  private enqueue<T>(task: () => Promise<T>): Promise<T> {
    const run: Promise<T> = this.chain.then(task, task);
    this.chain = run.then((): void => {
    }, (): void => {
    });
    return run;
  }

  /** 统一的 native 调用入口：在工作线程执行 op，返回结果字符串 */
  private run(op: string, a: string, b: string, c: string): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      try {
        guardRun(op, a, b, c, (result: string) => {
          resolve(result !== undefined && result !== null ? result : '');
        });
      } catch (e) {
        reject(new Error('guard_native_call'));
      }
    });
  }

  async init(): Promise<void> {
    if (this.ready) {
      return;
    }
    return this.enqueue(async (): Promise<void> => {
      if (this.ready) {
        return;
      }
      if (this.initTask === null) {
        this.initTask = this.doInit();
      }
      return this.initTask;
    });
  }

  private async doInit(): Promise<void> {
    const t0: number = Date.now();
    const port: number = await guardHttpServer.start();
    guardSetHttpPort(port);
    // 顺序有讲究：
    //   _pre      —— SHA-1/SHA-256、URL polyfill、__assets/__artifact 容器
    //   pako      —— inflateRawSync
    //   compat    —— Buffer / node:crypto / node:zlib 模拟
    //   bootstrap —— 插件静态解包器（要 Buffer + pako）
    //   deps      —— DRPYDeps（cheerio 等），drpy_host 的选择器要用
    //   host      —— req/joinUrl/local/pdfa/pdfh/pd（req 走 __httpSync）
    //   core      —— globalThis.__drpy
    const order: string[] = [
      '_pre.js',
      'pako_inflate.min.js',
      '_compat.js',
      '_bootstrap.js',
      'drpy-dependencies.js',
      'drpy_host.js',
      'drpy-core.js'
    ];
    let script: string = '';
    for (const name of order) {
      script += '\n;/* ' + name + ' */\n' + await this.readRaw(name) + '\n';
    }
    // _pre.js 会把 __assets 重置成空对象，所以资产必须跟运行时一次性灌进去
    // （native 侧先跑运行时脚本、再 SetAssets，两步原子完成）。
    const assets: Record<string, string> = {};
    for (const name of GuardNativeImpl.ASSETS) {
      assets[name] = await this.readRaw(name);
    }
    const err: string = await this.run('init', script, JSON.stringify(assets), '');
    if (err.length > 0) {
      throw new Error('guard_runtime: ' + err.slice(0, 160));
    }
    this.ready = true;
    guardLog('init ok in ' + (Date.now() - t0) + 'ms addr=' + script.length +
      ' assets=' + JSON.stringify(assets).length);
  }

  /**
   * 静态解包：插件字节 → DRPY 规则代码。
   * 返回 null 表示这个插件解不出来（白名单外/换了壳），调用方静默回落。
   */
  async bootstrap(artifactB64: string, adapter: string, ext: string): Promise<GuardBootResult | null> {
    await this.init();
    return this.enqueue(async (): Promise<GuardBootResult | null> => {
      const raw: string = await this.run('bootstrap', artifactB64, adapter, ext);
      if (raw.length === 0) {
        guardWarn('bootstrap empty ' + adapter);
        return null;
      }
      let obj: GuardBootResult | null = null;
      try {
        obj = JSON.parse(raw) as GuardBootResult;
      } catch (e) {
        guardWarn('bootstrap not json: ' + raw.slice(0, 300));
        return null;
      }
      if (obj === null || obj.error !== undefined) {
        guardWarn('bootstrap err ' + adapter + ': ' + String(obj === null ? 'null' : obj.error).slice(0, 600));
        return null;
      }
      if (!obj.rule || obj.rule.length === 0) {
        guardWarn('bootstrap no rule ' + adapter);
        return null;
      }
      // 解包也是在同一个 JS 上下文里跑的，之前 prepare 进去的规则已经不可信
      this.rule = '';
      return obj;
    });
  }

  /**
   * pan 类站点（csp_PanWebShare 那批）：订阅里已给镜像 host 与适配器名，
   * 不需要插件字节，直接按配置产出规则。
   */
  async panRule(cfgJson: string): Promise<GuardBootResult | null> {
    await this.init();
    return this.enqueue(async (): Promise<GuardBootResult | null> => {
      // 参数顺序必须跟 Bootstrap(artifactB64, adapter, extension) 对齐：
      // 这里没有插件字节，把 '' 放在 artifact 位、'@pan' 放在 adapter 位、cfg 放在 ext 位。
      // 顺序写反的话 native 会当成普通 bootstrap 去解插件，报 guard_artifact_invalid。
      const raw: string = await this.run('bootstrap', '', '@pan', cfgJson);
      if (raw.length === 0) {
        guardWarn('pan bootstrap empty');
        return null;
      }
      let obj: GuardBootResult | null = null;
      try {
        obj = JSON.parse(raw) as GuardBootResult;
      } catch (e) {
        guardWarn('pan bootstrap not json: ' + raw.slice(0, 200));
        return null;
      }
      if (obj === null || obj.error !== undefined) {
        guardWarn('pan bootstrap err: ' + String(obj === null ? 'null' : obj.error).slice(0, 300));
        return null;
      }
      if (!obj.rule || obj.rule.length === 0) {
        return null;
      }
      this.rule = '';
      return obj;
    });
  }

  /**
   * App 类站点（csp_App99 / csp_AppSx / 双星）：协议参数全在订阅的 ext 里，
   * 不解插件，直接由 fty 适配器的 app99-v1 / appsx-v1 按配置生成规则。
   */
  async appRule(cfgJson: string): Promise<GuardBootResult | null> {
    await this.init();
    return this.enqueue(async (): Promise<GuardBootResult | null> => {
      // 同 panRule：'' 占 artifact 位，'@app' 占 adapter 位，cfg 放 ext 位
      const raw: string = await this.run('bootstrap', '', '@app', cfgJson);
      if (raw.length === 0) {
        guardWarn('app bootstrap empty');
        return null;
      }
      let obj: GuardBootResult | null = null;
      try {
        obj = JSON.parse(raw) as GuardBootResult;
      } catch (e) {
        guardWarn('app bootstrap not json: ' + raw.slice(0, 200));
        return null;
      }
      if (obj === null || obj.error !== undefined) {
        guardWarn('app bootstrap err: ' + String(obj === null ? 'null' : obj.error).slice(0, 300));
        return null;
      }
      if (!obj.rule || obj.rule.length === 0) {
        return null;
      }
      this.rule = '';
      return obj;
    });
  }

  /**
   * 执行一次规则方法：装规则 + 调用，必须落在同一个 enqueue 单元里。
   *
   * native 只有一个 JS 上下文。早先把 prepare 和 call 拆成两次入队，聚合搜索时
   * 8 条车道同时进来，队列会变成 prepare(A) prepare(B) … call(A)：轮到 call(A)
   * 时上下文里跑的是 B 的规则，一个明明能搜到片的站也会报 drpy_source_unavailable。
   * 单站搜索只排一条，永远撞不上 —— 这就是「单站一秒出结果、聚合全挂」的全部原因。
   */
  async execute(ruleCode: string, method: string, args: Object[]): Promise<string> {
    await this.init();
    return this.enqueue(async (): Promise<string> => {
      if (this.rule !== ruleCode) {
        const tp: number = Date.now();
        const perr: string = await this.run('prepare', ruleCode, '', '');
        if (perr.length > 0) {
          this.rule = '';
          throw new Error('guard_prepare: ' + perr.slice(0, 160));
        }
        this.rule = ruleCode;
        guardLog('prepare ok in ' + (Date.now() - tp) + 'ms');
      }
      const t0: number = Date.now();
      const argsJson: string = JSON.stringify(args);
      const result: string = await this.run('call', method, argsJson, '');
      guardLog('call ' + method + ' in ' + (Date.now() - t0) + 'ms len=' + result.length +
        (result.length < 2400 ? ' raw=' + result : ''));
      if (result.length === 0) {
        return '';
      }
      // native 侧出错时返回 {"error":"..."}，在这里拆开抛给调用方
      if (result.indexOf('{"error"') === 0) {
        let msg: string = result.slice(0, 160);
        try {
          const obj = JSON.parse(result) as Record<string, Object>;
          if (obj['error'] !== undefined) {
            msg = String(obj['error']);
          }
        } catch (e) {
          // 不是合法 JSON，直接用原文
        }
        throw new Error(msg);
      }
      return result;
    });
  }

  reset(): void {
    this.ready = false;
    this.rule = '';
    this.initTask = null;
    guardHttpServer.stop();
    this.enqueue(async (): Promise<void> => {
      await this.run('reset', '', '', '');
    });
  }
}

export interface GuardBootResult {
  version?: number;
  rule?: string;
  origin?: string;
  error?: string;
}

export const guardNative: GuardNativeImpl = new GuardNativeImpl();
