import { ImapFlow, type MailboxObject } from 'imapflow';
import PostalMime from 'postal-mime';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { CloudMail, messageId, plainText, threadKey } from '../src/cloud/mail';
import { compose, type Email, sentCopy } from '../src/cloud/mime';
import { type Connection, dotStuffed, send, verify } from '../src/cloud/smtp';
import { CODE_PLACEHOLDER, CUT_MARGIN, excerpt, redactText } from '../src/redact';

const account = { address: 'owner@icloud.com', password: 'abcd-efgh-ijkl-mnop' };

it('refuses an ambiguous reply and forward before opening mail', async () => {
    const mail = new CloudMail({ ...account, name: 'Owner' }, {} as DurableObjectStorage, async () => true);
    await expect(mail.build({ in_reply_to: 'a', forward_of: 'b' })).rejects.toThrow(
        'either a reply or a forward',
    );
});

it('uses a stable 120-bit key for each thread root', async () => {
    const key = await threadKey('one@example.com');
    expect(key).toMatch(/^[A-Za-z0-9_-]{20}$/);
    expect(await threadKey('one@example.com')).toBe(key);
    expect(await threadKey('two@example.com')).not.toBe(key);
});

// Plays an SMTP server: answers each command with the next scripted reply, and records what the
// client sent and whether it upgraded to TLS before signing in.
function server(replies: Record<string, string>) {
    const sent: string[] = [];
    let tls = false;
    const closed: boolean[] = [];
    const make = (): Connection => {
        const upgraded = tls;
        let respond: (line: string) => void = () => {};
        const readable = new ReadableStream<Uint8Array>({
            start(controller) {
                respond = (line) => controller.enqueue(new TextEncoder().encode(`${line}\r\n`));
                if (!tls) respond('220 smtp.example ready');
            },
        });
        let data = false;
        const writable = new WritableStream<Uint8Array>({
            write(chunk) {
                const text = new TextDecoder().decode(chunk);
                if (data) {
                    sent.push(text);
                    if (text.endsWith('\r\n.\r\n')) {
                        data = false;
                        if (replies.QUEUED !== '') respond(replies.QUEUED ?? '250 queued');
                    }
                    return;
                }
                const command = text.trim();
                sent.push(tls || !command.startsWith('AUTH') ? command : 'AUTH BEFORE TLS');
                const verb = command.split(/[ :]/)[0] ?? '';
                if (verb === 'DATA') data = true;
                if (replies[verb] !== '') respond(replies[verb] ?? '250 ok');
            },
        });
        return {
            readable,
            writable,
            startTls: () => {
                tls = true;
                return make();
            },
            close: async () => {
                closed.push(upgraded);
            },
        };
    };
    return { connection: make(), sent, closed };
}

const ok = {
    EHLO: '250-hello\r\n250 AUTH PLAIN',
    STARTTLS: '220 go ahead',
    AUTH: '235 ok',
    DATA: '354 send',
    QUIT: '221 bye',
};

describe('sending through iCloud', () => {
    it('upgrades to TLS before signing in, then sends to every recipient', async () => {
        const { connection, sent } = server(ok);
        await send(
            account,
            ['ana@example.com', 'bob@example.com'],
            'Subject: Hi\r\n\r\n.hidden\r\n',
            connection,
        );
        expect(sent.slice(0, 4)).toEqual([
            'EHLO doorman',
            'STARTTLS',
            'EHLO doorman',
            expect.stringMatching(/^AUTH PLAIN /),
        ]);
        expect(sent).toContain('RCPT TO:<ana@example.com>');
        expect(sent).toContain('RCPT TO:<bob@example.com>');
        expect(sent.join('')).toContain('\r\n..hidden\r\n.\r\n');
    });

    it('does not wait for QUIT after acceptance', async () => {
        const { connection, closed } = server({ ...ok, QUIT: '' });
        await send(account, ['ana@example.com'], 'Hi', connection);
        expect(closed).toEqual([true]);
    });

    it('closes the TLS socket and warns of uncertain delivery on a missing acknowledgement', async () => {
        vi.useFakeTimers();
        try {
            const { connection, closed } = server({ ...ok, QUEUED: '' });
            const result = expect(send(account, ['ana@example.com'], 'Hi', connection)).rejects.toThrow(
                'uncertain',
            );
            await vi.advanceTimersByTimeAsync(30_000);
            await result;
            expect(closed).toEqual([true]);
        } finally {
            vi.useRealTimers();
        }
    });

    it('withholds the body when access changes during SMTP setup', async () => {
        const { connection, sent, closed } = server(ok);
        await expect(
            send(account, ['ana@example.com'], 'Private body', connection, async () => {
                throw new Error('Access changed');
            }),
        ).rejects.toThrow('Access changed');
        expect(sent.at(-1)).toBe('DATA');
        expect(closed).toEqual([true]);
    });

    it('treats a malformed final reply as uncertain', async () => {
        const { connection } = server({ ...ok, QUEUED: 'invalid reply' });
        await expect(send(account, ['ana@example.com'], 'Hi', connection)).rejects.toThrow('uncertain');
    });

    it('reports a definite rejection after DATA', async () => {
        const { connection } = server({ ...ok, QUEUED: '550 refused' });
        await expect(send(account, ['ana@example.com'], 'Hi', connection)).rejects.toThrow('550');
    });

    it('says the password was refused rather than failing vaguely', async () => {
        const { connection } = server({ ...ok, AUTH: '535 5.7.8 bad credentials' });
        await expect(verify(account, connection)).rejects.toThrow('iCloud refused the password.');
    });

    it('stuffs only dots at the start of a line', () => {
        expect(dotStuffed('.a\r\nb.c\r\n.\r\n')).toBe('..a\r\nb.c\r\n..\r\n');
    });
});

const email: Email = {
    from: { name: 'Zoë Owner', address: 'owner@icloud.com' },
    to: ['ana@example.com'],
    cc: ['bob@example.com'],
    subject: 'Café plans ☕️ for the long weekend, with a subject long enough to need folding',
    body: `Total = 5 €\nA line long enough that quoted-printable has to break it somewhere ${'x'.repeat(80)}\n\n— Zoë`,
    messageId: '<abc123@icloud.com>',
    date: new Date('2026-12-14T10:00:00Z'),
    inReplyTo: '<orig@example.com>',
    references: '<root@example.com> <orig@example.com>',
    attachments: [],
};

describe('building an email', () => {
    it('reads back exactly as written, in any language', async () => {
        const raw = compose(email);
        expect(raw.split('\r\n').every((line) => line.length <= 998)).toBe(true);
        const parsed = await PostalMime.parse(raw);
        expect(parsed.subject).toBe(email.subject);
        expect(parsed.from).toEqual({ name: 'Zoë Owner', address: 'owner@icloud.com' });
        expect(parsed.text?.trimEnd()).toBe(email.body);
        expect(parsed.inReplyTo).toBe('<orig@example.com>');
        expect(parsed.messageId).toBe('<abc123@icloud.com>');
    });

    it('keeps a literal encoded word in the subject exactly as previewed', async () => {
        const mail = new CloudMail(
            { ...account, name: 'Owner' },
            {} as DurableObjectStorage,
            async () => true,
        );
        const built = await mail.build({ to: email.to, subject: 'Sample =?UTF-8?Q?Cafe?=', body: 'Test' });
        expect((await PostalMime.parse(built.message)).subject).toBe(built.shown.subject);
    });

    it('refuses a subject that would change on the wire', async () => {
        const mail = new CloudMail(
            { ...account, name: 'Owner' },
            {} as DurableObjectStorage,
            async () => true,
        );
        await expect(mail.build({ to: email.to, subject: 'First\nSecond', body: 'Test' })).rejects.toThrow(
            'line breaks',
        );
    });

    it('keeps the root and most recent parent of a long thread', async () => {
        const ids = Array.from({ length: 24 }, (_, i) => `<${i}@example.com>`);
        const parsed = await PostalMime.parse(compose({ ...email, references: ids.join(' ') }));
        const refs = parsed.references?.split(/\s+/);
        expect(refs).toHaveLength(20);
        expect(refs?.[0]).toBe(ids[0]);
        expect(refs?.at(-1)).toBe(ids.at(-1));
    });

    it.each(['=?utf-8?B?VGVzdA==?=.txt', `${'考'.repeat(120)}.pdf`])(
        'rejects unsafe filename %s before submission',
        (name) => {
            expect(() =>
                compose({
                    ...email,
                    attachments: [{ name, type: 'application/pdf', data: new Uint8Array([1]) }],
                }),
            ).toThrow(/attachment/i);
        },
    );

    it('keeps blind recipients in the owner copy only', async () => {
        const wire = compose(email);
        const owner = sentCopy(wire, ['hidden@example.com']);
        expect((await PostalMime.parse(wire)).bcc).toBeUndefined();
        expect((await PostalMime.parse(owner)).bcc).toMatchObject([{ address: 'hidden@example.com' }]);
    });

    it.each(['résumé.pdf', 'Q"4.pdf', 'A\\B.pdf'])('preserves attachment bytes and name %s', async (name) => {
        const data = new Uint8Array([0, 1, 2, 255, 254, 10, 13]);
        const parsed = await PostalMime.parse(
            compose({ ...email, attachments: [{ name, type: 'application/pdf', data }] }),
        );
        expect(parsed.attachments[0]?.filename).toBe(name);
        expect(new Uint8Array(parsed.attachments[0]?.content as ArrayBuffer)).toEqual(data);
        expect(parsed.text?.trimEnd()).toBe(email.body);
    });
});

describe('changing a saved draft', () => {
    afterEach(() => vi.restoreAllMocks());

    async function save(reply = false) {
        const store = new Map<string, unknown>();
        const mail = new CloudMail(
            { ...account, name: 'Owner' },
            {
                get: async (id: string) => store.get(id),
                put: async (id: string, value: unknown) => void store.set(id, value),
                delete: async (id: string) => store.delete(id),
            } as unknown as DurableObjectStorage,
            async () => true,
        );
        const drafts = new Map<number, string>();
        const client = ImapFlow.prototype;
        vi.spyOn(client, 'connect').mockResolvedValue(undefined);
        vi.spyOn(client, 'logout').mockResolvedValue(undefined);
        vi.spyOn(client, 'list').mockResolvedValue([
            { path: 'INBOX', flags: new Set<string>() } as Awaited<ReturnType<ImapFlow['list']>>[number],
        ]);
        vi.spyOn(client, 'append').mockImplementation(async (_, raw) => {
            const uid = drafts.size + 1;
            drafts.set(uid, String(raw));
            return { destination: 'Drafts', uid, uidValidity: 1n };
        });
        vi.spyOn(client, 'mailboxOpen').mockResolvedValue({ uidValidity: 1n } as MailboxObject);
        vi.spyOn(client, 'search').mockResolvedValue([1]);
        vi.spyOn(client, 'fetchOne').mockImplementation(async (requested) => ({
            uid: 1,
            seq: 1,
            source: new TextEncoder().encode(
                String(requested) === '42'
                    ? 'Message-ID: <source@example.com>\r\nSubject: Original\r\n\r\nHi'
                    : (drafts.get(1) ?? ''),
            ),
        }));
        vi.spyOn(client, 'messageMove').mockImplementation(async () => {
            drafts.delete(1);
            return { path: 'Drafts', destination: 'Trash' };
        });
        const delivered: string[] = [];
        vi.spyOn(mail, 'deliver').mockImplementation(async (built, verify) => {
            await verify?.();
            delivered.push(built.message);
        });
        const args = { to: email.to, cc: email.cc, subject: email.subject, body: email.body };
        const created = await mail.run(
            'mail_create_draft',
            reply ? { ...args, in_reply_to: await messageId(account.address, 'INBOX', 1n, 42) } : args,
        );
        if (!created.ok) throw new Error(created.error);
        const { draft_id } = created.result as { draft_id: string };
        return { mail, drafts, args, draft_id, delivered, store };
    }

    it('recognizes recipients previously copied in Sent', async () => {
        const { mail } = await save();
        const address = 'cc@example.com';
        const client = ImapFlow.prototype;
        vi.mocked(client.search).mockImplementation(async (query) =>
            JSON.stringify(query).includes('"cc"') ? [1] : [],
        );
        vi.spyOn(client, 'fetchAll').mockResolvedValue([
            { uid: 1, seq: 1, envelope: { cc: [{ address }] } },
        ] as Awaited<ReturnType<ImapFlow['fetchAll']>>);
        expect(await mail.newRecipients([address])).toEqual([]);
    });

    it('keeps complete Unicode characters in approval context', async () => {
        const { mail, args } = await save();
        vi.mocked(ImapFlow.prototype.fetchOne).mockResolvedValueOnce({
            uid: 42,
            seq: 1,
            source: new TextEncoder().encode(compose({ ...email, subject: `${'a'.repeat(118)}💡xyz` })),
        });
        const built = await mail.build({
            ...args,
            in_reply_to: await messageId(account.address, 'INBOX', 1n, 42),
        });
        expect(built.context).toContain(`${'a'.repeat(118)}…`);
    });

    it('does not return a shared unusable thread identifier for mail without IDs', async () => {
        const { mail, store } = await save();
        vi.mocked(ImapFlow.prototype.fetchOne).mockResolvedValueOnce({
            uid: 42,
            seq: 1,
            source: new TextEncoder().encode('Subject: Missing ID\r\n\r\nHello'),
        });
        const result = await mail.run('mail_read', { id: await messageId(account.address, 'INBOX', 1n, 42) });
        expect(result).toMatchObject({ ok: true, result: { thread_id: null } });
        expect(store.has(`cloud:thread:${await threadKey('')}`)).toBe(false);
    });

    it('includes replies with only In-Reply-To and excludes partial matches', async () => {
        const { mail, store } = await save();
        const root = '<thread@example.com>';
        const key = await threadKey(root);
        store.set(`cloud:thread:${key}`, root);
        const client = ImapFlow.prototype;
        vi.mocked(client.search).mockImplementation(async (query) =>
            JSON.stringify(query).includes('in-reply-to') ? [1, 2] : [],
        );
        vi.spyOn(client, 'fetchAll').mockResolvedValue([
            { uid: 1, seq: 1 },
            { uid: 2, seq: 2 },
        ]);
        vi.mocked(client.fetchOne).mockImplementation(async (uid) => ({
            uid: Number(uid),
            seq: Number(uid),
            source: new TextEncoder().encode(
                `Message-ID: <reply@example.com>\r\nIn-Reply-To: ${String(uid) === '1' ? root : '<other@example.com>'}\r\nSubject: Reply\r\n\r\nHello`,
            ),
        }));
        const result = await mail.run('mail_read_thread', { thread_id: key });
        expect(result).toMatchObject({
            ok: true,
            result: { messages: [{ thread_id: key, subject: 'Reply' }] },
        });
    });

    it('refuses a stale mailbox generation and another account even with the same UID', async () => {
        const { mail } = await save();
        for (const id of [
            await messageId(account.address, 'INBOX', 2n, 42),
            await messageId('other@example.com', 'INBOX', 1n, 42),
        ]) {
            await expect(mail.build({ in_reply_to: id })).rejects.toThrow('expired');
        }
    });

    it('replies in the same thread when the parent has only In-Reply-To', async () => {
        const { mail, args } = await save();
        vi.mocked(ImapFlow.prototype.fetchOne).mockResolvedValueOnce({
            uid: 42,
            seq: 1,
            source: new TextEncoder().encode(
                'Message-ID: <parent@example.com>\r\nIn-Reply-To: <root@example.com>\r\n\r\nHello',
            ),
        });
        const built = await mail.build({
            ...args,
            in_reply_to: await messageId(account.address, 'INBOX', 1n, 42),
        });
        const parsed = await PostalMime.parse(built.message);
        expect(parsed.references).toBe('<root@example.com> <parent@example.com>');
        expect(parsed.inReplyTo).toBe('<parent@example.com>');
    });

    it('preserves the verified reply headers on replacement', async () => {
        const { mail, drafts, draft_id, args } = await save(true);
        expect(await mail.run('mail_update_draft', { ...args, body: 'Edit', draft_id })).toMatchObject({
            ok: true,
        });
        const parsed = await PostalMime.parse(drafts.get(2) ?? '');
        expect(parsed.inReplyTo).toBe('<source@example.com>');
        expect(parsed.references).toContain('<source@example.com>');
    });

    it('checks the draft again just before submitting it', async () => {
        const { mail, drafts, draft_id, delivered } = await save();
        const build = mail.build.bind(mail);
        vi.spyOn(mail, 'build').mockImplementation(async (args) => {
            const built = await build(args);
            drafts.set(1, 'Edited in Mail');
            return built;
        });
        expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: false });
        expect(delivered).toEqual([]);
        expect(drafts.get(1)).toBe('Edited in Mail');
    });

    it('keeps ownership when another account tries to edit a draft', async () => {
        const { mail, store, draft_id, args } = await save();
        const other = new CloudMail(
            { ...account, address: 'other@example.com', name: 'Other' },
            {
                get: async (key: string) => store.get(key),
                delete: async (key: string) => store.delete(key),
            } as unknown as DurableObjectStorage,
            async () => true,
        );
        expect(await other.run('mail_update_draft', { ...args, draft_id })).toMatchObject({ ok: false });
        expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: true });
    });

    it('distinguishes a lost IMAP append reply from a rejected save', async () => {
        const { mail, args, drafts } = await save();
        vi.mocked(ImapFlow.prototype.append).mockImplementationOnce(async (_, raw) => {
            drafts.set(2, String(raw));
            throw new Error('lost acknowledgement');
        });
        const result = await mail.run('mail_create_draft', { ...args, body: 'New text' });
        expect(drafts.size).toBe(2);
        expect(result).toMatchObject({
            ok: true,
            result: {
                status: 'unconfirmed',
                draft_id: null,
                message: expect.stringContaining('Check Drafts'),
            },
        });
    });

    it('distinguishes an explicit IMAP rejection from a lost reply', async () => {
        const { mail, args, drafts } = await save();
        vi.mocked(ImapFlow.prototype.append).mockRejectedValueOnce({ responseStatus: 'NO' });
        expect(await mail.run('mail_create_draft', args)).toMatchObject({ ok: false });
        expect(drafts.size).toBe(1);
    });

    it('preserves the original after a lost replacement reply', async () => {
        const { mail, args, draft_id, drafts } = await save();
        vi.mocked(ImapFlow.prototype.append).mockRejectedValueOnce(new Error('Disconnected'));
        const result = await mail.run('mail_update_draft', { ...args, draft_id, body: 'Changed' });
        expect(result).toMatchObject({ ok: true, result: { status: 'unconfirmed', draft_id: null } });
        expect(drafts.has(1)).toBe(true);
    });

    it('warns about the live draft when the move returns false after sending', async () => {
        const { mail, draft_id, delivered, drafts } = await save();
        vi.mocked(ImapFlow.prototype.messageMove).mockResolvedValue(false);
        const result = await mail.sendDraft(draft_id);
        expect(delivered).toHaveLength(1);
        expect(drafts.size).toBe(1);
        expect(result).toMatchObject({ ok: true, result: { status: 'sent', warning: expect.any(String) } });
    });

    it('warns about two drafts if the old one could not be moved', async () => {
        const { mail, draft_id, drafts, args } = await save();
        vi.mocked(ImapFlow.prototype.messageMove).mockResolvedValue(false);
        const result = await mail.run('mail_update_draft', { ...args, body: 'Changed', draft_id });
        expect(drafts.size).toBe(2);
        expect(result).toMatchObject({ ok: true, result: { status: 'saved', warning: expect.any(String) } });
        expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: false });
    });

    it('keeps accepted status on failed draft cleanup', async () => {
        const { mail, store, draft_id, delivered } = await save();
        vi.spyOn(store, 'delete').mockImplementation(() => {
            throw new Error('cleanup unavailable');
        });
        const result = await mail.sendDraft(draft_id);
        expect(delivered).toHaveLength(1);
        expect(result).toMatchObject({ ok: true, result: { status: 'sent', warning: expect.any(String) } });
        expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: false });
        expect(delivered).toHaveLength(1);
    });

    it('sends the unchanged draft and removes it from Drafts', async () => {
        const { mail, draft_id, drafts, delivered } = await save();
        expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: true });
        expect(delivered).toHaveLength(1);
        expect(drafts.size).toBe(0);
    });

    it.each(['Bcc', 'To/Cc', 'attachment'])(
        'leaves a draft with an owner edit to %s intact',
        async (edit) => {
            const { mail, draft_id, drafts, args, delivered } = await save();
            const raw = drafts.get(1) ?? '';
            const changed =
                edit === 'Bcc'
                    ? `Bcc: person@example.com\r\n${raw}`
                    : edit === 'To/Cc'
                      ? raw.replace(
                            'To: ana@example.com\r\nCc: bob@example.com',
                            'To: bob@example.com\r\nCc: ana@example.com',
                        )
                      : compose({
                            ...email,
                            messageId: (await PostalMime.parse(raw)).messageId ?? '',
                            attachments: [
                                { name: 'new.txt', type: 'text/plain', data: new Uint8Array([65]) },
                            ],
                        });
            drafts.set(1, changed);
            expect(await mail.sendDraft(draft_id)).toMatchObject({ ok: false });
            expect(await mail.run('mail_update_draft', { ...args, draft_id })).toMatchObject({ ok: false });
            expect(delivered).toEqual([]);
            expect([...drafts.values()]).toEqual([changed]);
        },
    );
});

describe('cutting iCloud text', () => {
    // The Worker drops the margin once redaction has seen it, so what agents get is the limit.
    it('sends the redaction margin past the limit, as the Mac does', () => {
        expect(excerpt('x'.repeat(400), 300)).toEqual({ text: 'x'.repeat(300 + CUT_MARGIN), cut: true });
        expect(excerpt('Short', 300)).toEqual({ text: 'Short', cut: false });
        expect(excerpt('Short', 300, true)).toEqual({ text: 'Short', cut: true });
    });
});

describe('reading an HTML-only email', () => {
    it.each([
        'Your code is <b>&#52;&#56;&#49;&#57;&#50;&#55;</b>',
        'Your code is 4&zwnj;8&zwnj;1&zwnj;9\u200b2&#x200B;7',
        'Your code is &#52&#56&#49&#57&#50&#55',
        'Your code is 4&#10;8&#8195;1&#9;9&#847;2&#xA0;7',
        'Your code is <span>\n<td>4</td>\n<td>8</td>\n<td>1</td>\n<td>9</td>\n<td>2</td>\n<td>7</td></span>',
    ])('reads a code as it shows, so it is hidden: %s', async (html) => {
        const text = plainText(await PostalMime.parse(`Content-Type: text/html\r\n\r\n${html}`));
        expect(redactText(text, { strict: true })).toBe(`Your code is ${CODE_PLACEHOLDER}`);
    });
});

describe('threading a reply', () => {
    it('keeps only well-formed ids from the original, so none can add a header', () => {
        const raw = compose({
            ...email,
            inReplyTo: '<ok@example.com>\r\nBcc: spy@example.com',
            references: '<a@example.com> bad\rid <b@example.com>',
        });
        expect(raw).toContain('In-Reply-To: <ok@example.com>\r\n');
        expect(raw).toContain('References: <a@example.com> <b@example.com>\r\n');
        expect(raw).not.toMatch(/spy|bad|\rid/);
    });
});
it('audit outgoing mail line length for a supported recipient list', () => {
    const raw = compose({
        ...email,
        to: Array.from({ length: 50 }, (_, i) => `reviewperson${i}@example.com`),
    });
    expect(Math.max(...raw.split('\r\n').map((line) => line.length))).toBeLessThanOrEqual(998);
});
