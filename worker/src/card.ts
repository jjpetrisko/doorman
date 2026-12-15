// The email card: an MCP App that shows a saved draft in the chat with a Send button, for apps
// that show MCP Apps. Its Send calls `mail_send_draft`, which agents aren't shown, with a token
// the result carries outside what the model reads.

export const CARD_MIME = 'text/html;profile=mcp-app';
export const SEND_TOKEN_KEY = 'doorman/sendToken';
const UI_EXTENSION = 'io.modelcontextprotocol/ui';

// Whether a client's declared capabilities say it shows MCP Apps.
export function showsCards(capabilities: unknown): boolean {
    const extensions = (capabilities as { extensions?: Record<string, { mimeTypes?: unknown }> })?.extensions;
    const mimeTypes = extensions?.[UI_EXTENSION]?.mimeTypes;
    return Array.isArray(mimeTypes) && mimeTypes.includes(CARD_MIME);
}

// Self-contained: the default MCP Apps sandbox allows inline script and style and no network.
// Every value is set as text, never markup, since the agent wrote it.
export const CARD_HTML = `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="color-scheme" content="light dark">
<style>
:root {
    color-scheme: light dark;
    --surface: var(--color-background-secondary, light-dark(#f4f3ee, #2b2a27));
    --inset: var(--color-background-tertiary, light-dark(#ffffff, #353431));
    --fg: var(--color-text-primary, light-dark(#1f1e1d, #f5f4ef));
    --muted: var(--color-text-secondary, light-dark(#6b6a66, #a6a49e));
    --line: var(--color-border-primary, light-dark(#e3e1da, #45443f));
    --hover: light-dark(rgb(0 0 0 / 0.06), rgb(255 255 255 / 0.08));
}
* { box-sizing: border-box; }
[hidden] { display: none !important; }
body { margin: 0; background: transparent; color: var(--fg); font: 15px/1.5 var(--font-sans, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif); }
.card { background: var(--surface); border: 1px solid var(--line); border-radius: 16px; padding: 12px 16px 16px; }
header { display: flex; align-items: center; gap: 8px; color: var(--muted); font-size: 14px; font-weight: 500; }
header > svg { width: 18px; height: 18px; flex: none; }
#title { flex: 1; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.icon { display: grid; place-items: center; width: 30px; height: 30px; padding: 0; color: var(--muted); background: transparent; border-radius: 8px; }
.icon:hover { background: var(--hover); color: var(--fg); }
.icon svg { width: 17px; height: 17px; }
#content { margin-top: 10px; }
.mail { background: var(--inset); border-radius: 12px; padding: 0 16px; }
.row { display: flex; align-items: baseline; gap: 6px; padding: 11px 0; border-bottom: 1px solid var(--line); overflow-wrap: anywhere; }
.label { color: var(--muted); flex: none; }
.subject { font-weight: 600; }
.body { margin: 0; padding: 14px 0 16px; white-space: pre-wrap; overflow-wrap: anywhere; max-height: 360px; overflow: auto; font: inherit; }
input, textarea { flex: 1; min-width: 0; font: inherit; color: var(--fg); background: transparent; border: 0; padding: 0; outline: none; }
textarea { display: block; width: 100%; min-height: 160px; padding: 14px 0 16px; resize: vertical; }
input:focus, textarea:focus { caret-color: var(--fg); }
#editor:focus-within { box-shadow: 0 0 0 2px light-dark(#8ab4f8, #4a7fd4); }
footer { display: flex; align-items: center; gap: 10px; margin-top: 14px; }
.note { flex: 1; color: var(--muted); font-size: 13px; }
.note.error { color: light-dark(#b3261e, #f2b8b5); }
.note.done { color: var(--fg); font-weight: 600; }
button { font: inherit; font-weight: 600; border: 0; cursor: pointer; }
.primary { color: var(--surface); background: var(--fg); border-radius: 10px; padding: 7px 18px; }
.primary:hover { opacity: 0.88; }
.secondary { color: var(--fg); background: var(--inset); border-radius: 10px; padding: 7px 16px; }
.secondary:hover { background: var(--hover); }
button:disabled { opacity: 0.45; cursor: default; }
.message { color: var(--muted); padding: 16px; }
</style>
</head>
<body>
<div class="card" id="card" hidden>
<header>
<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="5" width="18" height="14" rx="2.5"/><path d="m4 7 8 6 8-6"/></svg>
<span id="title">Email draft</span>
<button class="icon" id="copy" title="Copy" aria-label="Copy email"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" aria-hidden="true"><rect x="8" y="8" width="12" height="12" rx="2.5"/><path d="M16 8V6.5A2.5 2.5 0 0 0 13.5 4h-7A2.5 2.5 0 0 0 4 6.5v7A2.5 2.5 0 0 0 6.5 16H8"/></svg></button>
<button class="icon" id="close" title="Close" aria-label="Close"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18"/></svg></button>
</header>
<div id="content">
<div class="mail" id="view"><div id="fields"></div><pre class="body" id="body"></pre></div>
<div class="mail" id="editor" hidden>
<label class="row"><span class="label">To:</span><input id="edit-to" autocomplete="off"></label>
<label class="row"><span class="label">Cc:</span><input id="edit-cc" autocomplete="off"></label>
<label class="row"><span class="label">Subject:</span><input id="edit-subject" autocomplete="off"></label>
<textarea id="edit-body" aria-label="Message"></textarea>
</div>
<footer>
<button class="secondary" id="edit" hidden>Edit</button>
<button class="secondary" id="cancel" hidden>Cancel</button>
<span class="note" id="note"></span>
<button class="primary" id="save" hidden>Save</button>
<button class="primary" id="send" hidden>Send</button>
</footer>
</div>
</div>
<div class="card message" id="message" hidden></div>
<script>
const pending = new Map();
let nextId = 1;
// The draft as saved: its id, what it holds, and the token that lets this card send it.
let current = null;

const post = (message) => window.parent.postMessage({ jsonrpc: '2.0', ...message }, '*');
const request = (method, params) => {
    const id = nextId++;
    post({ id, method, params });
    return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
};
const el = (id) => document.getElementById(id);
const textOf = (result) => (result.content || []).find((c) => c.type === 'text')?.text || '';
const show = (ids, visible) => ids.forEach((id) => { el(id).hidden = !visible; });
const addresses = (text) => text.split(/[\\s,;]+/).filter(Boolean);

function applyHost(context) {
    if (!context) return;
    const root = document.documentElement;
    if (context.theme) root.style.colorScheme = context.theme;
    for (const [name, value] of Object.entries(context.styles?.variables || {})) {
        if (value) root.style.setProperty(name, value);
    }
    if (context.styles?.css?.fonts) {
        const fonts = document.createElement('style');
        fonts.textContent = context.styles.css.fonts;
        document.head.append(fonts);
    }
}

function field(label, value, className) {
    if (!value) return;
    const row = document.createElement('div');
    const name = document.createElement('span');
    const text = document.createElement('span');
    row.className = 'row' + (className ? ' ' + className : '');
    name.className = 'label';
    name.textContent = label;
    text.textContent = value;
    row.append(...(label ? [name, text] : [text]));
    el('fields').append(row);
}

function note(text, kind) {
    el('note').textContent = text;
    el('note').className = 'note' + (kind ? ' ' + kind : '');
}

function showMessage(text) {
    el('card').hidden = true;
    el('message').hidden = false;
    el('message').textContent = text;
}

function viewing() {
    show(['view', 'edit', 'copy'], true);
    show(['editor', 'cancel', 'save'], false);
    el('edit').hidden = current.text || !current.id;
    el('send').hidden = !current.token;
}

function render(result) {
    const saved = result.structuredContent?.draft;
    if (result.structuredContent?.status === 'unconfirmed')
        return showMessage(result.structuredContent.message || 'Check Drafts in Mail before saving again.');
    if (!result.isError && !saved && result.structuredContent?.status === 'saved') {
        return showMessage(result.structuredContent.warning || 'Saved in Drafts. Send it from Mail.');
    }
    if (result.isError || !saved) return showMessage(textOf(result) || 'The draft wasn’t saved.');
    const redacted = result.structuredContent.redacted === true;
    const id = redacted ? null : result.structuredContent.draft_id;
    const text = saved.kind === 'text';
    el('title').textContent = text ? 'Text draft' : 'Email draft';
    el('copy').setAttribute('aria-label', text ? 'Copy text' : 'Copy email');
    current = { text, id: typeof id === 'string' ? id : null, draft: saved, token: redacted ? null : result._meta?.['${SEND_TOKEN_KEY}'] };
    el('fields').replaceChildren();
    field('To:', (saved.to || []).join(', '));
    field('Cc:', (saved.cc || []).join(', '));
    field('From:', saved.from);
    field('', saved.subject, 'subject');
    el('body').textContent = (saved.body || '').trimEnd();
    el('card').hidden = false;
    el('message').hidden = true;
    viewing();
    if (text) return note(redacted ? 'Some details are hidden. Sending is disabled.' : current.token ? 'Your Mac approval settings apply.' : 'Draft only. Copy this text to Messages.');
    if (current.id && !saved.to?.length && !saved.cc?.length && !result.structuredContent.warning)
        return note('Saved in Drafts. Add a recipient before sending.');
    note(redacted ? 'Some details are hidden. Edit and send this draft in Mail.' : result.structuredContent.warning || (current.token ? 'Saved in Drafts' : 'Saved in Drafts. Send it from Mail.'));
}

function startEditing() {
    const saved = current.draft;
    el('edit-to').value = (saved.to || []).join(', ');
    el('edit-cc').value = (saved.cc || []).join(', ');
    el('edit-subject').value = saved.subject || '';
    el('edit-body').value = (saved.body || '').trimEnd();
    show(['view', 'edit', 'send', 'copy'], false);
    show(['editor', 'cancel', 'save'], true);
    note('');
    el('edit-body').focus();
}

async function call(name, args, busy, failed) {
    const controls = ['save', 'send', 'cancel', 'edit', 'edit-to', 'edit-cc', 'edit-subject', 'edit-body'].map(el);
    controls.forEach((b) => { b.disabled = true; });
    note(busy);
    try {
        const result = await request('tools/call', { name, arguments: args });
        if (result.isError) note(textOf(result) || failed, 'error');
        return result.isError ? null : result;
    } catch {
        note(name === 'messages_send_draft' ? 'Check Messages before sending again.' : name === 'mail_send_draft' ? 'Delivery is uncertain. A missing Sent copy does not mean it failed. Verify delivery before resending.' : 'Check Drafts in Mail before saving again.', 'error');
        return null;
    } finally {
        controls.forEach((b) => { b.disabled = false; });
    }
}

async function save() {
    const result = await call(
        'mail_update_draft',
        {
            draft_id: current.id,
            to: addresses(el('edit-to').value),
            cc: addresses(el('edit-cc').value),
            subject: el('edit-subject').value,
            body: el('edit-body').value,
        },
        'Saving…',
        'Doorman couldn’t save your changes.',
    );
    if (!result) return;
    render(result);

}

async function send() {
    const result = await call(
        current.text ? 'messages_send_draft' : 'mail_send_draft',
        { draft_id: current.id, token: current.token },
        'Sending…',
        current.text ? 'Doorman couldn’t send this text.' : 'Doorman couldn’t send this email.',
    );
    if (!result) return;
    show(['send', 'edit'], false);
    if (current.text) {
        const status = result.structuredContent?.status;
        if (status === 'pending') return note('Waiting for your approval in Doorman.');
        if (status !== 'sent') return note('Check Messages before sending again.', 'error');
    }
    if (result.structuredContent?.status === 'sent') note(result.structuredContent.warning || 'Sent', 'done');
    else note('Delivery is uncertain. A missing Sent copy does not mean it failed. Verify delivery before resending.', 'error');
}

async function copy() {
    const saved = current.draft;
    const text = current.text ? saved.body : [
        'To: ' + (saved.to || []).join(', '),
        ...(saved.cc?.length ? ['Cc: ' + saved.cc.join(', ')] : []),
        'Subject: ' + (saved.subject || ''),
        '',
        (saved.body || '').trimEnd(),
    ].join('\\n');
    try {
        await navigator.clipboard.writeText(text);
    } catch {
        const area = document.createElement('textarea');
        area.value = text;
        document.body.append(area);
        area.select();
        document.execCommand('copy');
        area.remove();
    }
    note('Copied');
}

function toggleClosed() {
    const closing = !el('content').hidden;
    el('content').hidden = closing;
    el('copy').hidden = closing || !el('editor').hidden;
    el('title').textContent = current.text ? 'Text draft' : closing ? 'Email draft: ' + (current.draft.subject || '') : 'Email draft';
    el('close').title = closing ? 'Show' : 'Close';
    el('close').setAttribute('aria-label', el('close').title);
    el('close').style.transform = closing ? 'rotate(45deg)' : '';
}

el('edit').addEventListener('click', startEditing);
el('cancel').addEventListener('click', () => { viewing(); note('Saved in Drafts'); });
el('save').addEventListener('click', save);
el('send').addEventListener('click', send);
el('copy').addEventListener('click', copy);
el('close').addEventListener('click', toggleClosed);

window.addEventListener('message', (event) => {
    if (event.source !== window.parent) return;
    const message = event.data;
    if (!message || message.jsonrpc !== '2.0') return;
    if (message.method === undefined) {
        const waiting = pending.get(message.id);
        if (!waiting) return;
        pending.delete(message.id);
        if (message.error) waiting.reject(message.error);
        else waiting.resolve(message.result);
    } else if (message.method === 'ui/notifications/tool-result') {
        render(message.params);
    } else if (message.method === 'ui/notifications/host-context-changed') {
        applyHost(message.params);
    } else if (message.id !== undefined) {
        post({ id: message.id, result: {} });
    }
});

new ResizeObserver(() => {
    post({
        method: 'ui/notifications/size-changed',
        params: { height: Math.ceil(document.documentElement.getBoundingClientRect().height) },
    });
}).observe(document.body);

request('ui/initialize', {
    appInfo: { name: 'Doorman', version: '1' },
    appCapabilities: {},
    protocolVersion: '2026-01-26',
}).then((result) => {
    applyHost(result?.hostContext);
    post({ method: 'ui/notifications/initialized', params: {} });
});
</script>
</body>
</html>`;

// Apps keep a card by its address, so the address changes whenever the card does.
function fnv1a(text: string): string {
    let hash = 0x811c9dc5;
    for (let i = 0; i < text.length; i++) hash = Math.imul(hash ^ text.charCodeAt(i), 0x01000193);
    return (hash >>> 0).toString(16);
}

export const CARD_URI = `ui://doorman/draft-${fnv1a(CARD_HTML)}`;
