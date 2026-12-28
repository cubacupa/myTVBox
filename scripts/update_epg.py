#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 MyRadioBox 的电台节目单 `radio/epg.json`（中国/国际台 + Radiko 日本台 合并成一份）。

数据来源：
  · cooltv 整站 EPG  https://cooltv.top/epg.json       （中国 / 国际 / 部分美国台）
  · Radiko 官方节目表 https://radiko.jp/v3/program/station/date/{yyyymmdd}/{id}.xml
只保留：
  · 电台表 `radio/stations.json` 里有的台（按归一化台名匹配）
  · 今天（北京时间）已经播过的节目（节目单面板可回看）+ 未来 36 小时
  · Radiko 今天、明天覆盖到的广播日，再多带一天余量

用法（在仓库根目录）：
    python3 scripts/update_epg.py
    python3 scripts/update_epg.py --out radio/epg.json
    python3 scripts/update_epg.py --cooltv-json /path/to/epg.json   # 用本地缓存跳过下载

输出的 JSON 是 App 的合并格式，每行一个台，方便直接在 GitHub 网页上改：
{
  "v": 1,
  "name": "MyRadioBox EPG",
  "updated": "2026-12-28 16:30:00 +0800",
  "at": 1798446600000,
  "dates": ["20261227", "20261228", "20261229"],
  "ch": [
    {"n":"中国之声","s":[毫秒...],"e":[毫秒...],"t":["节目名"...]},
    ...
  ],
  "jp": {
    "TBS":{"s":[...],"e":[...],"t":[...]},
    ...
  }
}
`n` 是归一化后的台名（去掉 FM/AM 频率、空格、常见分隔符，转小写），
`s`/`e` 是本地时间毫秒时间戳，`t` 与之一一对应。
"""

import argparse
import concurrent.futures
import html
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

COOLTV_URL = "https://cooltv.top/epg.json"
UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/120.0 Safari/537.36"
)
RADIKO_BASE = "https://radiko.jp/v3/program/station/date"
RADIKO_UA = "Dalvik/2.1.0 (Linux; U; Android 14.0.0; G9S9B16/AP4A.250105.002.B1)"

CST = timezone(timedelta(hours=8))
JST = timezone(timedelta(hours=9))

AHEAD_MS = 36 * 3600 * 1000

# 与 App 里「日本电台」分类的 109 个 Radiko 台保持一致
RADIKO_IDS = [
    '802', 'HBC', 'STV', 'AIR-G', 'NORTHWAVE', 'RAB', 'AFB', 'IBC', 'FMI', 'TBC', 'DATEFM',
    'ABS', 'AFM', 'YBC', 'RFM', 'RFC', 'FMF', 'JOIK', 'JOHK', 'TBS', 'QRR', 'LFR', 'INT',
    'FMT', 'FMJ', 'JORF', 'BAYFM78', 'NACK5', 'YFM', 'IBS', 'CRT', 'RADIOBERRY', 'FMGUNMA',
    'JOAK', 'BSN', 'FMNIIGATA', 'KNB', 'FMTOYAMA', 'MRO', 'HELLOFIVE', 'FBC', 'FMFUKUI', 'YBS',
    'FM-FUJI', 'SBC', 'FMN', 'JOCK', 'CBC', 'TOKAIRADIO', 'GBS', 'ZIP-FM', 'FMAICHI', 'FMGIFU',
    'SBS', 'K-MIX', 'FMMIE', 'ABC', 'MBS', 'OBC', 'CCL', 'FMO', 'CRK', 'KISSFMKOBE', 'E-RADIO',
    'KBS', 'ALPHA-STATION', 'WBS', 'JOBK', 'BSS', 'FM-SANIN', 'RSK', 'FM-OKAYAMA', 'RCC',
    'HFM', 'KRY', 'FMY', 'JRT', 'FM807', 'RNC', 'FMKAGAWA', 'RNB', 'JOEU-FM', 'RKC', 'HI-SIX',
    'JOFK', 'JOZK', 'RKB', 'KBC', 'LOVEFM', 'CROSSFM', 'FMFUKUOKA', 'FMS', 'NBC', 'FMNAGASAKI',
    'RKK', 'FMK', 'OBS', 'FM_OITA', 'MRT', 'JOYFM', 'MBC', 'MYUFM', 'RBC', 'ROK', 'FM_OKINAWA',
    'JOLK', 'RN1', 'RN2', 'JOAK-FM',
]


def norm(name):
    """频道名归一：去掉 FM/AM 频率、空格、常见分隔符，统一小写（与 App 的 RadioEpg.norm 一致）。"""
    s = (name or "").strip()
    if not s:
        return ""
    s = re.sub(r"([FA]M)\s*\d+(\.\d+)?", "", s, flags=re.IGNORECASE)
    s = re.sub(r"[\s\u3000·\-—_]+", "", s)
    return s.lower()


def stamp_cst(v):
    """cooltv 的 14 位时间（北京时间）→ 毫秒时间戳。"""
    s = str(v)[:14]
    if len(s) < 14:
        return 0
    try:
        dt = datetime.strptime(s, "%Y%m%d%H%M%S").replace(tzinfo=CST)
    except ValueError:
        return 0
    return int(dt.timestamp() * 1000)


def stamp_jst(v):
    """Radiko 的 14 位时间（日本时间）→ 毫秒时间戳。"""
    s = str(v)[:14]
    if len(s) < 14:
        return 0
    try:
        dt = datetime.strptime(s, "%Y%m%d%H%M%S").replace(tzinfo=JST)
    except ValueError:
        return 0
    return int(dt.timestamp() * 1000)


def bcast_date(ms):
    """广播日（JST 05:00 切日）yyyymmdd：JST 05:00 = UTC 前一天 20:00 = UTC+4 零点。"""
    d = datetime.fromtimestamp(ms / 1000, tz=timezone.utc) + timedelta(hours=4)
    return d.strftime("%Y%m%d")


def next_date_key(key):
    d = datetime.strptime(key, "%Y%m%d")
    return (d + timedelta(days=1)).strftime("%Y%m%d")


def fetch_bytes(url, headers, timeout=180):
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def load_cooltv(local_path):
    if local_path:
        print(f"· cooltv EPG: 读本地文件 {local_path}")
        with open(local_path, "rb") as f:
            return json.loads(f.read().decode("utf-8", "replace"))
    print("· cooltv EPG: 正在下载（整份约 6~7MB，可能要一两分钟）…")
    raw = fetch_bytes(
        COOLTV_URL,
        {
            "User-Agent": UA,
            "Referer": "https://cooltv.top/",
            "Accept-Encoding": "identity",
        },
        timeout=240,
    )
    print(f"  已下载 {len(raw) / 1024:.0f} KB")
    return json.loads(raw.decode("utf-8", "replace"))


def build_ch(epg, station_names, now_ms):
    """cooltv 整站 JSON → App 的 ch 列表（只留库里的台、今天已播过的和未来 36 小时）。"""
    keep = {norm(n) for n in station_names if norm(n)}
    channels = epg.get("channels") or {}
    data = epg.get("data") or {}
    d = datetime.fromtimestamp(now_ms / 1000, tz=CST)
    today_start = int(datetime(d.year, d.month, d.day, tzinfo=CST).timestamp() * 1000)
    horizon = now_ms + AHEAD_MS

    merged = {}  # norm 台名 → {s: prog}
    for cid, name in channels.items():
        k = norm(name)
        if not k or (keep and k not in keep):
            continue
        rows = data.get(cid)
        if not isinstance(rows, list) or not rows:
            continue
        slot = merged.setdefault(k, {})
        for row in rows:
            if not isinstance(row, list) or len(row) < 3:
                continue
            st = stamp_cst(row[0])
            en = stamp_cst(row[1])
            if st <= 0 or en <= st:
                continue
            if en < today_start or st > horizon:
                continue
            title = str(row[2]).strip()
            if not title:
                continue
            old = slot.get(st)
            if old is None:
                slot[st] = (en, title)

    out = []
    for k in sorted(merged):
        progs = merged[k]
        if not progs:
            continue
        keys = sorted(progs)
        out.append(
            {
                "n": k,
                "s": keys,
                "e": [progs[x][0] for x in keys],
                "t": [progs[x][1] for x in keys],
            }
        )
    return out


def parse_radiko_day(xml):
    """单台单天的 Radiko XML → [(start_ms, end_ms, title), ...]。"""
    out = []
    if "<prog" not in xml:
        return out
    for m in re.finditer(r"<prog\b([^>]*)>([\s\S]*?)</prog>", xml):
        attrs = m.group(1)
        fm = re.search(r'\bft="(\d{14})"', attrs)
        tm = re.search(r'\bto="(\d{14})"', attrs)
        if not fm or not tm:
            continue
        st = stamp_jst(fm.group(1))
        en = stamp_jst(tm.group(1))
        if st <= 0 or en <= st:
            continue
        ttm = re.search(r"<title>([\s\S]*?)</title>", m.group(2))
        if not ttm:
            continue
        title = re.sub(r"[\r\n\t]+", " ", html.unescape(ttm.group(1))).strip()
        if not title:
            continue
        out.append((st, en, title))
    return out


def fetch_radiko_day(task):
    sid, date = task
    url = f"{RADIKO_BASE}/{date}/{sid}.xml"
    for attempt in range(2):
        try:
            raw = fetch_bytes(url, {"User-Agent": RADIKO_UA}, timeout=15)
            xml = raw.decode("utf-8", "replace")
            return sid, date, parse_radiko_day(xml)
        except (urllib.error.URLError, TimeoutError, OSError):
            if attempt == 1:
                return sid, date, None
            time.sleep(0.6)
    return sid, date, None


def build_jp(now_ms, workers=12):
    """Radiko 109 台 × 今天/明天（+1 天余量）→ {id: {s,e,t}} 以及实际有数据的日期。"""
    d = datetime.fromtimestamp(now_ms / 1000, tz=CST)
    day_start = int(datetime(d.year, d.month, d.day, tzinfo=CST).timestamp() * 1000)
    a = bcast_date(day_start)
    b = bcast_date(day_start + 86400000 - 1)
    dates = sorted({a, b, next_date_key(b)})
    horizon = now_ms + AHEAD_MS

    tasks = [(sid, dt) for dt in dates for sid in RADIKO_IDS]
    got = {}  # sid → {s: (e, t)}
    ok_dates = set()
    failed = 0
    print(f"· Radiko: {len(RADIKO_IDS)} 台 × {len(dates)} 天（{', '.join(dates)}）…")
    t0 = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for sid, date, progs in ex.map(fetch_radiko_day, tasks):
            if progs is None:
                failed += 1
                continue
            if not progs:
                continue
            ok_dates.add(date)
            slot = got.setdefault(sid, {})
            for st, en, title in progs:
                if en <= day_start or st >= horizon:
                    continue
                slot.setdefault(st, (en, title))
    print(f"  完成：{len(got)} 台有节目，失败 {failed} 个请求，用时 {time.time() - t0:.0f}s")

    jp = {}
    for sid in RADIKO_IDS:
        slot = got.get(sid)
        if not slot:
            continue
        keys = sorted(slot)
        jp[sid] = {
            "s": keys,
            "e": [slot[x][0] for x in keys],
            "t": [slot[x][1] for x in keys],
        }
    return jp, sorted(ok_dates)


def dump_doc(doc):
    """按行输出：每行一个台，方便在 GitHub 上直接改某个台。"""
    lines = ["{"]
    lines.append('  "v": 1,')
    lines.append(f'  "name": {json.dumps(doc["name"], ensure_ascii=False)},')
    lines.append(f'  "updated": {json.dumps(doc["updated"], ensure_ascii=False)},')
    lines.append(f'  "at": {doc["at"]},')
    lines.append(f'  "dates": {json.dumps(doc["dates"])},')
    ch = doc["ch"]
    if ch:
        lines.append('  "ch": [')
        for i, c in enumerate(ch):
            comma = "," if i < len(ch) - 1 else ""
            lines.append("    " + json.dumps(c, ensure_ascii=False, separators=(",", ":")) + comma)
        lines.append("  ],")
    else:
        lines.append('  "ch": [],')
    jp = doc["jp"]
    if jp:
        lines.append('  "jp": {')
        keys = list(jp.keys())
        for i, k in enumerate(keys):
            comma = "," if i < len(keys) - 1 else ""
            lines.append(
                "    "
                + json.dumps(k, ensure_ascii=False)
                + ":"
                + json.dumps(jp[k], ensure_ascii=False, separators=(",", ":"))
                + comma
            )
        lines.append("  }")
    else:
        lines.append('  "jp": {}')
    lines.append("}")
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser(description="生成 MyRadioBox 合并节目单 radio/epg.json")
    ap.add_argument("--out", default=str(ROOT / "radio" / "epg.json"), help="输出路径")
    ap.add_argument("--stations", default=str(ROOT / "radio" / "stations.json"), help="电台表 JSON（取台名筛 cooltv 频道）")
    ap.add_argument("--cooltv-json", default="", help="本地 cooltv epg.json 缓存（跳过下载，调试用）")
    ap.add_argument("--skip-jp", action="store_true", help="不抓 Radiko（只更新 ch）")
    args = ap.parse_args()

    now_ms = int(time.time() * 1000)
    station_names = []
    sp = Path(args.stations)
    if sp.exists():
        try:
            st = json.loads(sp.read_text(encoding="utf-8"))
            for s in st.get("stations") or []:
                if isinstance(s, dict) and s.get("name"):
                    station_names.append(str(s["name"]))
        except Exception as e:  # noqa: BLE001
            print(f"! 读取电台表失败（不筛频道）：{e}", file=sys.stderr)
    print(f"· 电台表：{len(station_names)} 个台名")

    # 读一下现有输出：某一路抓失败时沿用旧文件里的那一半，不要把已有节目单清空
    out = Path(args.out)
    old = {}
    if out.exists():
        try:
            old = json.loads(out.read_text(encoding="utf-8"))
        except Exception as e:  # noqa: BLE001
            print(f"! 现有 {out} 解析失败，忽略：{e}", file=sys.stderr)

    try:
        epg = load_cooltv(args.cooltv_json)
        ch = build_ch(epg, station_names, now_ms)
        print(f"· cooltv：留下 {len(ch)} 个台，{sum(len(c['s']) for c in ch)} 条节目")
    except Exception as e:  # noqa: BLE001
        print(f"! cooltv 拉取/解析失败：{e}", file=sys.stderr)
        ch = []

    jp, dates = {}, []
    if not args.skip_jp:
        try:
            jp, dates = build_jp(now_ms)
        except Exception as e:  # noqa: BLE001
            print(f"! Radiko 拉取/解析失败：{e}", file=sys.stderr)

    if not ch:
        old_ch = old.get("ch") or []
        if old_ch:
            ch = old_ch
            print(f"::warning title=EPG::cooltv 没有拿到数据，沿用旧文件里的 {len(ch)} 个普通台")
        else:
            print("! cooltv 没拿到数据，且没有旧的 ch 可沿用", file=sys.stderr)

    if not jp:
        old_jp = old.get("jp") or {}
        if old_jp:
            jp = old_jp
            dates = old.get("dates") or dates
            print(f"::warning title=EPG::Radiko 没有拿到数据，沿用旧文件里的 {len(jp)} 个日本台")

    if not ch and not jp:
        print("! 两边都没拿到数据，保留原文件不覆盖", file=sys.stderr)
        return 1

    doc = {
        "name": "MyRadioBox EPG",
        "updated": datetime.fromtimestamp(now_ms / 1000, tz=CST).strftime("%Y-%m-%d %H:%M:%S %z"),
        "at": now_ms,
        "dates": dates,
        "ch": ch,
        "jp": jp,
    }
    text = dump_doc(doc)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(out.suffix + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, out)
    print(f"✓ 已写入 {out}（{len(text.encode('utf-8')) / 1024:.0f} KB）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
