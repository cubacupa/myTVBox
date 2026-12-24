# 第三方组件与致谢

本工程原创代码、文档按 **GPL-3.0-only** 发布（见 [LICENSE](LICENSE)）。以下组件保留各自版权与许可，
不归本工程作者所有；分发本工程时请一并保留这些声明。

| 组件 | 版本 / 来源 | 许可 | 在工程中的位置 |
|---|---|---|---|
| **Marco Movie** | [Pilipala9919/MarcoMovie](https://github.com/Pilipala9919/MarcoMovie)，Copyright (C) 2026 Pilipala | GPL-3.0-only | `entry/src/main/resources/rawfile/catpaw/` 下的脚本宿主与站点适配器 |
| **dr_py**（drpy 运行时上游） | [hjdhnx/dr_py](https://github.com/hjdhnx/dr_py) `ca23ffdb`，来源与 SHA-256 见 `catpaw/drpy-provenance.json` | LGPL-3.0-only | `catpaw/drpy-core.js`、`catpaw/drpy-encoding.cjs`、`catpaw/drpy-dependencies.js` 等 |
| **QuickJS** | [quickjs-ng](https://github.com/quickjs-ng/quickjs)，Copyright (c) Fabrice Bellard / Charlie Gordon / Ben Noordhuis / Saúl Ibarra Corretgé | MIT | `entry/src/main/cpp/quickjs/` |
| **libmpv（mpv 播放内核）** | 预编译 `libmpv.so`（mpv `v0.41.0-dev-g151325780-dirty`，内建 gpu-next / ohos EGL 渲染、ohcodec 硬解、ohaudio 音频输出、FFmpeg、libplacebo、libass、mbedtls），取自 [yucen-z/Oplayer](https://github.com/yucen-z/Oplayer) 随包分发的二进制；上游 [mpv](https://mpv.io) / [FFmpeg](https://ffmpeg.org) | mpv 为 GPL-2.0-or-later（含 LGPL 组件）；FFmpeg 以 LGPL-3.0 方式编译；Oplayer 工程整体按 AGPL-3.0 发布 | `entry/libs/arm64-v8a/libmpv.so`，经 `entry/src/main/cpp/tvbox_mpv.cpp` 与 `entry/src/main/ets/utils/MpvEngine.ets` 调用 |
| **Ark Pixel Font** | [TakWolf/ark-pixel-font](https://github.com/TakWolf/ark-pixel-font) 12px 比例宽度简体中文版（已裁剪字符集） | SIL OFL 1.1 | `entry/src/main/resources/rawfile/fonts/ark-pixel-12.ttf`（电台液晶屏点阵字） |
| **Silkscreen** | [google/fonts: ofl/silkscreen](https://github.com/google/fonts/tree/main/ofl/silkscreen) | SIL OFL 1.1 | `entry/src/main/resources/rawfile/fonts/silkscreen.ttf`（英文点阵字） |
| drpy 运行时依赖 | cheerio、CryptoJS、JSEncrypt、jsep 等，逐个包的版本与许可记录在 `catpaw/drpy-provenance.json` 的 `packages` 段 | MIT / ISC / BSD 等（见记录） | `catpaw/drpy-dependencies.js` |

## 关于修改

`catpaw/` 下的脚本不是原样照搬，按 GPL-3.0 第 5(a) 条在此说明改动，文件内也保留了原版权头：

- **宿主替换**：Marco Movie 原版通过 Dart/Android 侧的原生方法提供网络、URL 解析、存储等能力；
  本工程改为在自带的 QuickJS（`entry/src/main/cpp/guard_vm.cpp`）里运行，由
  `catpaw/drpy_host.js`、`catpaw/_pre.js`、`catpaw/_bootstrap.js`、`catpaw/_compat.js`
  用同步回环桥（`__httpSync`）替代这些原生方法。
- **站点适配器**：`catpaw/drpy-wex-pan-adapter.cjs` 由本项目修改，用于网盘分享链接的收集、
  分线路与目录展开；其余 `drpy-*-adapter.cjs` 用于解析各类加壳站点。
- **drpy 运行时**：`catpaw/drpy-core.js` 在文件头部保留了「修改自上游 DRPY」的说明，
  未改动的上游文件与校验值见 `catpaw/drpy-provenance.json`。
- 除上述脚本外，`entry/src/main/cpp/guard_vm.cpp`、`lx_vm.cpp`、`napi_init.cpp` 及 `entry/src/main/ets/`
  下的全部代码为本工程原创，按 GPL-3.0-only 发布。

## 许可兼容性说明

drpy 上游是 LGPL-3.0-only，Marco Movie 的适配器与脚本宿主是 GPL-3.0-only。
本工程把两者与本工程代码一起打包进同一个 HAP 分发，因此整体按 **GPL-3.0-only** 发布
（LGPL-3.0 第 3 条允许把 LGPL 作品并入 GPLv3 作品）。QuickJS 为 MIT，与 GPL 兼容。

`libmpv.so` 来自按 AGPL-3.0 发布的 Oplayer 工程（其内 FFmpeg 以 LGPL-3.0 方式编译）。
AGPL-3.0 第 13 条允许把 AGPL-3.0 作品与 GPL-3.0 作品结合，结合后的整体适用 AGPL-3.0；
本工程源码已在仓库完整公开，包含调用 libmpv 的全部桥接代码（`entry/src/main/cpp/tvbox_mpv.cpp`、
`entry/src/main/ets/utils/MpvEngine.ets`），满足其源码提供要求。`libmpv.so` 为原样引入，未做修改。
如再分发修改过的 `libmpv.so`，需同时提供其对应源码并保留 AGPL-3.0 许可。

## 字体

电台页液晶屏的跑马灯用两套点阵字体，均为 SIL OFL 1.1，可随包分发：

| 字体 | 用途 | 文件 |
| --- | --- | --- |
| Ark Pixel 12px | 中文台名，12 设计像素一格，1 格/设计像素 | `rawfile/fonts/ark-pixel-12.ttf` |
| Silkscreen | 纯 ASCII 台名，8 设计像素 em、大写 5 像素高，2 格/设计像素 | `rawfile/fonts/silkscreen.ttf` |

来源与许可原文见 `entry/src/main/resources/rawfile/fonts/NOTICE.txt`，按 OFL 要求随包保留，勿删。
