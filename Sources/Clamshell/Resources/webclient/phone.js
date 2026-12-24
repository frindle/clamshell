// Setting up phone approval from the browser (PHONE_APPROVAL_SETUP and
// PHONE_APPROVAL_STATUS, PROTOCOL.md "Approval from a phone"): the Pushover
// application token and user key, the web address and the switch.
// No DOM access at load time, so `node --test` can import this directly.
//
// The keys are never stored by this code (no localStorage, no IndexedDB),
// never logged, and are cleared from the form right after they are sent.

export const PHONE_APPROVAL_SETUP = 0x5D;
export const PHONE_APPROVAL_STATUS = 0x5E;
export const PHONE_MAX_PAYLOAD_BYTES = 1024;
// Only the "not now" answer is kept, under this key.
export const PHONE_DISMISSED_KEY = 'clamshell.phoneSetupDismissed';

const enc = new TextEncoder();
const dec = new TextDecoder();

// Pushover application tokens and user keys: 30 letters and digits.
export function validKey(s) { return typeof s === 'string' && /^[A-Za-z0-9]{30}$/.test(s); }

// "https://host" or "https://host:port" with nothing after it (one trailing
// slash is dropped), as a browser spells it in its Origin header, which is what
// the host compares: no default port, a punycode host. null for anything else.
export function cleanAddress(s) {
  if (typeof s !== 'string') return null;
  let t = s.trim();
  if (t.endsWith('/')) t = t.slice(0, -1);
  if (!/^https:\/\/[^/\\?#@\s]+$/.test(t)) return null;
  try { return new URL(t).origin; } catch (e) { return null; }
}

function trimmed({ appToken = '', userKey = '', baseURL = '', enable = false } = {}) {
  return { token: String(appToken).trim(), user: String(userKey).trim(), base: String(baseURL).trim(), enable: enable === true };
}

// What to tell the person when the form cannot be sent, or null.
export function phoneProblem(values) {
  const { token, user, base, enable } = trimmed(values);
  if (token && !validKey(token)) return 'The application token must be 30 letters and digits.';
  if (user && !validKey(user)) return 'The user key must be 30 letters and digits.';
  if (base && !cleanAddress(base)) return 'The web address must be https://host or https://host:port, with nothing after it.';
  if (!token && !user && !base && !enable) return 'Nothing to save.';
  return null;
}

// The wire payload, or null when the host would refuse it. An empty field is
// left out, so the Mac keeps what it has.
export function setupPayload(values) {
  if (phoneProblem(values)) return null;
  const { token, user, base, enable } = trimmed(values);
  const body = { v: 1 };
  if (token) body.appToken = token;
  if (user) body.userKey = user;
  if (base) body.baseURL = cleanAddress(base);
  if (enable) body.enable = true;
  const bytes = enc.encode(JSON.stringify(body));
  return bytes.length <= PHONE_MAX_PAYLOAD_BYTES ? bytes : null;
}

// PHONE_APPROVAL_STATUS: { enabled, appTokenSaved, userKeySaved, baseURL }, or null.
// With `result` only when it answers a setup.
export function parseStatus(payload) {
  let o;
  try { o = JSON.parse(dec.decode(payload)); } catch (e) { return null; }
  if (!o || typeof o !== 'object') return null;
  const { enabled, appTokenSaved, userKeySaved, baseURL } = o;
  if (typeof enabled !== 'boolean' || typeof appTokenSaved !== 'boolean'
    || typeof userKeySaved !== 'boolean' || typeof baseURL !== 'string') return null;
  const status = { enabled, appTokenSaved, userKeySaved, baseURL };
  if (Object.hasOwn(ANSWERS, o.result)) status.result = o.result;
  return status;
}

const ANSWERS = {
  saved: 'Saved. The Mac now has:',
  notSaved: 'The Mac could not save everything to its Keychain. A key shown as saved may still be the old one. Enter the keys again. The Mac now has:',
  refused: 'The Mac did not accept this and changed nothing. It has:',
};
// What became of the setup this status answers.
export function answerText(status) { return ANSWERS[status.result]; }

// What to show. The menu entry: the host offers setup (capability bit 10) and
// said what is set, which it tells only a device that may change it. The card
// after sign-in also needs a key missing and no "not now" in this browser.
export function phoneSetupUI(hostOffers, status, dismissed) {
  const menu = !!hostOffers && !!status;
  return { menu, card: menu && (!status.appTokenSaved || !status.userKeySaved) && !dismissed };
}

// The address to start from: the one the Mac has, else this page's origin
// when it is https.
export function startAddress(status, origin) {
  if (status && status.baseURL) return status.baseURL;
  return cleanAddress(origin || '') || '';
}

// Lines for the card: whether each key is saved, never a key.
export function statusRows(status) {
  const saved = (b) => (b ? 'saved' : 'not set');
  return [`Application token: ${saved(status.appTokenSaved)}`, `User key: ${saved(status.userKeySaved)}`,
    `Web address: ${status.baseURL || 'not set'}`, `Phone approval: ${status.enabled ? 'on' : 'off'}`];
}

// The form. `doc` is the document (injectable for tests). `onSubmit(values)`
// returns true once it has sent them; the fields are then cleared.
export function buildPhoneForm(doc, { address = '', enabled = false, onSubmit }) {
  const form = doc.createElement('form');
  form.id = 'phoneForm';
  form.method = 'post'; // never GET: a native submit would put values in the address
  form.action = '#';
  form.noValidate = true; // our messages, not the browser's
  form.setAttribute('autocomplete', 'off');
  // No `name` attributes: a form submitted without this script would carry no values.
  const field = (type, id, label, placeholder) => {
    const i = doc.createElement('input');
    i.type = type; i.id = id; i.placeholder = placeholder;
    i.setAttribute('aria-label', label);
    i.setAttribute('autocomplete', 'off'); i.setAttribute('autocapitalize', 'off'); i.setAttribute('autocorrect', 'off');
    i.spellcheck = false;
    return i;
  };
  const appToken = field('password', 'phoneAppToken', 'Pushover application token', 'Application token (empty: keep)');
  const userKey = field('password', 'phoneUserKey', 'Pushover user key', 'User key (empty: keep)');
  const baseURL = field('url', 'phoneAddress', 'Web address', 'https://host or https://host:port');
  baseURL.value = address;
  const parts = [appToken, userKey, baseURL];
  let enable = null;
  if (!enabled) {
    enable = doc.createElement('input');
    enable.type = 'checkbox'; enable.id = 'phoneEnable'; enable.checked = true;
    const label = doc.createElement('label');
    label.append(enable, ' Turn phone approval on');
    parts.push(label);
  }
  const submitButton = doc.createElement('button');
  submitButton.type = 'submit'; submitButton.textContent = 'Save on the Mac';
  parts.push(submitButton);
  form.append(...parts);
  form.addEventListener('submit', (e) => {
    e.preventDefault();
    const sent = onSubmit({ appToken: appToken.value, userKey: userKey.value, baseURL: baseURL.value,
      enable: !!(enable && enable.checked) });
    if (sent) { appToken.value = ''; userKey.value = ''; baseURL.value = ''; }
  });
  return { form, appToken, userKey, baseURL, enable, submitButton };
}
