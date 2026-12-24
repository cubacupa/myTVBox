// 双引擎兜底用的 libmpv NAPI 桥。
//
// 只做最小必要面：mpv 自带解封装/音视频解码/音画同步/渲染，画面直接画进
// XComponent 的 OHNativeWindow（vo=gpu-next，硬解走 ohcodec），音频走 libmpv
// 内置的 oaudio 后端。ArkTS 侧只负责给地址、读进度、发控制命令。
//
// 所有 mpv 调用都在本文件内串行保护；loadfile/seek/set 走后台命令队列，
// 不阻塞 UI 线程。事件线程只用来打日志和记录结束原因，进度由 ArkTS 轮询缓存式读取。

#include <napi/native_api.h>
#include <hilog/log.h>
#include <native_window/external_window.h>
#include <mpv/client.h>

#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr const char *kTag = "TVBoxMpv";

std::mutex g_mu;
mpv_handle *g_mpv = nullptr;
OHNativeWindow *g_win = nullptr;
bool g_inited = false;
std::atomic<bool> g_stop{false};
std::atomic<int> g_endReason{-1};

std::thread g_cmdThread;
std::thread g_evtThread;
std::mutex g_qMu;
std::condition_variable g_qCv;
std::deque<std::vector<std::string>> g_q;
bool g_qRun = false;

void LogI(const char *fmt, const char *a = "", int b = 0) {
  OH_LOG_Print(LOG_APP, LOG_INFO, 0, kTag, fmt, a, b);
}

napi_value MakeInt(napi_env env, int32_t v) {
  napi_value out = nullptr;
  napi_create_int32(env, v, &out);
  return out;
}

napi_value MakeDouble(napi_env env, double v) {
  napi_value out = nullptr;
  napi_create_double(env, v, &out);
  return out;
}

std::string ArgStr(napi_env env, napi_value v) {
  if (v == nullptr) {
    return std::string();
  }
  size_t len = 0;
  if (napi_get_value_string_utf8(env, v, nullptr, 0, &len) != napi_ok || len == 0) {
    return std::string();
  }
  std::vector<char> buf(len + 1, 0);
  size_t got = 0;
  if (napi_get_value_string_utf8(env, v, buf.data(), buf.size(), &got) != napi_ok) {
    return std::string();
  }
  return std::string(buf.data(), got);
}

std::string Trim(const std::string &s) {
  size_t a = 0;
  const size_t b = s.size();
  while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) {
    a++;
  }
  size_t e = b;
  while (e > a && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) {
    e--;
  }
  return s.substr(a, e - a);
}

void Enqueue(std::vector<std::string> args, bool dropPendingSeeks) {
  {
    std::lock_guard<std::mutex> lk(g_qMu);
    if (!g_qRun) {
      return;
    }
    if (dropPendingSeeks) {
      for (auto it = g_q.begin(); it != g_q.end();) {
        if (!it->empty() && (*it)[0] == "seek") {
          it = g_q.erase(it);
        } else {
          ++it;
        }
      }
    }
    g_q.push_back(std::move(args));
  }
  g_qCv.notify_one();
}

void CmdLoop() {
  for (;;) {
    std::vector<std::string> args;
    {
      std::unique_lock<std::mutex> lk(g_qMu);
      g_qCv.wait(lk, [] { return !g_q.empty() || !g_qRun; });
      if (!g_qRun && g_q.empty()) {
        break;
      }
      args = std::move(g_q.front());
      g_q.pop_front();
    }
    if (args.empty()) {
      continue;
    }
    std::vector<const char *> c;
    c.reserve(args.size() + 1);
    for (auto &a : args) {
      c.push_back(a.c_str());
    }
    c.push_back(nullptr);
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv == nullptr || !g_inited) {
      continue;
    }
    int rc = mpv_command(g_mpv, c.data());
    if (rc < 0) {
      OH_LOG_Print(LOG_APP, LOG_WARN, 0, kTag, "cmd %{public}s rc=%{public}d", args[0].c_str(), rc);
    }
  }
}

std::string StrProp(mpv_handle *h, const char *name) {
  char *s = mpv_get_property_string(h, name);
  std::string out = s != nullptr ? s : "";
  if (s != nullptr) {
    mpv_free(s);
  }
  return out;
}

void EvtLoop() {
  mpv_handle *h = nullptr;
  {
    std::lock_guard<std::mutex> lk(g_mu);
    h = g_mpv;
  }
  if (h == nullptr) {
    return;
  }
  for (;;) {
    if (g_stop.load()) {
      break;
    }
    mpv_event *ev = mpv_wait_event(h, 0.05);
    if (ev == nullptr || ev->event_id == MPV_EVENT_NONE) {
      continue;
    }
    if (ev->event_id == MPV_EVENT_SHUTDOWN) {
      break;
    }
    if (ev->event_id == MPV_EVENT_FILE_LOADED) {
      std::lock_guard<std::mutex> lk(g_mu);
      const std::string vc = StrProp(h, "video-codec");
      const std::string ac = StrProp(h, "audio-codec");
      const std::string hw = StrProp(h, "hwdec-current");
      const std::string ap = StrProp(h, "audio-params");
      OH_LOG_Print(LOG_APP, LOG_INFO, 0, kTag,
        "loaded vcodec=%{public}s acodec=%{public}s hwdec=%{public}s audio=%{public}s",
        vc.c_str(), ac.c_str(), hw.c_str(), ap.c_str());
    } else if (ev->event_id == MPV_EVENT_END_FILE) {
      auto *ef = static_cast<mpv_event_end_file *>(ev->data);
      const int reason = ef != nullptr ? ef->reason : -1;
      const int err = ef != nullptr ? ef->error : 0;
      g_endReason.store(reason);
      OH_LOG_Print(LOG_APP, LOG_WARN, 0, kTag, "end_file reason=%{public}d error=%{public}d (%{public}s)",
        reason, err, mpv_error_string(err));
    } else if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
      auto *msg = static_cast<mpv_event_log_message *>(ev->data);
      if (msg != nullptr && msg->text != nullptr) {
        std::string t(msg->text);
        while (!t.empty() && (t.back() == '\n' || t.back() == '\r')) {
          t.pop_back();
        }
        OH_LOG_Print(LOG_APP, LOG_WARN, 0, kTag, "[%{public}s] %{public}s",
          msg->prefix != nullptr ? msg->prefix : "mpv", t.c_str());
      }
    }
  }
}

napi_value InitCb(napi_env env, napi_callback_info) {
  std::lock_guard<std::mutex> lk(g_mu);
  if (g_mpv != nullptr) {
    return MakeInt(env, 0);
  }
  g_mpv = mpv_create();
  if (g_mpv == nullptr) {
    OH_LOG_Print(LOG_APP, LOG_ERROR, 0, kTag, "mpv_create failed");
    return MakeInt(env, -1);
  }
  g_inited = false;
  g_stop.store(false);
  g_endReason.store(-1);
  auto opt = [](const char *k, const char *v) { mpv_set_option_string(g_mpv, k, v); };
  opt("vo", "gpu-next");
  // 自行适配的 ohcodec 不在 auto 白名单里，必须点名，否则会静默回落到 CPU 软解
  // 先走拷贝输出（ohcodec-copy）：零拷贝在部分电视芯片上与 EGL 外置纹理映射对不上
  opt("hwdec", "ohcodec-copy,ohcodec");
  // H.264 走 OHCodec 硬解会在部分机器上取帧超时（UpdateSurfaceImage failed），
  // 只对 HEVC/AV1/VP9 开硬解，H.264 留给软解
  opt("hwdec-codecs", "hevc,av1,vp9");
  opt("keep-open", "yes");
  opt("idle", "yes");
  opt("terminal", "no");
  opt("input-default-bindings", "no");
  opt("osc", "no");
  opt("msg-level", "all=no");
  opt("audio-client-name", "myTVBox");
  opt("audio-channels", "stereo");
  opt("audio-samplerate", "48000");
  opt("video-sync", "audio");
  opt("sub-fonts-dir", "/system/fonts");
  opt("sub-font", "HarmonyOS Sans SC");
  mpv_request_log_messages(g_mpv, "warn");
  return MakeInt(env, 0);
}

napi_value AttachCb(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string sidStr = ArgStr(env, args[0]);
  if (sidStr.empty()) {
    return MakeInt(env, -2);
  }
  uint64_t sid = 0;
  {
    char *end = nullptr;
    const unsigned long long v = strtoull(sidStr.c_str(), &end, 10);
    if (end == sidStr.c_str() || v == 0) {
      return MakeInt(env, -2);
    }
    sid = static_cast<uint64_t>(v);
  }
  OHNativeWindow *win = nullptr;
  {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv == nullptr) {
      return MakeInt(env, -10);
    }
    if (g_inited) {
      return MakeInt(env, 0);
    }
    if (OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid, &win) != 0 || win == nullptr) {
      OH_LOG_Print(LOG_APP, LOG_ERROR, 0, kTag, "create native window failed sid=0x%{public}llx",
        static_cast<unsigned long long>(sid));
      return MakeInt(env, -5);
    }
    g_win = win;
    int64_t wid = static_cast<int64_t>(reinterpret_cast<uintptr_t>(win));
    const int rcOpt = mpv_set_option(g_mpv, "wid", MPV_FORMAT_INT64, &wid);
    const int rcInit = rcOpt < 0 ? rcOpt : mpv_initialize(g_mpv);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, kTag, "attach wid=0x%{public}llx opt=%{public}d init=%{public}d",
      static_cast<unsigned long long>(wid), rcOpt, rcInit);
    if (rcInit < 0) {
      if (g_mpv != nullptr) {
        mpv_terminate_destroy(g_mpv);
        g_mpv = nullptr;
      }
      OH_NativeWindow_DestroyNativeWindow(g_win);
      g_win = nullptr;
      return MakeInt(env, -7);
    }
    g_inited = true;
    {
      std::lock_guard<std::mutex> qlk(g_qMu);
      g_q.clear();
      g_qRun = true;
    }
    if (!g_cmdThread.joinable()) {
      g_cmdThread = std::thread(CmdLoop);
    }
    if (!g_evtThread.joinable()) {
      g_evtThread = std::thread(EvtLoop);
    }
  }
  return MakeInt(env, 0);
}

// load(url, headers)  headers: 按行 "Name: value"，空串 = 无
napi_value LoadCb(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string url = ArgStr(env, args[0]);
  const std::string headers = ArgStr(env, args[1]);
  if (url.empty()) {
    return MakeInt(env, -2);
  }
  {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv == nullptr || !g_inited) {
      return MakeInt(env, -1);
    }
    if (url[0] != '/' && !headers.empty()) {
      std::string fields;
      std::string ref;
      std::string ua;
      size_t pos = 0;
      while (pos < headers.size()) {
        size_t e = headers.find('\n', pos);
        if (e == std::string::npos) {
          e = headers.size();
        }
        const std::string line = Trim(headers.substr(pos, e - pos));
        pos = e + 1;
        const size_t c = line.find(':');
        if (c == std::string::npos || c == 0) {
          continue;
        }
        const std::string k = Trim(line.substr(0, c));
        const std::string v = Trim(line.substr(c + 1));
        if (v.empty()) {
          continue;
        }
        std::string kl = k;
        for (auto &ch : kl) {
          ch = static_cast<char>(tolower(static_cast<unsigned char>(ch)));
        }
        if (kl == "referer") {
          ref = v;
        } else if (kl == "user-agent") {
          ua = v;
        } else {
          if (!fields.empty()) {
            fields += ",";
          }
          fields += k + ": " + v;
        }
      }
      if (!ref.empty()) {
        mpv_set_property_string(g_mpv, "referrer", ref.c_str());
      }
      if (!ua.empty()) {
        // 自定义 UA 走 header 字段，避免 mpv 的 user-agent 选项被内部默认值盖回去
        if (!fields.empty()) {
          fields += ",";
        }
        fields += "User-Agent: " + ua;
      }
      if (!fields.empty()) {
        const int rc = mpv_set_property_string(g_mpv, "http-header-fields", fields.c_str());
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, kTag, "load headers fields rc=%{public}d len=%{public}d",
          rc, static_cast<int>(fields.size()));
      }
    }
    g_endReason.store(-1);
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, kTag, "load %{public}s", url.c_str());
  }
  Enqueue({"loadfile", url, "replace"}, false);
  return MakeInt(env, 0);
}

napi_value SetOptionCb(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string k = ArgStr(env, args[0]);
  const std::string v = ArgStr(env, args[1]);
  if (k.empty()) {
    return MakeInt(env, -2);
  }
  {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv == nullptr) {
      return MakeInt(env, -1);
    }
    if (!g_inited) {
      return MakeInt(env, mpv_set_option_string(g_mpv, k.c_str(), v.c_str()));
    }
  }
  Enqueue({"set", k, v}, false);
  return MakeInt(env, 0);
}

napi_value CommandCb(napi_env env, napi_callback_info info) {
  size_t argc = 12;
  napi_value args[12] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return MakeInt(env, -2);
  }
  std::vector<std::string> cmd;
  for (size_t i = 0; i < argc && i < 12; i++) {
    cmd.push_back(ArgStr(env, args[i]));
  }
  const bool isSeek = cmd[0] == "seek";
  Enqueue(std::move(cmd), isSeek);
  return MakeInt(env, 0);
}

napi_value PauseCb(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  bool p = false;
  if (argc < 1 || napi_get_value_bool(env, args[0], &p) != napi_ok) {
    return MakeInt(env, -2);
  }
  Enqueue({"set", "pause", p ? "yes" : "no"}, false);
  return MakeInt(env, 0);
}

napi_value SeekCb(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  double sec = 0;
  if (argc < 1 || napi_get_value_double(env, args[0], &sec) != napi_ok || !std::isfinite(sec)) {
    return MakeInt(env, -2);
  }
  if (sec < 0) {
    sec = 0;
  }
  char buf[32] = {0};
  snprintf(buf, sizeof(buf), "%.3f", sec);
  Enqueue({"seek", std::string(buf), "absolute"}, true);
  return MakeInt(env, 0);
}

napi_value GetNumberCb(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string name = ArgStr(env, args[0]);
  if (name.empty()) {
    return MakeDouble(env, NAN);
  }
  std::lock_guard<std::mutex> lk(g_mu);
  if (g_mpv == nullptr || !g_inited) {
    return MakeDouble(env, NAN);
  }
  double v = NAN;
  if (mpv_get_property(g_mpv, name.c_str(), MPV_FORMAT_DOUBLE, &v) >= 0) {
    return MakeDouble(env, v);
  }
  int flag = 0;
  if (mpv_get_property(g_mpv, name.c_str(), MPV_FORMAT_FLAG, &flag) >= 0) {
    return MakeDouble(env, static_cast<double>(flag));
  }
  return MakeDouble(env, NAN);
}

napi_value GetStringCb(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  const std::string name = ArgStr(env, args[0]);
  std::string v;
  if (!name.empty()) {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv != nullptr && g_inited) {
      v = StrProp(g_mpv, name.c_str());
    }
  }
  napi_value out = nullptr;
  napi_create_string_utf8(env, v.c_str(), v.size(), &out);
  return out;
}

napi_value EndReasonCb(napi_env env, napi_callback_info) {
  return MakeInt(env, g_endReason.load());
}

napi_value DestroyCb(napi_env env, napi_callback_info) {
  {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv == nullptr) {
      return MakeInt(env, 0);
    }
    g_stop.store(true);
    if (g_inited) {
      const char *q[] = {"quit", nullptr};
      mpv_command_async(g_mpv, 0, q);
    }
  }
  {
    std::lock_guard<std::mutex> lk(g_qMu);
    g_qRun = false;
    g_q.clear();
  }
  g_qCv.notify_all();
  if (g_cmdThread.joinable()) {
    g_cmdThread.join();
  }
  if (g_evtThread.joinable()) {
    g_evtThread.join();
  }
  {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_mpv != nullptr) {
      mpv_terminate_destroy(g_mpv);
      g_mpv = nullptr;
    }
    if (g_win != nullptr) {
      OH_NativeWindow_DestroyNativeWindow(g_win);
      g_win = nullptr;
    }
    g_inited = false;
    g_stop.store(false);
    g_endReason.store(-1);
    {
      std::lock_guard<std::mutex> qlk(g_qMu);
      g_qRun = false;
      g_q.clear();
    }
  }
  return MakeInt(env, 0);
}

napi_value InitModule(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"init", nullptr, InitCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"attach", nullptr, AttachCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"load", nullptr, LoadCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setOption", nullptr, SetOptionCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"command", nullptr, CommandCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pause", nullptr, PauseCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"seek", nullptr, SeekCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getNumber", nullptr, GetNumberCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getString", nullptr, GetStringCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"endReason", nullptr, EndReasonCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"destroy", nullptr, DestroyCb, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

napi_module g_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = InitModule,
  .nm_modname = "tvboxmpv",
  .nm_priv = nullptr,
  .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterTvboxMpvModule(void) {
  napi_module_register(&g_module);
}
