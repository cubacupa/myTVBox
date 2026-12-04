#include <napi/native_api.h>

#include <string>
#include <vector>

#include "lx_vm.h"
#include "guard_vm.h"

namespace {
std::string GetStringArg(napi_env env, napi_value value) {
  if (value == nullptr) {
    return std::string();
  }
  // 脚本可能有上 MB，先问长度再按需分配，避免固定缓冲区静默截断
  size_t len = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok) {
    return std::string();
  }
  if (len == 0) {
    return std::string();
  }
  std::vector<char> buf(len + 1, 0);
  size_t got = 0;
  if (napi_get_value_string_utf8(env, value, buf.data(), buf.size(), &got) != napi_ok) {
    return std::string();
  }
  return std::string(buf.data(), got);
}

napi_value MakeString(napi_env env, const std::string& s) {
  napi_value ret = nullptr;
  napi_create_string_utf8(env, s.c_str(), s.size(), &ret);
  return ret;
}

/**
 * Guard 任务：所有会触发 QuickJS 求值的操作（注入运行时、解包插件、装规则、跑方法）
 * 都必须落在工作线程。DRPY 运行时约 1.4MB、提取器资产另 1.4MB，在 UI 线程编译
 * 会直接吃满 3~6 秒触发 THREAD_BLOCK 被系统杀进程。
 */
struct GuardTaskData {
  std::string op;
  std::string a;
  std::string b;
  std::string c;
  std::string result;
  napi_ref callbackRef;
};
}  // namespace

/** guardSetHttpPort(port): void —— 设置回环 HTTP 服务端口（纯赋值，主线程可调） */
static napi_value GuardSetHttpPort(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc >= 1) {
    int32_t port = 0;
    if (napi_get_value_int32(env, args[0], &port) == napi_ok) {
      GuardVm::SetHttpPort(static_cast<int>(port));
    }
  }
  napi_value ret = nullptr;
  napi_get_undefined(env, &ret);
  return ret;
}

/** probe(host: (op, a, b) => string): string */
static napi_value Probe(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1 || args[0] == nullptr) {
    return MakeString(env, "{\"vm\":\"fail\",\"err\":\"missing host callback\"}");
  }
  LxVm::SetHost(env, args[0]);
  return MakeString(env, LxVm::Probe());
}

/** runScript(host, source): string  ("" 表示成功) */
static napi_value RunScript(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 2) {
    return MakeString(env, "missing args");
  }
  LxVm::SetHost(env, args[0]);
  return MakeString(env, LxVm::RunScript(GetStringArg(env, args[1])));
}

/** sources(): string */
static napi_value Sources(napi_env env, napi_callback_info info) {
  (void)info;
  return MakeString(env, LxVm::Sources());
}

/** emit(name, a, b, c): string —— 触发 JS 侧 __lx_emit__ */
static napi_value Emit(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return MakeString(env, "missing name");
  }
  return MakeString(env, LxVm::Emit(GetStringArg(env, args[0]),
                                    argc > 1 ? GetStringArg(env, args[1]) : std::string(),
                                    argc > 2 ? GetStringArg(env, args[2]) : std::string(),
                                    argc > 3 ? GetStringArg(env, args[3]) : std::string()));
}

/** 工作线程：按 op 执行一次 Guard 操作 */
static void GuardRunExecute(napi_env env, void* data) {
  (void)env;
  GuardTaskData* d = static_cast<GuardTaskData*>(data);
  if (d->op == "init") {
    // a = 运行时脚本，b = 提取器资产 JSON；两步必须原子完成
    std::string err = GuardVm::LoadRuntime(d->a);
    if (!err.empty()) {
      d->result = err;
      return;
    }
    d->result = GuardVm::SetAssets(d->b);
  } else if (d->op == "prepare") {
    d->result = GuardVm::Prepare(d->a);
  } else if (d->op == "bootstrap") {
    d->result = GuardVm::Bootstrap(d->a, d->b, d->c);
  } else if (d->op == "call") {
    d->result = GuardVm::Call(d->a, d->b);
  } else if (d->op == "reset") {
    GuardVm::Reset();
    d->result = std::string();
  } else {
    d->result = std::string("unknown_op");
  }
}

static void GuardRunComplete(napi_env env, napi_status status, void* data) {
  GuardTaskData* d = static_cast<GuardTaskData*>(data);
  if (d == nullptr) return;
  if (status == napi_ok && d->callbackRef != nullptr) {
    napi_value cb = nullptr;
    if (napi_get_reference_value(env, d->callbackRef, &cb) == napi_ok && cb != nullptr) {
      napi_value argv[1];
      argv[0] = MakeString(env, d->result);
      napi_value undefined = nullptr;
      napi_get_undefined(env, &undefined);
      napi_call_function(env, undefined, cb, 1, argv, nullptr);
    }
  }
  if (d->callbackRef != nullptr) napi_delete_reference(env, d->callbackRef);
  delete d;
}

/**
 * guardRun(op, a, b, c, cb)：在工作线程执行 Guard 操作，完成回调 cb(result)。
 * op: init / prepare / bootstrap / call / reset
 */
static napi_value GuardRun(napi_env env, napi_callback_info info) {
  size_t argc = 5;
  napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 5 || args[4] == nullptr) {
    return MakeString(env, "missing args");
  }
  GuardTaskData* d = new GuardTaskData();
  d->op = argc > 0 ? GetStringArg(env, args[0]) : std::string();
  d->a = argc > 1 ? GetStringArg(env, args[1]) : std::string();
  d->b = argc > 2 ? GetStringArg(env, args[2]) : std::string();
  d->c = argc > 3 ? GetStringArg(env, args[3]) : std::string();
  d->callbackRef = nullptr;
  napi_create_reference(env, args[4], 1, &d->callbackRef);

  napi_value asyncName = nullptr;
  napi_create_string_utf8(env, "guardRun", NAPI_AUTO_LENGTH, &asyncName);
  napi_async_work work = nullptr;
  napi_create_async_work(env, nullptr, asyncName, GuardRunExecute, GuardRunComplete, d, &work);
  napi_queue_async_work(env, work);
  napi_value ret = nullptr;
  napi_get_undefined(env, &ret);
  return ret;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"probe", nullptr, Probe, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"runScript", nullptr, RunScript, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"sources", nullptr, Sources, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"emit", nullptr, Emit, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"guardSetHttpPort", nullptr, GuardSetHttpPort, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"guardRun", nullptr, GuardRun, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}
EXTERN_C_END

static napi_module walkmanVmModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterWalkmanVmModule(void) {
  napi_module_register(&walkmanVmModule);
}
