// Tests for webclient/phone.js: the PHONE_APPROVAL_SETUP payload, the
// PHONE_APPROVAL_STATUS reader, when the setup card and menu entry show, and
// the form. The keys are made up.
import { test } from 'node:test';
import assert from 'node:assert';
import { readFileSync } from 'node:fs';
import * as P from '../Sources/Clamshell/Resources/webclient/phone.js';
import { CAP, hostHas, setHostCapabilities } from '../Sources/Clamshell/Resources/webclient/input.js';
import { WEB_CAPS } from '../Sources/Clamshell/Resources/webclient/auth.js';

const source = (path) => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
const TOKEN = 'FakeAppToken' + '0'.repeat(18);
const USER = 'FakeUserKey' + '1'.repeat(19);
const ADDRESS = 'https://mac.example.com';
const decode = (bytes) => JSON.parse(new TextDecoder().decode(bytes));
const missing = { enabled: false, appTokenSaved: false, userKeySaved: false, baseURL: '' };
const both = { enabled: true, appTokenSaved: true, userKeySaved: true, baseURL: ADDRESS };

test('message types and capability bit match the Mac host', () => {
  assert.strictEqual(P.PHONE_APPROVAL_SETUP, 0x5D);
  assert.strictEqual(P.PHONE_APPROVAL_STATUS, 0x5E);
  assert.strictEqual(CAP.phoneApprovalSetup, 1 << 10);
  assert.notStrictEqual(WEB_CAPS & CAP.phoneApprovalSetup, 0, 'the web client sets bit 10');
  const swift = source('Sources/Clamshell/Streaming/StreamProtocol.swift');
  assert.match(swift, /case phoneApprovalSetup = 0x5D\b/);
  assert.match(swift, /case phoneApprovalStatus = 0x5E\b/);
  assert.match(swift, /static let phoneApprovalSetup = StreamCapabilities\(rawValue: 1 << 10\)/);
  assert.match(source('Sources/Clamshell/Auth/PhoneApprovalSetup.swift'), /static let maxPayloadBytes = 1024\b/);
  assert.strictEqual(P.PHONE_MAX_PAYLOAD_BYTES, 1024);
});

test('payload is the documented JSON, and an empty field is left out', () => {
  assert.deepStrictEqual(decode(P.setupPayload({ appToken: ` ${TOKEN}\n`, userKey: USER, baseURL: `${ADDRESS}/`, enable: true })),
    { v: 1, appToken: TOKEN, userKey: USER, baseURL: ADDRESS, enable: true });
  assert.deepStrictEqual(decode(P.setupPayload({ appToken: TOKEN, userKey: '  ', baseURL: '' })), { v: 1, appToken: TOKEN });
  assert.deepStrictEqual(decode(P.setupPayload({ userKey: USER, enable: false })), { v: 1, userKey: USER });
  assert.deepStrictEqual(decode(P.setupPayload({ baseURL: `${ADDRESS}:8443` })), { v: 1, baseURL: `${ADDRESS}:8443` });
  assert.deepStrictEqual(decode(P.setupPayload({ enable: true })), { v: 1, enable: true });
});

test('what the host would refuse is not sent, with the host\'s words', () => {
  const host = source('Sources/Clamshell/Auth/PhoneApprovalSetup.swift');
  const said = (values) => {
    assert.strictEqual(P.setupPayload(values), null, JSON.stringify(values));
    const text = P.phoneProblem(values);
    assert.ok(text);
    return text;
  };
  for (const bad of [TOKEN.slice(1), TOKEN + '0', TOKEN.slice(1) + '-', TOKEN.slice(1) + 'é', TOKEN.slice(1) + '٣']) {
    const text = said({ appToken: bad, userKey: USER });
    assert.strictEqual(text, 'The application token must be 30 letters and digits.');
    assert.ok(host.includes(`"${text}"`), 'the same text as the host');
  }
  const userText = said({ appToken: TOKEN, userKey: 'short' });
  assert.strictEqual(userText, 'The user key must be 30 letters and digits.');
  assert.ok(host.includes(`"${userText}"`));
  for (const bad of ['http://mac.example.com', 'https://mac.example.com/approve', 'https://mac.example.com?x=1',
    'https://mac.example.com#x', 'https://someone:pw@mac.example.com', 'https://someone@mac.example.com',
    'https://', 'mac.example.com', 'ftp://mac.example.com', 'https://mac example.com', 'https://:8443']) {
    const text = said({ baseURL: bad });
    assert.strictEqual(text, 'The web address must be https://host or https://host:port, with nothing after it.', bad);
    assert.ok(host.includes(`"${text}"`));
    assert.strictEqual(P.cleanAddress(bad), null, bad);
  }
  assert.strictEqual(said({}), 'Nothing to save.');
  assert.strictEqual(said({ appToken: '', userKey: ' ', baseURL: '', enable: false }), 'Nothing to save.');
  // Under the host's 1024 bytes: a long address is refused here, not by the host.
  const long = 'https://' + Array(20).fill('a'.repeat(60)).join('.') + '.example.com';
  assert.strictEqual(P.cleanAddress(long), long);
  assert.strictEqual(P.setupPayload({ baseURL: long }), null);
  assert.strictEqual(P.phoneProblem({ appToken: TOKEN, userKey: USER, baseURL: ADDRESS }), null);
});

test('addresses the host takes are kept as typed, less one trailing slash', () => {
  assert.strictEqual(P.cleanAddress(` ${ADDRESS}/ `), ADDRESS);
  assert.strictEqual(P.cleanAddress(`${ADDRESS}:8443`), `${ADDRESS}:8443`);
  assert.strictEqual(P.cleanAddress(`${ADDRESS}//`), null);
  assert.strictEqual(P.cleanAddress(undefined), null);
  assert.strictEqual(P.validKey(TOKEN), true);
  assert.strictEqual(P.validKey('7'.repeat(30)), true);
  assert.strictEqual(P.validKey(30), false);
});

test('the status is read only in its documented shape', () => {
  const enc = (s) => new TextEncoder().encode(s);
  // The exact bytes the Mac sends (PhoneApprovalSetupTests.testStatusSaysWhatIsSetAndNeverASecret).
  assert.deepStrictEqual(P.parseStatus(enc('{"appTokenSaved":true,"baseURL":"https://mac.example.com","enabled":true,"userKeySaved":false}')),
    { enabled: true, appTokenSaved: true, userKeySaved: false, baseURL: ADDRESS });
  for (const bad of ['', 'not json', '[]', 'null', '{"enabled":true,"appTokenSaved":true,"userKeySaved":true}',
    '{"enabled":"yes","appTokenSaved":true,"userKeySaved":true,"baseURL":""}',
    '{"enabled":true,"appTokenSaved":1,"userKeySaved":true,"baseURL":""}',
    '{"enabled":true,"appTokenSaved":true,"userKeySaved":true,"baseURL":null}']) {
    assert.strictEqual(P.parseStatus(enc(bad)), null, bad);
  }
  assert.deepStrictEqual(P.statusRows({ ...missing, baseURL: ADDRESS }),
    ['Application token: not set', 'User key: not set', `Web address: ${ADDRESS}`, 'Phone approval: off']);
  assert.deepStrictEqual(P.statusRows(both), ['Application token: saved', 'User key: saved', `Web address: ${ADDRESS}`, 'Phone approval: on']);
  assert.deepStrictEqual(P.statusRows(missing).slice(2), ['Web address: not set', 'Phone approval: off']);
});

test('the card shows after sign-in on a Mac host when a key is missing, until "not now"', () => {
  assert.deepStrictEqual(P.phoneSetupUI(true, missing, false), { menu: true, card: true });
  assert.deepStrictEqual(P.phoneSetupUI(true, { ...both, userKeySaved: false }, false), { menu: true, card: true });
  assert.deepStrictEqual(P.phoneSetupUI(true, { ...both, appTokenSaved: false }, false), { menu: true, card: true });
  assert.deepStrictEqual(P.phoneSetupUI(true, both, false), { menu: true, card: false }, 'both keys saved');
  assert.deepStrictEqual(P.phoneSetupUI(true, missing, true), { menu: true, card: false }, 'not now');
  assert.deepStrictEqual(P.phoneSetupUI(true, null, false), { menu: false, card: false }, 'no status: not a device that may');
  assert.deepStrictEqual(P.phoneSetupUI(false, missing, false), { menu: false, card: false }, 'the host does not offer it');
});

test('a Windows host shows neither the card nor the menu entry', () => {
  // The bits the Windows host puts in its challenge, read from its source.
  const bitOf = {};
  for (const m of source('WindowsShared/WireBytes.cs').matchAll(/public const uint (\w+) = 1u << (\d+);/g)) bitOf[m[1]] = 1 << Number(m[2]);
  const expr = source('WindowsServer/StreamServer.cs').match(/uint HostCapabilities\(\) =>([^;]+);/);
  assert.ok(expr, 'found HostCapabilities() in WindowsServer/StreamServer.cs');
  const names = [...expr[1].matchAll(/Caps\.(\w+)/g)].map((m) => m[1]);
  assert.ok(names.length >= 3, 'found the Windows host capabilities');
  const windows = names.reduce((bits, n) => { assert.ok(n in bitOf, n); return bits | bitOf[n]; }, 0);
  try {
    setHostCapabilities(windows);
    assert.strictEqual(hostHas(CAP.phoneApprovalSetup), false);
    assert.deepStrictEqual(P.phoneSetupUI(hostHas(CAP.phoneApprovalSetup), missing, false), { menu: false, card: false });
    setHostCapabilities(windows | CAP.phoneApprovalSetup);
    assert.deepStrictEqual(P.phoneSetupUI(hostHas(CAP.phoneApprovalSetup), missing, false), { menu: true, card: true },
      'the same status from a Mac host');
  } finally { setHostCapabilities(0); }
});

test('the address starts as what the Mac has, else this https page\'s origin', () => {
  assert.strictEqual(P.startAddress(null, ADDRESS), ADDRESS);
  assert.strictEqual(P.startAddress(missing, `${ADDRESS}:8443`), `${ADDRESS}:8443`);
  assert.strictEqual(P.startAddress({ ...missing, baseURL: 'https://other.example.com' }, ADDRESS), 'https://other.example.com');
  assert.strictEqual(P.startAddress(missing, 'http://mac.example.com:5901'), '', 'never an http origin');
  assert.strictEqual(P.startAddress(missing, ''), '');
});

// A minimal DOM: just what buildPhoneForm touches.
class El {
  constructor(tag) { this.tag = tag; this.attrs = {}; this.children = []; this.handlers = {}; this.value = ''; }
  setAttribute(k, v) { this.attrs[k] = v; }
  append(...c) { this.children.push(...c); }
  addEventListener(t, f) { this.handlers[t] = f; }
}
const fakeDoc = { createElement: (t) => new El(t) };

test('the form: secret fields that nothing fills, saves or corrects', () => {
  const f = P.buildPhoneForm(fakeDoc, { address: ADDRESS, enabled: false, onSubmit: () => true });
  assert.strictEqual(f.form.tag, 'form');
  assert.strictEqual(f.form.method, 'post');
  assert.strictEqual(f.form.noValidate, true);
  assert.strictEqual(f.form.attrs.autocomplete, 'off');
  assert.strictEqual(f.appToken.type, 'password');
  assert.strictEqual(f.userKey.type, 'password');
  for (const i of [f.appToken, f.userKey, f.baseURL]) {
    assert.strictEqual(i.tag, 'input');
    assert.strictEqual(i.attrs.autocomplete, 'off', i.id);
    assert.strictEqual(i.attrs.autocapitalize, 'off', i.id);
    assert.strictEqual(i.attrs.autocorrect, 'off', i.id);
    assert.strictEqual(i.spellcheck, false, i.id);
    assert.strictEqual(i.name, undefined, `${i.id} has no name, so a plain form post carries nothing`);
    assert.ok(i.attrs['aria-label'], i.id);
  }
  assert.strictEqual(f.appToken.value, '');
  assert.strictEqual(f.userKey.value, '');
  assert.strictEqual(f.baseURL.value, ADDRESS);
  assert.strictEqual(f.enable.type, 'checkbox');
  assert.strictEqual(f.enable.checked, true, 'turning it on is offered when it is off');
  assert.strictEqual(f.submitButton.type, 'submit');
  assert.strictEqual(f.form.children[0], f.appToken);
  assert.strictEqual(f.form.children.at(-1), f.submitButton);
  assert.strictEqual(P.buildPhoneForm(fakeDoc, { enabled: true, onSubmit: () => true }).enable, null, 'no switch when it is on');
});

test('sending clears the fields; a refused form keeps what was typed', () => {
  const got = [];
  let answer = false;
  const f = P.buildPhoneForm(fakeDoc, { address: ADDRESS, enabled: false, onSubmit: (v) => { got.push(v); return answer; } });
  f.appToken.value = TOKEN; f.userKey.value = 'short';
  let prevented = false;
  f.form.handlers.submit({ preventDefault: () => { prevented = true; } });
  assert.ok(prevented, 'the page never navigates');
  assert.deepStrictEqual(got[0], { appToken: TOKEN, userKey: 'short', baseURL: ADDRESS, enable: true });
  assert.strictEqual(f.userKey.value, 'short', 'kept to be fixed');
  answer = true;
  f.userKey.value = USER;
  f.enable.checked = false;
  f.form.handlers.submit({ preventDefault: () => {} });
  assert.deepStrictEqual(got[1], { appToken: TOKEN, userKey: USER, baseURL: ADDRESS, enable: false });
  assert.deepStrictEqual([f.appToken.value, f.userKey.value, f.baseURL.value], ['', '', '']);
});

test('nothing in phone.js stores or prints a key', () => {
  const code = source('Sources/Clamshell/Resources/webclient/phone.js').split('\n').filter((l) => !l.trim().startsWith('//')).join('\n');
  assert.doesNotMatch(code, /localStorage|sessionStorage|indexedDB|caches|document\.cookie|console\./);
});
