namespace NightCamViewer;

/// The viewer's screen. It runs in the system's WebView2 (Edge) engine so the H.264 picture is decoded by
/// the graphics card. It's served from memory; nothing is loaded from the internet.
static class Page
{
    public const string Origin = "https://nightcam.viewer/";

    public const string Html = """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
<style>
  html, body { margin: 0; height: 100%; background: #000; overflow: hidden; color: #fff; user-select: none;
    font-family: "Segoe UI Variable Display", "Segoe UI", sans-serif; }
  body.idle { cursor: none; }
  canvas { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; transition: opacity .3s; }
  body.waiting canvas { opacity: .3; }
  .pill { background: rgba(0, 0, 0, .78); }
  #message { position: absolute; left: 50%; top: 50%; transform: translate(-50%, -50%); border-radius: 18px;
    padding: 22px 34px 24px; text-align: center; width: max-content; max-width: min(620px, 86vw); }
  body:not(.waiting) #message { display: none; }
  #message h1 { font-size: 26px; font-weight: 600; margin: 0; }
  #message p { font-size: 16px; color: rgba(255, 255, 255, .72); margin: 8px 0 0; line-height: 1.35; }
  #message small { display: block; font-size: 13px; color: rgba(255, 255, 255, .6); margin-top: 14px; }
  #rec { position: absolute; left: 24px; top: 24px; border-radius: 22px; padding: 8px 18px 8px 16px; font-size: 18px;
    font-weight: 700; display: none; align-items: center; gap: 10px; font-variant-numeric: tabular-nums; }
  #rec i { width: 14px; height: 14px; border-radius: 50%; background: #ff5c54; animation: blink 1.6s infinite; }
  @keyframes blink { 50% { opacity: .25; } }
  #count { position: absolute; inset: 0; display: none; flex-direction: column; align-items: center; justify-content: center;
    pointer-events: none; text-shadow: 0 0 26px rgba(0, 0, 0, .95), 0 0 6px rgba(0, 0, 0, .8); }
  #count b { font-size: min(240px, 34vh); font-weight: 900; line-height: 1; font-variant-numeric: tabular-nums; }
  #count span { font-size: min(32px, 5vh); font-weight: 600; margin-top: 6px; }
  #count.alert { color: #ff5c54; }
  #count.gold { color: #ffc463; }
  .badge { position: absolute; border-radius: 16px; padding: 7px 16px 8px; font-size: 14px; font-weight: 600;
    opacity: 0; transition: opacity .6s; pointer-events: none; }
  .badge.show { opacity: 1; transition: opacity .15s; }
  #hint { left: 50%; bottom: 28px; transform: translateX(-50%); width: max-content; max-width: 86vw; text-align: center; }
  #hint.error { color: #ff8a84; }
  #info { right: 24px; top: 24px; font-variant-numeric: tabular-nums; color: rgba(255, 255, 255, .85); }
</style>
</head>
<body class="waiting">
<canvas id="video" width="16" height="9"></canvas>
<div id="message" class="pill">
  <h1 id="title">Starting…</h1>
  <p id="detail"></p>
  <small>USB cable only. Nothing goes over Wi-Fi or the internet.</small>
</div>
<div id="rec" class="pill"><i></i><span id="clock">REC 00:00</span></div>
<div id="count"><b id="number"></b><span id="caption"></span></div>
<div id="hint" class="badge pill">Double-click or press F11 for full screen</div>
<div id="info" class="badge pill"></div>
<script>
"use strict";
const $ = id => document.getElementById(id);
const canvas = $("video");
const ctx = canvas.getContext("2d", { alpha: false, desynchronized: true });
const host = window.chrome.webview;
const log = text => host.postMessage({ kind: "log", text: String(text) });
window.addEventListener("error", e => log("error: " + e.message));

let decoder = null, streamKey = "", waitingForKey = true, connected = false, hasPicture = false;
let frames = 0, fps = 0, fullScreen = false;
// Frames sent turned a quarter clockwise, by timestamp, so they're drawn upright again.
const turnedAt = new Map();
// The newest decoded picture, drawn at the screen's next refresh. Older ones are skipped, never queued.
let pending = null, paintQueued = false;
let lastKeyRequest = 0;
// Measured each second for the viewer's log, so a freeze can be traced to the phone, the cable or this PC.
let stats = { decoded: 0, painted: 0, maxPaintGap: 0, maxDecodeQueue: 0, skippedWaiting: 0, keyRequests: 0 };
let lastPaint = 0;

// After a missed frame the decoder can only go on from a keyframe, so the phone is asked for one right away
// instead of the picture freezing until the next regular one.
function requestKey() {
  const now = performance.now();
  if (now - lastKeyRequest < 250) return;
  lastKeyRequest = now;
  stats.keyRequests++;
  host.postMessage({ kind: "key" });
}

// ---- Video ----

// The stream settings (SPS) at the front of a keyframe name the H.264 profile and level the decoder needs.
function spsOf(bytes) {
  const end = Math.min(bytes.length - 4, 512);
  for (let i = 0; i < end; i++) {
    if (bytes[i] === 0 && bytes[i + 1] === 0 && bytes[i + 2] === 1 && (bytes[i + 3] & 0x1f) === 7) {
      let j = i + 4;
      while (j < bytes.length - 3 && !(bytes[j] === 0 && bytes[j + 1] === 0 && (bytes[j + 2] === 1 || bytes[j + 2] === 0))) j++;
      return bytes.subarray(i + 4, j);
    }
  }
  return null;
}

function closeDecoder() {
  if (decoder && decoder.state !== "closed") { try { decoder.close(); } catch (e) {} }
  decoder = null;
  streamKey = "";
  waitingForKey = true;
  if (pending) { pending.frame.close(); pending = null; }
}

function openDecoder(sps) {
  closeDecoder();
  const hex = n => n.toString(16).padStart(2, "0");
  const codec = "avc1." + hex(sps[0]) + hex(sps[1]) + hex(sps[2]);
  decoder = new VideoDecoder({ output: decoded, error: e => { log("decoder: " + e.message); closeDecoder(); requestKey(); } });
  // No description: the frames arrive in Annex B form with their stream settings inline.
  decoder.configure({ codec, optimizeForLatency: true });
  streamKey = Array.from(sps, hex).join("");
}

function onVideo(bytes, key, timestamp, turned) {
  if (key) {
    const sps = spsOf(bytes);
    if (sps && sps.length >= 3) {
      const id = Array.from(sps, n => n.toString(16).padStart(2, "0")).join("");
      if (!decoder || id !== streamKey) openDecoder(sps);
    }
    waitingForKey = false;
  }
  if (!decoder || waitingForKey) { stats.skippedWaiting++; if (connected) requestKey(); return; }
  stats.maxDecodeQueue = Math.max(stats.maxDecodeQueue, decoder.decodeQueueSize);
  // Far behind: skip to a fresh keyframe from the phone instead of building up delay.
  if (!key && decoder.decodeQueueSize > 12) { waitingForKey = true; requestKey(); return; }
  try {
    if (turned) turnedAt.set(timestamp, true);
    decoder.decode(new EncodedVideoChunk({ type: key ? "key" : "delta", timestamp, data: bytes }));
  } catch (e) {
    log("decode: " + e.message);
    closeDecoder();
    requestKey();
  }
}

function decoded(frame) {
  stats.decoded++;
  const turned = turnedAt.has(frame.timestamp);
  for (const t of turnedAt.keys()) { if (t <= frame.timestamp) turnedAt.delete(t); else break; }
  if (pending) pending.frame.close();
  pending = { frame, turned };
  if (!paintQueued) { paintQueued = true; requestAnimationFrame(paint); }
}

function paint() {
  paintQueued = false;
  const next = pending;
  pending = null;
  if (!next) return;
  const now = performance.now();
  if (lastPaint) stats.maxPaintGap = Math.max(stats.maxPaintGap, now - lastPaint);
  lastPaint = now;
  stats.painted++;
  draw(next.frame, next.turned);
}

setInterval(() => {
  host.postMessage({ kind: "stats", decoded: stats.decoded, painted: stats.painted,
    maxPaintGap: Math.round(stats.maxPaintGap), maxDecodeQueue: stats.maxDecodeQueue,
    skippedWaiting: stats.skippedWaiting, keyRequests: stats.keyRequests });
  stats = { decoded: 0, painted: 0, maxPaintGap: 0, maxDecodeQueue: 0, skippedWaiting: 0, keyRequests: 0 };
}, 1000);

function draw(frame, turned) {
  const width = turned ? frame.displayHeight : frame.displayWidth;
  const height = turned ? frame.displayWidth : frame.displayHeight;
  if (canvas.width !== width || canvas.height !== height) {
    canvas.width = width;
    canvas.height = height;
    showInfo(5000);
  }
  if (turned) {
    ctx.setTransform(0, -1, 1, 0, 0, height);
    ctx.drawImage(frame, 0, 0);
    ctx.setTransform(1, 0, 0, 1, 0, 0);
  } else {
    ctx.drawImage(frame, 0, 0);
  }
  frame.close();
  frames++;
  if (!hasPicture) { hasPicture = true; refresh(); }
}

setInterval(() => { fps = frames; frames = 0; updateInfo(); }, 1000);

// ---- Screens ----

const states = {
  NoService: ["Apple's USB service isn't running", "Install Apple Devices from the Microsoft Store (or iTunes), then reopen NightCam Viewer."],
  NoPhone: ["Plug in your iPhone", "Connect it to this computer with a cable. Unlock it and tap Trust if it asks."],
  NoApp: ["Open NightCam on your iPhone", "Keep it on screen. The picture appears here as soon as the camera starts."],
  OldApp: ["Update NightCam on your iPhone", "This viewer needs NightCam 3.6 or later. Install the latest IPA with Sideloadly."],
  Connected: ["Connected", "Waiting for the camera…"],
};

function setState(state) {
  connected = state === "Connected";
  if (!connected) { closeDecoder(); hasPicture = false; }
  const [title, detail] = states[state] || states.NoApp;
  $("title").textContent = title;
  $("detail").textContent = detail;
  refresh();
}

function refresh() {
  document.body.classList.toggle("waiting", !(connected && hasPicture));
}

let recordingSince = 0;
function setStatus(status) {
  if (status.recording && !recordingSince) recordingSince = performance.now();
  if (!status.recording) recordingSince = 0;
  $("rec").style.display = status.recording ? "flex" : "none";
  tickClock();

  const count = $("count");
  $("number").textContent = status.countdown ?? "";
  $("number").style.display = status.countdown == null ? "none" : "block";
  $("caption").textContent = status.caption ?? "";
  count.classList.toggle("alert", !!status.alert);
  count.classList.toggle("gold", !status.alert && status.caption === "Recording starts");
  count.style.display = status.countdown != null || status.caption ? "flex" : "none";
}

function tickClock() {
  if (!recordingSince) return;
  const total = Math.floor((performance.now() - recordingSince) / 1000);
  const h = Math.floor(total / 3600), m = Math.floor(total / 60) % 60, s = total % 60;
  const two = n => String(n).padStart(2, "0");
  $("clock").textContent = "REC  " + (h ? h + ":" + two(m) : two(m)) + ":" + two(s);
}
setInterval(tickClock, 250);

let infoTimer = 0;
function updateInfo() {
  if (!hasPicture) return;
  const tall = canvas.height > canvas.width;
  const long = Math.max(canvas.width, canvas.height);
  const label = long >= 3800 ? "4K" : long >= 1900 ? "1080p" : long >= 1270 ? "720p" : "";
  $("info").textContent = canvas.width + " × " + canvas.height + (label ? " (" + label + (tall ? ", upright" : "") + ")" : "") + " · " + fps + " fps";
}
function showInfo(ms) {
  updateInfo();
  $("info").classList.add("show");
  clearTimeout(infoTimer);
  infoTimer = setTimeout(() => $("info").classList.remove("show"), ms);
}

let hintTimer = 0;
function showHint(text, ms, error) {
  $("hint").textContent = text;
  $("hint").classList.toggle("error", !!error);
  $("hint").classList.add("show");
  clearTimeout(hintTimer);
  hintTimer = setTimeout(() => $("hint").classList.remove("show"), ms);
}

let idleTimer = 0;
function wake() {
  document.body.classList.remove("idle");
  clearTimeout(idleTimer);
  if (fullScreen) idleTimer = setTimeout(() => document.body.classList.add("idle"), 2500);
}

// ---- Host ----

host.addEventListener("message", e => {
  const m = e.data;
  if (m.kind === "state") setState(m.state);
  else if (m.kind === "status") setStatus(m);
  else if (m.kind === "fullscreen") { fullScreen = m.on; wake(); }
  else if (m.kind === "hint") showHint(m.text, 2500);
  else if (m.kind === "notice") showHint(m.text, 4500, m.error);
});

host.addEventListener("sharedbufferreceived", e => {
  const buffer = e.getBuffer();
  try {
    const meta = e.additionalData;
    onVideo(new Uint8Array(buffer, 0, meta.length), meta.key, meta.timestamp, !!meta.turned);
  } finally {
    host.releaseBuffer(buffer);
  }
});

document.addEventListener("dblclick", () => host.postMessage({ kind: "fullscreen" }));
document.addEventListener("keydown", e => {
  if (e.ctrlKey || e.altKey || e.metaKey) return;
  if (e.key === "F11" || e.key === "f" || e.key === "F") host.postMessage({ kind: "fullscreen" });
  else if (e.key === "Escape") host.postMessage({ kind: "leave" });
  else if (e.key === "t" || e.key === "T") host.postMessage({ kind: "topmost" });
  else if (e.key === "i" || e.key === "I") showInfo(4000);
  else return;
  e.preventDefault();
});
document.addEventListener("mousemove", () => { wake(); if (hasPicture) showInfo(2500); });
document.addEventListener("contextmenu", e => e.preventDefault());

showHint("Double-click or press F11 for full screen", 6000);
host.postMessage({ kind: "ready" });
</script>
</body>
</html>
""";
}
