#!/usr/bin/env python3
"""
ROI Watcher — a virtual contact sensor for things a fixed camera sees
through glass (e.g. the garage door across the yard, framed by a webcam
at the edge of the shot). Built from the 2026-12-22 16:23 investigation:
"did the garage door open?" deserved a one-command answer, not an
evening of hand-run ffmpeg pipelines.

How it reads each recording (1 fps timelapse):
  1. Per-frame luma change inside the ROI (cropped signalstats YDIF) and
     in the full frame. LOCALIZED change = something in the ROI moved;
     a matching FULL-FRAME spike = the camera re-exposed (sun, lights)
     and the event is discarded — the wind-gust false positive that
     nearly masqueraded as a door on 12-22.
  2. Rigid-block test: the changed pixels must form one compact slab
     (a door is solid; wind-blown fronds are thin scattered edges).
  3. Optional audio gate (--audio-gate): a garage motor sustains >=6 s
     of sub-250 Hz rumble; correlated rumble upgrades the verdict.

Outputs a console timeline, --json events, and a before/during/after
thumbnail sheet per event into --sheets-dir.

Usage:
    .venv/bin/python detect_roi.py --roi 990,420,930,660 --label garage_view \
        --audio-gate --json /tmp/roi_events.json recordings/2026-12-22/timelapse_*.mov
"""

import os
import sys
import glob
import math
import argparse
import tempfile
import subprocess
import statistics
from datetime import datetime, timedelta

# Reuse binary resolution, probing and filename parsing from the intrusion tool
from detect_intrusion import FFMPEG, FFPROBE, run_ffprobe, HAS_PIL, _parse_media_timestamp

try:
    from PIL import Image, ImageChops, ImageDraw
    HAS_PIL_LOCAL = True
except ImportError:
    HAS_PIL_LOCAL = False

ROI_CHANGE_FLOOR   = 3.0    # YDIF floor: median + max(8*MAD, this) = event threshold
GLOBAL_RATIO_MAX   = 0.5    # full-frame spike this close to the ROI spike = re-exposure
MERGE_GAP_FRAMES   = 1      # runs separated by <= this many quiet frames merge
BLOCK_CELL_GRID    = (32, 24)   # downsampled diff grid for the rigid-block test
BLOCK_PIXEL_THR    = 18     # luma delta (0-255) counting as "changed"
BLOCK_COMPACT_MIN  = 0.45   # changed cells inside their bounding box = rigid slab
BLOCK_AREA_RANGE   = (0.02, 0.60)  # changed fraction of ROI that a door plausibly covers
AUDIO_MERGE_S      = 20     # rumble may start this long before the pixel event
AUDIO_MIN_SUSTAIN  = 6      # seconds of sustained sub-250 Hz energy = motor-like


def parse_ydif(path):
    """(pts_time, YDIF) pairs from signalstats metadata output."""
    out, t = [], None
    for line in open(path, errors="replace"):
        if "pts_time:" in line:
            t = float(line.split("pts_time:")[1].split()[0])
        elif "YDIF=" in line and t is not None:
            raw = line.split("YDIF=")[1].strip()
            try:
                out.append((t, float(raw)))
            except ValueError:
                pass
    return out


def parse_audio(path):
    """(second, RMS dB) pairs from a low-passed astats run."""
    out, t = [], None
    for line in open(path, errors="replace"):
        if "pts_time:" in line:
            t = float(line.split("pts_time:")[1].split()[0])
        elif "RMS_level=" in line and t is not None:
            raw = line.split("RMS_level=")[1].strip()
            try:
                out.append((t, float(raw)))
            except ValueError:
                pass
    return out


def run_ydif(mov, roi=None):
    """YDIF series; roi=(x,y,w,h) crops first. Returns [(pts, val)]."""
    meta = tempfile.NamedTemporaryFile(suffix=".txt", delete=False)
    meta.close()
    vf = "signalstats,metadata=print:key=lavfi.signalstats.YDIF:file=%s" % meta.name
    if roi:
        x, y, w, h = roi
        vf = "crop=%d:%d:%d:%d," % (w, h, x, y) + vf
    subprocess.run([FFMPEG, "-hide_banner", "-nostats", "-loglevel", "error",
                    "-i", mov, "-an", "-vf", vf, "-f", "null", "-"],
                   check=True)
    series = parse_ydif(meta.name)
    os.unlink(meta.name)
    return series


def run_lowfreq_audio(mov):
    """Per-second RMS (dB) of sub-250 Hz audio."""
    meta = tempfile.NamedTemporaryFile(suffix=".txt", delete=False)
    meta.close()
    subprocess.run([FFMPEG, "-hide_banner", "-nostats", "-loglevel", "error",
                    "-i", mov, "-vn",
                    "-af", "lowpass=f=250,astats=metadata=1:reset=44100,"
                           "ametadata=print:key=lavfi.astats.Overall.RMS_level:file=%s" % meta.name,
                    "-f", "null", "-"], check=True)
    series = parse_audio(meta.name)
    os.unlink(meta.name)
    return series


def grab_crop(mov, at_s, roi, out_png):
    x, y, w, h = roi
    subprocess.run([FFMPEG, "-y", "-hide_banner", "-loglevel", "error",
                    "-ss", "%.2f" % max(0.0, at_s), "-i", mov, "-frames:v", "1",
                    "-vf", "crop=%d:%d:%d:%d" % (w, h, x, y), out_png],
                   check=True)


def rigid_block(before_png, during_png):
    """Changed cells must form one compact slab. Returns
    (is_rigid, changed_fraction, compactness) — (False, None, None) without PIL."""
    if not HAS_PIL_LOCAL:
        return False, None, None
    before = Image.open(before_png).convert("L")
    during = Image.open(during_png).convert("L")
    if before.size != during.size:
        return False, None, None
    diff = ImageChops.difference(before, during).point(lambda p: 255 if p > BLOCK_PIXEL_THR else 0)
    cells = diff.resize(BLOCK_CELL_GRID, Image.BOX)
    data = list(cells.getdata())
    changed = sum(1 for p in data if p > 40)
    frac = changed / len(data)
    if changed == 0:
        return False, frac, 0.0
    xs, ys = [], []
    gw, gh = BLOCK_CELL_GRID
    for i, p in enumerate(data):
        if p > 40:
            xs.append(i % gw)
            ys.append(i // gw)
    bw, bh = (max(xs) - min(xs) + 1), (max(ys) - min(ys) + 1)
    compact = changed / float(bw * bh)
    rigid = (BLOCK_COMPACT_MIN <= compact
             and BLOCK_AREA_RANGE[0] <= frac <= BLOCK_AREA_RANGE[1])
    return rigid, frac, compact


def wall_clock(base, pts):
    if base is None:
        return "+%.0fs" % pts
    return (base + timedelta(seconds=pts)).strftime("%H:%M:%S")


def analyze(mov, roi, label, audio_gate, min_frames, json_out, sheets_dir):
    print("🎬 %s" % os.path.basename(mov))
    # Frame size sanity: the ROI must fit
    probe = run_ffprobe(mov, "-select_streams", "v:0",
                        "-show_entries", "stream=width,height", "-of", "json")
    streams = probe.get("streams") or [{}]
    width, height = streams[0].get("width"), streams[0].get("height")
    x, y, w, h = roi
    if width and height and (x + w > width or y + h > height):
        print("   ⚠️  ROI %s does not fit frame %sx%s — skipping" % (roi, width, height))
        return []

    base = _parse_media_timestamp(os.path.basename(mov), "timelapse_")
    fmt = run_ffprobe(mov, "-show_entries", "format=duration", "-of", "json")
    try:
        duration = float(fmt.get("format", {}).get("duration") or 0.0)
    except (TypeError, ValueError):
        duration = 0.0

    roi_series = run_ydif(mov, roi)
    full_series = run_ydif(mov, None)
    full_at = {round(t, 2): v for t, v in full_series}
    if not roi_series:
        print("   ⚠️  no signalstats output — skipping")
        return []

    vals = sorted(v for _, v in roi_series)
    med = vals[len(vals) // 2]
    mad = sorted(abs(v - med) for v in vals)[len(vals) // 2] or 0.1
    thr = med + max(8 * mad, ROI_CHANGE_FLOOR)

    # Group threshold crossings into events, merging tiny gaps
    events, cur, last_t = [], [], None
    for t, v in roi_series:
        if v > thr:
            if cur and last_t is not None and (t - last_t) > MERGE_GAP_FRAMES + 0.5:
                events.append(cur)
                cur = []
            cur.append((t, v))
            last_t = t
        elif cur and (t - last_t) > MERGE_GAP_FRAMES + 0.5:
            events.append(cur)
            cur = []
            last_t = None
    if cur:
        events.append(cur)
    events = [e for e in events if len(e) >= min_frames]

    audio = run_lowfreq_audio(mov) if audio_gate else []
    audio_evts = []
    if audio:
        av = sorted(v for _, v in audio if not math.isnan(v))
        a_base = av[len(av) // 2]
        a_thr = a_base + 8
        run = []
        for t, v in audio:
            ok = (not math.isnan(v)) and v > a_thr
            if ok:
                run.append((t, v))
            else:
                if run and (run[-1][0] - run[0][0]) >= AUDIO_MIN_SUSTAIN:
                    audio_evts.append((run[0][0], run[-1][0]))
                run = []
        if run and (run[-1][0] - run[0][0]) >= AUDIO_MIN_SUSTAIN:
            audio_evts.append((run[0][0], run[-1][0]))

    results = []
    sheet_dir = None
    for ev in events:
        t0, t1 = ev[0][0], ev[-1][0]
        peak_t, peak_v = max(ev, key=lambda p: p[1])
        full_peak = max((full_at.get(round(t, 2), 0.0) for t, _ in ev), default=0.0)
        g_ratio = (full_peak / peak_v) if peak_v else 1.0
        verdicts, rigid, frac, compact = [], False, None, None

        if g_ratio > GLOBAL_RATIO_MAX:
            verdicts.append("exposure/global (full frame moved with the ROI — re-exposure, not an object)")

        with tempfile.TemporaryDirectory() as td:
            before_png = os.path.join(td, "before.png")
            during_png = os.path.join(td, "during.png")
            after_png = os.path.join(td, "after.png")
            try:
                grab_crop(mov, t0 - 2.0, roi, before_png)
                grab_crop(mov, peak_t, roi, during_png)
                grab_crop(mov, min(t1 + 2.0, max(0.0, duration - 0.5)), roi, after_png)
                rigid, frac, compact = rigid_block(before_png, during_png)
                if HAS_PIL_LOCAL:
                    if not rigid and frac is not None:
                        verdicts.append("scattered change (compactness %.2f, area %.0f%%) — vegetation/wind, not a slab"
                                        % (compact, frac * 100))
                    elif frac is not None and not (BLOCK_AREA_RANGE[0] <= frac <= BLOCK_AREA_RANGE[1]):
                        verdicts.append("change covers %.0f%% of the ROI — outside door range" % (frac * 100))
                    if sheets_dir and rigid:
                        sheet_dir = sheets_dir
                        os.makedirs(sheet_dir, exist_ok=True)
                        stamp = wall_clock(base, t0).replace(":", "")
                        imgs = [Image.open(p) for p in (before_png, during_png, after_png)]
                        hmin = min(i.height for i in imgs)
                        imgs = [i.resize((int(i.width * hmin / i.height), hmin)) for i in imgs]
                        sheet = Image.new("RGB", (sum(i.width for i in imgs) + 8 * 2, hmin + 22), "black")
                        xoff = 0
                        d = ImageDraw.Draw(sheet)
                        caps = [("before %s" % wall_clock(base, t0), imgs[0]),
                                ("during %s" % wall_clock(base, peak_t), imgs[1]),
                                ("after %s" % wall_clock(base, t1), imgs[2])]
                        for name, im in caps:
                            sheet.paste(im, (xoff, 0))
                            d.text((xoff + 4, hmin + 4), name, fill="white")
                            xoff += im.width + 8
                        sheet.save(os.path.join(sheet_dir, "%s_%s_event.png" % (label, stamp)))
            except subprocess.CalledProcessError:
                verdicts.append("frame grab failed near segment boundary")

        rumble = any(s <= t1 + 10 and e >= t0 - AUDIO_MERGE_S for s, e in audio_evts)
        if audio_gate and not rumble:
            verdicts.append("no sustained low-frequency rumble (a door motor would sing)")

        door_like = (not verdicts) or (rigid and rumble and all("exposure" not in v for v in verdicts))
        res = {
            "start": wall_clock(base, t0),
            "end": wall_clock(base, t1),
            "duration_s": round(t1 - t0, 1),
            "max_roi_ydif": round(peak_v, 1),
            "full_frame_ydif": round(full_peak, 1),
            "global_ratio": round(g_ratio, 2),
            "rigid_block": rigid,
            "changed_fraction": round(frac, 3) if frac is not None else None,
            "compactness": round(compact, 2) if compact is not None else None,
            "motor_rumble": rumble,
            "verdict": "DOOR-LIKE" if door_like else "rejected: " + "; ".join(verdicts),
        }
        results.append(res)
        flag = "🚨 DOOR-LIKE" if door_like else "—  "
        print("   %s %s–%s (%.0fs) roiYDIF=%.1f full=%.1f rigid=%s rumble=%s"
              % (flag, res["start"], res["end"], res["duration_s"], peak_v, full_peak,
                 rigid, rumble))
        if not door_like:
            for v in verdicts:
                print("        · %s" % v)

    if not results:
        print("   ✅ No ROI movement above threshold (median %.1f, alert > %.1f)" % (med, thr))
    if json_out is not None:
        json_out.append({"file": mov, "label": label, "events": results})
    return results


def main():
    ap = argparse.ArgumentParser(description="Detect rigid-object movement (garage door) in a fixed-camera ROI")
    ap.add_argument("movs", nargs="+", help="timelapse MOV files (glob them in shell)")
    ap.add_argument("--roi", required=True, help="region of interest X,Y,W,H in frame pixels")
    ap.add_argument("--label", default="roi", help="event/sheet label (e.g. garage_view)")
    ap.add_argument("--audio-gate", action="store_true",
                    help="require sustained sub-250 Hz rumble for a DOOR-LIKE verdict")
    ap.add_argument("--min-frames", type=int, default=2, help="shortest event to keep (frames ≈ seconds at 1 fps)")
    ap.add_argument("--json", default=None, help="write all events to this JSON path")
    ap.add_argument("--sheets-dir", default=None, help="write before/during/after sheets here")
    args = ap.parse_args()

    try:
        roi = tuple(int(v) for v in args.roi.split(","))
        assert len(roi) == 4
    except Exception:
        sys.exit("❌ --roi wants X,Y,W,H  (got %r)" % args.roi)

    movs = []
    for pattern in args.movs:
        movs.extend(sorted(glob.glob(pattern)) if any(c in pattern for c in "*?[") else [pattern])
    if not movs:
        sys.exit("❌ no recordings matched")

    print("🛡️  ROI Watcher — label=%s roi=%s audio_gate=%s" % (args.label, roi, args.audio_gate))
    print("=" * 60)
    collected = []
    door_like_total = 0
    for mov in movs:
        results = analyze(mov, roi, args.label, args.audio_gate, args.min_frames,
                          collected, args.sheets_dir)
        door_like_total += sum(1 for r in results if r["verdict"] == "DOOR-LIKE")

    print("=" * 60)
    if door_like_total:
        print("🚨 %d DOOR-LIKE event(s) across %d recording(s) — review sheets in %s"
              % (door_like_total, len(movs), args.sheets_dir or "(no --sheets-dir)"))
    else:
        print("✅ No door-like events across %d recording(s)." % len(movs))
    if args.json:
        import json
        with open(args.json, "w") as f:
            json.dump(collected, f, indent=1)
        print("📊 Events saved: %s" % args.json)


if __name__ == "__main__":
    main()
