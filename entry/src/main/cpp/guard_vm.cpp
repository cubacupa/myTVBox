#include "guard_vm.h"

#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <hilog/log.h>
#include <netinet/in.h>
#include <pthread.h>
#include <string>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <vector>

#include "quickjs.h"

namespace {

JSRuntime* g_rt = nullptr;
JSContext* g_ctx = nullptr;
int g_httpPort = 0;

std::string JsToString(JSContext* ctx, JSValueConst v) {
  if (JS_IsUndefined(v) || JS_IsNull(v)) return std::string();
  size_t len = 0;
  const char* s = JS_ToCStringLen(ctx, &len, v);
  if (s == nullptr) return std::string();
  std::string out(s, len);
  JS_FreeCString(ctx, s);
  return out;
}

bool SendAll(int fd, const char* buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
    if (n <= 0) {
      if (errno == EINTR) continue;
      return false;
    }
    off += static_cast<size_t>(n);
  }
  return true;
}

bool RecvAll(int fd, char* buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t n = recv(fd, buf + off, len - off, 0);
    if (n <= 0) {
      if (errno == EINTR) continue;
      return false;
    }
    off += static_cast<size_t>(n);
  }
  return true;
}

/** JS: __httpSync(url, optionsJson) -> responseJson
 *  通过回环 TCP 把请求交给 ArkTS 主线程，同步等待结果。*/
JSValue HttpSyncFunc(JSContext* ctx, JSValueConst thisVal, int argc, JSValueConst* argv) {
  (void)thisVal;
  if (argc < 1 || g_httpPort <= 0) return JS_NewString(ctx, "{\"error\":\"guard_http_unavailable\"}");
  std::string url = JsToString(ctx, argv[0]);
  std::string opts = argc > 1 ? JsToString(ctx, argv[1]) : std::string("{}");
  if (opts.empty()) opts = "{}";

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return JS_NewString(ctx, "{\"error\":\"guard_http_socket\"}");
  struct timeval tv;
  tv.tv_sec = 20;
  tv.tv_usec = 0;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons(static_cast<uint16_t>(g_httpPort));
  inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
  if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0) {
    close(fd);
    return JS_NewString(ctx, "{\"error\":\"guard_http_connect\"}");
  }

  // payload = 4-byte big-endian length + {url, options}
  std::string payload = "{\"url\":";
  payload += "\"";
  for (char c : url) {
    if (c == '"' || c == '\\') payload += '\\';
    payload += c;
  }
  payload += "\",\"options\":" + opts + "}";
  uint32_t plen = htonl(static_cast<uint32_t>(payload.size()));
  bool ok = SendAll(fd, reinterpret_cast<const char*>(&plen), 4) &&
            SendAll(fd, payload.data(), payload.size());
  std::string result;
  if (ok) {
    uint32_t rlenNet = 0;
    if (RecvAll(fd, reinterpret_cast<char*>(&rlenNet), 4)) {
      uint32_t rlen = ntohl(rlenNet);
      if (rlen > 0 && rlen <= (8u << 20)) {
        std::vector<char> buf(rlen + 1, 0);
        if (RecvAll(fd, buf.data(), rlen)) result.assign(buf.data(), rlen);
      }
    }
  }
  close(fd);
  if (result.empty()) result = "{\"error\":\"guard_http_timeout\"}";
  return JS_NewString(ctx, result.c_str());
}

void PumpJobs() {
  if (g_rt == nullptr) return;
  JSContext* ctx = nullptr;
  int guard = 0;
  while (JS_ExecutePendingJob(g_rt, &ctx) > 0 && guard++ < 10000) {
  }
}

/** 当前线程的栈大小；取不到返回 0 */
size_t ThreadStackSize() {
  pthread_attr_t attr;
  void* addr = nullptr;
  size_t size = 0;
  if (pthread_getattr_np(pthread_self(), &attr) == 0) {
    pthread_attr_getstack(&attr, &addr, &size);
    pthread_attr_destroy(&attr);
  }
  return size;
}

bool EnsureVm() {
  if (g_ctx != nullptr) return true;
  g_rt = JS_NewRuntime();
  if (g_rt == nullptr) return false;
  // QuickJS 默认只有 256KB 栈，比 V8 小得多。这个站点解析 30KB 详情页时做的递归
  // 在 V8 里能过，在这里会先爆 "Maximum call stack size exceeded"。
  //
  // 关键是「栈上限」必须小于**执行线程**的真实栈，否则 QuickJS 的软检查永远不触发，
  // 深递归就直接 SIGSEGV 杀进程（而不是抛一个能捕获的异常）。
  // 本进程 RLIMIT_STACK 是 8MB，取 6MB 留 1~2MB 余量。
  size_t budget = 6u << 20;
  const size_t tstack = ThreadStackSize();
  if (tstack > (3u << 20) && tstack - (1u << 20) < budget) {
    budget = tstack - (1u << 20);
  }
  JS_SetMaxStackSize(g_rt, budget);
  OH_LOG_Print(LOG_APP, LOG_INFO, 0x0000, "TVBOX_CPP",
               "init thread_stack=%{public}zu js_stack=%{public}zu", tstack, budget);
  g_ctx = JS_NewContext(g_rt);
  if (g_ctx == nullptr) return false;
  JSValue global = JS_GetGlobalObject(g_ctx);
  JS_SetPropertyStr(g_ctx, global, "__httpSync",
                    JS_NewCFunction(g_ctx, HttpSyncFunc, "__httpSync", 2));
  JS_FreeValue(g_ctx, global);
  return true;
}

std::string EvalRaw(const std::string& src, bool* ok) {
  *ok = false;
  if (!EnsureVm()) return "engine init failed";
  // QuickJS 的 stack_limit = 「设上限那刻的栈指针 - stack_size」。引擎初始化跑在 napi
  // 工作线程，真正执行在 UI 线程，两边的栈地址完全不同 —— 不在这里重算基准，
  // 上限就是跟别的线程的地址比，阈值小时误报爆栈、阈值大时直撞真实栈崩溃。
  JS_UpdateStackTop(g_rt);
  JSValue v = JS_Eval(g_ctx, src.c_str(), src.size(), "<guard>", JS_EVAL_TYPE_GLOBAL);
  std::string out;
  if (JS_IsException(v)) {
    JSValue ex = JS_GetException(g_ctx);
    out = JsToString(g_ctx, ex);
    // 带上调用栈，否则只有一句 message，定位不到是规则里哪一行
    JSValue st = JS_GetPropertyStr(g_ctx, ex, "stack");
    if (!JS_IsUndefined(st) && !JS_IsNull(st)) {
      std::string trace = JsToString(g_ctx, st);
      if (!trace.empty()) {
        if (trace.size() > 900) trace.resize(900);
        out += " @@stack:" + trace;
      }
    }
    JS_FreeValue(g_ctx, st);
    JS_FreeValue(g_ctx, ex);
  } else {
    out = JsToString(g_ctx, v);
    *ok = true;
  }
  JS_FreeValue(g_ctx, v);
  PumpJobs();
  return out;
}

/** JS 字符串字面量（负责转义） */
std::string JsQuote(const std::string& s) {
  std::string out = "\"";
  for (char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          char buf[8];
          snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(static_cast<unsigned char>(c)));
          out += buf;
        } else {
          out += c;
        }
    }
  }
  out += "\"";
  return out;
}

}  // namespace

void GuardVm::SetHttpPort(int port) {
  g_httpPort = port;
}

std::string GuardVm::LoadRuntime(const std::string& assetsJson) {
  // assetsJson = {"_pre.js": "...", "_compat.js": "...", ...}
  // 由 ArkTS 侧按固定顺序拼成完整脚本后再传入，这里只做注入。
  bool ok = false;
  std::string err = EvalRaw(assetsJson, &ok);
  return ok ? std::string() : err;
}

std::string GuardVm::SetAssets(const std::string& assetsJson) {
  // _pre.js 在加载时会把 __assets 重置成空对象，所以必须在 LoadRuntime 之后调用。
  std::string script =
      "Object.assign(globalThis.__assets||(globalThis.__assets={}),JSON.parse(" +
      JsQuote(assetsJson) + "));'ok'";
  bool ok = false;
  std::string err = EvalRaw(script, &ok);
  return ok ? std::string() : err;
}

std::string GuardVm::Bootstrap(const std::string& artifactB64, const std::string& adapter,
                               const std::string& extension) {
  std::string extArg = extension.empty() ? "null" : JsQuote(extension);
  std::string script;
  if (adapter == "@pan") {
    // 配置中心/pan 类站点：订阅里直接给了镜像 host 与适配器名，不涉及插件字节，
    // 走 __runPanRule(cfgJson) 直出规则。
    script = "__runPanRule(" + extArg + ")";
  } else if (adapter == "@app") {
    // App 类站点（csp_App99 / csp_AppSx / 双星）：协议参数全在 ext 里，
    // 同样不解插件，直接 __runAppRule(cfgJson)。
    script = "__runAppRule(" + extArg + ")";
  } else {
    script = "globalThis.__artifact=" + JsQuote(artifactB64) + ";" +
             "__runGuardBootstrap(" + JsQuote(adapter) + "," + extArg + ")";
  }
  bool ok = false;
  std::string out = EvalRaw(script, &ok);
  if (!ok) {
    return std::string("{\"error\":\"guard_bootstrap_throw\"}");
  }
  return out;
}

std::string GuardVm::Prepare(const std::string& ruleCode) {
  // __drpy.init((function(){ <ruleCode> ; return rule; })())
  std::string script =
      "globalThis.__drpy.init((function(){\n" + ruleCode +
      "\n;if(typeof rule!=='object'||rule===null)throw new Error('drpy_rule_missing');"
      "return rule;})());'ok'";
  bool ok = false;
  std::string err = EvalRaw(script, &ok);
  return ok ? std::string() : err;
}

std::string GuardVm::Call(const std::string& method, const std::string& argsJson) {
  // 注意：这里不能在外面再套一层 JSON.stringify —— DRPY 方法多数直接返回 JSON 字符串，
  // 再 stringify 一次会把结果变成「带引号的字符串」，ArkTS 侧解析出来就不是对象了。
  std::string script =
      "(function(){"
      "const a=" + (argsJson.empty() ? std::string("[]") : argsJson) + ";"
      "const r=__drpy[\"" + method + "\"](...a);"
      "if(r&&typeof r.then==='function')throw new Error('drpy_async_result');"
      "return typeof r==='string'?r:JSON.stringify(r);})()";
  bool ok = false;
  std::string out = EvalRaw(script, &ok);
  // 错误文本里现在带 @@stack（含换行和引号），必须转义，否则 ArkTS 侧 JSON.parse 会失败
  return ok ? out : ("{\"error\":" + JsQuote(out) + "}");
}

void GuardVm::Reset() {
  if (g_ctx != nullptr) {
    JS_FreeContext(g_ctx);
    g_ctx = nullptr;
  }
  if (g_rt != nullptr) {
    JS_FreeRuntime(g_rt);
    g_rt = nullptr;
  }
}
