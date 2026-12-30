# radio/ —— MyRadioBox 电台数据

| 文件 | 作用 |
|---|---|
| `stations.json` | 电台表（MyRadioBox 内置默认电台源） |
| `epg.json` | 节目单：中国/国际/美国台 + Radiko 日本台，合并成一份。App 默认从 `https://cdn.jsdelivr.net/gh/cubacupa/myTVBox@main/radio/epg.json` 拉取 |
| `../scripts/update_epg.py` | 重新抓取 cooltv + Radiko 官方节目表并生成 `epg.json` |
| `models/haas-ja-v1.5-decoder.int8.onnx` | Haas-ja-v1.5 int8 的 decoder（固定 `mode=0`，自带 sherpa-onnx 原生库才认；由 App 仓库 `tools/fix_haas_decoder.py` 生成） |
| `models/silero_vad.onnx` | Silero VAD，日语离线识别用 |
| `models/zh/` | 中英流式 zipformer（tokens / decoder / joiner + encoder 切成的 `.p1`/`.p2` 两段，App 下载后拼回 `encoder-epoch-99-avg-1.int8.onnx`；encoder 32.6MB 超过 jsDelivr 20MB 单文件上限才切开） |

## 听写模型（App 内按需下载）

MyRadioBox 发布包默认不带听写模型；设置页「听写模型」里：

- **中英（流式，50MB）**：`asr/zh/`，tokens / decoder / joiner 与切片的 encoder 均来自本仓库 `models/zh/`。
- **Haas（准，660MB）**：`asr/Haas-ja-v1.5-int8/`，encoder/joiner/tokens 来自 `csukuangfj/sherpa-onnx-nemo-haas-ja-v1.5-int8`（hf-mirror 优先），decoder 和 VAD 来自本仓库 `models/`。
- **Moonshine（省，73MB）**：`asr/ja/`，来自 `csukuangfj2/sherpa-onnx-moonshine-tiny-ja-quantized-2026-02-27` + 本仓库 VAD。

体积均按十进制 MB 计（与 App 内进度显示一致）。

## epg.json 结构

每行一个台，可直接在 GitHub 网页上编辑：

```json
{
  "v": 1,
  "name": "MyRadioBox EPG",
  "updated": "2026-12-28 15:10:32 +0800",
  "at": 1798441832940,
  "dates": ["20261227", "20261228", "20261229"],
  "ch": [
    {"n":"中国之声","s":[毫秒时间戳...],"e":[毫秒时间戳...],"t":["节目名"...]}
  ],
  "jp": {
    "TBS":{"s":[...],"e":[...],"t":[...]}
  }
}
```

- `ch`：普通台（中国 / 国际 / 美国）。`n` 是归一化后的台名（去掉 FM/AM 频率、空格和分隔符，转小写），要和电台表里的台名对得上；`s`/`e`/`t` 是开始毫秒时间戳、结束毫秒时间戳、节目名，三个数组一一对应。
- `jp`：Radiko 日本台，key 是 Radiko 台 id（TBS、QRR、802……）。
- `dates`：日本台数据覆盖到的广播日（`yyyymmdd`，JST 05:00 切日）。App 发现当前需要的日期不在里面会重新拉取。
- 修改后在 GitHub 上提交，等一会儿（或访问 `https://purge.jsdelivr.net/gh/cubacupa/myTVBox@main/radio/epg.json` 清一下 CDN 缓存）App 就会用新的，不用更新软件。

## 重新生成

```bash
python3 scripts/update_epg.py            # 抓 cooltv + Radiko，写入 radio/epg.json
python3 scripts/update_epg.py --skip-jp  # 只更新普通台（cooltv）
```

`.github/workflows/update-epg.yml` 每 6 小时自动跑一次并提交；也可以在 GitHub 仓库的 Actions 页面点 **Run workflow** 手动跑。
