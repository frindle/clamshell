import { test } from 'node:test';
import assert from 'node:assert';
import { tapToNorm, pinchView, clampView, IDENTITY, touchMetrics } from '../Sources/Clamshell/Resources/webclient/zoom.js';

const box = { left: 0, top: 0, w: 400, h: 800 };
const frame = { w: 400, h: 800 }; // fills the box, no letterbox
const near = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} != ${b}`);

test('a tap at zoom 1 maps straight across', () => {
  const p = tapToNorm(100, 200, IDENTITY, box, frame);
  near(p.x, 0.25); near(p.y, 0.25);
});

test('a tap at zoom 2.5 maps through the scale', () => {
  const v = clampView({ s: 2.5, tx: 0, ty: 0 }, 400, 800);
  const p = tapToNorm(250, 500, v, box, frame);
  near(p.x, 250 / 2.5 / 400); near(p.y, 500 / 2.5 / 800);
});

test('a tap while zoomed and panned maps through both', () => {
  const v = clampView({ s: 2.5, tx: -300, ty: -600 }, 400, 800);
  const p = tapToNorm(100, 200, v, box, frame);
  near(p.x, ((100 + 300) / 2.5) / 400); near(p.y, ((200 + 600) / 2.5) / 800);
});

test('letterbox is accounted for', () => {
  const wide = { w: 800, h: 400 }; // shown 400x200, centred vertically in the 400x800 box
  const p = tapToNorm(200, 400, IDENTITY, box, wide);
  near(p.x, 0.5); near(p.y, 0.5);
});

test('a pinch keeps the point under the fingers and cannot leave the picture', () => {
  const start = touchMetrics({ x: 150, y: 300 }, { x: 250, y: 500 });
  const now = touchMetrics({ x: 100, y: 200 }, { x: 300, y: 600 }); // twice as far apart, same middle
  const v = pinchView(IDENTITY, start, now, 400, 800);
  near(v.s, 2);
  const under = tapToNorm(200, 400, v, box, frame);
  near(under.x, 0.5); near(under.y, 0.5);
  const out = pinchView(IDENTITY, start, touchMetrics({ x: 0, y: 0 }, { x: 4000, y: 8000 }), 400, 800);
  assert.ok(out.s <= 6 && out.tx <= 0 && out.ty <= 0);
});
