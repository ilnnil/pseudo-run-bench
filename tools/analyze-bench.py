"""Analyze readiness-gated LARP benchmark runs from *-meta.json and *.log files."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import sys
from pathlib import Path
from typing import Any

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\s+(.*)$")
PRESENTS_RE = re.compile(
    r"times between presents over (\d+) frames:\s+"
    r"shortest ([0-9.]+) ms,\s+median ([0-9.]+),\s+95th percentile ([0-9.]+),\s+"
    r"99th ([0-9.]+),\s+longest ([0-9.]+);\s+"
    r"change from one to the next:\s+median ([0-9.]+) ms,\s+95th percentile ([0-9.]+),\s+largest ([0-9.]+)"
)
FPS_RE = re.compile(
    r"([0-9.]+) fps,\s+([0-9.]+) ms/frame\s+\(([0-9.]+) ms preparing:\s+copies ([0-9.]+) ms ([0-9.]+) MB;\s+"
    r"([0-9.]+) ms on the GPU;\s+([0-9.]+) ms copying back ([0-9.]+) MB\),\s+(\d+) draws/frame"
)


def parse_utc(s: str) -> dt.datetime:
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(s)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def parse_log(log_path: Path) -> dict[str, Any]:
    meta_info: dict[str, Any] = {
        "build": None,
        "console": None,
        "settings": None,
        "rt": None,
        "recording_threads": None,
        "pads": [],
        "dstorage": None,
        "dstorage_errors": [],
        "dlss_feature": None,
        "nvprofile": None,
        "pipeline_ready_line": None,
        "occluded_present": 0,
        "windows": [],
    }
    pending_presents: dict[str, Any] | None = None

    with log_path.open("r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = ANSI_RE.sub("", raw).rstrip("\r\n")
            if line.startswith("build "):
                meta_info["build"] = line.split(None, 1)[1].strip()
            elif line.startswith("console "):
                meta_info["console"] = line.split(None, 1)[1].strip()
            elif line.startswith("settings ") and "options set:" in line:
                meta_info["settings"] = line.split(None, 1)[1].strip()

            m_ts = TS_RE.match(line)
            if not m_ts:
                continue
            ts = parse_utc(m_ts.group(1))
            body = m_ts.group(2)

            if "host ray tracing:" in body:
                meta_info["rt"] = body
            elif "larp::subrender: recording threads:" in body:
                meta_info["recording_threads"] = body
            elif "host pads:" in body:
                meta_info["pads"].append(f"{m_ts.group(1)} {body}")
            elif "dstorage store: read" in body:
                meta_info["dstorage"] = body
            elif "dstorage store: cannot be opened" in body:
                meta_info["dstorage_errors"].append(line)
            elif "DLSS: feature made" in body:
                meta_info["dlss_feature"] = body
            elif "NVIDIA driver profile:" in body:
                meta_info["nvprofile"] = body
            elif "every queued one is made, the title gets its input" in body:
                meta_info["pipeline_ready_line"] = f"{m_ts.group(1)} {body}"
            if "0x087a0001" in body:
                meta_info["occluded_present"] += 1

            m_pres = PRESENTS_RE.search(body)
            if m_pres:
                pending_presents = {
                    "ts": ts,
                    "ts_str": m_ts.group(1),
                    "frames": int(m_pres.group(1)),
                    "shortest_ms": float(m_pres.group(2)),
                    "median_ms": float(m_pres.group(3)),
                    "p95_ms": float(m_pres.group(4)),
                    "p99_ms": float(m_pres.group(5)),
                    "longest_ms": float(m_pres.group(6)),
                    "delta_median_ms": float(m_pres.group(7)),
                    "delta_p95_ms": float(m_pres.group(8)),
                    "delta_largest_ms": float(m_pres.group(9)),
                }
                continue

            m_fps = FPS_RE.search(body)
            if m_fps and pending_presents is not None:
                win = {
                    **pending_presents,
                    "fps": float(m_fps.group(1)),
                    "ms_per_frame": float(m_fps.group(2)),
                    "prep_ms": float(m_fps.group(3)),
                    "gpu_ms": float(m_fps.group(6)),
                    "draws_per_frame": int(m_fps.group(9)),
                }
                meta_info["windows"].append(win)
                pending_presents = None

    # Attach approximate window start = previous window ts (or ts - frames*ms_per_frame)
    prev_ts: dt.datetime | None = None
    for win in meta_info["windows"]:
        if prev_ts is not None and (win["ts"] - prev_ts).total_seconds() < 15.0:
            win["start_ts"] = prev_ts
        else:
            dur_s = (win["frames"] * win["ms_per_frame"]) / 1000.0
            win["start_ts"] = win["ts"] - dt.timedelta(seconds=dur_s)
        win["dur_s"] = (win["ts"] - win["start_ts"]).total_seconds()
        prev_ts = win["ts"]

    return meta_info


def summarize_windows(windows: list[dict[str, Any]], label: str) -> dict[str, Any] | None:
    if not windows:
        return None
    total_frames = sum(w["frames"] for w in windows)
    total_dur_s = sum(w["dur_s"] for w in windows)
    weighted_fps = total_frames / total_dur_s if total_dur_s > 0 else 0.0
    weighted_ms = sum(w["frames"] * w["ms_per_frame"] for w in windows) / total_frames
    weighted_prep = sum(w["frames"] * w["prep_ms"] for w in windows) / total_frames
    weighted_draws = sum(w["frames"] * w["draws_per_frame"] for w in windows) / total_frames
    medians = [w["median_ms"] for w in windows]
    return {
        "label": label,
        "window_count": len(windows),
        "span_start": windows[0]["start_ts"].isoformat(),
        "span_end": windows[-1]["ts"].isoformat(),
        "total_frames": total_frames,
        "total_dur_s": round(total_dur_s, 3),
        "weighted_fps": round(weighted_fps, 2),
        "weighted_ms_per_frame": round(weighted_ms, 2),
        "weighted_prep_ms": round(weighted_prep, 2),
        "mean_draws_per_frame": round(weighted_draws, 1),
        "window_median_min_ms": min(medians),
        "window_median_max_ms": max(medians),
        "max_window_p95_ms": max(w["p95_ms"] for w in windows),
        "max_window_p99_ms": max(w["p99_ms"] for w in windows),
        "max_frame_ms": max(w["longest_ms"] for w in windows),
        "max_delta_ms": max(w["delta_largest_ms"] for w in windows),
        "windows_over_50ms": sum(1 for w in windows if w["longest_ms"] > 50.0),
        "windows_over_100ms": sum(1 for w in windows if w["longest_ms"] > 100.0),
    }


def analyze_run(meta_path: Path) -> dict[str, Any]:
    meta = json.loads(meta_path.read_text(encoding="utf-8-sig"))
    log_path = meta_path.parent / Path(meta["log_path"]).name
    parsed = parse_log(log_path)

    replay_start = parse_utc(meta["replay_start_utc"])
    replay_end = parse_utc(meta["replay_end_utc"])
    throttle_ts = parse_utc(meta["throttle_utc"]) if meta.get("throttle_utc") else replay_start

    # Strict inside-replay windows: start_ts >= replay_start and ts <= replay_end + 1.5s
    # Note: we also report strictly enclosed windows [start_ts >= boundary, ts <= replay_end]
    full_windows = [
        w for w in parsed["windows"]
        if w["start_ts"] >= replay_start and w["ts"] <= replay_end
    ]
    throttle_windows = [
        w for w in parsed["windows"]
        if w["start_ts"] >= throttle_ts and w["ts"] <= replay_end
    ]
    # Also compute overlapping windows (any window overlapping [throttle_ts, replay_end]) for completeness
    throttle_overlap = [
        w for w in parsed["windows"]
        if w["ts"] > throttle_ts and w["start_ts"] < replay_end
    ]

    print("=" * 88)
    print(f"RUN: mode={meta['mode']}  run_id={meta['run_id']}  clean_exit={meta['clean_exit']} (code={meta['exit_code']})")
    if meta.get("larp_exe"):
        print(f"Executable: {meta['larp_exe']}")
    print(f"Log:        {log_path}")
    print(f"Build:      {parsed['build']}")
    print(f"Console:    {parsed['console']}")
    print(f"Settings:   {parsed['settings']}")
    print(f"RT:         {parsed['rt']}")
    print(f"Workers:    {parsed['recording_threads']}")
    print(f"DStorage:   {parsed['dstorage']} (lock_errors={len(parsed['dstorage_errors'])})")
    print(f"DLSS:       {parsed['dlss_feature']}")
    if parsed.get("nvprofile"):
        print(f"NVProfile:  {parsed['nvprofile']}")
    print(f"Occluded:   {parsed['occluded_present']} (0x087a0001 warnings)")
    for p in parsed["pads"]:
        print(f"Pad:        {p}")
    print(
        f"Markers:    replay_start={meta['replay_start_utc']}  throttle={meta.get('throttle_utc')} "
        f"(+{meta.get('throttle_elapsed_ms')} ms)  replay_end={meta['replay_end_utc']} "
        f"(dur={meta.get('replay_duration_s')} s)"
    )

    for label, subset in [
        ("Full Replay (strictly enclosed ~5s windows)", full_windows),
        ("Active Driving Post-Throttle (strictly enclosed ~5s windows)", throttle_windows),
        ("Active Driving Post-Throttle (all overlapping ~5s windows)", throttle_overlap),
    ]:
        summary = summarize_windows(subset, label)
        print(f"\n--- {label} ---")
        if summary is None:
            print("  (no matching windows)")
            continue
        print(
            f"  windows={summary['window_count']}  span=[{summary['span_start']} .. {summary['span_end']}]  "
            f"frames={summary['total_frames']}  dur={summary['total_dur_s']}s"
        )
        print(
            f"  weighted_fps={summary['weighted_fps']}  weighted_ms={summary['weighted_ms_per_frame']} ms  "
            f"weighted_prep={summary['weighted_prep_ms']} ms  mean_draws={summary['mean_draws_per_frame']}"
        )
        print(
            f"  window_median_range=[{summary['window_median_min_ms']}, {summary['window_median_max_ms']}] ms  "
            f"max_win_p95={summary['max_window_p95_ms']} ms  max_win_p99={summary['max_window_p99_ms']} ms  "
            f"max_frame={summary['max_frame_ms']} ms  max_delta={summary['max_delta_ms']} ms"
        )
        print(
            f"  windows_with_longest>50ms={summary['windows_over_50ms']}/{summary['window_count']}  "
            f"windows_with_longest>100ms={summary['windows_over_100ms']}/{summary['window_count']}"
        )

    print("\n--- Per-Window Trace (from replay_start overlap through replay_end + 1 window) ---")
    print("  start_utc                -> end_utc                   | frames |   fps |  mean | med_w | p95_w | p99_w |   max | d_max |  prep | draws | seg")
    for w in parsed["windows"]:
        if w["ts"] < replay_start or w["start_ts"] > replay_end + dt.timedelta(seconds=5):
            continue
        seg = "post_rt" if w["start_ts"] >= throttle_ts and w["ts"] <= replay_end else (
            "pre_rt" if w["start_ts"] >= replay_start and w["ts"] <= replay_end else "edge"
        )
        print(
            f"  {w['start_ts'].strftime('%H:%M:%S.%f')[:12]} -> {w['ts'].strftime('%H:%M:%S.%f')[:12]} | "
            f"{w['frames']:6d} | {w['fps']:5.1f} | {w['ms_per_frame']:5.1f} | {w['median_ms']:5.1f} | "
            f"{w['p95_ms']:5.1f} | {w['p99_ms']:5.1f} | {w['longest_ms']:5.1f} | {w['delta_largest_ms']:5.1f} | "
            f"{w['prep_ms']:5.1f} | {w['draws_per_frame']:5d} | {seg}"
        )

    return {
        "mode": meta["mode"],
        "run_id": meta["run_id"],
        "full": summarize_windows(full_windows, "full"),
        "post_throttle": summarize_windows(throttle_windows, "post_throttle"),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("meta_files", nargs="+", type=Path)
    args = ap.parse_args()

    results = [analyze_run(p) for p in args.meta_files]

    if len(results) > 1:
        print("\n" + "=" * 88)
        print("SIDE-BY-SIDE COMPARISON (retail ~5s window aggregates; median-of-medians not pooled)")
        for key, title in [("full", "Full Replay Window"), ("post_throttle", "Post-Throttle Active Driving Window")]:
            print(f"\n[{title}]")
            print(f"  {'Metric':<28} " + " ".join(f"{r['mode'] + ' (' + r['run_id'] + ')':>24}" for r in results))
            metrics = [
                ("windows", "window_count"),
                ("total_frames", "total_frames"),
                ("total_dur_s", "total_dur_s"),
                ("weighted_fps", "weighted_fps"),
                ("weighted_ms_per_frame", "weighted_ms_per_frame"),
                ("weighted_prep_ms", "weighted_prep_ms"),
                ("mean_draws_per_frame", "mean_draws_per_frame"),
                ("window_median_min_ms", "window_median_min_ms"),
                ("window_median_max_ms", "window_median_max_ms"),
                ("max_window_p95_ms", "max_window_p95_ms"),
                ("max_window_p99_ms", "max_window_p99_ms"),
                ("max_frame_ms", "max_frame_ms"),
                ("max_delta_ms", "max_delta_ms"),
                ("windows_over_50ms", "windows_over_50ms"),
                ("windows_over_100ms", "windows_over_100ms"),
            ]
            for label, field in metrics:
                vals = []
                for r in results:
                    s = r[key]
                    vals.append(f"{s[field] if s else 'N/A':>24}")
                print(f"  {label:<28} " + " ".join(vals))

    return 0


if __name__ == "__main__":
    sys.exit(main())
