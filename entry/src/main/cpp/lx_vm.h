#ifndef WALKMAN_LX_VM_H
#define WALKMAN_LX_VM_H

#include <string>
#include <napi/native_api.h>

/**
 * lx-music 自定义源脚本运行时（QuickJS 内嵌引擎）。
 * 不用系统 JSVM：HarmonyOS 的 JSVM 需要 ACL 受限权限才能执行脚本，
 * 内嵌 QuickJS 只是普通静态库，不受该限制。
 *
 * 宿主能力（HTTP / 加解密 / 日志）通过 ArkTS 侧回调同步桥接。
 */
class LxVm {
public:
  /** 绑定 ArkTS 侧的宿主回调 fn(op: string, a: string, b: string): string */
  static void SetHost(napi_env env, napi_value fn);

  /** 冒烟测试：跑几段 JS 并回调宿主，返回诊断 JSON */
  static std::string Probe();

  /** 执行自定义源脚本（或注入的前置 bootstrap），返回 "" 表示成功 */
  static std::string RunScript(const std::string& src);

  /** 取脚本 init 时上报的源信息 JSON */
  static std::string Sources();

  /** 触发 JS 侧事件：__lx_emit__(name, a, b, c)，返回同步结果 */
  static std::string Emit(const std::string& name, const std::string& a,
                          const std::string& b, const std::string& c);
};

#endif
