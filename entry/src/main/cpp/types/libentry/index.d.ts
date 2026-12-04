export type LxHostCallback = (op: string, a: string, b: string) => string;

/** 冒烟测试：跑几段 JS 并回调宿主，返回诊断 JSON */
export const probe: (host: LxHostCallback) => string;

/** 执行脚本（用户源或前置契约层），返回空串表示成功 */
export const runScript: (host: LxHostCallback, source: string) => string;

/** 取脚本 init 时上报的源信息 JSON */
export const sources: () => string;

/** 触发 JS 侧事件 __lx_emit__(name, a, b, c) */
export const emit: (name: string, a: string, b: string, c: string) => string;

// ── Guard 站点 DRPY 引擎 ──
/** 设置回环 HTTP 服务端口 */
export const guardSetHttpPort: (port: number) => void;
/**
 * 在工作线程执行一次 Guard 操作，完成后回调 cb(result)。
 * op: init(a=运行时脚本, b=资产JSON) / prepare(a=规则代码) /
 *     bootstrap(a=插件base64, b=适配器, c=扩展名) / call(a=方法, b=参数JSON) / reset
 */
export const guardRun: (
  op: string, a: string, b: string, c: string, cb: (result: string) => void
) => void;
