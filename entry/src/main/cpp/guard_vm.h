#ifndef TVBOX_GUARD_VM_H
#define TVBOX_GUARD_VM_H

#include <string>
#include <napi/native_api.h>

/**
 * Guard 类站点（wex / fty …）DRPY 规则执行引擎。
 *
 * 与 lx_vm 的区别：DRPY 规则的 req() 是同步语义，必须在后台线程执行，
 * 通过回环 TCP 把 HTTP 请求交给 ArkTS 主线程（异步 HttpClient）处理。
 *
 * 调用流程（ArkTS 侧）：
 *   1. GuardHttpServer.start() 起本地 TCP server，拿到 port
 *   2. guardSetHttpPort(port) 告诉 native
 *   3. guardLoadRuntime(assetsJson) 注入 DRPY 兼容层 + core
 *   4. guardPrepare(ruleCode) 初始化站点规则
 *   5. guardCallAsync(method, argsJson, callback) 在 pthread 里同步执行
 *
 * 所有 JS 执行都在独立 pthread，主线程永不阻塞。
 */
class GuardVm {
public:
  /** 设置回环 HTTP 服务端口 */
  static void SetHttpPort(int port);

  /** 注入运行时脚本（兼容层、pako、core、选择器），assetsJson 为 {name: source} */
  static std::string LoadRuntime(const std::string& assetsJson);

  /** 把 rawfile 里的 DRPY 提取器源码灌进 globalThis.__assets（JSON: {name: source}） */
  static std::string SetAssets(const std::string& assetsJson);

  /**
   * 静态解包：插件字节（base64）→ 站点规则。
   * 返回 {"origin": "...", "rule": "...", "version": n} 或 {"error": "..."}。
   */
  static std::string Bootstrap(const std::string& artifactB64, const std::string& adapter,
                              const std::string& extension);

  /** 初始化一条 DRPY 规则；ruleCode 是 bootstrap 产出的 "var cfg=…;var rule=…;" */
  static std::string Prepare(const std::string& ruleCode);

  /** 执行一次方法（home/category/detail/search/play），返回 JSON 字符串 */
  static std::string Call(const std::string& method, const std::string& argsJson);

  /** 释放 VM */
  static void Reset();
};

#endif  // TVBOX_GUARD_VM_H
