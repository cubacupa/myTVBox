# 第三方组件与致谢

本工程原创代码、文档按 **GPL-3.0-only** 发布（见 [LICENSE](LICENSE)）。以下组件保留各自版权与许可，
不归本工程作者所有；分发本工程时请一并保留这些声明。

| 组件 | 版本 / 来源 | 许可 | 在工程中的位置 |
|---|---|---|---|
| **Marco Movie** | [Pilipala9919/MarcoMovie](https://github.com/Pilipala9919/MarcoMovie)，Copyright (C) 2026 Pilipala | GPL-3.0-only | `entry/src/main/resources/rawfile/catpaw/` 下的脚本宿主与站点适配器 |
| **dr_py**（drpy 运行时上游） | [hjdhnx/dr_py](https://github.com/hjdhnx/dr_py) `ca23ffdb`，来源与 SHA-256 见 `catpaw/drpy-provenance.json` | LGPL-3.0-only | `catpaw/drpy-core.js`、`catpaw/drpy-encoding.cjs`、`catpaw/drpy-dependencies.js` 等 |
| **QuickJS** | [quickjs-ng](https://github.com/quickjs-ng/quickjs)，Copyright (c) Fabrice Bellard / Charlie Gordon / Ben Noordhuis / Saúl Ibarra Corretgé | MIT | `entry/src/main/cpp/quickjs/` |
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
