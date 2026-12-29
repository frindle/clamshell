// Two pages of the web client in one browser: the one that connects last keeps the Mac, the other
// stops for good. Both used to take it back from each other every few seconds.
// Run: node tests/test-webclient-tabs.js
const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const code = fs.readFileSync(path.join(__dirname, '../Sources/Clamshell/Resources/webclient/client.js'), 'utf8');
const stop = code.match(/\/\/ The Mac serves one viewer per display\.[\s\S]*?\nfunction userDisconnect\(\) \{[\s\S]*?\n\}\n/)[0];
const connected = code.match(/\nfunction onConnected\(\) \{[\s\S]*?\n\}\n/)[0];

function browser() {
  const open = [];
  return class {
    constructor(name) { this.name = name; open.push(this); }
    postMessage(data) { for (const c of open) if (c !== this && c.name === this.name) c.onmessage({ data }); }
  };
}

function page(BroadcastChannel, display, attentionView = false) {
  const p = { status: '', closed: false };
  const make = new Function('BroadcastChannel', 'display', 'attentionView', 'showStatus', 'current', `
    let wantConnection = true, connectSeq = 0, reconnectTimer = null, countdownTimer = null;
    const setHostCapabilities = () => {}, updateLoginButton = () => {}, updateCaptureButton = () => {};
    const resetPhoneSetup = () => {}, resetSessionState = () => {}, hideCard = () => {};
    ${stop}${connected}
    return { onConnected, wants: () => wantConnection };`);
  const current = { timers: {}, sock: { close: () => { p.closed = true; } } };
  return Object.assign(p, make(BroadcastChannel, display, attentionView, (t) => { p.status = t; }, current));
}

test('the page that connects last keeps the Mac and the other one stops', () => {
  const B = browser();
  const first = page(B, 'a'), second = page(B, 'a');
  first.onConnected();
  assert.deepStrictEqual([first.wants(), second.wants()], [true, false]);
  assert.deepStrictEqual([first.closed, second.closed], [false, true]);
  assert.match(second.status, /open in another tab/);
  const third = page(B, 'a');
  third.onConnected();
  assert.deepStrictEqual([first.wants(), third.wants()], [false, true]);
});

test('another display and the attention view are left alone', () => {
  const B = browser();
  const a = page(B, 'a'), b = page(B, 'b'), c = page(B, 'c'), attention = page(B, 'c', true);
  a.onConnected(); attention.onConnected();
  assert.deepStrictEqual([a, b, c, attention].map((p) => p.wants()), [true, true, true, true]);
});

test('a browser without BroadcastChannel still connects', () => {
  const p = page(undefined, 'a');
  p.onConnected();
  assert.ok(p.wants());
});
