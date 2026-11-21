// Swarm web view telemetry: how long a key press takes to reach the screen, frames that run
// long, and how long each message from Swift takes to render. Sent to Swift in batches
// ({action: "telemetry"}), which forwards them to swarmd's telemetry store.
"use strict";

(function () {
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.swarm;
  if (!handler) return; // the standalone preview has nowhere to send them

  let queue = [];
  const inputLags = [];
  const frames = { long: 0, worst: 0 };
  let watchUntil = 0;
  let watching = false;
  let lastFrame = 0;

  function context() {
    const st = window.SwarmChat && window.SwarmChat.getState ? window.SwarmChat.getState() : {};
    return { screen: st.screen, items: st.itemCount, working: st.working, session: st.sessionId || undefined };
  }

  function record(kind, ms, data) {
    const e = Object.assign({ kind, src: "web", t: Date.now() / 1000, ms: Math.round(ms * 10) / 10 }, data || {});
    queue.push(e);
    if (queue.length >= 50) flush();
  }

  function flush() {
    if (!queue.length) return;
    handler.postMessage({ action: "telemetry", events: queue });
    queue = [];
  }

  function percentile(sorted, p) {
    return sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * p))];
  }

  // Every 30 s: one summary of key-to-screen times and long frames, then send what is queued.
  setInterval(() => {
    if (inputLags.length) {
      const sorted = inputLags.splice(0).sort((a, b) => a - b);
      record("input_summary", percentile(sorted, 0.5), Object.assign({
        n: sorted.length, p95: Math.round(percentile(sorted, 0.95)), max: Math.round(sorted[sorted.length - 1]),
      }, context()));
    }
    if (frames.long) {
      record("long_frames", frames.worst, Object.assign({ n: frames.long }, context()));
      frames.long = 0;
      frames.worst = 0;
    }
    flush();
  }, 30000);
  document.addEventListener("visibilitychange", () => { if (document.hidden) flush(); });

  // Frames are watched only for a few seconds after typing or rendering, not all the time.
  function watchFrames(seconds) {
    watchUntil = Math.max(watchUntil, performance.now() + seconds * 1000);
    if (watching) return;
    watching = true;
    lastFrame = 0;
    const step = (t) => {
      if (lastFrame) {
        const gap = t - lastFrame;
        // Over 5 s is the app coming back from the background, not a slow frame.
        if (gap > 50 && gap < 5000) {
          frames.long += 1;
          frames.worst = Math.max(frames.worst, gap);
          if (gap > 250) record("long_frame", gap, context());
        }
      }
      lastFrame = t;
      if (t < watchUntil && !document.hidden) requestAnimationFrame(step);
      else watching = false;
    };
    requestAnimationFrame(step);
  }

  // Key press to the frame that shows it: from the event's own time stamp to the next paint.
  function onInputEvent(e) {
    const start = e.timeStamp;
    watchFrames(2);
    requestAnimationFrame(() => {
      setTimeout(() => {
        const lag = performance.now() - start;
        inputLags.push(lag);
        if (lag > 150) {
          // What the page held at that moment: size, running animations (shimmer, spinners) and glass.
          const anims = document.getAnimations ? document.getAnimations() : [];
          record("input_lag", lag, Object.assign({
            type: e.type, key: e.key && e.key.length > 1 ? e.key : undefined,
            height: document.documentElement.scrollHeight,
            nodes: document.getElementsByTagName("*").length,
            animations: anims.filter((a) => a.playState === "running").length,
            shimmer: document.querySelectorAll(".shimmer").length,
          }, context()));
        }
      }, 0);
    });
  }
  document.addEventListener("keydown", onInputEvent, true);
  document.addEventListener("beforeinput", (e) => { if (e.inputType && e.inputType.startsWith("insertComposition")) onInputEvent(e); }, true);

  // Rendering of what Swift sends: the synchronous part, and until the next frame.
  function wrap() {
    const chat = window.SwarmChat;
    if (!chat || chat.__timed) return;
    const receive = chat.receive;
    chat.receive = function (msg) {
      const start = performance.now();
      const result = receive.apply(this, arguments);
      const type = msg && msg.type;
      if (type === "setSession" || type === "patch" || type === "setHome") {
        const sync = performance.now() - start;
        const upserts = (msg.upsert && msg.upsert.length) || (msg.items && msg.items.length) || 0;
        watchFrames(1);
        requestAnimationFrame(() => setTimeout(() => {
          const total = performance.now() - start;
          if (total < 10000 && (type !== "patch" || total > 50)) {
            record("render", total, Object.assign({ type, sync_ms: Math.round(sync), upserts }, context()));
          }
        }, 0));
      }
      return result;
    };
    chat.__timed = true;
  }
  if (window.SwarmChat) wrap();
  else document.addEventListener("DOMContentLoaded", wrap);
  window.addEventListener("load", wrap);
})();
