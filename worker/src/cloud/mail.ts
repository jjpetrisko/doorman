import { ImapFlow, type ListResponse } from 'imapflow';
import PostalMime, { type Address, type Email as Parsed } from 'postal-mime';
import { base64url, sha256 } from '../crypto';
import { excerpt } from '../redact';
import { type Attachment, compose, sentCopy } from './mime';
import * as smtp from './smtp';

// iCloud Mail over IMAP and SMTP, answering the same operations, in the same shapes, as Mail on
// the Mac (mac/Sources/DoormanCore/MailStore.swift and MailActions.swift). Redaction, search
// matching and the owner's settings are applied by the caller exactly as for the Mac.

export type CloudAccount = { attempt?: string; address: string; password: string; name: string };

type Result = { ok: true; result: unknown } | { ok: false; error: string };

const SCAN_BATCH = 50;
const PER_FOLDER = 50;
const SNIPPET_BYTES = 16_384;
const MAX_TEXT = 20_000;
const MAX_ALL_PARTS = 400_000;
const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024;
const MAX_ATTACHMENT_TEXT = 50_000;
const THREAD_LIMIT = 25;

export class CloudMailError extends Error {}

export async function withImap<T>(
    account: CloudAccount,
    work: (client: ImapFlow) => Promise<T>,
    verifying = false,
): Promise<T> {
    const client = new ImapFlow({
        host: 'imap.mail.me.com',
        port: 993,
        secure: true,
        // iCloud signs in with the part of the address before the @.
        auth: { user: account.address.split('@')[0] ?? '', pass: account.password },
        logger: false,
        disableAutoIdle: true,
        disableCompression: true,
        disableAutoEnable: verifying,
        connectionTimeout: 15_000,
        greetingTimeout: 10_000,
        socketTimeout: 60_000,
    });
    // A socket fault outside the connect promise must not abort the relay event.
    client.on('error', () => client.close());
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
        if (verifying) {
            await Promise.race([
                client.connect(),
                new Promise<never>((_, reject) => {
                    timer = setTimeout(
                        () =>
                            reject(new CloudMailError('iCloud Mail did not answer the incoming mail check.')),
                        20_000,
                    );
                }),
            ]);
        } else await client.connect();
        return await work(client);
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        if (verifying) client.close();
        else await client.logout().catch(() => client.close());
    }
}

// Signs in to both servers without changing anything.
export async function verify(account: CloudAccount, outgoing?: () => void): Promise<void> {
    await withImap(account, async () => {}, true).catch((error: { authenticationFailed?: boolean }) => {
        if (error instanceof CloudMailError) throw error;
        throw new CloudMailError(
            error.authenticationFailed
                ? 'iCloud refused the password.'
                : 'Doorman couldn’t reach iCloud Mail.',
        );
    });
    outgoing?.();
    try {
        await smtp.verify(account);
    } catch (error) {
        if (error instanceof smtp.SmtpError) throw error;
        throw new CloudMailError('Doorman couldn’t reach the outgoing iCloud server.');
    }
}

// MARK: Ids

// 120 bits fit the tools' 20-character id limit.
export async function threadKey(root: string): Promise<string> {
    return (await sha256(root)).slice(0, 20);
}

function fnv1a(text: string): string {
    let hash = 0x811c9dc5;
    for (let i = 0; i < text.length; i++) hash = Math.imul(hash ^ text.charCodeAt(i), 0x01000193);
    return (hash >>> 0).toString(36);
}

// IMAP UIDs are only meaningful within one account and mailbox generation.
export async function messageId(address: string, path: string, generation: bigint, uid: number) {
    const binding = await threadKey(JSON.stringify([address, path, String(generation), uid]));
    return [fnv1a(path), uid, binding].join('.');
}

async function sourceDigest(source: Uint8Array) {
    return base64url(new Uint8Array(await crypto.subtle.digest('SHA-256', new Uint8Array(source))));
}

function role(folder: ListResponse): string | null {
    const special: Record<string, string> = {
        '\\Inbox': 'inbox',
        '\\Sent': 'sent',
        '\\Drafts': 'drafts',
        '\\Trash': 'trash',
        '\\Junk': 'junk',
        '\\Archive': 'archive',
    };
    if (folder.specialUse && special[folder.specialUse]) return special[folder.specialUse] ?? null;
    const byName: Record<string, string> = {
        inbox: 'inbox',
        'sent messages': 'sent',
        drafts: 'drafts',
        'deleted messages': 'trash',
        junk: 'junk',
        archive: 'archive',
    };
    return byName[folder.path.toLowerCase()] ?? null;
}

async function folders(client: ImapFlow): Promise<ListResponse[]> {
    return (await client.list()).filter((f) => !f.flags.has('\\Noselect'));
}

// A message's whole source and arrival date in the open folder, or null if it's gone.
async function source(client: ImapFlow, uid: number): Promise<{ source: Uint8Array; date: Date } | null> {
    const message = await client.fetchOne(
        String(uid),
        { uid: true, internalDate: true, source: true },
        { uid: true },
    );
    return message && message.source !== undefined
        ? { source: message.source, date: new Date(message.internalDate ?? 0) }
        : null;
}

async function folderWithRole(client: ImapFlow, wanted: string, fallback: string): Promise<string> {
    return (await folders(client)).find((f) => role(f) === wanted)?.path ?? fallback;
}

// MARK: Formatting

function person(address: Address | undefined): string {
    if (!address) return '';
    if ('group' in address && address.group) return address.name;
    const mailbox = address as { name: string; address: string };
    return mailbox.name ? `${mailbox.name} <${mailbox.address}>` : mailbox.address;
}

function people(list: Address[] | undefined): string[] {
    return (list ?? []).flatMap((a) => ('group' in a && a.group ? a.group.map(person) : [person(a)]));
}

function bareAddresses(list: Address[] | undefined): string[] {
    return (list ?? []).flatMap((a) =>
        'group' in a && a.group ? a.group.map((m) => m.address) : [(a as { address: string }).address],
    );
}

// A stranger's text as one short visible line (MailActions.oneLine).
function oneLine(text: string): string {
    const line = text.replace(/[\p{C}\p{Z}\s]+/gu, ' ').trim();
    return line.length > 120 ? `${line.slice(0, 119).replace(/[\uD800-\uDBFF]$/, '')}…` : line;
}

const iso = (date: Date) => date.toISOString().replace(/\.\d{3}Z$/, 'Z');

const ENTITIES: Record<string, string> = {
    amp: '&',
    lt: '<',
    gt: '>',
    quot: '"',
    apos: "'",
    nbsp: ' ',
    ensp: ' ',
    emsp: ' ',
    thinsp: ' ',
    copy: '©',
    reg: '®',
    trade: '™',
    hellip: '…',
    mdash: '—',
    ndash: '–',
    lsquo: '‘',
    rsquo: '’',
    ldquo: '“',
    rdquo: '”',
    bull: '•',
    middot: '·',
    laquo: '«',
    raquo: '»',
    euro: '€',
    pound: '£',
    deg: '°',
    times: '×',
    zwnj: '\u200c',
    zwj: '\u200d',
    shy: '\u00ad',
};

function entity(match: string, name: string): string {
    if (name[0] !== '#') return ENTITIES[name.toLowerCase()] ?? match;
    const code =
        name[1] === 'x' || name[1] === 'X' ? Number.parseInt(name.slice(2), 16) : Number(name.slice(1));
    return code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : '';
}

// As HTMLText on the Mac, so a code split by markup, entities or table cells reads as it shows
// and redaction finds it: all whitespace, written or decoded, is one space; cells are separated
// by a space. Line breaks from tags are held as a private-use mark until then.
const BREAK = '\uE000';

export function plainText(email: Parsed): string {
    return email.text || htmlText(email.html ?? '');
}

function htmlText(html: string): string {
    return html
        .replace(/<!--[\s\S]*?-->|<(script|style|head|title|template)\b[^>]*>[\s\S]*?<\/\1\s*>/gi, '')
        .replace(/<\/?(?:p|h[1-6]|blockquote|table|ul|ol|pre)\b[^>]*>/gi, BREAK + BREAK)
        .replace(
            /<\/?(?:div|tr|li|hr|dt|dd|section|article|header|footer|address)\b[^>]*>|<br\b[^>]*>/gi,
            BREAK,
        )
        .replace(/<\/?t[dh]\b[^>]*>/gi, ' ')
        .replace(/<[^>]*>/g, '')
        .replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);?/gi, entity)
        .replace(/\p{Cf}|\u034f/gu, '')
        .replace(/[\s\p{Zs}]+/gu, ' ')
        .replace(new RegExp(` *(?:${BREAK} *)+`, 'g'), (run) => (run.split(BREAK).length > 2 ? '\n\n' : '\n'))
        .trim();
}

const parse = (source: Uint8Array) => PostalMime.parse(source, { forceRfc822Attachments: true });

// The conversation an email belongs to: the first message it refers back to, or itself.
function threadRoot(email: Parsed): string {
    return (
        email.references?.trim().split(/\s+/)[0] || email.inReplyTo?.trim() || email.messageId?.trim() || ''
    );
}

// MARK: Operations

export type OutgoingArgs = {
    to?: string[];
    cc?: string[];
    bcc?: string[];
    subject?: string;
    body?: string;
    in_reply_to?: string;
    forward_of?: string;
};

// An email built for sending or saving, and what the owner is shown before approving it.
export type Built = {
    message: string;
    originalDigest?: string;
    recipients: string[];
    shown: {
        from: string;
        to: string[];
        cc: string[];
        bcc: string[];
        subject: string;
        content: string;
        attachments: string[];
    };
    messageId: string;
    // What is being replied to or forwarded, as the owner should see it.
    context: string | null;
};

type StoredDraft = {
    claimed?: boolean;
    account: string;
    originalDigest?: string;
    messageId: string;
    digest: string;
    uid?: number;
    uidValidity?: string;
    args: OutgoingArgs;
};

export class CloudMail {
    constructor(
        private readonly account: CloudAccount,
        private readonly storage: DurableObjectStorage,
        private readonly mayWrite: (operation: 'send' | 'draft') => Promise<boolean>,
    ) {}

    async requireWrite(operation: 'send' | 'draft'): Promise<void> {
        if (!(await this.mayWrite(operation)))
            throw new CloudMailError('Access changed. The mail operation was cancelled.');
    }

    async run(op: string, args: Record<string, unknown>): Promise<Result> {
        try {
            return { ok: true, result: await this.operation(op, args) };
        } catch (error) {
            return {
                ok: false,
                error:
                    error instanceof CloudMailError || error instanceof smtp.SmtpError
                        ? error.message
                        : 'iCloud Mail couldn’t complete this request.',
            };
        }
    }

    private operation(op: string, args: Record<string, unknown>): Promise<unknown> {
        switch (op) {
            case 'mail_list_folders':
                return this.listFolders();
            case 'mail_search':
                return this.scan(args);
            case 'mail_read':
                return this.read(String(args.id), args.all_parts === true);
            case 'mail_read_thread':
                return this.readThread(String(args.thread_id));
            case 'mail_get_attachment':
                return this.attachment(String(args.id), Number(args.index));
            case 'mail_create_draft':
                return this.saveDraft(args as OutgoingArgs);
            case 'mail_update_draft':
                return this.updateDraft(String(args.draft_id), args as OutgoingArgs);
            default:
                throw new CloudMailError(`iCloud Mail doesn’t support ${op}.`);
        }
    }

    private async listFolders() {
        return withImap(this.account, async (client) => {
            const list = await client.list({ statusQuery: { messages: true, unseen: true } });
            return {
                folders: list
                    .filter((f) => !f.flags.has('\\Noselect'))
                    .map((f) => ({
                        id: fnv1a(f.path),
                        name: f.path,
                        role: role(f),
                        total: f.status?.messages ?? 0,
                        unread: f.status?.unseen ?? 0,
                    })),
            };
        });
    }

    // A fixed batch of candidates, newest first across folders, filtered only by structured
    // fields; free-text matching happens in the Worker on redacted text. The cursor holds, per
    // folder, the uid below which the next batch starts (0: that folder is done).
    private async scan(args: Record<string, unknown>) {
        const position: Record<string, number> = args.cursor ? JSON.parse(atob(String(args.cursor))) : {};
        const includeBodies = typeof args.query === 'string' && args.query !== '';
        return withImap(this.account, async (client) => {
            const all = (await client.list({ statusQuery: { messages: true } })).filter(
                (f) => !f.flags.has('\\Noselect'),
            );
            const named = args.folder ? all.filter((f) => fnv1a(f.path) === args.folder) : all;
            if (args.folder && !named.length) throw new CloudMailError('Unknown folder id.');
            const searched = named.filter((f) => f.status?.messages !== 0);
            const candidates: {
                folder: ListResponse;
                generation: bigint;
                uid: number;
                date: Date;
                source: Uint8Array;
                unread: boolean;
                last: boolean;
            }[] = [];
            for (const folder of searched) {
                const below = position[fnv1a(folder.path)];
                if (below === 0 || below === 1) continue;
                const { uidValidity: generation } = await client.mailboxOpen(folder.path, { readOnly: true });
                const found =
                    (await client.search(
                        {
                            ...(below ? { uid: `1:${below - 1}` } : {}),
                            ...(typeof args.from === 'string' ? { from: args.from } : {}),
                            ...(typeof args.to === 'string' ? { to: args.to } : {}),
                            ...(typeof args.since === 'string' ? { since: args.since } : {}),
                            ...(typeof args.before === 'string' ? { before: args.before } : {}),
                            ...(args.unread === true ? { seen: false } : {}),
                        },
                        { uid: true },
                    )) || [];
                const uids = found.sort((a, b) => a - b).slice(-PER_FOLDER);
                if (!uids.length) continue;
                const messages = await client.fetchAll(
                    uids.join(','),
                    { uid: true, internalDate: true, flags: true },
                    { uid: true },
                );
                for (const m of messages) {
                    candidates.push({
                        folder,
                        generation,
                        uid: m.uid,
                        date: new Date(m.internalDate ?? 0),
                        source: new Uint8Array(),
                        unread: !m.flags?.has('\\Seen'),
                        last: m.uid === uids[0] && found.length <= PER_FOLDER,
                    });
                }
            }
            // Newest first across folders, but highest uid first within each, so a folder's place
            // is always "every uid above here is done" even where moved-in mail has older dates.
            const queues = new Map<string, typeof candidates>();
            for (const c of candidates.sort((a, b) => b.uid - a.uid)) {
                const key = fnv1a(c.folder.path);
                queues.set(key, [...(queues.get(key) ?? []), c]);
            }
            const taken: typeof candidates = [];
            while (taken.length < SCAN_BATCH) {
                let next: (typeof candidates)[number] | undefined;
                for (const queue of queues.values()) {
                    const head = queue[0];
                    if (head && (!next || head.date > next.date)) next = head;
                }
                if (!next) break;
                queues.get(fnv1a(next.folder.path))?.shift();
                taken.push(next);
            }
            // Only the emails kept are downloaded, and only their start, for the snippet.
            const byFolder = Map.groupBy(taken, (c) => c.folder.path);
            for (const [path, group] of byFolder) {
                const mailbox = await client.mailboxOpen(path, { readOnly: true });
                if (mailbox.uidValidity !== group[0]?.generation)
                    throw new CloudMailError('Mailbox changed. Search again.');
                const sources = await client.fetchAll(
                    group.map((c) => c.uid).join(','),
                    { uid: true, source: { maxLength: SNIPPET_BYTES } },
                    { uid: true },
                );
                for (const c of group)
                    c.source = sources.find((m) => m.uid === c.uid)?.source ?? new Uint8Array();
            }
            const cursor = { ...position };
            const hits = [];
            const threads: Record<string, string> = {};
            for (const candidate of taken) {
                const key = fnv1a(candidate.folder.path);
                cursor[key] = candidate.last ? 0 : candidate.uid;
                const email = await parse(candidate.source);
                const text = plainText(email).replace(/\s+/g, ' ').trim();
                const partial = candidate.source.length >= SNIPPET_BYTES;
                const snippet = excerpt(text, 300, partial);
                const body = includeBodies ? excerpt(plainText(email), 4000, partial) : null;
                const root = threadRoot(email);
                const thread = root ? await threadKey(root) : null;
                if (thread) threads[`cloud:thread:${thread}`] = root;
                hits.push({
                    id: await messageId(
                        this.account.address,
                        candidate.folder.path,
                        candidate.generation,
                        candidate.uid,
                    ),
                    folder: candidate.folder.path,
                    from: person(email.from),
                    match_to: args.match_to ? people(email.to) : undefined,
                    subject: email.subject ?? '',
                    date: iso(candidate.date),
                    unread: candidate.unread,
                    thread_id: thread,
                    snippet: snippet.text,
                    snippet_truncated: snippet.cut,
                    match_body: body?.text ?? null,
                    match_body_truncated: body?.cut ?? false,
                    position: btoa(JSON.stringify(cursor)),
                });
            }
            if (Object.keys(threads).length) await this.storage.put(threads);
            const done = searched.every((f) => cursor[fnv1a(f.path)] === 0) || candidates.length === 0;
            return { hits, next_cursor: done ? null : btoa(JSON.stringify(cursor)) };
        });
    }

    // Opens the folder a message id names and fetches its whole source.
    private async fetch(client: ImapFlow, id: string) {
        const [folderKey, uidText] = id.split('.');
        const folder = (await folders(client)).find((f) => fnv1a(f.path) === folderKey);
        const uid = Number(uidText);
        if (!folder || !Number.isInteger(uid) || uid <= 0) throw new CloudMailError('Unknown message id.');
        const mailbox = await client.mailboxOpen(folder.path, { readOnly: true });
        if (id !== (await messageId(this.account.address, folder.path, mailbox.uidValidity, uid)))
            throw new CloudMailError('Message reference expired. Search again.');
        const message = await source(client, uid);
        if (!message) throw new CloudMailError('Unknown message id.');
        return { folder, uid, ...message };
    }

    private async describe(folder: ListResponse, id: string, date: Date, email: Parsed, allParts: boolean) {
        const root = threadRoot(email);
        const thread = root ? await threadKey(root) : null;
        if (thread) await this.storage.put(`cloud:thread:${thread}`, root);
        // As the Mac's all parts: the HTML also as it reads, so redaction sees a code it hides.
        const text = allParts
            ? [email.text, email.html && htmlText(email.html), email.html].filter(Boolean).join('\n\n')
            : plainText(email);
        const body = excerpt(text, allParts ? MAX_ALL_PARTS : MAX_TEXT);
        return {
            id,
            subject: email.subject ?? '',
            from: person(email.from),
            date: iso(date),
            folder: folder.path,
            message_id: email.messageId ?? null,
            thread_id: thread,
            to: people(email.to),
            cc: people(email.cc),
            body: body.text,
            body_truncated: body.cut,
            contains_email: email.attachments.some((a) => a.mimeType === 'message/rfc822'),
            all_parts: allParts,
            attachments: email.attachments.filter((a) => a.filename).map((a) => a.filename),
        };
    }

    private async read(id: string, allParts: boolean) {
        return withImap(this.account, async (client) => {
            const { folder, date, source } = await this.fetch(client, id);
            return this.describe(folder, id, date, await parse(source), allParts);
        });
    }

    private async readThread(threadId: string) {
        const root = await this.storage.get<string>(`cloud:thread:${threadId}`);
        if (!root) throw new CloudMailError('Unknown thread id.');
        return withImap(this.account, async (client) => {
            const found: { folder: ListResponse; generation: bigint; uid: number; date: Date }[] = [];
            for (const folder of await folders(client)) {
                if (role(folder) === 'trash' || role(folder) === 'junk') continue;
                const { uidValidity: generation } = await client.mailboxOpen(folder.path, { readOnly: true });
                const uids =
                    (await client.search(
                        {
                            or: [
                                { header: { 'message-id': root } },
                                { header: { references: root } },
                                { header: { 'in-reply-to': root } },
                            ],
                        },
                        { uid: true },
                    )) || [];
                if (!uids.length) continue;
                for (const m of await client.fetchAll(
                    uids.join(','),
                    { uid: true, internalDate: true },
                    { uid: true },
                )) {
                    found.push({ folder, generation, uid: m.uid, date: new Date(m.internalDate ?? 0) });
                }
            }
            const newest = found
                .sort((a, b) => b.date.getTime() - a.date.getTime())
                .slice(0, THREAD_LIMIT * 4);
            if (!newest.length) throw new CloudMailError('Unknown thread id.');
            const messages = [];
            for (const m of newest) {
                const mailbox = await client.mailboxOpen(m.folder.path, { readOnly: true });
                if (mailbox.uidValidity !== m.generation)
                    throw new CloudMailError('Mailbox changed. Search again.');
                const id = await messageId(this.account.address, m.folder.path, m.generation, m.uid);
                const fetched = await source(client, m.uid);
                if (fetched) {
                    const parsed = await parse(fetched.source);
                    if (threadRoot(parsed) !== root) continue;
                    messages.unshift(await this.describe(m.folder, id, m.date, parsed, false));
                    if (messages.length === THREAD_LIMIT) break;
                }
            }
            return { messages };
        });
    }

    private async attachment(id: string, index: number) {
        return withImap(this.account, async (client) => {
            const { source } = await this.fetch(client, id);
            const email = await parse(source);
            if (email.attachments.some((a) => a.mimeType === 'message/rfc822')) {
                throw new CloudMailError(
                    'This email has another email attached inside it, so Doorman won’t pass on its attachments.',
                );
            }
            const named = email.attachments.filter((a) => a.filename);
            const file = named[index];
            if (!file) throw new CloudMailError('That attachment isn’t in this email.');
            const bytes =
                typeof file.content === 'string'
                    ? new TextEncoder().encode(file.content)
                    : new Uint8Array(file.content as ArrayBuffer);
            if (bytes.length > MAX_ATTACHMENT_BYTES)
                throw new CloudMailError('That attachment is larger than 10 MB.');
            const result: Record<string, unknown> = {
                subject: email.subject ?? '',
                from: bareAddresses(email.from ? [email.from] : [])[0] ?? '',
                email_id: id,
                index,
                name: file.filename,
                mime_type: file.mimeType,
                size: bytes.length,
            };
            if (file.mimeType.startsWith('text/')) {
                const text = excerpt(new TextDecoder().decode(bytes), MAX_ATTACHMENT_TEXT);
                result.text = text.text;
                result.text_truncated = text.cut;
            } else {
                let binary = '';
                for (let i = 0; i < bytes.length; i += 0x8000)
                    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
                result.data_base64 = btoa(binary);
            }
            return result;
        });
    }

    // MARK: Building

    // Builds `args` as an email from the owner, threading a reply under its original and carrying
    // a forward's text and named attachments. What it returns is exactly what would go out.
    async build(args: OutgoingArgs, client?: ImapFlow): Promise<Built> {
        if (/\p{Cc}/u.test(args.subject ?? ''))
            throw new CloudMailError('The subject can’t contain line breaks or control characters.');
        if (args.in_reply_to !== undefined && args.forward_of !== undefined) {
            throw new CloudMailError('Choose either a reply or a forward.');
        }
        const work = async (c: ImapFlow | undefined): Promise<Built> => {
            const original = args.in_reply_to ?? args.forward_of;
            let headers: { inReplyTo?: string; references?: string } = {};
            let content = args.body ?? '';
            let attachments: Attachment[] = [];
            let context: string | null = null;
            let originalDigest: string | undefined;
            if (original && c) {
                const { source, date } = await this.fetch(c, original);
                originalDigest = await sourceDigest(source);
                const email = await parse(source);
                const sender = bareAddresses(email.from ? [email.from] : [])[0] ?? '';
                context = `${args.in_reply_to ? 'Replying to' : 'Forwarding'} “${oneLine(email.subject ?? '')}” from ${oneLine(sender)}`;
                if (args.in_reply_to) {
                    const id = email.messageId?.trim();
                    headers = id
                        ? {
                              inReplyTo: id,
                              references: [email.references?.trim() || email.inReplyTo?.trim(), id]
                                  .filter(Boolean)
                                  .join(' '),
                          }
                        : {};
                } else {
                    if (email.attachments.some((a) => a.mimeType === 'message/rfc822' || !a.filename)) {
                        throw new CloudMailError(
                            'This email has parts Doorman can’t show you, so it won’t forward it.',
                        );
                    }
                    content += [
                        '\n\nBegin forwarded message:\n',
                        `From: ${person(email.from)}`,
                        `Subject: ${email.subject ?? ''}`,
                        `Date: ${iso(email.date ? new Date(email.date) : date)}`,
                        `To: ${people(email.to).join(', ')}`,
                        '',
                        plainText(email),
                    ].join('\n');
                    attachments = email.attachments.map((a) => ({
                        name: a.filename ?? '',
                        type: a.mimeType,
                        data:
                            typeof a.content === 'string'
                                ? new TextEncoder().encode(a.content)
                                : new Uint8Array(a.content as ArrayBuffer),
                    }));
                }
            }
            const token = crypto.randomUUID().replace(/-/g, '').slice(0, 16);
            const domain = this.account.address.split('@')[1] ?? 'icloud.com';
            const message = compose({
                from: { name: this.account.name, address: this.account.address },
                to: args.to ?? [],
                cc: args.cc ?? [],
                subject: args.subject ?? '',
                body: content,
                messageId: `<${token}@${domain}>`,
                date: new Date(),
                ...headers,
                attachments,
            });
            return {
                message,
                originalDigest,
                recipients: [...(args.to ?? []), ...(args.cc ?? []), ...(args.bcc ?? [])],
                messageId: `<${token}@${domain}>`,
                context,
                shown: {
                    from: this.account.address,
                    to: args.to ?? [],
                    cc: args.cc ?? [],
                    bcc: args.bcc ?? [],
                    subject: args.subject ?? '',
                    content,
                    attachments: attachments.map((a) => a.name),
                },
            };
        };
        if (client) return work(client);
        return args.in_reply_to || args.forward_of ? withImap(this.account, work) : work(undefined);
    }

    // Sends a built email, then files a copy in Sent as Mail would.
    async deliver(built: Built, verifyDraft?: () => Promise<void>): Promise<void> {
        await smtp.send(this.account, built.recipients, built.message, undefined, async () => {
            await verifyDraft?.();
            await this.requireWrite('send');
        });
        await withImap(this.account, async (client) => {
            const sent = await folderWithRole(client, 'sent', 'Sent Messages');
            await client.append(sent, sentCopy(built.message, built.shown.bcc), ['\\Seen']);
        }).catch(() => {});
    }

    // Recipients the owner has never emailed, judged from the Sent folder.
    async newRecipients(addresses: string[]): Promise<string[]> {
        return withImap(this.account, async (client) => {
            await client.mailboxOpen(await folderWithRole(client, 'sent', 'Sent Messages'), {
                readOnly: true,
            });
            const fresh: string[] = [];
            for (const address of addresses) {
                // SEARCH matches substrings, so each hit's own recipients are checked exactly.
                const uids = (
                    (await client.search(
                        { or: [{ to: address }, { cc: address }, { bcc: address }] },
                        { uid: true },
                    )) || []
                ).slice(-20);
                const sent = uids.length
                    ? await client.fetchAll(uids.join(','), { uid: true, envelope: true }, { uid: true })
                    : [];
                const exact = sent.some((m) =>
                    [...(m.envelope?.to ?? []), ...(m.envelope?.cc ?? []), ...(m.envelope?.bcc ?? [])].some(
                        (r) => r.address?.toLowerCase() === address.toLowerCase(),
                    ),
                );
                if (!exact) fresh.push(address);
            }
            return fresh;
        });
    }

    // MARK: Drafts

    private async saveDraft(args: OutgoingArgs, expected?: StoredDraft) {
        if (args.forward_of) throw new CloudMailError('Drafts can’t forward an email.');
        return withImap(this.account, async (client) => {
            const built = await this.build(args, client);
            if (expected && expected.originalDigest !== built.originalDigest)
                throw new CloudMailError('The original email changed. Edit this reply in Mail.');
            const folder = await folderWithRole(client, 'drafts', 'Drafts');
            await this.requireWrite('draft');
            const saved = await client
                .append(folder, built.message, ['\\Draft', '\\Seen'])
                .catch((error: unknown) => {
                    const status = (error as { responseStatus?: string } | null)?.responseStatus;
                    if (status === 'NO' || status === 'BAD') return false;
                    return null;
                });
            if (saved === null)
                return {
                    status: 'unconfirmed',
                    draft_id: null,
                    message: 'Check Drafts in Mail before trying to save again.',
                };
            if (!saved) throw new CloudMailError('iCloud couldn’t save the draft.');
            const id = built.messageId.slice(1, 17);
            const draft: StoredDraft = {
                account: this.account.address,
                originalDigest: built.originalDigest,
                messageId: built.messageId,
                digest: await sha256(built.message),
                uid: saved.uid,
                uidValidity: saved.uidValidity?.toString(),
                args,
            };
            try {
                await this.storage.put(`cloud:draft:${id}`, draft);
            } catch {
                return { status: 'saved', draft_id: null, warning: 'Draft saved. Finish it in Mail.' };
            }
            return {
                status: 'saved',
                draft_id: id,
                draft: {
                    from: built.shown.from,
                    to: built.shown.to,
                    cc: built.shown.cc,
                    subject: built.shown.subject,
                    body: (args.body ?? '').trimEnd(),
                },
            };
        });
    }

    // The draft as saved and its uid, if it's still in Drafts exactly as Doorman saved it.
    private async ownDraft(
        client: ImapFlow,
        id: string,
        cleanup = false,
    ): Promise<{ draft: StoredDraft; uid: number } | null> {
        const draft = await this.storage.get<StoredDraft>(`cloud:draft:${id}`);
        if (!draft?.digest || (draft.claimed && !cleanup) || draft.account !== this.account.address)
            return null;
        const mailbox = await client.mailboxOpen(await folderWithRole(client, 'drafts', 'Drafts'));
        if (draft.uidValidity && draft.uidValidity !== mailbox.uidValidity.toString()) return null;
        const uids =
            (await client.search({ header: { 'message-id': draft.messageId } }, { uid: true })) || [];
        const uid = uids[0];
        if (uids.length !== 1 || !uid || (draft.uid !== undefined && draft.uid !== uid)) return null;
        const message = await source(client, uid);
        if (!message) return null;
        // The complete MIME source covers owner edits to Bcc, attachments and rich text too.
        const hash = await crypto.subtle.digest('SHA-256', new Uint8Array(message.source));
        return base64url(new Uint8Array(hash)) === draft.digest ? { draft, uid } : null;
    }

    private async trash(client: ImapFlow, uid: number) {
        const trash = await folderWithRole(client, 'trash', 'Deleted Messages');
        await this.requireWrite('draft');
        if (!(await client.messageMove(String(uid), trash, { uid: true })))
            throw new CloudMailError('The original draft may still be in Mail.');
    }

    private async updateDraft(id: string, args: OutgoingArgs) {
        const stored = await this.storage.get<StoredDraft>(`cloud:draft:${id}`);
        if (!stored || stored.account !== this.account.address) {
            throw new CloudMailError('Only drafts this connector created can be changed.');
        }
        const old = await withImap(this.account, (client) => this.ownDraft(client, id));
        if (!old) {
            await this.storage.delete(`cloud:draft:${id}`);
            throw new CloudMailError('That draft was changed or sent, so it can’t be replaced.');
        }
        const result = await this.saveDraft({ ...args, in_reply_to: old.draft.args.in_reply_to }, old.draft);
        if (result.status === 'unconfirmed') return result;
        if (!result.draft_id)
            return { ...result, warning: 'The replacement and the original are both in Mail.' };
        // The replacement is already saved. Returning a failure would invite a duplicate.
        const cleaned = await withImap(this.account, async (client) => {
            const still = await this.ownDraft(client, id, true);
            if (still) await this.trash(client, still.uid);
            return !!still;
        }).catch(() => false);
        const forgotten = await this.storage.delete(`cloud:draft:${id}`).catch(() => false);
        return cleaned && forgotten
            ? result
            : { ...result, warning: 'The previous draft may still be in Drafts.' };
    }

    // Sends a draft Doorman saved, unchanged since, when the owner clicks Send on its card.
    async sendDraft(id: string): Promise<Result> {
        try {
            const draft = await withImap(this.account, (client) => this.ownDraft(client, id));
            if (!draft)
                throw new CloudMailError('This draft was changed or sent, so it can’t be sent from here.');
            const built = await this.build(draft.draft.args);
            if (built.originalDigest !== draft.draft.originalDigest)
                throw new CloudMailError('The original email changed. Check this reply in Mail.');
            await this.requireWrite('send');
            await this.deliver(built, async () => {
                const latest = await withImap(this.account, (client) => this.ownDraft(client, id));
                if (!latest || latest.uid !== draft.uid || latest.draft.digest !== draft.draft.digest)
                    throw new CloudMailError('The draft changed before submission. Check Mail.');
                await this.storage.put(`cloud:draft:${id}`, { ...latest.draft, claimed: true });
            });
            try {
                await withImap(this.account, async (client) => {
                    const still = await this.ownDraft(client, id, true);
                    if (!still) throw new CloudMailError('The original draft could not be verified.');
                    await this.trash(client, still.uid);
                });
                await this.storage.delete(`cloud:draft:${id}`);
            } catch {
                return {
                    ok: true,
                    result: { status: 'sent', warning: 'Sent. The original draft may still be in Mail.' },
                };
            }
            return { ok: true, result: { status: 'sent' } };
        } catch (error) {
            if (error instanceof smtp.Unconfirmed)
                return { ok: true, result: { status: 'unconfirmed', message: error.message } };
            return {
                ok: false,
                error:
                    error instanceof CloudMailError || error instanceof smtp.SmtpError
                        ? error.message
                        : 'iCloud Mail couldn’t send the email.',
            };
        }
    }
}
