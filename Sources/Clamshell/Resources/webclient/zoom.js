// Client-side zoom and pan of the stream view (attention view). Nothing here
// reaches the Mac: the picture is scaled and moved in the page, and a tap is
// mapped back through the same transform. The view is {s, tx, ty}: the page
// draws the canvas with `translate(tx, ty) scale(s)` from its top-left corner.

export const MAX_ZOOM = 6;
export const IDENTITY = Object.freeze({ s: 1, tx: 0, ty: 0 });

/** Keeps the picture covering the w x h box: zoom 1..MAX_ZOOM, no empty edge. */
export function clampView(v, w, h) {
  const s = Math.min(MAX_ZOOM, Math.max(1, v.s));
  return { s, tx: Math.min(0, Math.max(w - w * s, v.tx)), ty: Math.min(0, Math.max(h - h * s, v.ty)) };
}

/** The view after a pinch/pan: the content point that was under `start.mid` stays under `now.mid`. */
export function pinchView(from, start, now, w, h) {
  const s = from.s * (start.dist > 0 ? now.dist / start.dist : 1);
  const cx = (start.mid.x - from.tx) / from.s, cy = (start.mid.y - from.ty) / from.s;
  const clamped = Math.min(MAX_ZOOM, Math.max(1, s));
  return clampView({ s: clamped, tx: now.mid.x - cx * clamped, ty: now.mid.y - cy * clamped }, w, h);
}

/**
 * A touch point (page coordinates) as 0..1 across the Mac picture. `box` is
 * the untransformed canvas box {left, top, w, h}; `frame` is the stream's pixel
 * size, shown letterboxed (object-fit: contain) inside it.
 */
export function tapToNorm(x, y, view, box, frame) {
  const bx = (x - box.left - view.tx) / view.s, by = (y - box.top - view.ty) / view.s;
  const scale = Math.min(box.w / frame.w, box.h / frame.h);
  const dw = frame.w * scale, dh = frame.h * scale;
  const nx = (bx - (box.w - dw) / 2) / dw, ny = (by - (box.h - dh) / 2) / dh;
  return { x: Math.min(1, Math.max(0, nx)), y: Math.min(1, Math.max(0, ny)) };
}

export function touchMetrics(a, b) {
  return { dist: Math.hypot(a.x - b.x, a.y - b.y), mid: { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 } };
}
