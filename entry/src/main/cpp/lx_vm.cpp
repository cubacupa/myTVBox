#include "lx_vm.h"

#include <cstring>
#include <string>
#include <vector>

#include "quickjs.h"

namespace {
JSRuntime* g_rt = nullptr;
JSContext* g_ctx = nullptr;

napi_env g_napiEnv = nullptr;
napi_ref g_hostRef = nullptr;

std::string JsToString(JSContext* ctx, JSValueConst v) {
  const char* s = JS_ToCString(ctx, v);
  if (s == nullptr) {
    return std::string();
  }
  std::string out(s);
  JS_FreeCString(ctx, s);
  return out;
}

/** 同步回调 ArkTS 宿主函数 host(op, a, b) */
std::string CallHost(const std::string& op, const std::string& a, const std::string& b) {
  if (g_napiEnv == nullptr || g_hostRef == nullptr) {
    return std::string();
  }
  napi_value hostFn = nullptr;
  if (napi_get_reference_value(g_napiEnv, g_hostRef, &hostFn) != napi_ok || hostFn == nullptr) {
    return std::string();
  }
  napi_value argv[3];
  napi_value undefined = nullptr;
  napi_get_undefined(g_napiEnv, &undefined);
  napi_create_string_utf8(g_napiEnv, op.c_str(), op.size(), &argv[0]);
  napi_create_string_utf8(g_napiEnv, a.c_str(), a.size(), &argv[1]);
  napi_create_string_utf8(g_napiEnv, b.c_str(), b.size(), &argv[2]);
  napi_value ret = nullptr;
  napi_status callSt = napi_call_function(g_napiEnv, undefined, hostFn, 3, argv, &ret);
  if (callSt != napi_ok || ret == nullptr) {
    return std::string();
  }
  std::vector<char> buf(1 << 18);
  size_t len = 0;
  if (napi_get_value_string_utf8(g_napiEnv, ret, buf.data(), buf.size(), &len) != napi_ok) {
    return std::string();
  }
  return std::string(buf.data(), len);
}

/** JS 侧：__hostSync(op, a, b) -> string */
JSValue HostSyncFunc(JSContext* ctx, JSValueConst thisVal, int argc, JSValueConst* argv) {
  (void)thisVal;
  std::string op = argc > 0 ? JsToString(ctx, argv[0]) : std::string();
  std::string a = argc > 1 ? JsToString(ctx, argv[1]) : std::string();
  std::string b = argc > 2 ? JsToString(ctx, argv[2]) : std::string();
  return JS_NewString(ctx, CallHost(op, a, b).c_str());
}

/** 跑完 JS 后必须清微任务队列，否则 Promise 的 then 永不触发 */
void PumpJobs() {
  if (g_rt == nullptr) {
    return;
  }
  JSContext* ctx = nullptr;
  int guard = 0;
  while (JS_ExecutePendingJob(g_rt, &ctx) > 0 && guard++ < 10000) {
  }
}

bool EnsureVm() {
  if (g_ctx != nullptr) {
    return true;
  }
  g_rt = JS_NewRuntime();
  if (g_rt == nullptr) {
    return false;
  }
  g_ctx = JS_NewContext(g_rt);
  if (g_ctx == nullptr) {
    return false;
  }
  JSValue global = JS_GetGlobalObject(g_ctx);
  JS_SetPropertyStr(g_ctx, global, "__hostSync",
                    JS_NewCFunction(g_ctx, HostSyncFunc, "__hostSync", 3));
  JS_FreeValue(g_ctx, global);
  return true;
}

std::string EvalRaw(const std::string& src, bool* ok) {
  *ok = false;
  if (!EnsureVm()) {
    return "engine init failed";
  }
  JSValue v = JS_Eval(g_ctx, src.c_str(), src.size(), "<lx>", JS_EVAL_TYPE_GLOBAL);
  std::string out;
  if (JS_IsException(v)) {
    JSValue ex = JS_GetException(g_ctx);
    out = JsToString(g_ctx, ex);
    JS_FreeValue(g_ctx, ex);
  } else {
    out = JsToString(g_ctx, v);
    *ok = true;
  }
  JS_FreeValue(g_ctx, v);
  PumpJobs();
  return out;
}
}  // namespace

void LxVm::SetHost(napi_env env, napi_value fn) {
  g_napiEnv = env;
  if (g_hostRef != nullptr) {
    napi_delete_reference(env, g_hostRef);
    g_hostRef = nullptr;
  }
  napi_create_reference(env, fn, 1, &g_hostRef);
}

std::string LxVm::Probe() {
  if (!EnsureVm()) {
    return "{\"vm\":\"init-failed\"}";
  }
  struct CaseDef {
    const char* name;
    const char* src;
  };
  const CaseDef cases[] = {
      {"add", "1+1"},
      {"host", "__hostSync('ping','x','y')"},
      {"promise", "new Promise(r => r(42)).then(v => { globalThis.__p = v; })"},
      {"promiseVal", "String(globalThis.__p)"},
      {"microtask", "Promise.resolve().then(() => { globalThis.__m = 'ok'; }) || globalThis.__m"},
  };
  std::string json = "{\"cases\":[";
  bool first = true;
  for (const CaseDef& c : cases) {
    if (!first) {
      json += ",";
    }
    first = false;
    bool ok = false;
    std::string detail = EvalRaw(c.src, &ok);
    if (!ok) {
      detail = "EXC:" + detail;
    }
    json += std::string("{\"n\":\"") + c.name + "\",\"r\":\"" + detail + "\"}";
  }
  json += "]}";
  return json;
}

std::string LxVm::RunScript(const std::string& src) {
  bool ok = false;
  std::string out = EvalRaw(src, &ok);
  return ok ? std::string() : out;
}

std::string LxVm::Sources() {
  bool ok = false;
  std::string out = EvalRaw("String(globalThis.__lx_sources_json__ || '')", &ok);
  return ok ? out : std::string();
}

std::string LxVm::Emit(const std::string& name, const std::string& a,
                       const std::string& b, const std::string& c) {
  if (!EnsureVm()) {
    return "engine init failed";
  }
  JSValue global = JS_GetGlobalObject(g_ctx);
  JSValue fn = JS_GetPropertyStr(g_ctx, global, "__lx_emit__");
  if (!JS_IsFunction(g_ctx, fn)) {
    JS_FreeValue(g_ctx, fn);
    JS_FreeValue(g_ctx, global);
    return "emit handler missing";
  }
  JSValue args[4] = {JS_NewString(g_ctx, name.c_str()), JS_NewString(g_ctx, a.c_str()),
                     JS_NewString(g_ctx, b.c_str()), JS_NewString(g_ctx, c.c_str())};
  JSValue r = JS_Call(g_ctx, fn, global, 4, args);
  std::string out;
  if (JS_IsException(r)) {
    JSValue ex = JS_GetException(g_ctx);
    out = "EXC:" + JsToString(g_ctx, ex);
    JS_FreeValue(g_ctx, ex);
  } else {
    out = JsToString(g_ctx, r);
  }
  for (JSValue& a2 : args) {
    JS_FreeValue(g_ctx, a2);
  }
  JS_FreeValue(g_ctx, r);
  JS_FreeValue(g_ctx, fn);
  JS_FreeValue(g_ctx, global);
  PumpJobs();
  return out;
}
