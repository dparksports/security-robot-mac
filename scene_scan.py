#!/usr/bin/env python3
"""
Scene Scan — frame-by-frame analysis of continuous timelapse recordings
=======================================================================
Library module behind `detect_intrusion.py --timelapse`. The recorder writes
about one frame per second; keeping one frame in thirty (the older method)
cannot see anything shorter than half a minute. This module decodes every
frame at a small analysis resolution (default 320 px wide — enough for
person-sized change, about 50 MB for a 15-minute file; a night-long file is
streamed to disk and mapped, not shrunk) and scores three lanes:

  activity    movement (pixels changing between consecutive frames) and
              presence (pixels differing from a rolling background), reported
              when they persist; a lone frame counts only if it is large. A
              lasting difference with nothing moving into view is the picture
              shifting under a still scene — the camera's exposure, the light
  lighting    lights on/off, brightness steps, a light in an otherwise dark
              room (the one thing a camera can see at night), short bursts of
              saturated pixels (headlights, a torch), and runs of pure black
  visibility  the share of frames too dark for anything to be seen — a quiet
              night means little if the camera was blind

The background trails the footage by a few minutes and is rebuilt whenever the
illumination changes, so dawn and a switched light read as lighting events
rather than as an object filling the frame.

Wall-clock times come from the recording's filename start plus each frame's
own timestamp. Run `python3 scene_scan.py --selftest` for the synthetic checks.
"""

import json
import os
import shutil
import subprocess
import tempfile
import threading
from datetime import datetime, timedelta

import numpy as np

# ── Tunables ──
DEFAULT_WIDTH = 320          # analysis width in pixels; height follows the aspect ratio
MAX_STACK_BYTES = 400 << 20  # decoded frames past this go to a temporary file, not memory
DECODE_TIMEOUT = 1800        # seconds a single decode may take
SAT = 225                    # near-saturated pixel
DARK = 20                    # near-black pixel
BLACK = 2.0                  # mean luma under which a frame is "no picture at all"
LIT = 25.0                   # mean luma above which the scene counts as visible
DIFF = 30                    # per-pixel change that counts
MOTION_FRACTION = 15.0       # default activity threshold in % (detect_intrusion --threshold overrides)
MOTION_PERSIST = 2           # frames an activity must last (or one frame at twice the threshold)
MOTION_MERGE_GAP = 3         # frames; activity bursts this close form one event
SATURATED_MAX_SECONDS = 20   # a longer burst is a light left on, not headlights
STATE_REF_FRAMES = 30        # frames of recent luma the illumination state is measured against
STATE_MIN_SECONDS = 5        # a shorter illumination state is a flicker
RAMP_WINDOW_SECONDS = 600    # how far ahead a light-on is followed before calling it a ramp (dawn)
LIGHT_IN_DARK_MAX_SECONDS = 120   # longer lit spells in a dark recording are a light left on
OCCLUSION_WINDOW = 5         # frames around a brightness step examined for ongoing movement
OCCLUSION_MOVEMENT = 5.0     # movement % that means something is in front of the camera
BG_WINDOW = 300              # frames of history behind the background model
BG_REFRESH = 60              # frames between background refreshes
BG_MIN_HISTORY = 30          # frames an illumination state needs before presence is scored against it
WARMUP_FRAMES = 15           # black frames this early in a file are the camera starting up

ACTIVITY_KINDS = ("presence", "movement")
LIGHTING_KINDS = ("light_on", "light_off", "brightness_up", "brightness_down", "saturated", "no_picture",
                  "light_in_dark", "exposure_change")

KIND_LABELS = {
    "presence": "Presence",
    "movement": "Movement",
    "light_on": "Light on",
    "light_off": "Light off",
    "brightness_up": "Brighter",
    "brightness_down": "Dimmer",
    "saturated": "Saturated burst",
    "no_picture": "No picture",
    "light_in_dark": "Light in the dark",
    "exposure_change": "Exposure change",
}


# ── External tools ──────────────────────────────────────────────────────────

def resolve_binary(name):
    """Prefer the repo-local binary (installed by install_ffmpeg.sh), then $PATH."""
    local = os.path.join(os.path.dirname(os.path.abspath(__file__)), name)
    if os.path.isfile(local) and os.access(local, os.X_OK):
        return local
    return shutil.which(name) or os.path.join(".", name)


def ffprobe_json(ffprobe, path, *args):
    cmd = [ffprobe, "-v", "error", "-print_format", "json"] + list(args) + [path]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        return json.loads(result.stdout) if result.stdout else {}
    except (subprocess.TimeoutExpired, json.JSONDecodeError, FileNotFoundError):
        return {}


def video_geometry(ffprobe, path):
    """(width, height, duration) of the first video stream; zeros when unreadable."""
    info = ffprobe_json(ffprobe, path, "-select_streams", "v:0", "-show_streams", "-show_format")
    width = height = 0
    for stream in info.get("streams", []):
        width, height = int(stream.get("width", 0)), int(stream.get("height", 0))
    try:
        duration = float(info.get("format", {}).get("duration", 0))
    except (TypeError, ValueError):
        duration = 0.0
    return width, height, duration


def frame_timestamps(ffprobe, path):
    """Presentation time of every video frame, in seconds from the start of the file."""
    cmd = [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time",
           "-of", "csv=p=0", path]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    except (subprocess.TimeoutExpired, FileNotFoundError):
        return []
    stamps = []
    for line in result.stdout.splitlines():
        try:
            stamps.append(float(line.strip().rstrip(",")))
        except ValueError:
            continue
    return sorted(stamps)


def analysis_height(width, height, target_width):
    """Analysis height for `target_width`, rounded to even and never below 2."""
    if width <= 0 or height <= 0:
        return target_width // 2
    return max(2, 2 * round(target_width * height / width / 2))


def collect_frames(stream, frame_bytes, max_bytes=MAX_STACK_BYTES, to_disk=False):
    """Read raw frames from `stream` into one uint8 array.

    A stack that fits is returned as it is. A long recording — one night of the
    recorder before it rotated its files is 30,000 frames, 1.8 GB at analysis
    size — goes to a temporary file instead of memory and comes back as a
    read-only memory map of it, so its analysis stays at full width. A caller
    that knows the stack is too big passes `to_disk` and skips the detour.
    Returns (stack, file to remove when done or None).
    """
    buffer, spill, leftover = bytearray(), None, b""
    if to_disk:
        spill = tempfile.NamedTemporaryFile(prefix="scene_scan_", suffix=".gray", delete=False)
    while True:
        block = stream.read(frame_bytes * 64)
        if not block:
            break
        data = leftover + block
        whole = len(data) // frame_bytes * frame_bytes
        leftover = data[whole:]
        if spill is None and len(buffer) + whole > max_bytes:
            spill = tempfile.NamedTemporaryFile(prefix="scene_scan_", suffix=".gray", delete=False)
            spill.write(buffer)
            buffer = bytearray()
        if spill is not None:
            spill.write(data[:whole])
        else:
            buffer += data[:whole]
    if spill is None:
        return np.frombuffer(buffer, dtype=np.uint8), None
    spill.close()
    count = os.path.getsize(spill.name) // frame_bytes
    return np.memmap(spill.name, dtype=np.uint8, mode="r", shape=(count, frame_bytes)), spill.name


def decode_gray(ffmpeg, path, width, height, to_disk=False):
    """Every frame of `path` as a uint8 gray stack [frames, height, width].

    `-fps_mode passthrough` is essential: the recorder's container advertises
    a 15 or 30 fps rate while really holding about one frame per second, and
    ffmpeg's default constant-rate output would repeat each frame many times.

    Frames are read as they are decoded (`collect_frames`), so a recording's
    length costs disk at most. Returns (stack, file to remove when done or None).
    """
    base = [ffmpeg, "-v", "error", "-nostdin", "-i", path]
    tail = ["-vf", f"scale={width}:{height}:flags=area", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    message = ""
    for passthrough in (["-fps_mode", "passthrough"], ["-vsync", "0"]):    # ffmpeg before 5.1
        with tempfile.TemporaryFile() as errors:                # a pipe could fill and stall ffmpeg
            process = subprocess.Popen(base + passthrough + tail, stdout=subprocess.PIPE, stderr=errors)
            watchdog = threading.Timer(DECODE_TIMEOUT, process.kill)
            watchdog.start()
            try:
                frames, spill = collect_frames(process.stdout, width * height, to_disk=to_disk)
                process.stdout.close()
                code = process.wait()
            except BaseException:
                process.kill()
                process.wait()
                raise
            finally:
                watchdog.cancel()
            errors.seek(0)
            message = errors.read().decode("utf-8", "replace").strip()[-400:]
        if code == 0:
            return frames.reshape(-1, height, width), spill
        if spill:
            os.remove(spill)
    raise RuntimeError(message or "ffmpeg failed")


def start_time_of(path, prefix="timelapse_"):
    """Wall-clock start encoded in a recording's filename, or None."""
    name = os.path.basename(path)
    try:
        return datetime.strptime(name.replace(prefix, "").rsplit(".", 1)[0], "%Y-%m-%d_%H-%M-%S")
    except ValueError:
        return None


# ── Series ──────────────────────────────────────────────────────────────────

def frame_stats(frames):
    """(mean luma, % saturated pixels, % near-black pixels) per frame.

    Compared a block at a time: a night-long recording is not held in memory,
    and a full-size mask of it must not be either."""
    count = len(frames)
    luma, saturation, darkness = (np.empty(count) for _ in range(3))
    for start in range(0, count, 256):
        block = frames[start:start + 256]
        end = start + len(block)
        luma[start:end] = block.mean(axis=(1, 2))
        saturation[start:end] = (block >= SAT).mean(axis=(1, 2)) * 100
        darkness[start:end] = (block <= DARK).mean(axis=(1, 2)) * 100
    return luma, saturation, darkness


def illumination_band(luma):
    """Luma change around `luma` that means the illumination changed, not the contents."""
    return max(15.0, 0.25 * max(float(luma), 1.0))


def movement_series(frames, luma, threshold):
    """(% of pixels changing between consecutive frames, frames that merely revert a change).

    A one-frame flicker shows up twice in a plain frame-to-frame difference —
    once when it appears and once when the picture snaps back — which would
    make it pass as a two-frame event. On the second occasion the frame
    matches the one before the flicker; such frames are flagged `reverted`
    and don't count. The first frame scores 0.

    A frame whose overall brightness also left the previous frame's band is a
    lighting change, so its movement is 0 — the lighting lane reports it.
    """
    count = len(frames)
    movement, reverted = np.zeros(count), np.zeros(count, dtype=bool)
    if count < 2:
        return movement, reverted
    movement[1] = (np.abs(frames[1].astype(np.int16) - frames[0].astype(np.int16)) > DIFF).mean() * 100
    for start in range(2, count, 64):                  # chunked: a few int16 copies at a time
        end = min(start + 64, count)
        current = frames[start:end].astype(np.int16)
        step = np.abs(current - frames[start - 1:end - 1].astype(np.int16))
        back = np.abs(current - frames[start - 2:end - 2].astype(np.int16))
        movement[start:end] = (step > DIFF).mean(axis=(1, 2)) * 100
        reverted[start:end] = (back > DIFF).mean(axis=(1, 2)) * 100 < threshold / 2
    lit_change = np.abs(np.diff(luma)) >= np.array([illumination_band(v) for v in luma[:-1]])
    movement[1:][lit_change] = 0.0
    return movement, reverted


def illumination_states(luma, rel=0.25, absv=15.0):
    """Label each frame with an illumination state id (contiguous runs from 0).

    A new state starts when the mean luma leaves a band around the median of
    the last `STATE_REF_FRAMES` frames and stays out for two frames. Because
    the reference trails the footage, a slow ramp (dawn) stays one state while
    a switched light starts a new one. The new state's reference is seeded
    with its confirming frame alone: the two frames that trigger the change
    can straddle it (a display dimming on its way to black), and a reference
    between them would split the transition off as a state of its own.
    """
    count = len(luma)
    ids = np.zeros(count, dtype=int)
    if count == 0:
        return ids
    history = [float(luma[0])]
    current, outside = 0, 0
    for index in range(1, count):
        ids[index] = current
        reference = float(np.median(history[-STATE_REF_FRAMES:]))
        value = float(luma[index])
        if abs(value - reference) >= max(absv, rel * reference):
            outside += 1
            if outside >= 2:
                current += 1
                first = index - outside + 1
                ids[first:index + 1] = current
                history = [value]
                outside = 0
        else:
            outside = 0
            history.append(value)
    return ids


def state_spans(ids):
    """{state id: (first index, last index)} for a label array from `illumination_states`."""
    spans = {}
    for index, state in enumerate(ids):
        first, last = spans.get(int(state), (index, index))
        spans[int(state)] = (first, max(last, index))
    return spans


def presence_series(frames, luma, ids):
    """% of pixels differing from the rolling background, per frame.

    The background is the median of up to `BG_WINDOW` frames of history in the
    frame's own illumination state, refreshed every `BG_REFRESH` frames. A
    young state (under `BG_MIN_HISTORY` frames old) is not scored: it has no
    clean background yet, and what differs there is the light change itself.
    Frames whose overall brightness has left the background's band score 0 for
    the same reason. The opening block, which has no history, is compared
    with its own median.
    """
    count = len(frames)
    presence = np.zeros(count)
    if count < 2:
        return presence
    spans = state_spans(ids)
    background = background_luma = None
    for start in range(0, count, BG_REFRESH):
        end = min(start + BG_REFRESH, count)
        state_first = spans[int(ids[start])][0]
        history_lo = max(state_first, start - BG_WINDOW)
        if start - history_lo >= BG_MIN_HISTORY:
            source = frames[history_lo:start]
        elif background is None:
            source = frames[start:end]                 # opening block: no history yet
        else:
            continue                                   # young state: not scored
        background = np.median(source, axis=0)
        background_luma = float(background.mean())
        delta = np.abs(frames[start:end].astype(np.int16) - background.astype(np.int16))
        scores = (delta > DIFF).mean(axis=(1, 2)) * 100
        band = np.array([illumination_band(background_luma)] * (end - start))
        scores[np.abs(luma[start:end] - background_luma) >= band] = 0.0
        presence[start:end] = scores
    return presence


# ── Events ──────────────────────────────────────────────────────────────────

def runs_of(mask, min_len):
    """[(first, last)] inclusive runs of True with at least `min_len` frames."""
    found, index = [], 0
    while index < len(mask):
        if not mask[index]:
            index += 1
            continue
        last = index
        while last + 1 < len(mask) and mask[last + 1]:
            last += 1
        if last - index + 1 >= min_len:
            found.append((index, last))
        index = last + 1
    return found


def bridge(found, gap):
    """Merge (first, last) runs whose separation is at most `gap` frames."""
    merged = []
    for first, last in found:
        if merged and first - merged[-1][1] <= gap:
            merged[-1] = (merged[-1][0], last)
        else:
            merged.append((first, last))
    return merged


LIGHT_IN_DARK_TEXT = "lit for {seconds:.0f} s in an otherwise dark room — a lamp, a torch, a phone light, or headlights through a window"


def activity_events(presence, movement, threshold, dark=None, frame_seconds=1.0):
    """Sustained movement/presence as dicts (frame indices, inclusive).

    A burst must last `MOTION_PERSIST` frames or exceed twice the threshold in
    one frame; bursts within `MOTION_MERGE_GAP` frames of each other are one
    event, so a person crossing the view is not a scatter of blips. An event
    is "movement" when real motion was seen, otherwise "presence": something
    differs from the background without moving.

    Presence with no movement at its onset did not arrive — anything that
    enters the view moves into it, at a frame a second. In a lit scene it is
    the picture shifting under a still camera (the exposure, sunlight): handed
    to the lighting lane as "exposure_change". In a dark one it is light
    falling on the room — the camera's whole reach at night — and is reported
    as the light it is. (Both found on real footage: 7:47 am and 4:18 am.)
    """
    activity = np.maximum(presence, movement)
    moving = movement >= threshold
    events = []
    for first, last in bridge(runs_of(activity >= threshold, 1), MOTION_MERGE_GAP):
        span = slice(first, last + 1)
        if (activity[span] >= threshold).sum() < MOTION_PERSIST and not (activity[span] >= 2 * threshold).any():
            continue
        if (moving[span].sum() >= MOTION_PERSIST or (movement[span] >= 2 * threshold).any()):
            kind = "movement"
        elif movement[first:first + 3].max() >= OCCLUSION_MOVEMENT:
            kind = "presence"
        elif dark is not None and dark[first:first + MOTION_PERSIST].any():
            kind = "light_in_dark"
        else:
            kind = "exposure_change"
        peak = first + int(np.argmax(activity[span]))
        detail = (f"movement up to {float(movement[span].max()):.0f}% · presence up to "
                  f"{float(presence[span].max()):.0f}%")
        if kind == "exposure_change":
            detail = "the picture shifted with nothing moving — the camera's exposure or the light"
        elif kind == "light_in_dark":
            detail = LIGHT_IN_DARK_TEXT.format(seconds=(last - first + 1) * frame_seconds)
        events.append({"kind": kind, "start": first, "end": last, "score": float(activity[peak]),
                       "detail": detail})
    return events


def black_runs(luma, frame_seconds):
    """Pure-black frames that are "no picture": not camera start-up, and not the
    bottom of a lights-off (those are followed by a dark room, not a lit one)."""
    count = len(luma)
    found = []
    for first, last in runs_of(luma < BLACK, 3):
        if first <= WARMUP_FRAMES and last < 2 * WARMUP_FRAMES:
            continue
        if last + 1 < count and float(np.median(luma[last + 1:min(last + 16, count)])) < LIT:
            continue
        found.append({"kind": "no_picture", "start": first, "end": last, "score": 0.0,
                      "detail": "to end of file" if last >= count - 2 else ""})
    return found


def side_run(luma, start, step, lit):
    """Consecutive frames from `start` going in direction `step` that all stay on the
    `lit` side of the visible threshold."""
    index, length = start, 0
    while 0 <= index < len(luma) and (luma[index] >= LIT) == lit:
        length += 1
        index += step
    return length


def lighting_events(luma, movement, ids, frame_seconds, black):
    """Lighting-lane events as dicts (frame indices; a light going on or off and a
    brightness step are instantaneous, a light in the dark spans its spell).

    Lights on and off are found where the scene crosses the visible threshold
    and both sides hold for at least `STATE_MIN_SECONDS` — so a headlight
    flash is neither a light going on nor one going off. How long the scene
    had been lit is measured continuously: someone moving under a light makes
    the brightness swing, but does not cut the light's duration short.

    Brightness steps within one lighting range come from the illumination
    states, unless they coincide with movement — that is someone leaning into
    the camera, and the activity lane reports it.

    Crossings into or out of pure black are skipped (that is a "no picture"
    run), as are those in the camera's first frames (start-up).
    """
    count = len(luma)
    events = []
    spans = state_spans(ids)

    def moving_near(index):
        window = movement[max(0, index - OCCLUSION_WINDOW): index + OCCLUSION_WINDOW + 1]
        return (window >= OCCLUSION_MOVEMENT).sum() >= 3

    for index in range(max(1, WARMUP_FRAMES), count):
        rising = luma[index] >= LIT
        if rising == (luma[index - 1] >= LIT):
            continue
        if any(abs(run["start"] - index) * frame_seconds <= 3 or
               abs(run["end"] - index) * frame_seconds <= 3 for run in black):
            continue                                   # the camera going blind or recovering
        after = side_run(luma, index, 1, rising)
        before = side_run(luma, index - 1, -1, not rising)
        if min(after, before) * frame_seconds < STATE_MIN_SECONDS:
            # Too brief to be a light switched on — unless it was night. Three lit
            # seconds in a dark room are a torch sweeping it, and not nothing.
            # (Found on real footage: 4:18:53–56, the night before.)
            night = side_run(luma, index - before - 1, -1, False)
            night_level = float(np.median(luma[max(0, index - before - night):index - before])) if night else LIT
            if (not rising and night * frame_seconds >= STATE_MIN_SECONDS and night_level < LIT / 2
                    and index - before > WARMUP_FRAMES):
                events.append({"kind": "light_in_dark", "start": index - before, "end": index - 1, "score": 0.0,
                               "detail": LIGHT_IN_DARK_TEXT.format(seconds=before * frame_seconds)})
            continue                                   # a flash, or the end of one
        moving = moving_near(index)
        if rising:
            level = float(np.median(luma[max(0, index - before):index]))
            horizon = index + min(after, int(RAMP_WINDOW_SECONDS / frame_seconds) + 1)
            plateau = float(max(luma[index:horizon]))
            target = level + 0.8 * (plateau - level)
            reach = next((k for k in range(index, horizon) if luma[k] >= target), horizon - 1)
            kind = "light_on"
            detail = "switch" if (reach - index) * frame_seconds <= 30 else "ramp over minutes (dawn/dusk)"
        else:
            kind = "light_off"
            lit_for = before * frame_seconds
            detail = f"after {lit_for / 60:.0f} min lit" if lit_for >= 60 else f"after {lit_for:.0f} s lit"
        # Lights do get switched while people are moving: say so rather than drop it
        events.append({"kind": kind, "start": index, "end": index, "score": 0.0,
                       "detail": detail + (" [during motion]" if moving else "")})

    for index in range(1, count):
        if ids[index] == ids[index - 1]:
            continue
        first, last = spans[int(ids[index])]
        prev_first, prev_last = spans[int(ids[index - 1])]
        before = float(np.median(luma[prev_first:index]))
        after = float(np.median(luma[first:last + 1]))
        if (before >= LIT) != (after >= LIT) or before < BLACK or after < BLACK:
            continue                                   # a light going on/off, or no picture: handled above
        # A few seconds of light in a dark room is not flicker — as in the crossing loop
        brief = MOTION_PERSIST * frame_seconds if max(before, after) < LIT else STATE_MIN_SECONDS
        if min(last - first + 1, prev_last - prev_first + 1) * frame_seconds < brief:
            continue                                   # flicker
        if moving_near(index):
            continue                                   # someone leaning into the camera, not a light
        events.append({"kind": "brightness_up" if after > before else "brightness_down",
                       "start": index, "end": index, "score": 0.0, "level": before, "settled": after,
                       "detail": f"luma {before:.0f} → {after:.0f}"})

    # A short spell of light in an otherwise dark recording — someone with a lamp, a
    # torch, a phone light — reads as "brighter" then "dimmer". It is one event, and
    # the one thing a camera can see at night, so it must not be buried as a pair of
    # brightness steps. (Found on real footage: a person with a light at 4 am.)
    # The spell ends when the room goes dark again, or when a real light is switched
    # on — the usual way someone arrives in a dark room. That light keeps its own event.
    replaced = set()
    for up in [event for event in events if event["kind"] == "brightness_up" and event["level"] < LIT]:
        after = [e for e in events if up["start"] < e["start"]
                 and (e["start"] - up["start"]) * frame_seconds <= LIGHT_IN_DARK_MAX_SECONDS
                 and (e["kind"] == "light_on" or (e["kind"] == "brightness_down" and e["settled"] < LIT))]
        close = min(after, key=lambda e: e["start"]) if after else None
        if close is None:
            continue
        replaced.update((id(up), id(close)) if close["kind"] == "brightness_down" else (id(up),))
        # A glow swells over a few frames before it is bright enough to count as a
        # state of its own: the event starts where the room first rose above the dark.
        start = up["start"]
        raised = up["level"] + max(3.0, 0.2 * (float(luma[up["start"]:close["start"]].max()) - up["level"]))
        floor = max(up["start"] - int(LIGHT_IN_DARK_MAX_SECONDS / frame_seconds), 0)
        while start > floor and luma[start - 1] >= raised:
            start -= 1
        events.append({"kind": "light_in_dark", "start": start, "end": close["start"] - 1, "score": 0.0,
                       "detail": LIGHT_IN_DARK_TEXT.format(
                           seconds=(close["start"] - start) * frame_seconds)})
    return [event for event in events if id(event) not in replaced]


def light_spells(luma, frame_seconds):
    """Light in a dark recording, read from the brightness alone.

    The illumination states step in bands of fifteen levels, which a torch's
    glow on a near-black room never reaches — 0.6 → 15 is the room made
    visible, twenty-five times brighter. So spells are also taken straight from
    the frames: at least three levels above the trailing night level (and
    double it), and the room as dark again afterwards. A level that stays up is
    a step — the camera's gain settling after a light went out, a dim lamp left
    on — and the illumination states' business. (Both found on real footage.)
    """
    count = len(luma)
    glowing = np.zeros(count, dtype=bool)
    for index in range(WARMUP_FRAMES, count):           # the first frames are the camera starting
        night = float(np.median(luma[max(0, index - STATE_REF_FRAMES):index]))
        if night < LIT / 2 and luma[index] - night >= max(3.0, night):
            glowing[index] = True
    events = []
    for first, last in bridge(runs_of(glowing, 1), MOTION_MERGE_GAP):
        span = slice(first, last + 1)
        if glowing[span].sum() < MOTION_PERSIST and float(luma[span].max()) < LIT:
            continue                                   # one stray frame
        night = float(np.median(luma[max(0, first - STATE_REF_FRAMES):first])) if first else float(luma[first])
        settled = [float(np.median(luma[a:b])) for a, b in ((last + 1, last + 16), (last + 16, last + 31))
                   if b <= count]                      # two half-windows: a next light may fill one
        if settled and abs(min(settled) - night) >= max(3.0, night):
            continue                                   # it stayed brighter: a step, not a spell
        events.append({"kind": "light_in_dark", "start": first, "end": last, "score": 0.0,
                       "detail": LIGHT_IN_DARK_TEXT.format(seconds=(last - first + 1) * frame_seconds)})
    return events


def coalesce_lights(events, frame_seconds):
    """One "light_in_dark" per spell. The lighting lane finds one from the
    brightness stepping, the activity lane from the pixels that light up; a
    light that does both, or flickers across the threshold, is still one light."""
    lights = sorted((event for event in events if event["kind"] == "light_in_dark"),
                    key=lambda event: event["start"])
    merged = []
    for event in lights:
        if merged and event["start"] <= merged[-1]["end"] + MOTION_MERGE_GAP:
            merged[-1]["end"] = max(merged[-1]["end"], event["end"])
        else:
            merged.append(event)
    for event in merged:
        event["detail"] = LIGHT_IN_DARK_TEXT.format(seconds=(event["end"] - event["start"] + 1) * frame_seconds)
    return [event for event in events if event["kind"] != "light_in_dark"] + merged


def saturated_events(saturation, movement, frame_seconds):
    """Short bursts of saturated pixels above a ±60 s rolling baseline (headlights, a torch)."""
    count = len(saturation)
    window = max(int(round(60 / frame_seconds)), 1)
    baseline = np.array([np.median(saturation[max(0, k - window): k + window + 1]) for k in range(count)])
    over = (saturation - baseline) > np.maximum(1.0, 4 * baseline)
    events = []
    for first, last in runs_of(over, 1):
        if (last - first + 1) * frame_seconds > SATURATED_MAX_SECONDS:
            continue
        context = movement[max(0, first - 1): last + 2]
        events.append({"kind": "saturated", "start": first, "end": last,
                       "score": float(saturation[first:last + 1].max()),
                       "detail": f"{baseline[first]:.1f}% → {saturation[first:last + 1].max():.1f}% of frame"
                                 + (" [within motion]" if (context >= OCCLUSION_MOVEMENT).any() else "")})
    return events


def analyze_frames(frames, times, frame_seconds, threshold=MOTION_FRACTION):
    """Score a decoded stack. Returns the series plus time-ordered events (frame indices)."""
    luma, saturation, _darkness = frame_stats(frames)
    movement, reverted = movement_series(frames, luma, threshold)
    movement[reverted] = 0.0
    ids = illumination_states(luma)
    presence = presence_series(frames, luma, ids)
    black = black_runs(luma, frame_seconds)
    bursts = saturated_events(saturation, movement, frame_seconds)
    events = coalesce_lights(activity_events(presence, movement, threshold, luma < LIT, frame_seconds)
                             + lighting_events(luma, movement, ids, frame_seconds, black)
                             + light_spells(luma, frame_seconds), frame_seconds)
    # Headlights are reported once, as the burst they are — not again as a light in the dark
    events = [event for event in events if event["kind"] != "light_in_dark"
              or not any(burst["start"] <= event["start"] and event["end"] <= burst["end"] for burst in bursts)]
    events = events + bursts + black
    events.sort(key=lambda event: (event["start"], event["end"]))
    return {
        "luma": luma, "saturation": saturation, "movement": movement, "presence": presence,
        "states": ids, "times": np.asarray(times, dtype=float), "frame_seconds": frame_seconds,
        "events": events, "dark_frames": int((luma < LIT).sum()),
    }


# ── The clock on the frames ─────────────────────────────────────────────────

TEMPLATES_DIR = "templates"   # glyph templates for detect_gaps.py's stamp reader, beside this file
CLOCK_SAMPLES = 25            # frames read to map a recording's time onto the wall clock
CLOCK_TOLERANCE = 5.0         # seconds; less is rounding — whole-second stamps, a seek a frame early
CLOCK_OFFSET_LIMIT = 3600.0   # seconds; a bigger "drift" is a misread stamp, not the clock


def sane_offsets(points):
    """[(seconds into a file, seconds ahead)] with misreads dropped.

    Real recorder drift is minutes per night; one misclassified digit in the
    stamp reads as a nonsense year, thousands of hours off. (Found on real
    footage: one file of a healthy night read as +89,000 years.)
    """
    return [(t, ahead) for t, ahead in points if abs(ahead) <= CLOCK_OFFSET_LIMIT]


def on_the_clock(times, offsets):
    """`times` (seconds into a file) as the clock on its frames counts them:
    each moved ahead by the offset measured nearest to it."""
    where, ahead = zip(*offsets)
    return [float(t + np.interp(t, where, ahead)) for t in times]


def clock_offsets(path, duration, samples=CLOCK_SAMPLES):
    """[(seconds into a file, seconds the clock on its frames is ahead there)].

    The recorder burns the wall clock into every frame. One that stamps frames
    at a fixed rate while capturing slightly slower writes a file whose own
    time falls behind that clock — 21 minutes over one night, for the recorder
    before it wrote real timestamps — and every time worked out from the file
    is then wrong by that much. Reading the clock back keeps them true.

    Empty when the file's time and the clock agree (the healthy case, which
    costs two decoded frames) or when there are no glyph templates to read it
    with (detect_gaps.py --decode says how to make them).
    """
    start = start_time_of(path)
    if start is None or duration <= 0:
        return []
    try:
        from detect_gaps import analyze_stamps, load_templates, probe_video_size   # that module's stamp reader
    except ImportError:
        return []
    width, _height = probe_video_size(path)
    templates = load_templates(os.path.join(os.path.dirname(os.path.abspath(__file__)), TEMPLATES_DIR), width)
    if not templates:
        return []

    def read(count):
        return [(t, (stamp - start).total_seconds() - t)
                for t, stamp, _note in analyze_stamps(path, duration, count, templates)[1] if stamp]

    ends = read(2)                             # near the start and the end: where a drift or a step shows
    if len(ends) == 2 and max(abs(ahead) for _t, ahead in ends) <= CLOCK_TOLERANCE:
        return []
    points = sane_offsets(sorted(read(samples)))
    if len(points) < 2 or max(abs(ahead) for _t, ahead in points) <= CLOCK_TOLERANCE:
        return []                              # nothing to map with, or one misread frame
    # The filename is the start, to the second: anchor the map there rather than
    # hold the first frame to the offset measured minutes in
    return [(0.0, 0.0)] + points if points[0][0] > 0 else points


def clock_note(offsets, duration):
    """What a reader of the times should know about them, or "" when they need nothing."""
    if not offsets:
        return ""
    behind = max(ahead for _t, ahead in offsets)
    note = (f"the file's own time runs up to {behind:.0f} s behind the clock on its frames — "
            f"times here follow the frames")
    if duration and offsets[-1][0] < 0.9 * duration:
        # The stamp reader cannot read every frame: white digits on a pale wall, say.
        note += f" (read up to {offsets[-1][0] / 60:.0f} min in; later times are less certain)"
    return note


# ── One recording ───────────────────────────────────────────────────────────

class SceneAnalysis:
    """Everything `analyze_scene` learned about one recording."""

    def __init__(self, path):
        self.path = path
        self.filename = os.path.basename(path)
        self.start_time = start_time_of(path)
        self.duration = 0.0
        self.frames_decoded = 0
        self.frames_analyzed = 0
        self.analysis_size = (0, 0)
        self.frame_seconds = 1.0
        self.sampling_note = ""
        self.clock_offsets = []  # [(seconds into the file, seconds the frames' clock is ahead)]: see clock_offsets
        self.times = []          # seconds from the file's start as the clock on its frames counts them
        self.luma = []           # mean luma per analyzed frame
        self.scores = []         # max(presence, movement) per analyzed frame, %
        self.movement = []       # % of frame changing per step
        self.dark_frames = 0     # frames too dark to see in
        self.events = []         # dicts: kind, start, end, peak (seconds), seek (frame's place in the file),
                                 #        score, detail


def analyze_scene(path, ffmpeg, ffprobe, width=DEFAULT_WIDTH, step=1.0, threshold=MOTION_FRACTION):
    """Decode and score one recording. `step` keeps one frame per N seconds (1 = every frame)."""
    analysis = SceneAnalysis(path)
    src_width, src_height, analysis.duration = video_geometry(ffprobe, path)
    if src_width <= 0 or analysis.duration <= 0:
        return analysis

    # The recorder writes about one frame per second. A stack that would not fit
    # in memory goes to disk from the first frame (collect_frames).
    height = analysis_height(src_width, src_height, width)
    stamps = frame_timestamps(ffprobe, path)
    to_disk = len(stamps) * width * height > MAX_STACK_BYTES
    frames, spill = decode_gray(ffmpeg, path, width, height, to_disk)
    try:
        return score_frames(analysis, frames, stamps, path, step, threshold)
    finally:
        if spill:
            os.remove(spill)


def score_frames(analysis, frames, stamps, path, step, threshold):
    """Fill `analysis` from a decoded stack. `stamps` are the frames' times in the
    file; `step` keeps one frame per N seconds (1 = every frame)."""
    analysis.frames_decoded = len(frames)
    analysis.analysis_size = (frames.shape[2], frames.shape[1])
    if len(frames) < 2:
        return analysis

    if len(stamps) == len(frames):
        times = stamps
    else:
        times = [index * analysis.duration / len(frames) for index in range(len(frames))]
        analysis.sampling_note = (f"frame timestamps unavailable ({len(stamps)} packets vs "
                                  f"{len(frames)} frames) — even spacing assumed")

    if step > 1:
        keep = [index for index, t in enumerate(times)
                if index == 0 or int(t // step) != int(times[index - 1] // step)]
        frames = frames[keep]
        times = [times[index] for index in keep]
    positions = times                                   # where each frame sits in the file

    # Times follow the clock on the frames where the file's own has fallen behind it
    analysis.clock_offsets = clock_offsets(path, analysis.duration)
    if analysis.clock_offsets:
        times = on_the_clock(times, analysis.clock_offsets)
        analysis.sampling_note = "; ".join(filter(None, [analysis.sampling_note,
                                                         clock_note(analysis.clock_offsets, analysis.duration)]))

    spacing = float(np.median(np.diff(times))) if len(times) > 1 else step
    frame_seconds = spacing if spacing > 0 else step
    result = analyze_frames(frames, times, frame_seconds, threshold)
    analysis.frame_seconds = frame_seconds
    analysis.times = [float(t) for t in result["times"]]
    analysis.luma = [float(v) for v in result["luma"]]
    analysis.scores = [float(v) for v in np.maximum(result["presence"], result["movement"])]
    analysis.movement = [float(v) for v in result["movement"]]
    analysis.frames_analyzed = len(analysis.times)
    analysis.dark_frames = result["dark_frames"]
    analysis.events = []
    for event in result["events"]:
        span = slice(event["start"], event["end"] + 1)
        # The most informative frame: the busiest one of a movement, the brightest of
        # a lasting light — a thumbnail is small, and the first frame shows the least
        if event["kind"] in ACTIVITY_KINDS:
            peak = event["start"] + int(np.argmax(np.maximum(result["presence"], result["movement"])[span]))
        else:
            peak = event["start"] + int(np.argmax(result["luma"][span]))
        analysis.events.append({"kind": event["kind"], "start": float(times[event["start"]]),
                                "end": float(times[event["end"]]), "score": event["score"],
                                "detail": event["detail"], "peak": float(times[peak]),
                                "seek": float(positions[peak])})
    return analysis


# ── Self-test ───────────────────────────────────────────────────────────────

def selftest():
    """Synthetic stacks exercise each lane; returns the number of failures."""
    failures = []

    def check(name, condition, detail=""):
        print(f"{'PASS' if condition else 'FAIL'}: {name}{(' — ' + detail) if detail and not condition else ''}")
        if not condition:
            failures.append(name)

    rng = np.random.default_rng(1)
    base = rng.integers(60, 200, size=(180, 320), dtype=np.uint8)      # a lit, textured wall
    dark = (base // 40).astype(np.uint8)                                # luma ≈ 3: nothing to see

    def series(stack, step=1.0, threshold=MOTION_FRACTION):
        return analyze_frames(stack, [index * step for index in range(len(stack))], step, threshold)

    def kinds(result, group):
        return [(e["kind"], e["start"]) for e in result["events"] if e["kind"] in group]

    # 1. A person-sized object crossing a static lit scene
    stack = np.repeat(base[None], 300, axis=0)
    for offset, index in enumerate(range(100, 112)):                   # crosses the view left to right
        stack[index, 20:110, 40 + offset * 8:160 + offset * 8] = 20
    result = series(stack)
    activity = kinds(result, ACTIVITY_KINDS)
    check("object crossing → one activity event", len(activity) == 1, str(activity))
    check("… spanning the crossing (frames 100–111)", len(activity) == 1 and activity[0][1] <= 101,
          str(activity))
    check("… reported as movement", len(activity) == 1 and activity[0][0] == "movement", str(activity))
    check("… and no lighting event", not kinds(result, LIGHTING_KINDS), str(kinds(result, LIGHTING_KINDS)))

    # 2. A single-frame flicker is not an activity event; a large bright one
    #    is still reported by the saturated lane, which is what headlights look like
    stack = np.repeat(base[None], 200, axis=0)
    stack[120, 40:160, 20:110] = 20                                    # dark object, 19%, one frame
    check("single-frame flicker → no event", not series(stack)["events"],
          str([(e['kind'], e['start']) for e in series(stack)["events"]]))
    stack[120, :, :140] = 255                                           # white flash, 44% of the frame
    check("large single-frame flash → reported once",
          [(e["kind"], e["start"]) for e in series(stack)["events"]] == [("saturated", 120)],
          str([(e['kind'], e['start']) for e in series(stack)["events"]]))

    # 3. Lights off: a lighting event, not an object
    stack = np.repeat(base[None], 400, axis=0)
    stack[200:] = 2
    result = series(stack)
    check("lights off → light_off at frame 200", ("light_off", 200) in kinds(result, LIGHTING_KINDS),
          str(kinds(result, LIGHTING_KINDS)))
    check("… not reported as activity", not kinds(result, ACTIVITY_KINDS), str(kinds(result, ACTIVITY_KINDS)))

    # 4. Standing still: presence against the trailing background
    stack = np.repeat(base[None], 600, axis=0)
    stack[150:, 30:130, 60:200] = 25
    activity = kinds(series(stack), ACTIVITY_KINDS)
    check("standing still → presence from frame 150",
          len(activity) == 1 and activity[0] == ("presence", 150), str(activity))

    # 5. Headlights in a black scene: a saturated burst, not a light switched on
    stack = np.repeat(dark[None], 500, axis=0)
    stack[300:303, 60:120, 100:220] = 255
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("headlights → saturated burst at frame 300", ("saturated", 300) in lighting, str(lighting))
    check("… and nothing else", lighting == [("saturated", 300)], str(lighting))

    # 6. Camera covered in a lit room, then uncovered
    stack = np.repeat(base[None], 400, axis=0)
    stack[250:262] = 0
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("black run mid-file → no_picture at frame 250, and only that",
          lighting == [("no_picture", 250)], str(lighting))

    # 7. Lights going out in a dark room: the exposure settling is not "no picture"
    stack = np.repeat(base[None], 400, axis=0)
    stack[200:216] = 1                                                  # camera gain still adapting
    stack[216:] = 4
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("lights off into darkness → light_off only",
          lighting == [("light_off", 200)], str(lighting))

    # 8. Dawn ramp (about 0.13 luma per frame, as on real footage): lighting, no phantom
    #    object, dark frames counted
    shade = lambda factor: (base.astype(np.int16) * factor // 256).clip(0, 255).astype(np.uint8)  # noqa: E731
    stack = np.stack([shade(4 + k // 4) for k in range(400)] + [shade(104)] * 300)
    result = series(stack)
    lit_on = [e for e in result["events"] if e["kind"] == "light_on"]
    check("dawn ramp → light_on tagged as a ramp", len(lit_on) == 1 and "ramp" in lit_on[0]["detail"],
          str([(e['kind'], e['start'], e['detail']) for e in result["events"]]))
    check("… with no phantom activity", not kinds(result, ACTIVITY_KINDS), str(kinds(result, ACTIVITY_KINDS)))
    check("… and dark frames counted", result["dark_frames"] >= 20, str(result["dark_frames"]))

    # 9. A black night: blind, and quiet
    result = series(np.repeat(dark[None], 300, axis=0))
    check("black scene → every frame counted dark", result["dark_frames"] == 300)
    check("… with no events at all", not result["events"], str(result["events"]))

    # 10. Thinned analysis (one frame in five) still finds the crossing
    stack = np.repeat(base[None], 300, axis=0)
    stack[100:115, 20:110, 40:160] = 20
    check("one frame in five → crossing still reported",
          len(kinds(series(stack[::5], step=5.0), ACTIVITY_KINDS)) == 1)

    # 11. A light that dims through one transitional frame on its way out (found on real footage)
    stack = np.repeat(base[None], 300, axis=0)
    stack[150] = base // 2
    stack[151:] = 3
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("dimming transition → one light_off at the first dark frame",
          lighting == [("light_off", 151)], str(lighting))

    # 12. Recorder start: a black first frame, then the lit room — nothing happened
    stack = np.repeat(base[None], 300, axis=0)
    stack[0] = 0
    check("camera start-up frame → no event", not series(stack)["events"],
          str([(e['kind'], e['start']) for e in series(stack)["events"]]))

    # 13. Lights switched off while someone is still moving (found on real footage)
    stack = np.repeat(base[None], 300, axis=0)
    for offset, index in enumerate(range(160, 175)):                   # crosses the view left to right
        stack[index, 15:165, 10 + offset * 14:90 + offset * 14] = 20
    stack[175:] = 3
    off = [e for e in series(stack)["events"] if e["kind"] == "light_off"]
    check("light off during motion → still reported, and tagged",
          len(off) == 1 and off[0]["start"] == 175 and "during motion" in off[0]["detail"],
          str([(e['kind'], e['start'], e['detail']) for e in series(stack)["events"]]))

    # 14. … whereas someone leaning into a lit camera is left to the activity lane
    stack = np.repeat(base[None], 300, axis=0)
    for k, index in enumerate(range(150, 162)):
        stack[index] = (np.roll(base, 6 * k, axis=1) // 2 + 20).astype(np.uint8)   # textured, shifting
    result = series(stack)
    check("someone leaning into the camera → no lighting event", not kinds(result, LIGHTING_KINDS),
          str(kinds(result, LIGHTING_KINDS)))
    check("… but reported as movement", bool(kinds(result, ACTIVITY_KINDS)), str(kinds(result, ACTIVITY_KINDS)))

    # 15. A light in a dark room (found on real footage: someone with a light at 4 am)
    stack = np.repeat(dark[None], 400, axis=0)
    stack[197:200] = dark + 12                                              # the glow swells: luma ≈ 15
    stack[200:208] = dark + 18                                              # … and holds: luma ≈ 21
    result = series(stack)
    lighting = kinds(result, LIGHTING_KINDS)
    check("light in a dark room → one light_in_dark event", lighting == [("light_in_dark", 197)], str(lighting))
    check("… from the first frame the room rose to the last lit one (197–207)",
          bool(lighting) and result["events"][0]["end"] == 207, str(result["events"]))
    check("… with no phantom activity", not kinds(result, ACTIVITY_KINDS), str(kinds(result, ACTIVITY_KINDS)))
    stack[100:106] = dark + 18                                              # an earlier, separate glow
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("a second light earlier on → two events", lighting == [("light_in_dark", 100), ("light_in_dark", 197)],
          str(lighting))
    stack[208:] = (base * 0.6).astype(np.uint8)                             # … or the room light comes on
    lighting = kinds(series(stack), LIGHTING_KINDS)
    check("a light in the dark, then the room light on → the glow is kept, the room light is its own event",
          lighting == [("light_in_dark", 100), ("light_in_dark", 197), ("light_on", 208)], str(lighting))

    # 16. The camera's exposure easing down under a still scene (found on real footage)
    frame = np.zeros((180, 320), dtype=np.uint8)
    frame[:, :160], frame[:, 160:] = 130, 250                                # a wall, and a bright window
    stack = np.repeat(frame[None], 400, axis=0).copy()
    for step in range(4):
        stack[200 + step:, :, :160] = 130 - 12 * (step + 1)
    result = series(stack)
    check("exposure easing under a still scene → not activity", not kinds(result, ACTIVITY_KINDS),
          str(kinds(result, ACTIVITY_KINDS)))
    check("… but reported as an exposure change",
          bool([e for e in result["events"] if e["kind"] == "exposure_change"]), str(result["events"]))

    # 17. A recording too long to hold in memory is mapped from disk, not shrunk
    #     (the recorder's files before it rotated them: one night, 30,000 frames)
    import io
    raw = np.arange(18 * 4 * 6, dtype=np.uint8).tobytes()                  # 18 frames of 4×6
    small, spill = collect_frames(io.BytesIO(raw), 24, max_bytes=1 << 20)
    check("a stack that fits stays in memory", spill is None and small.tobytes() == raw, str(type(small)))
    long_raw = raw * 50                                                        # 21.6 KB over a 16 KB budget

    class Dribble:
        """Yields its data in blocks whose size ignores frame boundaries, as a decoder does."""

        def __init__(self, data, sizes):
            self.data, self.sizes, self.offset = data, sizes, 0

        def read(self, size):
            take = self.sizes[self.offset % len(self.sizes)]
            piece = self.data[self.offset:self.offset + take]
            self.offset += len(piece)
            return piece

    big, spill = collect_frames(Dribble(long_raw, (7, 1000, 13, 64, 307)), 24, max_bytes=1 << 14)
    check("a stack past the budget spills to a file and reads back whole",
          spill is not None and isinstance(big, np.memmap) and big.shape == (900, 24) and big.tobytes() == long_raw,
          f"{type(big).__name__} {getattr(big, 'shape', None)} spill={spill}")
    check("… read-only, so nothing is scored from a half-written frame",
          spill is not None and not big.flags.writeable)
    if spill:
        os.remove(spill)
    plain, spill = collect_frames(Dribble(long_raw, (7, 1000, 13, 64, 307)), 24, max_bytes=1 << 20)
    check("the same frames in memory and mapped agree", plain.tobytes() == long_raw and spill is None)
    forced, spill = collect_frames(Dribble(long_raw, (7, 1000, 13, 64, 307)), 24, max_bytes=1 << 14, to_disk=True)
    check("a stack known to be too big goes straight to the file", isinstance(forced, np.memmap)
          and forced.tobytes() == long_raw)
    if spill:
        os.remove(spill)

    # 18. Times follow the clock on the frames where a file's own has fallen behind it
    #     (found on real footage: the recorder's files before it wrote real timestamps)
    where = [(0.0, 1.0), (100.0, 11.0), (200.0, 31.0)]                  # read from frames at 0, 100, 200 s
    mapped = on_the_clock([0.0, 50.0, 150.0, 250.0], where)
    check("times move onto the frames' clock, interpolated between the frames read",
          [round(t, 1) for t in mapped] == [1.0, 56.0, 171.0, 281.0], str(mapped))
    check("… and keep their order", mapped == sorted(mapped))

    # 18b. A misread stamp must not poison the map (found on real footage: one file
    #      of a healthy night read its clock as tens of thousands of years off)
    misread = sane_offsets([(0.0, 0.0), (600.0, 1200.0), (1200.0, 3.2e11)])
    check("a stamp read as years off is dropped, the real drift kept",
          misread == [(0.0, 0.0), (600.0, 1200.0)], str(misread))
    check("… and a night whose every read is nonsense maps nothing at all",
          sane_offsets([(100.0, 3.2e11), (200.0, 3.4e11)]) == [])

    # 19. A dim glow that never brightens the whole frame enough to step its
    #     illumination state (found on real footage: a light at 4:18 am, the night before)
    stack = np.repeat(dark[None], 400, axis=0)
    glow = np.zeros((180, 320), dtype=np.int16)
    glow[40:120, 40:184] = 60                                              # a fifth of the frame, lit
    for ramp in range(1, 6):                                               # swells …
        stack[199 + ramp:] = np.clip(dark + glow * ramp / 5, 0, 255).astype(np.uint8)
    for ramp in range(4, -1, -1):                                          # … then fades
        stack[210 + (5 - ramp):] = np.clip(dark + glow * ramp / 5, 0, 255).astype(np.uint8)
    result = series(stack)
    lighting = kinds(result, LIGHTING_KINDS)
    check("a dim glow in a dark room → light_in_dark, not an exposure change",
          lighting == [("light_in_dark", 201)], str(lighting))
    check("… and nothing is called presence", not kinds(result, ACTIVITY_KINDS), str(kinds(result, ACTIVITY_KINDS)))
    check("… lasting as long as the room was brighter", result["events"] and result["events"][0]["end"] == 213,
          str(result["events"]))

    # 20. Three lit seconds in a dark room — too brief to be "a light switched on"
    stack = np.repeat(dark[None], 400, axis=0)
    stack[201:204] = dark + 40
    result = series(stack)
    lighting = kinds(result, LIGHTING_KINDS)
    check("three lit seconds in a dark room → one light_in_dark", lighting == [("light_in_dark", 201)],
          str(lighting))
    check("… covering exactly the lit frames (201–203)",
          bool(result["events"]) and result["events"][0]["end"] == 203, str(result["events"]))
    stack = np.repeat(base[None], 400, axis=0)
    stack[201:204] = base // 2                                               # the same brief change, in daylight
    check("a three-second change in a lit room → still nothing", not series(stack)["events"],
          str([(e['kind'], e['start']) for e in series(stack)["events"]]))

    # 21. A glow that never comes near the illumination band (found on real footage:
    #     a near-black room at 0.6, lit to 15 for four seconds — and clearly visible)
    stack = np.repeat(dark[None], 400, axis=0)
    for index, rise in enumerate((3, 6, 9, 9, 2)):
        stack[200 + index] = dark + rise
    result = series(stack)
    lighting = kinds(result, LIGHTING_KINDS)
    check("a dim glow in a near-black room → light_in_dark", lighting == [("light_in_dark", 200)], str(lighting))
    check("… from the swell to the fade (200–203)", result["events"] and result["events"][0]["end"] == 203,
          str(result["events"]))
    stack = np.repeat(dark[None], 400, axis=0)
    for index in (150, 210, 285):
        stack[index] = dark + 8                                                 # stray frames, not lit
    check("stray dim frames in the dark → nothing", not kinds(series(stack), LIGHTING_KINDS),
          str(kinds(series(stack), LIGHTING_KINDS)))
    stack[250] = dark + 60                                                       # one frame, clearly lit
    flash = kinds(series(stack), LIGHTING_KINDS)
    check("one clearly lit frame in the dark → light_in_dark", flash == [("light_in_dark", 250)], str(flash))
    dawn = np.repeat(dark[None], 1200, axis=0)
    dawn += (np.linspace(0, 60, 1200)[:, None, None]).astype(np.uint8)           # 20 min of sunrise
    kinds_ = kinds(series(dawn), LIGHTING_KINDS)
    check("sunrise → no light_in_dark", not [k for k in kinds_ if k[0] == "light_in_dark"], str(kinds_))

    print(f"\n{len(failures)} failure(s)" if failures else "\nall synthetic checks passed")
    return len(failures)


if __name__ == "__main__":
    import sys

    if "--selftest" in sys.argv:
        sys.exit(1 if selftest() else 0)
    # Default: scan the given recordings and print their events
    ffmpeg, ffprobe = resolve_binary("ffmpeg"), resolve_binary("ffprobe")
    for recording in sys.argv[1:]:
        scene = analyze_scene(recording, ffmpeg, ffprobe)
        dark_share = scene.dark_frames / max(scene.frames_analyzed, 1) * 100
        print(f"\n{scene.filename}  {scene.frames_analyzed} frames  {dark_share:.0f}% too dark to see")
        for event in scene.events:
            when = (scene.start_time + timedelta(seconds=event["start"])).strftime("%H:%M:%S") if scene.start_time else "?"
            print(f"   {when}  {KIND_LABELS.get(event['kind'], event['kind']):16s} "
                  f"{event['score']:5.1f}  {event['detail']}")
