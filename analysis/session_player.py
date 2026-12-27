#!/usr/bin/env python3
"""
Session Player — scrub a whole recording run as one video
=========================================================
Builds a scrubbable video from a folder of continuous `timelapse_*.mov`
recordings, and a player page for it, so a night of hourly files plays and
scrubs like one clip with wall-clock times on the bar. It also builds one
player per armed session of the Mac GUI app (SecurityRobotMac): those sessions
live in `~/Library/Application Support/SecurityRobotMac/Recordings/session-*/`
and are read-only here — one armed period is one player, its events come from
the session's own event log.

How it works
1. Index: each file's start time comes from its name and its true duration from
   ffprobe — the same coverage map detect_gaps.py draws. Where the recorder was
   off for more than --run-gap (an hour), the recordings are separate runs, and
   each run gets its own video and page.
2. Gaps of at least --gap-threshold seconds get a filler clip: black, silent,
   with a coloured border — in night footage "no footage" and "a dark room"
   look the same without it.
3. Stitch: every recording shares one encoding, so they are joined without
   re-encoding — seconds, and no quality loss (--quality original). The
   default, --quality proxy, re-encodes to a small copy instead: about a
   twentieth of the size, still one keyframe a second, so seeking is instant.
4. Play: session_player.html — one timeline bar for the whole run (recorded
   time green, gaps red, hours the camera could not see hatched), event pins
   from the intrusion report, drag-to-seek in wall-clock time, and an
   "activity only" mode that collapses the hours with nothing in them.

The bar is true to the wall clock. A recording from the recorder before it
wrote real timestamps runs minutes behind it over a night; its length on the
wall clock is read back from the clock burned into its frames
(scene_scan.clock_offsets) and the bar is spread over that.

The recordings are left alone: the stitched video is a derived copy, rebuilt
only when the set of recordings changes.

Usage:
    .venv/bin/python session_player.py                     # every timelapse_*.mov here,
                                                           #   plus every armed app session
    .venv/bin/python session_player.py --open               # … and open the viewer page
    .venv/bin/python session_player.py --quality original   # lossless full-size copy
    ./detect.sh --play                                     # detect, then play

Output: night_playback/index.html — the viewer, one card per run — and beside it
one folder per run, named by when the run started: session.mp4 (or .mov),
session.json (the timeline as stitched) and session_player.html. --retention
deletes derived runs older than its days; the recordings are never touched.
"""

import argparse
import glob
import hashlib
import html
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import urllib.parse
from datetime import datetime, timedelta

from scene_scan import clock_offsets, ffprobe_json, on_the_clock, resolve_binary, start_time_of, video_geometry

OUTPUT_DIR = "night_playback"
DEFAULT_GAP_THRESHOLD = 30.0   # seconds; shorter seams between files are rotation overhead
DEFAULT_RUN_GAP = 3600.0       # seconds; recordings farther apart than this are separate runs
DEFAULT_SERVE_PORT = 8766     # 8765 belongs to the tesla_tools dossier server
# Folders this tool wrote — CLI runs are named by start time; a run built from an armed
# session of the Mac GUI app keeps that session's `session-` name.
RUN_NAME_RE = re.compile(r"^(?:session-)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$")
PROXY_WIDTH = 480              # pixels; height follows the video
PROXY_CRF = 28
EVENT_PADDING = 15.0           # seconds kept either side of an event in "activity only" mode

# Armed sessions of the Mac GUI app (SecurityRobotMac): one folder per arm, written to
# Application Support and read-only from here — the app treats an unlisted file inside a
# session folder as tampering.
APP_RECORDINGS_ROOT = os.path.expanduser("~/Library/Application Support/SecurityRobotMac/Recordings")
APP_SESSION_RE = re.compile(r"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$")
RECENT_WRITE_GRACE = 120.0     # seconds; a rec-*.mov modified this recently may still be open

# (icon, colour, label) per event kind — kinds come from detect_intrusion.py's events file
# and, for armed sessions of the Mac GUI app, from their events.jsonl (person/motion/sound)
EVENT_STYLES = {
    "person": ("🧍", "#ef4444", "Person"),
    "motion": ("🟡", "#eab308", "Motion"),
    "movement": ("🔴", "#ef4444", "Movement"),
    "presence": ("🟠", "#f97316", "Presence"),
    "trigger": ("🔴", "#ef4444", "Trigger clip"),
    "sound": ("🔵", "#60a5fa", "Sound"),
    "light_on": ("💡", "#c084fc", "Light on"),
    "light_off": ("🌑", "#c084fc", "Light off"),
    "brightness_up": ("🔆", "#c084fc", "Brighter"),
    "brightness_down": ("🔅", "#c084fc", "Dimmer"),
    "saturated": ("🚗", "#f59e0b", "Saturated burst"),
    "no_picture": ("⛔", "#94a3b8", "No picture"),
    "light_in_dark": ("🔦", "#ef4444", "Light in the dark"),
    "exposure_change": ("📷", "#c084fc", "Exposure change"),
}

PLAYER_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>🎬 Session Player — __TITLE__</title>
<style>
:root{--bg:#08090f;--surf:#0f1320;--surf2:#161c2e;--border:rgba(255,255,255,0.08);--text:#e2e8f0;
      --dim:#64748b;--accent:#6366f1;--ok:#22c55e;--gap:#ef4444}
*{margin:0;padding:0;box-sizing:border-box}
body{font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;background:var(--bg);color:var(--text);
     height:100vh;display:flex;flex-direction:column;overflow:hidden}
header{height:54px;background:var(--surf);border-bottom:1px solid var(--border);display:flex;align-items:center;
       gap:16px;padding:0 16px;flex-shrink:0}
header h1{font-size:15px;font-weight:700;white-space:nowrap}
header .range{font-size:12px;color:var(--dim);white-space:nowrap}
header .range b{color:var(--text);font-weight:600}
.spd{display:flex;gap:4px;margin-left:auto}
.spd button,.tg{padding:5px 11px;border-radius:7px;border:1px solid var(--border);background:transparent;
     color:var(--dim);font-size:12px;cursor:pointer;transition:all .15s;white-space:nowrap}
.spd button.active,.tg.on{background:var(--accent);color:#fff;border-color:var(--accent)}
.spd button:hover,.tg:hover:not(:disabled){color:var(--text)}
.tg:disabled{opacity:.4;cursor:not-allowed}
.tg+.tg{margin-left:6px}
main{flex:1;display:flex;min-height:0}
#stage{flex:1;position:relative;background:#000;display:flex;align-items:center;justify-content:center}
video{max-width:100%;max-height:100%;display:block}
#readout{position:absolute;left:14px;bottom:12px;background:rgba(8,9,15,.82);border:1px solid var(--border);
         border-radius:10px;padding:9px 14px;pointer-events:none;max-width:70%}
#clock{font-size:22px;font-weight:700;font-variant-numeric:tabular-nums;letter-spacing:.01em}
#source{font-size:11.5px;color:var(--dim);margin-top:2px;font-variant-numeric:tabular-nums}
#source b{color:var(--text);font-weight:600}
#events{width:330px;flex-shrink:0;overflow-y:auto;background:var(--surf);border-left:1px solid var(--border)}
#events h2{font-size:12px;font-weight:700;color:var(--dim);text-transform:uppercase;letter-spacing:.06em;
           padding:12px 14px 8px;position:sticky;top:0;background:var(--surf)}
.ev{display:flex;gap:10px;align-items:flex-start;padding:8px 14px;cursor:pointer;border-left:3px solid transparent}
.ev:hover{background:var(--surf2)}
.ev.current{background:var(--surf2);border-left-color:var(--accent)}
.ev .ico{width:18px;text-align:center;flex-shrink:0}
.ev .t{font-size:12px;font-weight:600;font-variant-numeric:tabular-nums;white-space:nowrap}
.ev .k{font-size:11.5px;color:var(--dim);margin-top:1px}
.ev .k b{font-weight:600}
.ev .d{font-size:11px;color:var(--dim);margin-top:1px}
.ev .thumb{width:64px;height:40px;object-fit:cover;border-radius:5px;flex-shrink:0;margin-left:auto;
           border:1px solid var(--border)}
.empty{padding:14px;color:var(--dim);font-size:12.5px;line-height:1.5}
footer{flex-shrink:0;background:var(--surf);border-top:1px solid var(--border);padding:8px 16px 12px}
#legend{display:flex;gap:16px;font-size:11.5px;color:var(--dim);margin-bottom:4px;flex-wrap:wrap}
#legend i{display:inline-block;width:11px;height:11px;border-radius:2px;margin-right:5px;vertical-align:-1px}
#tl{width:100%;height:66px;display:block;cursor:crosshair;touch-action:none}
#bar{display:flex;align-items:center;gap:8px;margin-top:6px}
#bar button{width:36px;height:32px;border-radius:8px;border:1px solid var(--border);background:var(--surf2);
            color:var(--text);cursor:pointer;font-size:14px}
#bar button:hover{border-color:var(--accent)}
#bar #play{width:46px;font-size:17px}
#bar .sep{width:1px;height:24px;background:var(--border);margin:0 6px}
#bar .grow{flex:1}
#bar .tg{width:auto;padding:0 12px;white-space:nowrap}
#tip{position:fixed;background:var(--surf2);border:1px solid var(--border);border-radius:7px;padding:4px 9px;
     font-size:11.5px;pointer-events:none;display:none;z-index:9;white-space:nowrap;font-variant-numeric:tabular-nums}
#legend kbd{background:var(--surf2);border:1px solid var(--border);border-radius:4px;padding:0 4px;font-size:10.5px;font-family:inherit}
#warn{display:none;background:rgba(245,158,11,.12);color:#fcd34d;border-bottom:1px solid rgba(245,158,11,.3);
      padding:7px 16px;font-size:12.5px}
</style>
</head>
<body>
<header>
  <h1>🎬 Session Player</h1>
  <div class="range" id="range"></div>
  <div class="spd" id="spd"></div>
</header>
<div id="warn"></div>
<main>
  <div id="stage">
    <video id="v" src="__VIDEO__" preload="auto" playsinline
           onerror="document.getElementById('buildnote').style.display='flex'"></video>
    <div id="buildnote" style="display:none;position:absolute;inset:0;background:#0b1020e6;color:#e5e7eb;
         align-items:center;justify-content:center;text-align:center;font-size:14px;padding:24px">
      <div>⏳ This session's video is being rebuilt right now (the nightly job or a
        reconsolidation is stitching it).<br><br>The picture will appear here once the
        build finishes — try again in a few minutes.</div>
    </div>
    <div id="readout"><div id="clock">—</div><div id="source"></div></div>
  </div>
  <aside id="events"><h2>Events</h2><div id="evlist"></div></aside>
</main>
<footer>
  <div id="legend">
    <span><i style="background:#22c55e"></i>recorded</span>
    <span><i style="background:#24573a"></i>recorded, too dark to see</span>
    <span><i style="background:#ef4444"></i>no footage</span>
    <span>drag the bar to seek · <kbd>space</kbd> play · <kbd>←</kbd><kbd>→</kbd> 1 s · <kbd>shift</kbd>+ 60 s · <kbd>[</kbd><kbd>]</kbd> event</span>
  </div>
  <canvas id="tl"></canvas>
  <div id="bar">
    <button id="prev" title="Previous event [">⏮</button>
    <button id="back" title="Back 1 s (one frame)">◀</button>
    <button id="play" title="Play / pause (space)">▶</button>
    <button id="fwd" title="Forward 1 s (one frame)">▶|</button>
    <button id="next" title="Next event ]">⏭</button>
    <div class="sep"></div>
    <button class="tg on" id="skip" title="Jump over gaps while playing (g)">Skip gaps</button>
    <button class="tg" id="act" title="Show only the minutes around events (a)">Activity only</button>
    <div class="grow"></div>
    <div class="range" id="where"></div>
  </div>
</footer>
<div id="tip"></div>
<script>
const DATA = __DATA__;
const video = document.getElementById('v');
const canvas = document.getElementById('tl');
const ctx = canvas.getContext('2d');
const WIN = DATA.window;                 // {start, end} in epoch seconds
const SEG = DATA.segments;               // sorted; {ws, d, v, g, f?, dark?, w?}
const $ = id => document.getElementById(id);
let activityOnly = false, skipGaps = true, speed = 1, raf = 0, activity = [];

// ── wall clock ↔ video time ────────────────────────────────────────────────
// The stitched video is wall-clock linear except for sub-threshold seams
// between files, which are not in it; those clamp to the next file. A recording
// from the earlier recorder has `w`, the wall-clock time it covers, longer than
// `d`, its time in the video: time runs through it a little faster than real.
const wallLen = s => s.w ?? s.d;
function segmentAt(t) {
  for (const s of SEG) if (t < s.ws + wallLen(s)) return t >= s.ws ? s : null;
  return null;
}
function wallToVideo(t) {
  const s = segmentAt(t);
  if (s) return s.v + (t - s.ws) * s.d / wallLen(s);
  const last = SEG[SEG.length - 1];
  if (t >= last.ws + wallLen(last)) return last.v + last.d;
  if (t <= SEG[0].ws) return SEG[0].v;
  return SEG.find(s => s.ws > t).v;
}
function videoToWall(v) {
  for (const s of SEG) if (v < s.v + s.d) return s.ws + Math.max(v - s.v, 0) * wallLen(s) / s.d;
  const last = SEG[SEG.length - 1];
  return last.ws + wallLen(last);
}

// ── activity ranges: the minutes with something in them ────────────────────
function buildActivity() {
  const ranges = DATA.events.map(e => [e.t - DATA.pad, e.end + DATA.pad]).sort((a, b) => a[0] - b[0]);
  const merged = [];
  for (const r of ranges) {
    const last = merged[merged.length - 1];
    if (last && r[0] <= last[1]) last[1] = Math.max(last[1], r[1]); else merged.push([r[0], r[1]]);
  }
  activity = merged.filter(r => r[1] > WIN.start && r[0] < WIN.end)
                   .map(r => [Math.max(r[0], WIN.start), Math.min(r[1], WIN.end)]);
}
function activityLength() { return activity.reduce((sum, r) => sum + r[1] - r[0], 0); }
function toX(t) {
  const w = canvas.clientWidth;
  if (!activityOnly) return (t - WIN.start) / (WIN.end - WIN.start) * w;
  const total = activityLength() || 1;
  let acc = 0;
  for (const r of activity) {
    if (t <= r[0]) return acc / total * w;
    if (t <= r[1]) return (acc + t - r[0]) / total * w;
    acc += r[1] - r[0];
  }
  return w;
}
function fromX(x) {
  const w = canvas.clientWidth;
  if (!activityOnly) return WIN.start + x / w * (WIN.end - WIN.start);
  let acc = 0;
  const target = x / w * (activityLength() || 1);
  for (const r of activity) {
    const len = r[1] - r[0];
    if (target <= acc + len) return r[0] + (target - acc);
    acc += len;
  }
  return activity.length ? activity[activity.length - 1][1] : WIN.start;
}

// ── drawing ────────────────────────────────────────────────────────────────
const TOP = 16, BAR = 26;
const fmtClock = t => new Date(t * 1000).toLocaleTimeString('en-GB', {hour12: false});
const fmtDay = t => new Date(t * 1000).toLocaleDateString('en-US', {weekday: 'short', month: 'short', day: 'numeric'});
const fmtDur = s => { s = Math.round(s); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60);
  return h ? `${h} h ${m} min` : m ? `${m} min ${s % 60} s` : `${s} s`; };

function hatch(x0, x1, y, h) {
  ctx.save();
  ctx.beginPath(); ctx.rect(x0, y, x1 - x0, h); ctx.clip();
  ctx.strokeStyle = 'rgba(0,0,0,.4)'; ctx.lineWidth = 1;
  for (let x = x0 - h; x < x1; x += 6) { ctx.beginPath(); ctx.moveTo(x, y + h); ctx.lineTo(x + h, y); ctx.stroke(); }
  ctx.restore();
}
function spansOf(s) {
  if (!activityOnly) return [[s.ws, s.ws + wallLen(s)]];
  return activity.map(r => [Math.max(r[0], s.ws), Math.min(r[1], s.ws + wallLen(s))]).filter(r => r[1] > r[0]);
}
function draw() {
  const w = canvas.clientWidth, h = canvas.clientHeight, dpr = window.devicePixelRatio || 1;
  if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);
  ctx.fillStyle = activityOnly ? '#08090f' : '#0f1320';
  ctx.fillRect(0, TOP, w, BAR);
  if (activityOnly) {                       // faint outline of the whole run behind the ranges
    ctx.fillStyle = '#0f1320';
    for (const r of activity) ctx.fillRect(toX(r[0]), TOP, Math.max(toX(r[1]) - toX(r[0]), 1), BAR);
  }
  for (const s of SEG) {
    for (const [a, b] of spansOf(s)) {
      const x0 = toX(a), x1 = toX(b);
      ctx.fillStyle = s.g ? '#ef4444' : (s.dark >= 0.9 ? '#24573a' : '#22c55e');
      ctx.fillRect(x0, TOP, Math.max(x1 - x0, 1), BAR);
      if (!s.g && s.dark >= 0.9) hatch(x0, x1, TOP, BAR);
    }
  }
  for (const e of DATA.events) {
    const x = toX(e.t);
    ctx.fillStyle = e.color;
    ctx.beginPath(); ctx.arc(x, TOP - 6, 3.5, 0, Math.PI * 2); ctx.fill();
    ctx.fillRect(x - 1, TOP - 3, 2, BAR);
  }
  // hour labels
  ctx.font = '11px -apple-system, Helvetica, Arial, sans-serif';
  ctx.fillStyle = '#94a3b8'; ctx.textBaseline = 'alphabetic'; ctx.textAlign = 'center';
  if (!activityOnly) {
    const span = WIN.end - WIN.start, steps = [60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400];
    const step = steps.find(s => s / span * w >= 78) || 86400;
    const first = Math.ceil(WIN.start / step) * step;
    let lastDay = '';
    for (let t = first; t <= WIN.end; t += step) {
      const x = toX(t), day = fmtDay(t);
      ctx.fillText(day !== lastDay && span > 6 * 3600 ? `${fmtClock(t)} ${day.slice(0, 3)}` : fmtClock(t), x, h - 6);
      lastDay = day;
    }
  } else {
    ctx.textAlign = 'left';
    for (const r of activity) {
      const x0 = toX(r[0]), x1 = toX(r[1]);
      if (x1 - x0 >= 46) ctx.fillText(fmtClock(r[0]), x0 + 3, h - 6);
    }
  }
  // playhead
  const wall = videoToWall(video.currentTime || 0), px = toX(wall);
  ctx.fillStyle = '#fff';
  ctx.fillRect(px - 1, TOP - 10, 2, BAR + 20);
  readout(wall);
}
function readout(wall) {
  $('clock').textContent = `${fmtDay(wall)} · ${fmtClock(wall)}`;
  const s = segmentAt(wall);
  if (!s) { $('source').textContent = ''; }
  else if (s.g) {
    $('source').innerHTML = `<b>NO FOOTAGE</b> · gap of ${fmtDur(s.d)}`;
  } else {
    const off = wall - (s.fw ?? s.ws);        // the file's own start, for a file cut into pieces
    $('source').innerHTML = `<b>${s.f}</b> · ${Math.floor(off / 60)}:${String(Math.floor(off % 60)).padStart(2, '0')} into the file` +
      (s.dark >= 0.9 ? ' · <b>too dark to see</b>' : '');
  }
  const ev = DATA.events.find(e => wall >= e.t && wall <= e.end + 1) ||
             DATA.events.slice().reverse().find(e => wall >= e.t - 1);
  document.querySelectorAll('.ev').forEach(row => row.classList.toggle('current', !!ev && +row.dataset.i === DATA.events.indexOf(ev)));
  $('where').textContent = activityOnly
    ? `${fmtDur(Math.max(0, wall - WIN.start))} into the run · activity ${fmtDur(activityLength())} of ${fmtDur(WIN.end - WIN.start)}`
    : `${fmtDur(Math.max(0, wall - WIN.start))} into ${fmtDur(WIN.end - WIN.start)}`;
}

// ── seeking ────────────────────────────────────────────────────────────────
function seekWall(t, keepPlaying) {
  if (activityOnly) {
    const r = activity.find(r => t >= r[0] - 0.5 && t <= r[1] + 0.5);
    if (!r) { const next = activity.find(r => r[0] > t); t = next ? next[0] : (activity.length ? activity[activity.length - 1][1] - 0.5 : WIN.start); }
    t = Math.min(Math.max(t, WIN.start), WIN.end - 0.05);
  }
  video.currentTime = wallToVideo(t);
  if (keepPlaying && video.paused) play();
  draw();
}
function play() { video.playbackRate = speed; video.play().catch(() => {}); }
function toggle() { if (video.paused) play(); else video.pause(); }
function step(seconds) { seekWall(videoToWall(video.currentTime) + seconds, false); }
function jumpEvent(direction) {
  const wall = videoToWall(video.currentTime);
  const list = direction > 0 ? DATA.events : DATA.events.slice().reverse();
  const target = list.find(e => direction > 0 ? e.t > wall + 0.5 : e.t < wall - 0.5) ||
                 (direction > 0 ? DATA.events[0] : DATA.events[DATA.events.length - 1]);
  if (target) seekWall(target.t, false);
}

function tick() {
  if (!video.paused) {
    const wall = videoToWall(video.currentTime);
    if (skipGaps && !activityOnly) {
      const s = segmentAt(wall);
      if (s && s.g) seekWall(s.ws + s.d + 0.05, true);
    }
    if (activityOnly && !activity.find(r => wall >= r[0] && wall < r[1])) {
      const next = activity.find(r => r[0] > wall);
      if (next) seekWall(next[0], true); else video.pause();
    }
  }
  draw();
  raf = video.paused ? 0 : requestAnimationFrame(tick);
}

// ── controls ───────────────────────────────────────────────────────────────
[1, 4, 16, 60].forEach(s => {
  const b = document.createElement('button');
  b.textContent = s + '×'; b.dataset.s = s; if (s === speed) b.classList.add('active');
  b.onclick = () => { speed = s; video.playbackRate = s;
    document.querySelectorAll('#spd button').forEach(x => x.classList.toggle('active', +x.dataset.s === s)); };
  $('spd').appendChild(b);
});
$('play').onclick = toggle;
$('back').onclick = () => step(-1);
$('fwd').onclick = () => step(1);
$('prev').onclick = () => jumpEvent(-1);
$('next').onclick = () => jumpEvent(1);
$('skip').onclick = () => { skipGaps = !skipGaps; $('skip').classList.toggle('on', skipGaps); };
$('act').onclick = () => setActivity(!activityOnly);
function setActivity(on) {
  activityOnly = on;
  $('act').classList.toggle('on', on);
  if (on) {
    const wall = videoToWall(video.currentTime);
    if (!activity.find(r => wall >= r[0] && wall < r[1])) {
      const next = activity.find(r => r[0] > wall);
      seekWall(next ? next[0] : activity[activity.length - 1][0], false);
    }
  }
  draw();
}

let dragging = false;
function seekToX(x) { seekWall(fromX(Math.min(Math.max(x, 0), canvas.clientWidth)), !video.paused); }
canvas.addEventListener('pointerdown', e => {
  dragging = true;
  seekToX(e.offsetX);
  try { canvas.setPointerCapture(e.pointerId); } catch (error) { /* capture is a nicety, not a need */ }
});
canvas.addEventListener('pointermove', e => {
  if (dragging) seekToX(e.offsetX);
  const tip = $('tip'), t = fromX(e.offsetX), s = segmentAt(t);
  tip.style.display = 'block';
  tip.style.left = (e.clientX + 12) + 'px'; tip.style.top = (e.clientY - 34) + 'px';
  tip.textContent = `${fmtDay(t)} ${fmtClock(t)}${s ? (s.g ? ' · NO FOOTAGE' : ' · ' + s.f) : ''}`;
});
canvas.addEventListener('pointerup', () => { dragging = false; });
canvas.addEventListener('pointerleave', () => { $('tip').style.display = 'none'; });

document.addEventListener('keydown', e => {
  if (e.target.tagName === 'INPUT') return;
  if (e.code === 'Space') { e.preventDefault(); toggle(); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); step(e.shiftKey ? -60 : -1); }
  else if (e.key === 'ArrowRight') { e.preventDefault(); step(e.shiftKey ? 60 : 1); }
  else if (e.key === 'ArrowUp') { e.preventDefault(); jumpEvent(-1); }
  else if (e.key === 'ArrowDown') { e.preventDefault(); jumpEvent(1); }
  else if (e.key === '[') jumpEvent(-1);
  else if (e.key === ']') jumpEvent(1);
  else if (e.key === 'g') $('skip').click();
  else if (e.key === 'a' && !$('act').disabled) $('act').click();
  else if (e.key === 'Home') seekWall(WIN.start, false);
  else if (e.key === 'End') seekWall(WIN.end - 1, false);
});

video.addEventListener('play', () => { $('play').textContent = '⏸'; if (!raf) raf = requestAnimationFrame(tick); });
video.addEventListener('pause', () => { $('play').textContent = '▶'; draw(); });
video.addEventListener('seeked', draw);
video.addEventListener('timeupdate', draw);
video.addEventListener('error', () => {
  $('warn').style.display = 'block';
  $('warn').textContent = `This browser could not load ${DATA.video.src}. Try Safari, or run: python3 -m http.server in the ${DATA.dir} folder.`;
});
window.addEventListener('resize', draw);

// ── build the page ─────────────────────────────────────────────────────────
buildActivity();
if (DATA.notes && DATA.notes.length) {
  $('warn').style.display = 'block';
  $('warn').textContent = DATA.notes.join(' ');
}
if (!DATA.events.length) { $('act').disabled = true; $('act').title = DATA.events_hint || 'No events file — run detect_intrusion.py first'; }
$('range').innerHTML = `<b>${fmtDay(WIN.start)} ${fmtClock(WIN.start)}</b> → <b>${fmtDay(WIN.end)} ${fmtClock(WIN.end)}</b>` +
  ` · recorded ${fmtDur(DATA.recorded)} · ${DATA.gaps} gap${DATA.gaps === 1 ? '' : 's'} · ${DATA.events.length} events`;
if (DATA.events.length) {
  DATA.events.forEach((e, i) => {
    const row = document.createElement('div');
    row.className = 'ev'; row.dataset.i = i;
    row.innerHTML = `<div class="ico" style="color:${e.color}">${e.icon}</div><div>` +
      `<div class="t">${fmtDay(e.t).split(',')[0]} ${fmtClock(e.t)}</div>` +
      `<div class="k"><b style="color:${e.color}">${e.label}</b>${e.score ? ` · ${e.score.toFixed(0)}%` : ''}` +
      `${e.end > e.t + 1 ? ` · ${fmtDur(e.end - e.t)}` : ''}</div><div class="d">${e.detail || ''}</div></div>` +
      (e.thumb ? `<img class="thumb" src="${e.thumb}" alt="event thumbnail" loading="lazy">` : '');
    row.title = e.peak > e.t + 0.5 ? 'Open on the busiest or brightest second of the event' : '';
    row.onclick = () => { seekWall(e.peak, false); row.scrollIntoView({block: 'nearest', behavior: 'smooth'}); };
    $('evlist').appendChild(row);
  });
} else {
  $('evlist').innerHTML = DATA.events_hint
    ? `<div class="empty">${DATA.events_hint}</div>`
    : '<div class="empty">No events to show. Run <code>detect_intrusion.py --timelapse …</code> ' +
      'and pass its events file with <code>--events</code> to pin motion, sound and lighting events here.</div>';
}
video.addEventListener('loadedmetadata', () => {
  const drift = Math.abs(video.duration - DATA.video.duration);
  if (drift > Math.max(5, DATA.video.duration * 0.005)) {
    $('warn').style.display = 'block';
    $('warn').textContent = `The video reports ${fmtDur(video.duration)} but the index expects ${fmtDur(DATA.video.duration)} — rebuild with: session_player.py --force`;
  }
  // Browsers seek by asking for byte ranges; a server that ignores them leaves the video unseekable.
  const seekableTo = video.seekable.length ? video.seekable.end(video.seekable.length - 1) : 0;
  if (seekableTo < DATA.video.duration - 5) {
    $('warn').style.display = 'block';
    $('warn').textContent = `Only the first ${fmtDur(seekableTo)} of the video can be seeked here. ` +
      `Open the page by double-clicking it, or serve it with: session_player.py --serve`;
  }
  const first = DATA.events.find(e => ['person', 'movement', 'presence', 'motion', 'saturated', 'trigger'].includes(e.kind));
  if (first) {
    seekWall(first.t - 2, false);
  } else {
    // An overnight run legitimately starts on hours of near-black; open at
    // the first daylight instead of a black frame, and say so.
    const lit = (DATA.segments || []).find(s => !s.g && (s.dark ?? 0) < 0.5);
    if (lit && (lit.v || 0) > 1 && SEG.length && (SEG[0].dark ?? 0) >= 0.9) {
      seekWall(lit.ws, false);
      $('warn').style.display = 'block';
      $('warn').textContent = `Overnight footage is near-black — showing from first daylight at ` +
        `${fmtClock(lit.ws)}. Drag left to review the dark hours.`;
    } else {
      seekWall(WIN.start, false);
    }
  }
});
</script>
</body>
</html>
"""


def epoch(when):
    return when.timestamp()


def index_recordings(ffprobe, files, gap_threshold):
    """Ordered recordings and the holes between them.

    Returns (entries, holes): entry = {path, start, duration, wall, clock}; holes[i]
    is the wall-clock gap preceding entries[i + 1], or 0 when the files are
    contiguous (sub-threshold seams are ordinary rotation overhead and get no filler).

    `duration` is a file's own length and `wall` the wall-clock time it covers. They
    differ for a recording whose own time runs behind the clock on its frames — the
    recorder before it wrote real timestamps (scene_scan.clock_offsets, which also
    reads the offsets kept in `clock`; empty for a healthy file).
    """
    entries = []
    for path in files:
        start = start_time_of(path)
        _width, _height, duration = video_geometry(ffprobe, path)
        if start is None or duration <= 0:
            print(f"⚠️  Skipping {os.path.basename(path)}: no start time in its name, or unreadable")
            continue
        clock = clock_offsets(path, duration)
        entries.append({"path": os.path.abspath(path), "file": os.path.basename(path),
                        "start": start, "duration": duration,
                        "wall": on_the_clock([duration], clock)[0] if clock else duration, "clock": clock})
    if not entries:
        return [], []
    entries.sort(key=lambda entry: entry["start"])
    holes = []
    for previous, current in zip(entries, entries[1:]):
        hole = (current["start"] - (previous["start"] + timedelta(seconds=previous["wall"]))).total_seconds()
        holes.append(hole if hole >= gap_threshold else 0.0)
    return entries, holes


def on_wall_clock(timeline, entries):
    """The stitch timeline with every recording spread over the wall clock it really
    took. One whose own time fell behind the clock on its frames is cut at the frames
    that were read; each piece carries `w`, its length on the wall clock, beside `d`,
    its length in the video. Recordings from the current recorder are untouched."""
    clocks = {entry["file"]: entry["clock"] for entry in entries if entry["clock"]}
    spread = []
    for segment in timeline:
        points = clocks.get(segment.get("f"))
        if not points:
            spread.append(segment)
            continue
        cuts = sorted({0.0, segment["d"], *(min(max(t, 0.0), segment["d"]) for t, _ahead in points)})
        for start, end in zip(cuts, cuts[1:]):
            wall_start, wall_end = on_the_clock([start, end], points)
            spread.append(dict(segment, ws=segment["ws"] + wall_start, v=segment["v"] + start,
                               d=end - start, w=wall_end - wall_start, fw=segment["ws"]))
    return spread


def stream_params(ffprobe, path):
    """What a filler clip must match to sit beside the recordings in a lossless stitch:
    geometry, the video time base, the audio layout, and the codec."""
    width, height, _duration = video_geometry(ffprobe, path)
    timescale, rate, channels = 600, 44100, 1
    codec, has_audio = "h264", False
    for stream in ffprobe_json(ffprobe, path, "-show_streams").get("streams", []):
        base = str(stream.get("time_base", ""))
        if stream.get("codec_type") == "video":
            if "/" in base:
                timescale = int(base.split("/")[1])
            codec = str(stream.get("codec_name") or codec)
        elif stream.get("codec_type") == "audio":
            has_audio = True
            rate, channels = int(stream.get("sample_rate", rate)), int(stream.get("channels", channels))
    return width, height, timescale, rate, channels, codec, has_audio


def make_filler(ffmpeg, path, seconds, params):
    """Black and silence, exactly `seconds` long, framed in red: "no footage"."""
    width, height, timescale, rate, channels, codec, has_audio = params
    border = max(6, round(width * 0.014))
    base = [ffmpeg, "-v", "error", "-y",
            "-f", "lavfi", "-i", f"color=c=black:s={width}x{height}:r=1"]
    if has_audio:
        layout = "mono" if channels == 1 else "stereo"
        base += ["-f", "lavfi", "-i", f"anullsrc=channel_layout={layout}:sample_rate={rate}"]
    base += ["-t", f"{seconds:.3f}"]
    # No B-frames and the recordings' time base: the concat demuxer takes packets in
    # stored order and rescales by time base, so a filler that differs scrambles the
    # timeline. The filler's codec matches the recordings' too — the concat demuxer
    # wants one codec per stream even when it re-encodes.
    if codec == "hevc":
        vcodec = ["-c:v", "libx265", "-tag:v", "hvc1", "-preset", "veryfast", "-crf", "28"]
    else:
        vcodec = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18"]
    tail = vcodec + ["-pix_fmt", "yuv420p", "-bf", "0", "-video_track_timescale", str(timescale)]
    if has_audio:
        tail += ["-c:a", "aac", "-ar", str(rate), "-ac", str(channels), "-b:a", "128k"]
    tail.append(path)
    marked = base + ["-vf", f"drawbox=x=0:y=0:w=iw:h=ih:color=0xDC2626:t={border}"] + tail
    result = subprocess.run(marked, capture_output=True, timeout=600)
    if result.returncode != 0:                       # a build without drawbox: plain black
        result = subprocess.run(base + tail, capture_output=True, timeout=600)
    if result.returncode != 0:
        raise RuntimeError(result.stderr.decode("utf-8", "replace").strip()[-400:] or "filler failed")


def stitch(ffmpeg, ffprobe, entries, holes, work_dir, out_path, quality, proxy_width):
    """Join recordings and fillers into one file. Returns the timeline and the video's duration."""
    params = stream_params(ffprobe, entries[0]["path"])
    pieces, timeline, cursor = [], [], 0.0
    for index, entry in enumerate(entries):
        if index > 0 and holes[index - 1] > 0:
            filler = os.path.join(work_dir, f"gap_{index:03d}.mov")
            make_filler(ffmpeg, filler, holes[index - 1], params)
            pieces.append(filler)
            previous = entries[index - 1]["start"] + timedelta(seconds=entries[index - 1]["wall"])
            timeline.append({"ws": epoch(previous), "d": holes[index - 1], "v": cursor, "g": True})
            cursor += holes[index - 1]
        pieces.append(entry["path"])
        timeline.append({"ws": epoch(entry["start"]), "d": entry["duration"], "v": cursor, "g": False,
                         "f": entry["file"]})
        cursor += entry["duration"]

    listing = os.path.join(work_dir, "concat.txt")
    with open(listing, "w") as handle:
        for piece in pieces:
            handle.write(f"file '{piece}'\n")

    cmd = [ffmpeg, "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", listing]
    # Build to a temp name and move into place only on success: with +faststart
    # the output has no moov atom until ffmpeg's final remux pass, and a proxy
    # served mid-build is exactly the "black video" the browser shows.
    # The temp name keeps an .mp4 extension — ffmpeg picks the muxer from the
    # extension and refuses an unknown one like ".building".
    tmp_path = out_path + ".building.mp4"
    if quality == "original":
        cmd += ["-c", "copy", tmp_path]
    else:
        # passthrough keeps the recordings' ~1 fps timing; ffmpeg's default would
        # repeat frames to fill the 15/30 fps rate the container advertises.
        cmd += ["-vf", f"scale={proxy_width}:-2:flags=area", "-fps_mode", "passthrough",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", str(PROXY_CRF), "-g", "1", "-bf", "0",
                "-pix_fmt", "yuv420p", "-movflags", "+faststart"]
        if params[6]:                               # a session recorded without a mic has no audio
            cmd += ["-c:a", "aac", "-b:a", "32k", "-ac", str(min(params[4], 2))]
        cmd.append(tmp_path)
    print(f"   stitching {len(pieces)} pieces → {os.path.basename(out_path)} …", flush=True)
    result = subprocess.run(cmd, capture_output=True, timeout=6 * 3600)
    if result.returncode != 0:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise RuntimeError(result.stderr.decode("utf-8", "replace").strip()[-400:] or "stitch failed")
    os.replace(tmp_path, out_path)                  # atomic: the served file is always whole
    return timeline, cursor


def signature(entries, holes, quality, proxy_width):
    digest = hashlib.sha1()
    for entry in entries:
        digest.update(f"{entry['file']}|{os.path.getsize(entry['path'])}|{entry['duration']:.3f}\n".encode())
    digest.update((f"|{quality}|{proxy_width}|" + "/".join(f"{hole:.3f}" for hole in holes)).encode())
    return digest.hexdigest()


def load_events(path, window):
    """Events from detect_intrusion.py's events file, pinned to the run's window."""
    if not path or not os.path.exists(path):
        return [], {}
    try:
        data = json.load(open(path))
    except (OSError, json.JSONDecodeError):
        return [], {}
    darkness = {rec["file"]: rec.get("dark_fraction", 0.0) for rec in data.get("recordings", [])}
    events = []
    for event in data.get("events", []):
        style = EVENT_STYLES.get(event.get("kind"))
        if not style:
            continue
        try:
            start = datetime.fromisoformat(event["start"])
            end = datetime.fromisoformat(event.get("end") or event["start"])
        except (KeyError, TypeError, ValueError):
            continue
        if not window[0] - timedelta(seconds=5) <= start <= window[1] + timedelta(seconds=5):
            continue
        icon, color, label = style
        events.append({"t": start.timestamp(), "end": end.timestamp(), "kind": event["kind"], "icon": icon,
                       "color": color, "label": label, "score": event.get("score") or 0,
                       "peak": (datetime.fromisoformat(event["peak"]).timestamp() if event.get("peak")
                                else start.timestamp()),
                       "detail": (event.get("detail") or "").replace(" of frame", ""),
                       "file": event.get("file", "")})
    events.sort(key=lambda event: (event["t"], event["end"]))
    return events, darkness


# ── armed sessions of the Mac GUI app (SecurityRobotMac) ─────────────────────

def app_segment_start(path):
    """The wall-clock start in a rec-YYYYMMDD-HHMMSS.mov name, or None."""
    match = re.match(r"^rec-(\d{8}-\d{6})\.mov$", os.path.basename(path))
    if not match:
        return None
    try:
        return datetime.strptime(match.group(1), "%Y%m%d-%H%M%S")
    except ValueError:
        return None


def app_session_mode(session_dir):
    """The armed session's recording mode from the manifest header — 'events',
    'continuous' or 'monitor' — or None when there is no readable manifest."""
    try:
        with open(os.path.join(session_dir, "manifest.jsonl")) as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                match = re.search(r"mode=(\S+)", str(json.loads(line).get("info")))
                return match.group(1) if match else None
    except (OSError, json.JSONDecodeError):
        pass
    return None


def app_entry(ffprobe, path):
    """One rec-*.mov segment of an armed session as a run entry, or None.

    The start time comes from the signed sidecar the app writes beside every sealed
    segment (`startWallClock`, unix seconds) — the same source the app's own
    Recordings browser trusts. A segment without a sidecar is a crash leftover: it
    counts only when it is not being written right now, is timed from its name, and
    is flagged unsigned."""
    _width, _height, duration = video_geometry(ffprobe, path)
    if duration <= 0:
        return None
    start, signed = None, False
    try:
        with open(path + ".sig.json") as handle:
            start = datetime.fromtimestamp(json.load(handle)["record"]["startWallClock"])
            signed = True
    except (OSError, json.JSONDecodeError, KeyError, TypeError, ValueError, OverflowError):
        pass
    if not signed:
        try:
            age = datetime.now().timestamp() - os.stat(path).st_mtime
        except OSError:
            return None
        if age < RECENT_WRITE_GRACE:
            return None                       # an armed session is writing this one right now
        start = app_segment_start(path)
        if start is None:
            return None
    has_audio = any(stream.get("codec_type") == "audio"
                    for stream in ffprobe_json(ffprobe, path, "-show_streams").get("streams", []))
    return {"path": os.path.abspath(path), "file": os.path.basename(path), "start": start,
            "duration": duration, "wall": duration, "clock": None, "signed": signed,
            "has_audio": has_audio}


def load_app_sessions(ffprobe, root, gap_threshold):
    """Every armed session of the Mac GUI app under `root`, oldest last: each
    {name, session_dir, root, mode, unsigned, entries, holes}.

    One armed period is one run — a session folder is never split by --run-gap,
    whatever sleeps and wakes happened inside it. Segments with no sidecar that were
    modified recently are skipped as still being written (an armed session's open
    segment); they join the player once sealed, on a later rebuild."""
    sessions = []
    for path in sorted(glob.glob(os.path.join(root, "session-*"))):
        name = os.path.basename(path)
        if not os.path.isdir(path) or not name.startswith("session-"):
            continue
        suffix = name[len("session-"):]
        if not APP_SESSION_RE.match(suffix):
            continue
        mode = app_session_mode(path)
        if mode == "monitor":
            print(f"   ⏸  {name}: monitor mode records nothing — skipped")
            continue
        entries, unsigned, open_segments = [], 0, 0
        for segment in sorted(glob.glob(os.path.join(path, "rec-*.mov"))):
            entry = app_entry(ffprobe, segment)
            if entry is None:
                open_segments += 1
                continue
            if not entry["signed"]:
                unsigned += 1
            entries.append(entry)
        if not entries:
            print(f"   ⚠️  {name}: no sealed segment yet — skipped")
            continue
        if len({entry["has_audio"] for entry in entries}) > 1:
            print(f"   ⚠️  {name}: some segments have audio and some do not — the stitch "
                  f"needs one layout, so this session is skipped")
            continue
        entries.sort(key=lambda entry: entry["start"])
        holes = []
        for previous, current in zip(entries, entries[1:]):
            hole = (current["start"] - (previous["start"] + timedelta(seconds=previous["wall"]))).total_seconds()
            holes.append(hole if hole >= gap_threshold else 0.0)
        note = f" ({open_segments} still being written — they join on a later rebuild)" if open_segments else ""
        print(f"   🔒 {name}: {len(entries)} segment(s), mode {mode or 'unknown'}{note}")
        sessions.append({"name": "session-" + suffix, "session_dir": path, "root": root,
                         "mode": mode or "", "unsigned": unsigned, "entries": entries, "holes": holes})
    return sessions


def load_app_events(session_dir, record_root, window, thumbs_dir):
    """A session's own event log (events.jsonl), pinned to the run's window.

    The app records person/motion/sound events while armed, each with a JPEG
    thumbnail under the session's thumbnails/ folder, referenced by a path relative
    to the Recordings root. Thumbnails are copied into the run folder — a derived
    copy; nothing is written into the session folder itself, which the app treats
    as tampering."""
    events = []
    try:
        with open(os.path.join(session_dir, "events.jsonl")) as handle:
            lines = handle.read().splitlines()
    except OSError:
        return events
    os.makedirs(thumbs_dir, exist_ok=True)
    abs_root, real_root = os.path.abspath(record_root), os.path.realpath(record_root)
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            raw = json.loads(line)
        except json.JSONDecodeError:
            continue
        style = EVENT_STYLES.get(raw.get("kind"))
        if not style:
            continue
        try:
            when = float(raw["timestamp"])
            moment = datetime.fromtimestamp(when)
        except (KeyError, TypeError, ValueError, OverflowError, OSError):
            continue
        if not window[0] - timedelta(seconds=5) <= moment <= window[1] + timedelta(seconds=5):
            continue
        icon, color, label = style
        kind = raw["kind"]
        score, detail = 0.0, ""
        if kind == "person":
            score = float(raw.get("score") or 0.0) * 100.0     # a confidence in 0–1, shown as %
        elif kind == "motion":
            score = float(raw.get("score") or 0.0)             # already changed-pixels %
        elif kind == "sound":
            detail = f"{float(raw.get('score') or 0.0):+.0f} dB"
        thumb = ""
        reference = raw.get("thumbnail")
        if reference:
            joined = os.path.join(record_root, str(reference))
            # The reference must stay inside the Recordings root: lexically (a ".." in
            # the path) or resolved (a symlink planted inside the root).
            inside = (os.path.abspath(joined).startswith(abs_root + os.sep)
                      or os.path.realpath(joined).startswith(real_root + os.sep))
            if inside and os.path.isfile(joined):
                target = os.path.join(thumbs_dir, os.path.basename(joined))
                if not os.path.exists(target):
                    try:
                        shutil.copyfile(joined, target)
                    except OSError:
                        target = None
                thumb = f"thumbs/{os.path.basename(joined)}" if target else ""
        events.append({"t": when, "end": when, "kind": kind, "icon": icon, "color": color,
                       "label": label, "score": score, "peak": when, "detail": detail,
                       "file": str(raw.get("segment") or ""), "thumb": thumb})
    events.sort(key=lambda event: (event["t"], event["end"]))
    return events


class RangeHandler(http.server.SimpleHTTPRequestHandler):
    """Static files that answer Range requests. Browsers seek video by asking
    for byte ranges; the stock handler ignores Range, and the browser then
    reports the video as unseekable."""

    def send_head(self):
        path = self.translate_path(self.path)
        if os.path.isdir(path):
            return super().send_head()
        try:
            handle = open(path, "rb")
            size = os.fstat(handle.fileno()).st_size
        except OSError:
            self.send_error(404, "File not found")
            return None
        start, end, partial = 0, size - 1, False
        request = re.match(r"bytes=(\d*)-(\d*)$", self.headers.get("Range") or "")
        if request and (request.group(1) or request.group(2)):
            if request.group(1):
                start = int(request.group(1))
                end = int(request.group(2)) if request.group(2) else size - 1
            else:
                start = max(size - int(request.group(2)), 0)      # "last N bytes"
            end = min(end, size - 1)
            if start > end or start >= size:
                handle.close()
                self.send_error(416, "Requested range not satisfiable")
                return None
            partial = True
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type", self.guess_type(path))
        self.send_header("Accept-Ranges", "bytes")
        if partial:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Last-Modified", self.date_time_string(os.fstat(handle.fileno()).st_mtime))
        self.end_headers()
        self.range = (start, end)
        return handle

    def copyfile(self, source, outputfile):
        start, end = getattr(self, "range", (0, None))
        source.seek(start)
        remaining = None if end is None else end - start + 1
        while remaining is None or remaining > 0:
            chunk = source.read(1 << 16 if remaining is None else min(1 << 16, remaining))
            if not chunk:
                break
            outputfile.write(chunk)
            if remaining is not None:
                remaining -= len(chunk)

    def log_message(self, *args):
        pass                                              # keep the terminal quiet

    # ── viewer actions: derived-run deletion ("Delete…") and reconsolidation ("🔄 …") ──
    # Only a page served by this server can post here (a file:// page cannot reach a
    # same-origin POST), the body must be application/json (a plain form post from
    # a foreign page cannot be), and — for deletion — the name must be a folder this
    # tool wrote, so the recordings themselves are never reachable here.
    allow_delete = False
    allow_rebuild = False

    def do_POST(self):
        if self.path == "/delete" and not self.allow_delete \
                or self.path == "/reconsolidate" and not self.allow_rebuild:
            self.send_error(404, "Only /delete and /reconsolidate are posted")
            return
        if self.path not in ("/delete", "/reconsolidate"):
            self.send_error(404, "Only /delete and /reconsolidate are posted")
            return
        if (self.headers.get("Content-Type") or "").split(";")[0].strip().lower() != "application/json":
            self.send_error(415, "POST application/json")
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            payload = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, json.JSONDecodeError):
            self.reply_json(400, {"error": "body must be JSON"})
            return
        if self.path == "/reconsolidate":
            self.reconsolidate(payload)
        else:
            self.delete_run(payload)

    def delete_run(self, payload):
        run = payload.get("run") if isinstance(payload, dict) else None
        root = os.path.realpath(self.directory)
        target = os.path.realpath(os.path.join(root, run or ""))
        if not isinstance(run, str) or not RUN_NAME_RE.match(run):
            self.reply_json(400, {"error": "that is not a run folder name"})
        elif target == root or not target.startswith(root + os.sep):
            self.reply_json(400, {"error": "outside the playback folder"})
        elif not os.path.isdir(target) or not os.path.exists(os.path.join(target, "session.json")):
            self.reply_json(404, {"error": "no such derived run — a run folder holds session.json"})
        elif not _rebuild_lock.acquire(blocking=False):
            self.reply_json(409, {"error": "a reconsolidation is running — try again once it finishes"})
        else:
            try:
                size = folder_size(target)
                shutil.rmtree(target)
                remaining = [info for info in INDEX_RUNS if info["folder"] != run]
                if remaining:
                    build_index(remaining, root)          # the page loses the card too
                print(f"   🗑  deleted derived run {run} — {size / 1e9:.2f} GB freed (recordings untouched)")
                self.reply_json(200, {"ok": True, "freed": size})
            finally:
                _rebuild_lock.release()

    def reconsolidate(self, payload):
        days = payload.get("days", 2) if isinstance(payload, dict) else 2
        if isinstance(days, bool) or not isinstance(days, int) or not 1 <= days <= 7:
            self.reply_json(400, {"error": "days must be a whole number from 1 to 7"})
            return
        if not SERVE_STATE.get("args"):
            self.reply_json(500, {"error": "no build state — restart the viewer server"})
            return
        if not _rebuild_lock.acquire(blocking=False):
            self.reply_json(409, {"error": "a reconsolidation is already running"})
            return
        try:
            print(f"\n   🔄 reconsolidating the last {days} day(s), asked from the viewer")
            _page, players = consolidate(SERVE_STATE["args"], SERVE_STATE["ffmpeg"],
                                         SERVE_STATE["ffprobe"], SERVE_STATE["out_dir"], days=days)
            self.reply_json(200, {"ok": True, "days": days, "runs": len(players)})
        except (Exception, SystemExit) as error:
            self.reply_json(500, {"error": str(error) or error.__class__.__name__})
        finally:
            _rebuild_lock.release()

    def reply_json(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def fmt_span(seconds):
    seconds = int(round(seconds))
    hours, rest = divmod(seconds, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return f"{hours} h {minutes:02d} min"
    return f"{minutes} min {secs:02d} s" if minutes else f"{secs} s"


def split_runs(entries, holes, run_gap):
    """[(entries, holes)] per run, in time order. A run ends where the next recording
    starts more than `run_gap` seconds after the previous one ended, so a folder
    holding several nights gets one player per night, not one video with a
    twelve-hour black hole in it."""
    runs, current, current_holes = [], [], []
    for index, entry in enumerate(entries):
        if current:
            previous = entries[index - 1]
            gap = (entry["start"] - (previous["start"] + timedelta(seconds=previous["wall"]))).total_seconds()
            if gap > run_gap:
                runs.append((current, current_holes))
                current, current_holes = [], []
            else:
                current_holes.append(holes[index - 1])
        current.append(entry)
    if current:
        runs.append((current, current_holes))
    return runs


def journal_sessions(files):
    """Armed-session windows (session_start → stop) from the days' events.jsonl
    journals. All days merge into ONE time-ordered stream first — a session
    that crosses midnight has its stop in the next day's journal. An open
    session (start without stop yet) comes back with end=None. Days without
    journals simply contribute nothing."""
    events, seen = [], set()
    for f in files:
        d = os.path.dirname(f)
        if d in seen:
            continue
        seen.add(d)
        j = os.path.join(d, "events.jsonl")
        if not os.path.exists(j):
            continue
        for line in open(j, encoding="utf-8"):
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                continue
            ts, ev = e.get("ts"), e.get("event")
            if not ts or ev not in ("session_start", "stop"):
                continue
            try:
                t = datetime.fromisoformat(ts)
            except ValueError:
                m = re.match(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})", ts)
                if not m:
                    continue
                t = datetime.fromisoformat(m.group(1))   # 3.9 can't parse "-0800"; use local naive
            events.append((t, ev))
    events.sort(key=lambda p: p[0])
    windows = []
    start = None
    for t, ev in events:
        if ev == "session_start":
            if start is None:
                start = t
        elif start is not None:
            if t >= start:
                windows.append((start, t))
            start = None
    if start is not None:
        windows.append((start, None))
    windows.sort(key=lambda w: w[0])
    return windows


def _pair_holes(entries):
    """Gaps between consecutive entries inside one group (same semantics as
    split_runs' holes: seconds from the previous end to the next start)."""
    holes = []
    for prev, nxt in zip(entries, entries[1:]):
        holes.append((nxt["start"] - (prev["start"] + timedelta(seconds=prev["wall"]))).total_seconds())
    return holes


def split_runs_by_journal(entries, windows):
    """One armed period = one run (the journal knows session boundaries the
    file-gap heuristic can't see — a re-arm 8 s after the previous session's
    last segment used to merge into a 10-hour mega-player). Entries outside
    every window fall back to gap-splitting among themselves."""
    buckets, loose = [], []
    for e in entries:
        s = e["start"]
        candidates = [(abs((a - s).total_seconds()), a, b) for a, b in windows
                      if a - timedelta(seconds=90) <= s and (b is None or s <= b + timedelta(seconds=90))]
        if not candidates:
            loose.append(e)
            continue
        candidates.sort(key=lambda c: c[0])
        hit = (candidates[0][1], candidates[0][2])
        if not buckets or buckets[-1][0] != hit:
            buckets.append([hit, []])
        buckets[-1][1].append(e)
    runs = []
    for (a, b), group in buckets:
        group.sort(key=lambda e: e["start"])
        runs.append((group, _pair_holes(group)))
    if loose:
        runs.extend(split_runs(loose, _pair_holes(loose), DEFAULT_RUN_GAP))
    runs.sort(key=lambda r: r[0][0]["start"])
    return runs


def build_run(ffmpeg, ffprobe, entries, holes, run_dir, args, source="recorder", app=None):
    """One run: its video (reused when its recordings are unchanged), its timeline and
    its page. Returns (the page's path, a summary for the viewer)."""
    os.makedirs(run_dir, exist_ok=True)
    work_dir = os.path.join(run_dir, ".build")
    window = (entries[0]["start"], entries[-1]["start"] + timedelta(seconds=entries[-1]["wall"]))
    recorded = sum(entry["wall"] for entry in entries)
    print(f"\n   run: {len(entries)} recordings, {fmt_span(recorded)} of footage, "
          f"{window[0]:%b %d %H:%M} → {window[1]:%b %d %H:%M}")
    print(f"        {sum(1 for hole in holes if hole)} gap(s) of {fmt_span(sum(holes))} "
          f"≥ {args.gap_threshold:g} s will be marked as no footage")

    state_path = os.path.join(run_dir, "session.json")
    wanted = signature(entries, holes, args.quality, args.proxy_width)
    video_name = "session.mov" if args.quality == "original" else "session.mp4"
    video_path = os.path.join(run_dir, video_name)
    state = {}
    if os.path.exists(state_path):
        try:
            state = json.load(open(state_path))
        except (OSError, json.JSONDecodeError):
            state = {}
    video_ok = False
    if not args.force and state.get("signature") == wanted and os.path.exists(video_path) \
            and state.get("video") == video_name:
        # Integrity, not just existence: a proxy killed mid-build (or mid-faststart)
        # has no moov atom and the browser shows it as a black player. Probe it.
        probe = ffprobe_json(ffprobe, video_path, "-show_format")
        video_ok = float(probe.get("format", {}).get("duration") or 0) > 0
        if not video_ok:
            print(f"        existing {video_name} is unreadable (incomplete build?) — rebuilding")
    if video_ok:
        timeline, expected = state["segments"], state["video_duration"]
        print(f"        video unchanged — reusing {video_name}")
    else:
        os.makedirs(work_dir, exist_ok=True)
        timeline, expected = stitch(ffmpeg, ffprobe, entries, holes, work_dir, video_path,
                                    args.quality, args.proxy_width)
        _width, _height, built = video_geometry(ffprobe, video_path)
        if abs(built - expected) > max(5.0, expected * 0.005):
            print(f"⚠️  The stitched video is {fmt_span(built)} long but the index expects {fmt_span(expected)} — "
                  f"check it before relying on the bar's times")
        for stale in os.listdir(work_dir):
            os.remove(os.path.join(work_dir, stale))
    if os.path.isdir(work_dir) and not os.listdir(work_dir):
        os.rmdir(work_dir)

    stitched = timeline                           # as the video was built, kept for the next run
    timeline = on_wall_clock(timeline, entries)
    if app:                                       # an armed app session brings its own events
        events = load_app_events(app["session_dir"], app["root"], window,
                                 os.path.join(run_dir, "thumbs"))
        darkness = {}
        events_from, empty_note = "the app's event log", " (none recorded while armed)"
    else:
        events, darkness = load_events(args.events, window)
        events_from, empty_note = args.events, (" (no events file — run detect_intrusion.py first)"
                                                if not os.path.exists(args.events)
                                                else " (none fall inside this run's time range)")
    for segment in timeline:
        if not segment["g"]:
            segment["dark"] = darkness.get(segment["f"], 0.0)
    drifted = [entry for entry in entries if entry["clock"]]
    if drifted:
        print(f"        🕐 {', '.join(entry['file'] for entry in drifted)}: recorded by an earlier recorder, "
              f"whose timeline runs behind the wall clock — the bar follows the clock on its frames")
    notes = [f"{entry['file']} was recorded by an earlier recorder whose own timeline runs up to "
             f"{entry['clock'][-1][1] / 60:.0f} min behind the wall clock; the bar follows the clock "
             f"on its frames." for entry in drifted]
    if app and app["unsigned"]:
        notes.append(f"{app['unsigned']} segment(s) here have no signed sidecar — a crash leftover, "
                     f"timed from their names; the app's Verify tab flags them.")
    data = {
        "window": {"start": epoch(window[0]), "end": epoch(window[1])},
        "recorded": recorded,
        "gaps": sum(1 for segment in timeline if segment["g"]),
        "video": {"src": video_name, "duration": expected},
        "dir": os.path.relpath(run_dir),
        "pad": EVENT_PADDING,
        "segments": timeline,
        "events": events,
        "events_hint": ("" if events else "The session recorded no events while armed.") if app else "",
        "notes": notes,
    }
    json.dump({"signature": wanted, "video": video_name, "video_duration": expected, "segments": stitched},
              open(state_path, "w"), indent=1)

    title = f"{window[0]:%b %d %H:%M} → {window[1]:%b %d %H:%M}"
    page = (PLAYER_HTML.replace("__TITLE__", title).replace("__VIDEO__", video_name)
            .replace("__DATA__", json.dumps(data).replace("</", "<\\/")))
    html_path = os.path.join(run_dir, "session_player.html")
    with open(html_path, "w") as handle:
        handle.write(page)

    size = os.path.getsize(video_path)
    print(f"        video : {os.path.relpath(video_path)}  ({size / 1e9:.2f} GB, {fmt_span(expected)})")
    note = "" if events else empty_note
    print(f"        events: {len(events)} pinned from {events_from}{note}")

    counts = {}
    for event in events:
        entry = counts.setdefault(event["kind"], {"n": 0, "icon": event["icon"],
                                                  "color": event["color"], "label": event["label"]})
        entry["n"] += 1
    info = {"folder": os.path.basename(run_dir),
            "start": epoch(window[0]), "end": epoch(window[1]),
            "recorded": recorded, "recordings": len(entries),
            "video": video_name,
            "video_ok": os.path.exists(video_path) and float(ffprobe_json(ffprobe, video_path, "-show_format").get("format", {}).get("duration") or 0) > 0,
            "gaps": sum(1 for segment in timeline if segment["g"]),
            "gap_seconds": sum(segment["d"] for segment in timeline if segment["g"]),
            "events": len(events),
            "kinds": [counts[kind] for kind in sorted(counts, key=lambda k: -counts[k]["n"])],
            "dark": max((segment.get("dark", 0.0) for segment in timeline if not segment["g"]), default=0.0),
            "size": folder_size(run_dir),
            "player": f"{os.path.basename(run_dir)}/session_player.html",
            "source": source}
    if app:
        info["mode"] = app["mode"]
        if app["unsigned"]:
            info["unsigned"] = app["unsigned"]
    return html_path, info


INDEX_RUNS = []                # the viewer's most recent summaries, so /delete can rewrite its page
SERVE_STATE = {}               # args/ffmpeg/ffprobe/out_dir, so /reconsolidate can rebuild in-process
_rebuild_lock = threading.Lock()   # one build at a time — /delete also waits out a running rebuild


def folder_size(path):
    """Bytes of everything under `path`."""
    total = 0
    for base, _dirs, names in os.walk(path):
        for name in names:
            try:
                total += os.lstat(os.path.join(base, name)).st_size
            except OSError:
                pass
    return total


def prune_runs(out_dir, days, now=None):
    """Derived runs older than `days` are deleted, reclaiming their disk.

    Only folders this tool wrote — named by start time and holding session.json —
    are touched; the recordings themselves are never removed. Returns (n, bytes)."""
    if days <= 0:
        return 0, 0
    cutoff = (now or datetime.now()) - timedelta(days=days)
    pruned, freed = 0, 0
    for name in os.listdir(out_dir):
        path = os.path.join(out_dir, name)
        if not RUN_NAME_RE.match(name) or not os.path.isdir(path):
            continue
        if not os.path.exists(os.path.join(path, "session.json")):
            continue
        try:
            start = datetime.strptime(name[len("session-"):] if name.startswith("session-") else name,
                                      "%Y-%m-%d_%H-%M-%S")
        except ValueError:
            continue
        if start >= cutoff:
            continue
        size = folder_size(path)
        shutil.rmtree(path)
        pruned += 1
        freed += size
    return pruned, freed


INDEX_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Recording Viewer</title>
<style>
:root{--bg:#0b0e17;--surf:#12172a;--surf2:#1a2138;--border:#2a3352;--text:#e6e9f2;--dim:#8b93ab;--accent:#4f7cff;--danger:#ef4444}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:14px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
header{padding:18px 22px 10px}
h1{margin:0;font-size:19px}
.sub{color:var(--dim);font-size:12.5px;margin-top:4px}
.sub a{color:var(--accent);text-decoration:none}
.sub a:hover{text-decoration:underline}
#hint{display:none;margin:10px 22px 0;padding:9px 12px;border-radius:8px;background:rgba(245,158,11,.12);color:#fcd34d;font-size:12.5px}
#hint code{background:var(--surf2);padding:1px 5px;border-radius:4px}
main{padding:14px 22px 12px;display:grid;gap:14px;grid-template-columns:repeat(auto-fill,minmax(340px,1fr))}
.card{background:var(--surf);border:1px solid var(--border);border-radius:12px;padding:14px 16px}
.when{font-size:13.5px;font-weight:600}
.stat{color:var(--dim);font-size:12px;margin-top:5px}
.stat b{color:var(--text);font-weight:600}
.chips{display:flex;flex-wrap:wrap;gap:5px;margin-top:9px}
.chip{font-size:11.5px;background:var(--surf2);border-radius:6px;padding:2px 7px;color:var(--dim)}
.chip .n{color:var(--text);font-weight:600}
.foot{display:flex;align-items:center;gap:8px;margin-top:12px}
.foot .size{color:var(--dim);font-size:12px;margin-right:auto}
a.btn,button{font-size:12.5px;border-radius:7px;padding:6px 11px;border:1px solid var(--border);background:transparent;color:var(--text);cursor:pointer;text-decoration:none}
a.btn:hover,button:hover{border-color:var(--accent)}
button.del:hover{border-color:var(--danger);color:var(--danger)}
footer{padding:0 22px 26px;color:var(--dim);font-size:11.5px;max-width:70em}
</style>
</head>
<body>
<header>
  <h1>🎬 Recording Viewer</h1>
  <div class="sub" id="sub"></div>
  <div style="margin-top:9px"><button id="recon" style="display:none" onclick="reconsolidate()">🔄 Reconsolidate yesterday + today</button></div>
</header>
<div id="hint">Videos scrub only through the local server on this Mac. Start it with <code>.venv/bin/python session_player.py --serve</code> — or install it once with <code>install_view_server.sh</code>, and this page will just work.</div>
<main id="cards"></main>
<footer>Only the copies in night_playback/ can be deleted here — the recordings they were built from, in this folder or in the app's Application Support sessions, are never touched.</footer>
<script>
const DATA = __DATA__;
const $ = id => document.getElementById(id);
const fmtDur = s => { s = Math.round(s); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return d ? `${d} d ${h} h` : h ? `${h} h ${m} min` : m ? `${m} min` : `${s} s`; };
const fmtSize = b => b >= 1e9 ? (b / 1e9).toFixed(2) + ' GB' : (b / 1e6).toFixed(0) + ' MB';
const fmtClock = t => new Date(t * 1000).toLocaleTimeString('en-GB', {hour12: false});
const fmtDay = t => new Date(t * 1000).toLocaleDateString('en-US', {weekday: 'short', month: 'short', day: 'numeric'});
let SERVED = location.protocol.startsWith('http');
let BASE = '';

async function probe() {                       // a file:// page: is the server up to scrub against?
  if (!SERVED) {
    try {
      const reply = await fetch(`http://127.0.0.1:${DATA.port}/index.html`, {method: 'HEAD', mode: 'no-cors'});
      SERVED = true; BASE = `http://127.0.0.1:${DATA.port}`;
    } catch (e) {}
  }
  render();
}

function render() {
  const reports = Object.entries(DATA.reports).map(([name, href]) =>
    `<a href="${href}">${name === 'intrusion' ? '🛡️ events report' : '🗺️ coverage report'}</a>`).join(' · ');
  $('sub').innerHTML = `updated ${DATA.generated.replace('T', ' · ')} · ${DATA.runs.length} run${DATA.runs.length === 1 ? '' : 's'} · ${fmtSize(DATA.total)} of derived video${reports ? ' · ' + reports : ''}`;
  $('hint').style.display = SERVED ? 'none' : 'block';
  $('recon').style.display = SERVED ? 'inline-block' : 'none';
  $('cards').innerHTML = DATA.runs.map(runCard).join('');
}

function runCard(run) {
  const chips = [run.dark >= 0.5 ? `<span class="chip" title="share of frames too dark to see">🌑 <span class="n">${Math.round(run.dark * 100)}%</span></span>` : '',
                 ...run.kinds.slice(0, 6).map(k => `<span class="chip" title="${k.label}">${k.icon}<span class="n">${k.n}</span></span>`)].join('');
  const gaps = run.gaps ? ` · <b style="color:var(--danger)">${run.gaps} gap${run.gaps === 1 ? '' : 's'} (${fmtDur(run.gap_seconds)})</b>` : '';
  const del = SERVED ? `<button class="del" onclick="deleteRun('${run.folder}', ${run.size})">Delete…</button>` : '';
  const app = run.source === 'app';
  const badge = run.video_ok === false
    ? `<div class="stat" style="color:#fbbf24">⏳ video is being rebuilt — open the player in a few minutes</div>`
    : app
    ? `<div class="stat" style="color:#fbbf24">🔒 armed session of the SecurityRobotMac app${run.mode === 'events' ? ' — event clips, camera on only at triggers' : run.mode === 'continuous' ? ' — continuous recording' : ''}</div>`
    : '';
  const unsigned = run.unsigned
    ? `<div class="stat">⚠️ <b>${run.unsigned}</b> unsigned segment${run.unsigned === 1 ? '' : 's'} — crash leftovers, flagged by the app's Verify tab</div>`
    : '';
  const noun = app ? 'segment' : 'recording';
  return `<div class="card" id="card-${run.folder}">
    ${badge}
    <div class="when">${fmtDay(run.start)} ${fmtClock(run.start)} → ${fmtDay(run.end)} ${fmtClock(run.end)}</div>
    <div class="stat"><b>${run.recordings}</b> ${noun}${run.recordings === 1 ? '' : 's'} · <b>${fmtDur(run.recorded)}</b> recorded${gaps} · ${run.events} event${run.events === 1 ? '' : 's'}</div>
    ${unsigned}
    <div class="chips">${chips}</div>
    <div class="foot"><span class="size">${fmtSize(run.size)}</span><a class="btn" href="${BASE}/${run.player}">Open player ▶</a>${del}</div>
  </div>`;
}

async function deleteRun(folder, size) {
  const run = DATA.runs.find(r => r.folder === folder);
  const caveat = run && run.source === 'app'
    ? 'The armed session itself lives in Application Support and is NOT touched — though the app prunes sessions above its 5 GB cap, so a deleted player may not be rebuildable.'
    : 'The recordings are NOT touched — the video is rebuilt from them the next time it is needed.';
  if (!confirm(`Delete the derived video for ${folder}?\n\n${fmtSize(size)} of disk is freed. ${caveat}`)) return;
  try {
    const reply = await fetch(`${BASE}/delete`, {method: 'POST',
      headers: {'Content-Type': 'application/json'}, body: JSON.stringify({run: folder})});
    const body = await reply.json().catch(() => ({}));
    if (!reply.ok) { alert(body.error || `delete failed (${reply.status})`); return; }
    DATA.total -= size;
    DATA.runs = DATA.runs.filter(run => run.folder !== folder);
    render();
  } catch (e) { alert('delete failed: ' + e); }
}

async function reconsolidate() {
  const btn = $('recon');
  if (!confirm('Reconsolidate yesterday + today?\n\nUnchanged videos are reused — newly sealed segments join their armed sessions, and events and thumbnails refresh. Older days whose player is missing on disk are left to the nightly 09:00 job.')) return;
  btn.disabled = true; const label = btn.textContent; btn.textContent = 'Consolidating…';
  try {
    const reply = await fetch(`${BASE}/reconsolidate`, {method: 'POST',
      headers: {'Content-Type': 'application/json'}, body: JSON.stringify({days: 2})});
    const body = await reply.json().catch(() => ({}));
    if (!reply.ok) alert(body.error || `reconsolidate failed (${reply.status})`);
    else location.reload();                  // the server has rewritten this page on disk
  } catch (e) { alert('reconsolidate failed: ' + e); }
  btn.disabled = false; btn.textContent = label;
}

probe();
</script>
</body>
</html>
"""


def build_index(runs, out_dir):
    """The one page to open: every run as a card, with the reports beside it."""
    global INDEX_RUNS
    INDEX_RUNS[:] = runs
    reports = {}
    parent = os.path.dirname(out_dir)
    for name, key in (("intrusion_report.html", "intrusion"), ("coverage_report.html", "coverage")):
        if os.path.exists(os.path.join(parent, name)):
            reports[key] = f"../{name}"
    data = {"generated": datetime.now().isoformat(timespec="seconds"), "runs": runs,
            "total": sum(run["size"] for run in runs), "port": DEFAULT_SERVE_PORT, "reports": reports}
    page = INDEX_HTML.replace("__DATA__", json.dumps(data).replace("</", "<\\/"))
    html_path = os.path.join(out_dir, "index.html")
    with open(html_path, "w") as handle:
        handle.write(page)
    return html_path


def consolidate(args, ffmpeg, ffprobe, out_dir, days=None):
    """Discover every run — recorder runs and armed sessions of the Mac app — build or
    refresh each one's player, and rewrite the viewer page. Unchanged videos are reused
    (signature match), so a refresh is cheap: newly sealed segments and fresh events
    still join. With `days` set, only runs starting within the last `days` days are
    built from scratch; older ones keep the players already on disk and are never
    resurrected here (the daily job's full pass does that). Returns (the viewer page's
    path, the [(page, summary)] built)."""
    if days is None:
        days = getattr(args, "days", 0) or 0
    files = args.files or sorted(glob.glob("recordings/*/timelapse_*.mov") + glob.glob("timelapse_*.mov"))
    app_root = None
    if not args.no_app_sessions and (args.app_sessions or not args.files):
        app_root = args.app_sessions or APP_RECORDINGS_ROOT
    if not files and not app_root:
        sys.exit("❌ No recordings: pass timelapse_*.mov files, or run from the folder that holds them.")

    print("🎬 Session Player")
    print("=" * 50)
    runs = []                      # (entries, holes, folder name, armed-session dict or None)
    entries, holes = index_recordings(ffprobe, files, args.gap_threshold) if files else ([], [])
    windows = journal_sessions(files) if files else []
    if windows:
        for run_entries, run_holes in split_runs_by_journal(entries, windows):
            runs.append((run_entries, run_holes, run_entries[0]["start"].strftime("%Y-%m-%d_%H-%M-%S"), None))
        print(f"   {len(entries)} recordings in {len(runs)} armed session(s) (journal boundaries)")
    else:
        for run_entries, run_holes in split_runs(entries, holes, args.run_gap):
            runs.append((run_entries, run_holes, run_entries[0]["start"].strftime("%Y-%m-%d_%H-%M-%S"), None))
    if files:
        print(f"   {len(entries)} recordings in {len(runs)} run(s)")
    if app_root:
        if not os.path.isdir(app_root) and args.app_sessions:
            print(f"⚠️  --app-sessions: nothing at {app_root} — skipped")
        else:
            for session in load_app_sessions(ffprobe, app_root, args.gap_threshold):
                runs.append((session["entries"], session["holes"], session["name"], session))
    runs.sort(key=lambda run: run[0][0]["start"])

    if days > 0:
        cutoff = (datetime.now() - timedelta(days=days - 1)).replace(hour=0, minute=0, second=0, microsecond=0)
        scoped = []
        for run in runs:
            run_entries, _run_holes, name, _session = run
            if run_entries[0]["start"] < cutoff and not os.path.exists(os.path.join(out_dir, name, "session.json")):
                print(f"   ⏭  {name}: older than {days} day(s) with no player yet — left out "
                      f"(run without --days to build it)")
                continue
            scoped.append(run)
        runs = scoped
    if not runs:
        if args.files:
            sys.exit("❌ None of the given recordings could be indexed.")
        sys.exit("❌ Nothing to play: no timelapse recordings here, and no armed app sessions.")

    built = []
    for run_entries, run_holes, name, session in runs:
        run_dir = os.path.join(out_dir, name)
        if session:
            built.append(build_run(ffmpeg, ffprobe, run_entries, run_holes, run_dir, args,
                                   source="app", app=session))
        else:
            built.append(build_run(ffmpeg, ffprobe, run_entries, run_holes, run_dir, args))
    return build_index([info for _page, info in built], out_dir), built


# ── inspect player: a scrub page for ANY scanned video + its event JSONs ───

INSPECT_LANE_KINDS = [
    ("movement", ["movement", "presence"]),
    ("sound", ["sound"]),
    ("lighting", ["light_in_dark", "light_on", "light_off", "exposure_change",
                  "saturated", "no_picture"]),
    ("door", ["door_opened", "door_closed", "door_transit"]),
    ("journal", ["session_start", "rotate", "stop", "snapshot", "child_exit",
                 "writer_error", "guard_disk", "guard_watchdog", "start_failed",
                 "finalize_missing"]),
]
LANE_COLOR = {"movement": "#ef4444", "sound": "#f59e0b", "lighting": "#3b82f6",
              "door": "#22c55e", "journal": "#8b5cf6", "other": "#64748b"}

_INSPECT_DIR = [None]     # the folder load_inspect_events copies thumbnails into

INSPECT_TEMPLATE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Inspect — __TITLE_SAFE__</title>
<style>
  :root{--bg:#0b1020;--panel:#111827;--text:#e5e7eb;--dim:#64748b;--accent:#6366f1;--line:#1f2937}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;display:flex;height:100vh}
  #main{flex:1;display:flex;flex-direction:column;min-width:0}
  header{padding:10px 16px;border-bottom:1px solid var(--line)}
  header h1{margin:0;font-size:15px;font-weight:600}
  header .meta{color:var(--dim);font-size:12px;margin-top:2px}
  #stage{position:relative;flex:1;background:#000;display:flex;align-items:center;justify-content:center;min-height:0}
  video{max-width:100%;max-height:100%;outline:none}
  #tlwrap{padding:8px 16px 4px;border-top:1px solid var(--line);background:var(--panel)}
  #tl{width:100%;cursor:crosshair;display:block}
  #bar{display:flex;gap:8px;align-items:center;padding:6px 16px 12px;background:var(--panel);flex-wrap:wrap}
  button,select{background:#1f2937;color:var(--text);border:1px solid #374151;border-radius:6px;padding:4px 10px;font:12px inherit;cursor:pointer}
  button:hover{background:#374151}
  button.on{background:var(--accent);border-color:var(--accent)}
  kbd{background:#1f2937;border:1px solid #374151;border-radius:4px;padding:0 5px;font-size:11px;color:var(--dim)}
  .hint{color:var(--dim);font-size:11px;margin-left:auto}
  #side{width:320px;border-left:1px solid var(--line);display:flex;flex-direction:column;background:var(--panel)}
  #filters{display:flex;flex-wrap:wrap;gap:6px;padding:10px 12px;border-bottom:1px solid var(--line)}
  .chip{font-size:11px;padding:2px 8px;border-radius:999px;border:1px solid #374151;cursor:pointer;user-select:none}
  .chip.off{opacity:.35}
  #list{overflow-y:auto;flex:1}
  .ev{display:flex;gap:8px;padding:7px 12px;cursor:pointer;border-left:3px solid transparent}
  .ev:hover{background:#1f2937}
  .ev.active{border-left-color:var(--accent);background:#1e2438}
  .ev img{width:64px;height:36px;object-fit:cover;border-radius:4px;background:#000}
  .ev .t{font-family:ui-monospace,monospace;font-size:12px;color:var(--text);white-space:nowrap}
  .ev .k{font-size:11px;font-weight:600}
  .ev .d{font-size:11px;color:var(--dim);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;max-width:170px}
  #tip{position:fixed;background:#1f2937;border:1px solid #374151;border-radius:6px;padding:6px 8px;font-size:11px;pointer-events:none;display:none;z-index:5;max-width:280px}
</style></head>
<body>
<div id="main">
  <header><h1>🔍 Inspect — __TITLE_SAFE__</h1>
    <div class="meta" id="meta"></div></header>
  <div id="stage"><video id="v" src="__VIDEO__" preload="auto" playsinline controls></video></div>
  <div id="tlwrap"><canvas id="tl" height="150"></canvas></div>
  <div id="bar">
    <button id="prev" title="previous event">◀ event</button>
    <button id="next" title="next event">event ▶</button>
    <button id="review" title="play 5s before → 10s after each event">▶⏩ review</button>
    <select id="speed"><option value="0.5">0.5×</option><option value="1" selected>1×</option>
      <option value="2">2×</option><option value="4">4×</option></select>
    <span class="hint"><kbd>space</kbd> play · <kbd>←</kbd><kbd>→</kbd> 5 s · <kbd>shift</kbd>+ 30 s ·
      <kbd>[</kbd><kbd>]</kbd> event · <kbd>r</kbd> review · click a tick to seek</span>
  </div>
</div>
<div id="side"><div id="filters"></div><div id="list"></div></div>
<div id="tip"></div>
<script>
const DATA = __DATA__;
const DUR = DATA.duration || 1;
const LANES = DATA.lanes.map(l => l.lane);
const COLOR = {}; DATA.lanes.forEach(l => COLOR[l.lane] = l.color);
const EV = DATA.events;
const CORR = 5;                                   // movement+sound within 5 s = actor present
const video = document.getElementById('v');
const canvas = document.getElementById('tl');
const tip = document.getElementById('tip');
let filters = {}; LANES.forEach(l => filters[l] = true);
let review = false, reviewIdx = -1, hoverEv = null;

function fmtWall(sec){
  if (sec == null || isNaN(sec)) return '—';
  const base = DATA.start ? new Date(DATA.start.replace(' ', 'T')) : null;  // local, like the recorder
  if (base && !isNaN(base)) { const d = new Date(base.getTime() + sec * 1000);
    return d.toTimeString().slice(0, 8); }
  const s = Math.floor(sec), m = Math.floor(s / 60), h = Math.floor(m / 60);
  return (h ? h + ':' + String(m % 60).padStart(2, '0') : m) + ':' + String(s % 60).padStart(2, '0');
}
function visible(){ return EV.filter(e => filters[e.lane]); }
function corrBands(){                            // movement+sound co-occurring = actor present
  const mov = EV.filter(e => (e.lane === 'movement') && filters[e.lane]);
  const snd = EV.filter(e => (e.lane === 'sound') && filters[e.lane]);
  const bands = [];
  for (const m of mov) for (const s of snd) {
    const a = Math.min(m.t, s.t) - CORR, b = Math.max(m.end, s.end) + CORR;
    if (b >= a && b - a < 600) bands.push([Math.max(0, a), Math.min(DUR, b)]);
  }
  bands.sort((x, y) => x[0] - y[0]);
  const merged = [];
  for (const b of bands) {
    if (merged.length && b[0] <= merged[merged.length - 1][1])
      merged[merged.length - 1][1] = Math.max(merged[merged.length - 1][1], b[1]);
    else merged.push(b.slice());
  }
  return merged;
}
function draw(){
  const w = canvas.clientWidth, dpr = window.devicePixelRatio || 1;
  canvas.width = w * dpr; canvas.height = 150 * dpr;
  canvas.style.height = '150px';
  const ctx = canvas.getContext('2d'); ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  const laneH = 22, top = 30, x = t => Math.max(0, Math.min(w, t / DUR * w));
  ctx.fillStyle = '#111827'; ctx.fillRect(0, 0, w, 150);
  // ruler
  ctx.fillStyle = '#64748b'; ctx.font = '10px ui-monospace,monospace';
  const stepSec = DUR > 21600 ? 3600 : DUR > 3600 ? 1800 : 600;
  for (let t = 0; t <= DUR; t += stepSec) {
    ctx.fillRect(x(t), top - 6, 1, 3);
    ctx.fillText(fmtWall(t), Math.min(x(t) + 3, w - 58), top - 10);
  }
  // actor-present bands
  for (const b of corrBands()) {
    ctx.fillStyle = 'rgba(239,68,68,.13)';
    ctx.fillRect(x(b[0]), top, Math.max(2, x(b[1]) - x(b[0])), laneH * LANES.length);
    ctx.fillStyle = 'rgba(239,68,68,.55)'; ctx.font = '9px sans-serif';
    if (x(b[1]) - x(b[0]) > 42) ctx.fillText('actor present', x(b[0]) + 4, top + laneH * 1.2);
  }
  // lanes
  LANES.forEach((lane, li) => {
    const y = top + li * laneH;
    ctx.fillStyle = '#0b1020'; ctx.fillRect(0, y + 1, w, laneH - 2);
    ctx.fillStyle = '#1f2937'; ctx.fillRect(0, y + laneH - 1, w, 1);
    ctx.fillStyle = COLOR[lane] || '#64748b'; ctx.font = '9px sans-serif';
    ctx.fillText(lane, 4, y + 11);
    if (filters[lane]) for (const e of EV) if (e.lane === lane) {
      const ex = x(e.t), ew = Math.max(3, x(e.end) - ex);
      ctx.globalAlpha = hoverEv === e ? 1 : .8;
      ctx.fillRect(ex, y + 4, ew, laneH - 9);
      ctx.globalAlpha = 1;
    }
  });
  // playhead
  const px = x(video.currentTime || 0);
  ctx.fillStyle = '#e5e7eb'; ctx.fillRect(px - 1, top - 6, 2, laneH * LANES.length + 6);
}
function relist(){
  const list = document.getElementById('list'); list.innerHTML = '';
  for (const e of visible()) {
    const div = document.createElement('div'); div.className = 'ev'; div.dataset.t = e.t;
    div.innerHTML = (e.thumb ? `<img src="${e.thumb}" loading="lazy">` : `<div style="width:64px"></div>`)
      + `<div><div class="t">${fmtWall(e.t)}</div><div class="k" style="color:${COLOR[e.lane]}">${e.kind}${e.score ? ' ' + e.score.toFixed(0) + '%' : ''}</div>`
      + `<div class="d" title="${e.detail.replace(/"/g, '&quot;')}">${e.detail || ' '}</div></div>`;
    div.onclick = () => seekTo(e.t - 2);
    list.appendChild(div);
  }
  const f = document.getElementById('filters'); f.innerHTML = '';
  for (const lane of LANES) {
    const c = document.createElement('span'); c.className = 'chip' + (filters[lane] ? '' : ' off');
    c.style.color = COLOR[lane]; c.textContent = lane;
    c.onclick = () => { filters[lane] = !filters[lane]; c.classList.toggle('off'); relist(); draw(); };
    f.appendChild(c);
  }
}
function seekTo(t){ video.currentTime = Math.max(0, Math.min(DUR - .1, t)); }
function hop(dir){
  const evs = visible().sort((a, b) => a.t - b.t);
  const now = video.currentTime || 0;
  const next = dir > 0 ? evs.find(e => e.t > now + .5)
                       : [...evs].reverse().find(e => e.t < now - .5);
  if (next) seekTo(next.t - 2);
}
// review: play 5 s before → 10 s after each visible event at 2×
function setReview(on){
  review = on; document.getElementById('review').classList.toggle('on', on);
  if (on) {
    const evs = visible().sort((a, b) => a.t - b.t);
    if (!evs.length) { setReview(false); return; }
    reviewIdx = 0; video.playbackRate = 2; hopToReviewEvent(evs);
  } else { video.playbackRate = parseFloat(document.getElementById('speed').value); }
}
function hopToReviewEvent(evs){
  const ev = evs[reviewIdx];
  if (!ev) { setReview(false); return; }
  seekTo(Math.max(0, ev.t - 5)); video.play();
}
video.addEventListener('timeupdate', () => {
  if (!review) return;
  const evs = visible().sort((a, b) => a.t - b.t);
  const ev = evs[reviewIdx];
  if (!ev) { setReview(false); return; }
  if (video.currentTime >= Math.min(DUR - .2, ev.end + 10)) {
    reviewIdx += 1; hopToReviewEvent(evs);
  }
});
video.addEventListener('timeupdate', () => {
  const now = video.currentTime || 0;
  let active = null;
  for (const e of visible()) if (now >= e.t - 2 && now <= e.end + 10) active = e;
  document.querySelectorAll('.ev').forEach((el, i) => {
    const evs = visible(); el.classList.toggle('active', evs[i] && evs[i] === active);
    if (evs[i] === active) el.scrollIntoView({block: 'nearest'});
  });
});
// scrub + hover + click-to-seek on the canvas
let scrubbing = false;
canvas.addEventListener('pointerdown', e => { scrubbing = true; canvas.setPointerCapture(e.pointerId);
  seekTo((e.offsetX / canvas.clientWidth) * DUR); });
canvas.addEventListener('pointermove', e => {
  if (scrubbing) seekTo((e.offsetX / canvas.clientWidth) * DUR);
  const t = (e.offsetX / canvas.clientWidth) * DUR;
  hoverEv = null;
  for (const ev of visible()) if (Math.abs((ev.t + ev.end) / 2 - t) * canvas.clientWidth < 8
      || (t >= ev.t && t <= ev.end)) { hoverEv = ev; break; }
  if (hoverEv) {
    tip.style.display = 'block';
    tip.style.left = (e.clientX + 12) + 'px'; tip.style.top = (e.clientY + 10) + 'px';
    tip.innerHTML = `<b style="color:${COLOR[hoverEv.lane]}">${hoverEv.kind}</b> ${fmtWall(hoverEv.t)}`
      + `<br>${hoverEv.detail || ''}`;
    canvas.style.cursor = 'pointer';
  } else { tip.style.display = 'none'; canvas.style.cursor = 'crosshair'; }
  draw();
});
canvas.addEventListener('pointerup', () => scrubbing = false);
canvas.addEventListener('pointerleave', () => { tip.style.display = 'none'; });
document.addEventListener('keydown', e => {
  if (e.target.tagName === 'INPUT' || e.target.tagName === 'SELECT') return;
  if (e.code === 'Space') { e.preventDefault(); video.paused ? video.play() : video.pause(); }
  else if (e.key === 'ArrowLeft') seekTo((video.currentTime || 0) - (e.shiftKey ? 30 : 5));
  else if (e.key === 'ArrowRight') seekTo((video.currentTime || 0) + (e.shiftKey ? 30 : 5));
  else if (e.key === '[') hop(-1);
  else if (e.key === ']') hop(1);
  else if (e.key === 'r' || e.key === 'R') setReview(!review);
});
document.getElementById('prev').onclick = () => hop(-1);
document.getElementById('next').onclick = () => hop(1);
document.getElementById('review').onclick = () => setReview(!review);
document.getElementById('speed').onchange = e => video.playbackRate = parseFloat(e.target.value);
window.addEventListener('resize', draw);
document.getElementById('meta').textContent =
  (DATA.start ? 'start ' + DATA.start + ' · ' : '') + 'ends ' + fmtWall(DUR)
  + ' · ' + Math.round(DUR / 360) / 10 + ' h · ' + EV.length + ' events';
relist(); draw();
</script></body></html>
"""

def _kind_lane(kind):
    for lane, kinds in INSPECT_LANE_KINDS:
        if kind in kinds:
            return lane
    return "other"

def _video_start(video, start_arg):
    if start_arg:
        return datetime.strptime(start_arg, "%Y-%m-%d %H:%M:%S")
    m = re.search(r"(\d{4})-(\d{2})-(\d{2})[_ ](\d{2})-(\d{2})-(\d{2})", os.path.basename(video))
    if m:
        return datetime(*[int(v) for v in m.groups()])
    return None

def load_inspect_events(paths, video_start, duration):
    """Normalize detect-tool JSON exports and recorder events.jsonl files into
    one event list: {t, end, kind, lane, score, detail, thumb}. t is seconds
    from the video's first frame."""
    out, copied, skipped = [], 0, 0
    for n, path in enumerate(paths or []):
        raw = open(path, encoding="utf-8").read()
        doc = None
        try:
            doc = json.loads(raw)                      # whole-document JSON first
        except json.JSONDecodeError:
            pass
        if isinstance(doc, dict) and "events" in doc:
            events = doc["events"]
        elif isinstance(doc, list):
            events = doc
        else:                                          # fall back to JSONL (events.jsonl)
            events = []
            for line in raw.splitlines():
                line = line.strip()
                if line.startswith("{"):
                    try:
                        events.append(json.loads(line))
                    except json.JSONDecodeError:
                        pass
        for e in events:
            kind = e.get("kind") or e.get("event") or "other"
            lane = e.get("lane") or _kind_lane(kind)
            if e.get("ts"):
                try:
                    t0 = datetime.fromisoformat(e["ts"])
                except ValueError:
                    continue
                t = (t0 - video_start).total_seconds() if video_start else None
            else:
                st = e.get("start")
                if isinstance(st, str):
                    try:
                        t = (datetime.fromisoformat(st) - video_start).total_seconds() if video_start else None
                        if t is None:
                            t = 0.0
                    except ValueError:
                        t = float(re.findall(r"\d+:\d+[\d.:]*", st)[0].replace(":", ".")) if re.findall(r"\d+:\d+[\d.:]*", st) else None
                elif isinstance(st, (int, float)):
                    t = float(st)
                else:
                    continue
            if t is None:
                skipped += 1
                continue
            end = t + max(1.0, (e.get("duration_s") or 0.0))
            thumb = e.get("thumbnail_path")
            thumb_rel = None
            if thumb and os.path.exists(thumb):
                copied += 1
                thumb_rel = "thumb_%03d.jpg" % copied
            out.append({"t": round(max(0.0, min(t, duration)), 2),
                        "end": round(end, 2), "kind": kind, "lane": lane,
                        "score": e.get("score"), "detail": (e.get("detail") or "")[:120],
                        "thumb": thumb_rel})
            if thumb_rel:
                shutil.copyfile(thumb, os.path.join(_INSPECT_DIR[0], thumb_rel))
    return out, skipped

def build_inspect(args, ffmpeg, ffprobe, out_dir):
    """--inspect: one scrub page for one video + any scan-event JSONs.
    Derived-copy discipline applies here too: the folder holds a symlink to
    the source and its events — the source is never moved or modified."""
    video = os.path.abspath(args.inspect)
    if not os.path.exists(video):
        sys.exit(f"❌ no such video: {video}")
    slug = re.sub(r"[^A-Za-z0-9._-]", "_", os.path.splitext(os.path.basename(video))[0])[:60]
    folder = os.path.join(out_dir, f"inspect-{slug}")
    os.makedirs(folder, exist_ok=True)
    _INSPECT_DIR[0] = folder

    info = ffprobe_json(ffprobe, video, "-show_format")
    duration = float(info.get("format", {}).get("duration") or 0.0)
    video_start = _video_start(video, args.start)
    if not video_start:
        print("   ⚠️  no start time in the filename — pass --start; event wall times become offsets")

    link = os.path.join(folder, os.path.basename(video))
    if os.path.islink(link) or os.path.exists(link):
        os.remove(link)
    os.symlink(video, link)

    events, skipped = load_inspect_events(args.inspect_events, video_start, duration)
    events.sort(key=lambda e: e["t"])
    title = os.path.basename(video)
    data = {
        "video": title,
        "title": title,
        "start": video_start.strftime("%Y-%m-%d %H:%M:%S") if video_start else None,
        "duration": duration,
        "events": events,
        "lanes": [{"lane": lane, "color": LANE_COLOR[lane]} for lane, _ in INSPECT_LANE_KINDS] + [
            {"lane": "other", "color": LANE_COLOR["other"]}],
    }
    page = (INSPECT_TEMPLATE
            .replace("__DATA__", json.dumps(data, default=str))
            .replace("__TITLE_SAFE__", html.escape(title))
            .replace("__VIDEO__", urllib.parse.quote(title)))
    html_path = os.path.join(folder, "inspect.html")
    open(html_path, "w", encoding="utf-8").write(page)
    rel = os.path.relpath(html_path)
    print(f"   🔍 inspect page: {rel}  ({len(events)} events"
          + (f", {skipped} skipped outside the video" if skipped else "") + ")")
    print(f"      video: {os.path.relpath(link)} → {video}")
    return html_path


def main():
    parser = argparse.ArgumentParser(description="Scrub whole recording runs as one video each.")
    parser.add_argument("--inspect", metavar="VIDEO",
                        help="Build a multi-lane event-scrub inspect page for one video instead "
                             "of the usual run players (pair with --inspect-events)")
    parser.add_argument("--inspect-events", nargs="*", default=[],
                        help="Event files to overlay: detect_intrusion / detect_roi JSON exports "
                             "and the recorder's events.jsonl journals (lane per kind)")
    parser.add_argument("--start", metavar="'YYYY-MM-DD HH:MM:SS'",
                        help="Recording start time for --inspect (default: parsed from the filename)")
    parser.add_argument("files", nargs="*",
                        help="Recordings to include (default: every timelapse_*.mov in recordings/ and here)")
    parser.add_argument("--output", default=OUTPUT_DIR,
                        help=f"Folder for the players, one subfolder per run (default: {OUTPUT_DIR})")
    parser.add_argument("--quality", choices=("proxy", "original"), default="proxy",
                        help="proxy: small re-encoded copy (default); original: lossless full-size")
    parser.add_argument("--proxy-width", type=int, default=PROXY_WIDTH, help=f"Width of the proxy (default: {PROXY_WIDTH})")
    parser.add_argument("--gap-threshold", type=float, default=DEFAULT_GAP_THRESHOLD,
                        help=f"Holes at least this long (seconds) get a marked filler "
                             f"(default: {DEFAULT_GAP_THRESHOLD:g})")
    parser.add_argument("--run-gap", type=float, default=DEFAULT_RUN_GAP,
                        help=f"Recordings farther apart than this are separate runs, one player each "
                             f"(default: {DEFAULT_RUN_GAP:g})")
    parser.add_argument("--retention", type=float, default=0.0, metavar="DAYS",
                        help="Delete derived runs older than this many days at each rebuild "
                             "(default: none; the recordings themselves are never touched)")
    parser.add_argument("--days", type=int, default=0, metavar="DAYS",
                        help="Only build runs starting within the last N days — older runs keep the "
                             "players they already have, and are never rebuilt from scratch here "
                             "(default: all days)")
    parser.add_argument("--events", default="intrusion_report.json",
                        help="Events file from detect_intrusion.py to pin on the timelines")
    parser.add_argument("--app-sessions", nargs="?", const=APP_RECORDINGS_ROOT, default=None, metavar="DIR",
                        help="Also build a player for every armed session the Mac app recorded, from "
                             f"this Recordings root (default: {APP_RECORDINGS_ROOT}); with no recordings "
                             "named on the command line the app's sessions are included anyway")
    parser.add_argument("--no-app-sessions", action="store_true",
                        help="Skip the app's armed sessions even when discovering recordings")
    parser.add_argument("--force", action="store_true", help="Rebuild videos even if the recordings are unchanged")
    parser.add_argument("--open", action="store_true", help="Open the viewer page when done")
    parser.add_argument("--serve", type=int, nargs="?", const=DEFAULT_SERVE_PORT, metavar="PORT",
                        help="Serve the folder over HTTP on 127.0.0.1 and open the viewer there "
                             "instead (a browser can only scrub video it loads over HTTP)")
    args = parser.parse_args()

    ffmpeg, ffprobe = resolve_binary("ffmpeg"), resolve_binary("ffprobe")
    out_dir = os.path.abspath(args.output)
    os.makedirs(out_dir, exist_ok=True)

    if args.inspect:
        html_path = build_inspect(args, ffmpeg, ffprobe, out_dir)
        url_path = os.path.relpath(html_path, out_dir).replace(os.sep, "/")
        page_url = f"http://127.0.0.1:{args.serve or DEFAULT_SERVE_PORT}/{url_path}"
        if args.serve:
            import functools
            SERVE_STATE.update(args=args, ffmpeg=ffmpeg, ffprobe=ffprobe, out_dir=out_dir)

            class Serving(RangeHandler):
                allow_delete = True
                allow_rebuild = True

            handler = functools.partial(Serving, directory=out_dir)
            print(f"\n   serving {out_dir} at http://127.0.0.1:{args.serve}/ (Ctrl+C to stop)")
            try:
                server = http.server.ThreadingHTTPServer(("127.0.0.1", args.serve), handler)
            except OSError:
                print("   … a server is already on that port — open the page there instead")
                if args.open:
                    subprocess.Popen(["open", page_url])
                return
            if args.open:
                subprocess.Popen(["open", page_url])
            server.serve_forever()
        else:
            print(f"   open via the view server: {page_url}")
        return

    pruned, freed = prune_runs(out_dir, args.retention)
    if pruned:
        print(f"   🗑  pruned {pruned} derived run(s) older than {args.retention:g} days — "
              f"{freed / 1e9:.2f} GB freed (recordings untouched)")

    index_url = f"http://127.0.0.1:{args.serve}/index.html"
    if args.serve:
        # Bind FIRST, consolidate in the background: a viewer that is down for
        # the whole build is a viewer the user cannot reach at exactly the
        # moment they want it (the 09:00-job lesson). The page on disk is
        # served as-is while builds run; cards carry a building badge and the
        # index file is rewritten when consolidation lands — just refresh.
        import functools
        import threading

        SERVE_STATE.update(args=args, ffmpeg=ffmpeg, ffprobe=ffprobe, out_dir=out_dir)

        class Serving(RangeHandler):
            allow_delete = True                    # only the served page may delete runs
            allow_rebuild = True                   # …and reconsolidate recent days

        handler = functools.partial(Serving, directory=out_dir)
        print(f"   serving {out_dir} at http://127.0.0.1:{args.serve}/ immediately; "
              f"consolidation continues in the background", flush=True)
        try:
            server = http.server.ThreadingHTTPServer(("127.0.0.1", args.serve), handler)
        except OSError:
            print("   … though a server is already on that port — consolidating and opening the viewer there instead")
            consolidate(args, ffmpeg, ffprobe, out_dir)
            if args.open:
                subprocess.Popen(["open", index_url])
            return

        def build_in_background():
            # The same lock the /reconsolidate and /delete endpoints use, so a
            # background build can't race a viewer action.
            if not _rebuild_lock.acquire(blocking=False):
                print("   ⏭  a consolidation is already running — skipping the startup build", flush=True)
                return
            try:
                consolidate(args, ffmpeg, ffprobe, out_dir)
            except Exception as error:
                print(f"   ⚠️  background consolidation failed: {error}", flush=True)
            finally:
                _rebuild_lock.release()

        threading.Thread(target=build_in_background, daemon=True).start()
        if args.open:
            subprocess.Popen(["open", index_url])
        server.serve_forever()
    else:
        index_path, built = consolidate(args, ffmpeg, ffprobe, out_dir)
        print()
        for html_path, _info in built:
            print(f"   player: {os.path.relpath(html_path)}")
        print(f"   viewer: {os.path.relpath(index_path)}  ← open this")
        if args.open:
            subprocess.run(["open", index_path])


if __name__ == "__main__":
    main()
