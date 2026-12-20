#!/usr/bin/env python3
"""Join server/client BOLTKVM_FRAME_TRACE JSONL by frame pts (server capture wall us).

Usage:
  scripts/frame-trace-join.py <merged.jsonl> [--csv out.csv]

Each side writes JSONL lines {"role","event","pts",...}:
  server: encoded (encode_ms, bytes, key), sent (qwait_ms, send_ms),
          tile_sent (kind, qwait_ms, send_ms, bytes), dropped (reason)
  client: recv (recv_ms, offset_us, tiles?), decoded (decode_ms),
          present (present_ms, local=true; pts = server pts - offset)
Client `present` pts are local: converted back with the median offset_us
from the recv events (server pts = local + offset).
"""
import argparse
import csv
import json
import statistics
import sys
from collections import defaultdict


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    k = max(0, min(len(s) - 1, int(round((len(s) - 1) * p))))
    return s[k]


def fmt(v):
    return "-" if v is None else f"{v:.2f}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("--csv")
    args = ap.parse_args()

    events = []
    with open(args.trace, errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    if not events:
        print("no events", file=sys.stderr)
        return 1

    offsets = [e["offset_us"] for e in events
               if e.get("role") == "client" and e.get("event") == "recv"
               and "offset_us" in e]
    offset = statistics.median(offsets) if offsets else 0
    # present 的 pts 是本地 captureLocalMicros = server pts - offset（offset 会随
    # timeSync 微调，不能用中位数换算）：用 recv 事件的 (pts, offset_us) 建
    # local -> server 映射。
    local_to_server = {}
    for e in events:
        if e.get("role") == "client" and e.get("event") == "recv" and "offset_us" in e:
            local_to_server[e["pts"] - e["offset_us"]] = e["pts"]

    frames = defaultdict(dict)
    drops = 0
    for e in events:
        role, ev, pts = e.get("role"), e.get("event"), e.get("pts")
        if pts is None:
            continue
        if role == "client" and ev == "present":
            pts = local_to_server.get(pts, pts)
        d = frames[pts]
        if role == "server" and ev == "encoded":
            d["encode_ms"] = e.get("encode_ms")
            d["bytes"] = e.get("bytes")
        elif role == "server" and ev == "sent":
            d["qwait_ms"] = e.get("qwait_ms")
            d["send_ms"] = e.get("send_ms")
        elif role == "server" and ev == "tile_sent":
            d["tile_send_ms"] = max(d.get("tile_send_ms", 0), e.get("send_ms") or 0)
            d["tile_qwait_ms"] = max(d.get("tile_qwait_ms", 0), e.get("qwait_ms") or 0)
            d["tile_bytes"] = d.get("tile_bytes", 0) + (e.get("bytes") or 0)
        elif role == "server" and ev == "dropped":
            d["dropped"] = True
            drops += 1
        elif role == "client" and ev == "recv":
            d["recv_ms"] = e.get("recv_ms")
            d["tiles"] = e.get("tiles")
        elif role == "client" and ev == "decoded":
            d["decode_ms"] = e.get("decode_ms")
        elif role == "client" and ev == "present":
            d["present_ms"] = e.get("present_ms")

    keys = sorted(frames)
    stages = ["encode_ms", "qwait_ms", "send_ms", "tile_send_ms", "recv_ms", "decode_ms", "present_ms"]
    print(f"frames={len(keys)} drops={drops} offset_us={offset:.0f}")
    print(f"{'stage':14s} {'n':>6s} {'p50':>8s} {'p95':>8s} {'max':>8s}")
    for st in stages:
        vals = [frames[k][st] for k in keys if isinstance(frames[k].get(st), (int, float)) and frames[k][st] >= 0]
        if not vals:
            continue
        print(f"{st:14s} {len(vals):6d} {fmt(pct(vals, 0.5)):>8s} {fmt(pct(vals, 0.95)):>8s} {fmt(max(vals)):>8s}")
    # end-to-end (present_ms already = capture -> present)
    if args.csv:
        cols = ["pts", "encode_ms", "qwait_ms", "send_ms", "tile_qwait_ms", "tile_send_ms",
                "recv_ms", "decode_ms", "present_ms", "bytes", "tile_bytes", "dropped"]
        with open(args.csv, "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(cols)
            for k in keys:
                w.writerow([k] + [frames[k].get(c, "") for c in cols[1:]])
        print(f"wrote {args.csv}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
