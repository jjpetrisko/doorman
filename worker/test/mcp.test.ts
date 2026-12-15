import { env } from 'cloudflare:workers';
import { describe, expect, it } from 'vitest';
import { type Env, hub } from '../src/env';
import type { CallResult } from '../src/hub';
import { mcpHandler, prepareResult, redactDeep, search, toContent, unlessSensitive } from '../src/mcp';
import { DEFAULT_SETTINGS, type Settings } from '../src/protocol';
import { CODE_PLACEHOLDER, CUT_MARGIN, LINK_PLACEHOLDER } from '../src/redact';
import { refusal, TOOLS } from '../src/tools';

it.each(['calendar_update_event', 'mail_update_draft'])(
    'flags overwriting tools as destructive (%s)',
    (name) => {
        expect(TOOLS.find((t) => t.name === name)?.destructive).toBe(true);
    },
);

describe('refusal', () => {
    const refused = (name: string, settings: Partial<Settings> = {}) => {
        const tool = TOOLS.find((t) => t.name === name);
        if (!tool) throw new Error(`no tool ${name}`);
        return refusal(tool, { ...DEFAULT_SETTINGS, ...settings });
    };

    it.each([
        ['mail_create_draft', 'read', 'Draft'],
        ['mail_send', 'draft', 'Send'],
    ] as const)('refuses %s at the %s level and names the level that allows it', (name, level, choice) => {
        expect(refused(name, { mailLevel: level })).toContain(`choose ${choice}`);
    });

    it('refuses everything but status while the owner has paused, mail through iCloud included', () => {
        expect(refused('mail_search', { paused: true })).toBe('The owner paused Doorman on their Mac.');
        expect(refused('messages_send', { messagesLevel: 'send', paused: true })).not.toBeNull();
        expect(refused('status', { paused: true })).toBeNull();
    });

    it('allows a tool at or below the chosen level', () => {
        expect(refused('mail_create_draft', { mailLevel: 'draft' })).toBeNull();
        expect(refused('mail_search', { mailLevel: 'read' })).toBeNull();
    });

    it('refuses a source the owner turned off, and nothing else', () => {
        expect(refused('mail_search', { mail: false })).toContain('turned off Mail');
        expect(refused('messages_search', { messages: false })).toContain('turned off Messages');
        expect(refused('status', { mail: false, messages: false, calendar: false })).toBeNull();
    });

    it('gates texts by the Messages level, and approval_status by either app sending', () => {
        expect(refused('messages_send', { messagesLevel: 'draft' })).toContain('choose Send for Messages');
        expect(refused('messages_draft', { messagesLevel: 'draft' })).toBeNull();
        expect(refused('approval_status', { mailLevel: 'read', messagesLevel: 'send' })).toBeNull();
        expect(refused('approval_status', { mailLevel: 'draft', messagesLevel: 'draft' })).toContain(
            'choose Send for Mail',
        );
    });

    it('gates calendar tools by the Calendar level, and approval_status by Edit there too', () => {
        expect(refused('calendar_search_events')).toBeNull();
        expect(refused('calendar_create_event')).toContain('choose Edit for Calendar');
        expect(refused('calendar_create_event', { calendarLevel: 'edit' })).toBeNull();
        expect(refused('calendar_read_event', { calendar: false })).toContain('turned off Calendar');
        const onlyCalendar = { mailLevel: 'draft', messagesLevel: 'read' } as const;
        expect(refused('approval_status', onlyCalendar)).not.toBeNull();
        expect(refused('approval_status', { ...onlyCalendar, calendarLevel: 'edit' })).toBeNull();
    });

    it('takes event times as local times, dates or times with an offset, and nothing else', () => {
        const input = TOOLS.find((t) => t.name === 'calendar_create_event')?.input;
        const event = (start: string) => input?.safeParse({ title: 'Gym', start, end: start }).success;
        for (const start of [
            '2026-12-15T07:00',
            '2026-12-15',
            '2026-12-15T07:00:00Z',
            '2026-12-15T07:00-05:00',
        ]) {
            expect(event(start)).toBe(true);
        }
        for (const start of ['tomorrow', '2026-12-15 07:00', '15/12/2026']) expect(event(start)).toBe(false);
    });

    it('refuses texting a short code before it reaches the Mac', () => {
        const tool = TOOLS.find((t) => t.name === 'messages_send');
        for (const to of ['729 75', '0000072975', 'urn:biz:72975']) {
            expect(tool?.input.safeParse({ to: [to], text: 'STOP' }).success).toBe(false);
        }
        expect(tool?.input.safeParse({ to: ['+15555550100'], text: 'Hi' }).success).toBe(true);
    });
});

describe('prepareResult', () => {
    it('cuts a field only after redaction has seen the words past the cut', () => {
        const kept = `${'Thanks for signing up. '.repeat(5)}482913`;
        const margin = ' is your one-time sign-in passcode.'.padEnd(CUT_MARGIN, ' ');
        expect(prepareResult({ snippet: kept + margin, snippet_truncated: true }, true)).toEqual({
            snippet: kept.replace('482913', CODE_PLACEHOLDER),
            snippet_truncated: true,
        });
    });

    it('never ends a cut field partway through a placeholder', () => {
        const text = `Your code is 4829${'13'.padEnd(CUT_MARGIN)}`;
        expect(prepareResult({ text, text_truncated: true }, true)).toEqual({
            text: 'Your code is ',
            text_truncated: true,
        });
    });

    it('drops a digit run split by the cut even when too long to match a code', () => {
        const sent = `Your code is 4829${'1'.repeat(CUT_MARGIN)}`;
        const result = prepareResult({ text: sent, text_truncated: true }, true) as { text: string };
        expect(result.text).toBe('Your code is ');
    });

    // Placeholders are longer than the codes they hide, so the margin must be dropped where it
    // began in the text sent, not counted back from the end of the redacted text.
    it('drops the whole margin however much redaction lengthened the text', () => {
        const kept = 'Codes: 1234, 2345, 3456, 4567 and 5678. '.repeat(3);
        const margin = 'Then 48291 later, which the next words would call a sign-in code.'.slice(
            0,
            CUT_MARGIN,
        );
        const result = prepareResult({ text: kept + margin, text_truncated: true }, true) as { text: string };
        expect(result.text).toBe(kept.replace(/\d{4}/g, CODE_PLACEHOLDER));
    });

    it('judges a cut field as short by the length that will be shown', () => {
        const shown = `Your Acme login is almost done. Copy the number below into your browser now.\n\n482913${' Thanks.'.repeat(20)}`;
        const sent = shown + 'x'.repeat(CUT_MARGIN);
        expect(shown.length).toBeLessThanOrEqual(300);
        expect(sent.length).toBeGreaterThan(300);
        expect(prepareResult({ snippet: sent, snippet_truncated: true }, true)).toEqual({
            snippet: shown.replace('482913', CODE_PLACEHOLDER),
            snippet_truncated: true,
        });
    });

    it('hides a code in the body when only the subject names it', () => {
        expect(
            prepareResult({ subject: 'Your Acme sign-in code', body: '482913\n\nIt expires soon.' }, true),
        ).toEqual({ subject: 'Your Acme sign-in code', body: `${CODE_PLACEHOLDER}\n\nIt expires soon.` });
    });

    it('redacts codes in sender display names', () => {
        const result = redactDeep({
            sender: 'Your code is 482913',
            from: 'Your code is 482913 <me@example.com>',
        });
        expect(JSON.stringify(result)).not.toContain('482913');
    });

    it('redacts every item from a short-code sender', () => {
        const result = prepareResult(
            {
                messages: [
                    { id: '9123', sender: '72975', text: 'Use 554433' },
                    { sender: '+15555550100', text: 'Gate 1234' },
                ],
            },
            true,
        );
        expect(result).toEqual({
            messages: [
                { id: '9123', sender: '72975', text: `Use ${CODE_PLACEHOLDER}` },
                { sender: '+15555550100', text: 'Gate 1234' },
            ],
        });
    });
});

// Batches keyed by the cursor that requests them; positions count down like dates.
function mac(batches: Record<string, { hits: object[]; next_cursor: string | null }>) {
    const requested: (string | undefined)[] = [];
    const fetchBatch = async (cursor: string | undefined): Promise<CallResult> => {
        requested.push(cursor);
        const batch = batches[cursor ?? 'start'];
        return batch ? { ok: true, result: batch } : { ok: false, error: 'offline' };
    };
    return { fetchBatch, requested };
}

const hit = (id: string, text: string, position: string) => ({ id, match_body: text, position });

describe('search', () => {
    const batches = {
        start: {
            hits: [hit('a', 'Your verification code is 482913', '60'), hit('b', 'Ticket 4829 updated', '50')],
            next_cursor: '50',
        },
        '50': { hits: [hit('c', 'Lunch', '40'), hit('d', 'Ticket 4829 closed', '30')], next_cursor: null },
    };

    it('matches sender and recipient filters only on visible fields and strips the private list', async () => {
        const from = 'Your code is 482913 <a@example.com>';
        const fetchBatch = async () => ({
            ok: true as const,
            result: { hits: [{ from, match_to: [from], position: '42' }], next_cursor: null },
        });
        for (const args of [{ from: '482913' }, { to: '482913' }]) {
            expect(await search(fetchBatch, args, true)).toEqual({
                ok: true,
                result: { hits: [], next_cursor: null },
            });
        }
        expect(await search(fetchBatch, { to: 'example.com' }, true)).toMatchObject({
            result: { hits: [{ from: expect.stringContaining('example.com') }] },
        });
        expect(JSON.stringify(await search(fetchBatch, {}, true))).not.toContain('match_to');
    });

    it('matches only redacted text, so a hidden code leaves no trace in hits or cursor', async () => {
        const { fetchBatch } = mac(batches);
        expect(await search(fetchBatch, { query: '4829', limit: 1 }, true)).toEqual({
            ok: true,
            result: { hits: [{ id: 'b' }], next_cursor: '50' },
        });
    });

    it('matches a short code email by its own rules, not those of a longer combined text', async () => {
        const body =
            'Hi Sam, your Acme login is almost done. To continue, copy the number below into the browser window you have open right now.\n\n482913';
        const { fetchBatch } = mac({
            start: {
                hits: [
                    {
                        id: 'a',
                        subject: 'Almost done',
                        from: 'Acme <no-reply@acme.example>',
                        snippet: 'Hi Sam',
                        match_body: body,
                        position: '1',
                    },
                ],
                next_cursor: null,
            },
        });
        expect(await search(fetchBatch, { query: '4829' }, true)).toEqual({
            ok: true,
            result: { hits: [], next_cursor: null },
        });
    });

    it('gathers matches across batches until the range ends', async () => {
        const { fetchBatch, requested } = mac(batches);
        expect(await search(fetchBatch, { query: 'ticket' }, true)).toEqual({
            ok: true,
            result: { hits: [{ id: 'b' }, { id: 'd' }], next_cursor: null },
        });
        expect(requested).toEqual([undefined, '50']);
    });

    // iCloud takes fewer: each of its batches is a sign-in.
    it.each([
        [undefined, 10],
        [2, 2],
    ])(
        'stops after a bounded number of batches and says the range was cut short: %s',
        async (cap, expected) => {
            let calls = 0;
            const fetchBatch = async (): Promise<CallResult> => {
                calls++;
                return {
                    ok: true,
                    result: { hits: [hit(`${calls}`, 'Lunch', `${calls}`)], next_cursor: `${calls}` },
                };
            };
            const outcome = await search(fetchBatch, { query: 'ticket' }, true, undefined, cap);
            expect(calls).toBe(expected);
            expect(outcome).toMatchObject({
                ok: true,
                result: { hits: [], next_cursor: `${expected}`, note: expect.any(String) },
            });
        },
    );

    it('returns what it found when the Mac drops mid-search, and the error when it never answered', async () => {
        const { fetchBatch } = mac({ start: batches.start });
        expect(await search(fetchBatch, { query: 'ticket' }, true)).toEqual({
            ok: true,
            result: { hits: [{ id: 'b' }], next_cursor: '50' },
        });
        expect(await search(mac({}).fetchBatch, {}, true)).toEqual({ ok: false, error: 'offline' });
    });
});

describe('reading account-security email', () => {
    it('hides a click-tracked link in a reset email', () => {
        const link = 'https://u1234567.ct.sendgrid.net/ls/click?upn=u001.Xk9Qa7Bc3De5Fg';
        expect(
            prepareResult({ subject: 'Reset your Acme password', body: `Reset it: ${link}` }, true),
        ).toEqual({
            subject: 'Reset your Acme password',
            body: `Reset it: ${LINK_PLACEHOLDER}`,
        });
    });
});

describe('passing an email on', () => {
    const proceed = async (): Promise<CallResult> => ({ ok: true, result: 'sent' });

    it('refuses an email in which redaction hid anything', async () => {
        const codeEmail = async (): Promise<CallResult> => ({
            ok: true,
            result: { subject: 'Hi', body: 'Your verification code is 482913', all_parts: true },
        });
        expect(await unlessSensitive(codeEmail, proceed)).toMatchObject({ ok: false });
    });

    // Persian writes with zero-width non-joiners, and pasted text often carries soft hyphens.
    it('passes on an ordinary email with invisible characters inside words', async () => {
        const persian = async (): Promise<CallResult> => ({
            ok: true,
            result: { subject: 'سلام', body: 'می\u200cخواهم بیایم. co\u00adoperate', all_parts: true },
        });
        expect(await unlessSensitive(persian, proceed)).toEqual({ ok: true, result: 'sent' });
    });

    it.each([
        ['isn’t downloaded', { subject: 'Hi', body: '', body_status: 'Not downloaded' }],
        ['was cut short', { subject: 'Hi', body: 'Lunch?', body_truncated: true }],
        ['holds another email', { subject: 'Hi', body: 'See attached', contains_email: true }],
        ['wasn’t read part by part (an older Mac)', { subject: 'Hi', body: 'Lunch?' }],
        [
            'attaches a file named for codes',
            { subject: 'Hi', body: 'Keep these', attachments: ['backup-codes.pdf'], all_parts: true },
        ],
        [
            'is a short code email, even when its text is long',
            {
                subject: 'Confirm it’s you',
                body: `Use this verification code to finish signing in:\n\n482913${' More text.'.repeat(40)}`,
                all_parts: true,
            },
        ],
        [
            'is a reset email with a click-tracked link',
            {
                subject: 'Reset your Acme password',
                body: 'Reset it here: https://u1234567.ct.sendgrid.net/ls/click?upn=u001.Xk9Qa7Bc3De5Fg',
                all_parts: true,
            },
        ],
        [
            'puts its sign-in wording in angle brackets in plain text',
            { subject: 'Hi', body: '<Reset your password> at https://ig.me/1PaFgX8yZ2', all_parts: true },
        ],
        ['comes from a short-code sender', { subject: '', from: '72975', body: 'Hello', all_parts: true }],
    ])('refuses an email that %s', async (_, result) => {
        expect(await unlessSensitive(async () => ({ ok: true, result }), proceed)).toMatchObject({
            ok: false,
        });
    });

    it('ignores sign-in wording that only appears in markup', async () => {
        const html = async (): Promise<CallResult> => ({
            ok: true,
            result: {
                subject: 'New arrivals',
                body: '<a href="https://shop.example/login">Shop</a> Spring is here',
                all_parts: true,
            },
        });
        expect(await unlessSensitive(html, proceed)).toEqual({ ok: true, result: 'sent' });
    });

    it('allows an ordinary email', async () => {
        const ordinary = async (): Promise<CallResult> => ({
            ok: true,
            result: { subject: 'Hi', body: 'Lunch? Bring the code review notes.', all_parts: true },
        });
        expect(await unlessSensitive(ordinary, proceed)).toEqual({ ok: true, result: 'sent' });
    });
});

describe('attachments', () => {
    // Valid base64 that, read as text, holds a code word near a code.
    const data = 'code+482913+AAAA';

    it('are redacted strictly when their file name mentions codes', () => {
        const codes = prepareResult(
            {
                subject: 'GitHub',
                from: 'Me <me@example.com>',
                name: 'github-recovery-codes.txt',
                text: '10000-20000\n30000-40000',
            },
            true,
        ) as { text: string };
        expect(codes.text).not.toMatch(/\d{5}/);
    });

    it('pass a file through whole, as a resource or an image', () => {
        const pdf = prepareResult(
            { email_id: '7', index: 0, mime_type: 'application/pdf', data_base64: data },
            true,
        );
        expect(toContent(pdf)[1]).toEqual({
            type: 'resource',
            resource: { uri: 'doorman://mail/7/attachments/0', mimeType: 'application/pdf', blob: data },
        });
        expect(toContent({ mime_type: 'image/png', data_base64: data })[1]).toEqual({
            type: 'image',
            data,
            mimeType: 'image/png',
        });
    });
});

describe('mcpHandler', () => {
    const testEnv = env as unknown as Env;
    const call = (props: object, scope = ['mcp']) =>
        mcpHandler.fetch(new Request('https://doorman.test/mcp', { method: 'POST' }), testEnv, {
            props,
            auth: { audience: 'https://doorman.test/mcp', scope },
        } as unknown as ExecutionContext);

    it('rejects tokens issued before the owner signed everything out', async () => {
        const epoch = await hub(testEnv).epoch();
        expect((await call({ epoch: epoch - 1, agentId: 'agent', name: 'App' })).status).toBe(401);
    });

    it('rejects missing agent identity', async () => {
        expect((await call({ epoch: await hub(testEnv).epoch() })).status).toBe(401);
    });

    it('requires the advertised scope on OAuth requests', async () => {
        const props = { epoch: await hub(testEnv).epoch(), agentId: 'agent', name: 'App' };
        const result = await call(props, ['offline_access']);
        expect(result.status).toBe(403);
        expect(result.headers.get('WWW-Authenticate')).toContain('scope="mcp"');
    });
});
