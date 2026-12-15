import { beforeEach, describe, expect, it, vi } from 'vitest';
import * as cloud from '../src/cloud/mail';
import { CloudMail } from '../src/cloud/mail';
import { hub } from '../src/env';
import { MAC_OFFLINE, parseCloudAccount } from '../src/hub';
import { serveMcp } from '../src/mcp';
import { DEFAULT_SETTINGS } from '../src/protocol';
import { CALENDAR, fakeICloud, ics } from './fake-icloud';
import { connectMac, testEnv } from './mac';

const agent = { id: 'a1', name: 'Claude' };
const email = { to: ['ana@example.com'], subject: 'Lunch', body: 'Noon?' };

// The one lookup these tests would make to iCloud itself, signing in as an address someone may own.
beforeEach(() => {
    vi.spyOn(CloudMail.prototype, 'newRecipients').mockResolvedValue([]);
});

describe('cloud mail', () => {
    it('reports sign-in progress and final result only to the signed-in Mac', async () => {
        const verify = vi.spyOn(cloud, 'verify').mockImplementation(async (_account, outgoing) => {
            outgoing?.();
        });
        try {
            const mac = await connectMac();
            expect(await mac.next('ready')).toEqual({ type: 'ready', cloudPasswordPresent: true });
            expect(verify).not.toHaveBeenCalled();
            mac.send({ type: 'check_cloud_mail' });
            expect(await mac.next('cloud_check')).toMatchObject({ phase: 'incoming' });
            expect(await mac.next('cloud_check')).toMatchObject({ phase: 'outgoing' });
            expect(await mac.next('cloud_mail')).toEqual({ type: 'cloud_mail', address: 'owner@icloud.com' });
            verify.mockRejectedValueOnce(new Error('iCloud refused the password.'));
            mac.send({ type: 'check_cloud_mail' });
            expect(await mac.next('cloud_mail')).toMatchObject({ error: 'iCloud refused the password.' });
        } finally {
            verify.mockRestore();
        }
    });

    it('reports that mail works with the Mac off', async () => {
        await expect(hub(testEnv).status()).resolves.toMatchObject({ macOnline: false, cloudMail: true });
    });

    it('leaves mail to the Mac while the owner has iCloud switched off', async () => {
        await expect(hub(testEnv).call('mail_list_folders', {}, agent)).resolves.toEqual({
            ok: false,
            error: MAC_OFFLINE,
        });
    });

    it('reports only enabled unpaused services as available offline', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const epoch = await hub(testEnv).epoch();
        for (const paused of [false, true]) {
            mac.send({
                type: 'settings',
                settings: { ...DEFAULT_SETTINGS, cloudMail: true, mail: false, paused },
                revision: 3,
            });
            await mac.next('settings_applied');
            const request = new Request('https://doorman.test/mcp', {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    Accept: 'application/json, text/event-stream',
                },
                body: JSON.stringify({
                    jsonrpc: '2.0',
                    id: 1,
                    method: 'tools/call',
                    params: { name: 'status', arguments: {} },
                }),
            });
            const response = await serveMcp(request, testEnv, epoch, agent);
            const text = await response.text();
            const data = text.startsWith('{') ? text : (text.match(/^data: (.*)$/m)?.[1] ?? 'null');
            const content = JSON.parse(data).result.content[0].text;
            expect(JSON.parse(content.split('\n').at(-1))).toMatchObject({
                mail_works_without_mac: false,
                icloud_calendars_work_without_mac: !paused,
            });
        }
        mac.send({ type: 'settings', settings: DEFAULT_SETTINGS, revision: 4 });
        await mac.next('settings_applied');
    });

    it('won’t send an email that needs approval while the Mac is off', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true } });
        await expect(mac.next('agents')).resolves.toBeDefined();
        mac.ws.close();
        while ((await hub(testEnv).status()).macOnline) await new Promise((r) => setTimeout(r, 5));
        const outcome = await hub(testEnv).call('mail_send', email, agent);
        expect(outcome).toMatchObject({ ok: false, error: expect.stringContaining('mail_create_draft') });
    });

    it('asks the owner on the Mac, showing exactly what would go out, and honors a denial', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true } });
        const sent = await hub(testEnv).call('mail_send', { ...email, bcc: ['bo@example.com'] }, agent);
        expect(sent).toMatchObject({ ok: true, result: { status: 'pending' } });
        const { approval_id: id } = (sent as unknown as { result: { approval_id: string } }).result;

        const asked = await mac.next('approval');
        expect(asked).toMatchObject({
            id,
            agent: 'Claude',
            email: {
                from: 'owner@icloud.com',
                to: ['ana@example.com'],
                bcc: ['bo@example.com'],
                subject: 'Lunch',
                content: 'Noon?',
                context: null,
            },
        });

        mac.send({ type: 'approval_decision', id, send: false });
        await expect(mac.next('approval_result')).resolves.toMatchObject({ id, status: 'denied' });
        await expect(hub(testEnv).call('approval_status', { approval_id: id }, agent)).resolves.toEqual({
            ok: true,
            result: { status: 'denied' },
        });
        // A decision can't be taken back.
        mac.send({ type: 'approval_decision', id, send: true });
        await expect(hub(testEnv).call('approval_status', { approval_id: id }, agent)).resolves.toMatchObject(
            {
                result: { status: 'denied' },
            },
        );
    });

    it('asks the owner before changing their own event through iCloud, then changes it', async () => {
        const icloud = fakeICloud();
        try {
            const id = `${CALENDAR}dentist.ics`;
            icloud.store(
                id,
                ics('UID:dentist', 'DTSTART:20261215T140000Z', 'DTEND:20261215T150000Z', 'SUMMARY:Dentist'),
            );
            const mac = await connectMac();
            await mac.next('ready');
            const settings = {
                ...DEFAULT_SETTINGS,
                calendarLevel: 'edit',
                cloudMail: true,
                timeZone: 'America/New_York',
            };
            mac.send({ type: 'settings', settings });
            await mac.next('agents');

            const asked = await hub(testEnv).call(
                'calendar_update_event',
                { event_id: id, title: 'Dentist, moved' },
                agent,
            );
            expect(asked).toMatchObject({ ok: true, result: { status: 'pending' } });
            const { approval_id: approval } = (asked as unknown as { result: { approval_id: string } })
                .result;
            await expect(mac.next('approval')).resolves.toMatchObject({
                id: approval,
                event: {
                    before: { title: 'Dentist', calendar: 'Home', start: '2026-12-15T09:00:00-05:00' },
                    after: { title: 'Dentist, moved' },
                },
            });
            expect(icloud.events.get(id)?.ics).toContain('SUMMARY:Dentist\r\n');

            mac.send({ type: 'approval_decision', id: approval, send: true });
            await expect(mac.next('approval_result')).resolves.toMatchObject({
                id: approval,
                status: 'sent',
            });
            expect(icloud.events.get(id)?.ics).toContain('SUMMARY:Dentist\\, moved');
        } finally {
            icloud.restore();
        }
    });

    it.each(['paused', 'read only', 'removed', 'signed out'])(
        'refuses an old approval after access changes (%s)',
        async (change) => {
            const mac = await connectMac();
            await mac.next('ready');
            await mac.next('agents');
            const settings = { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true };
            const id = crypto.randomUUID();
            mac.send({ type: 'settings', settings });
            mac.send({ type: 'add_key', id, name: 'Test', hash: 'x'.repeat(43) });
            await mac.next('agents');
            const result = await hub(testEnv).call('mail_send', email, { ...agent, id });
            expect(result).toMatchObject({ ok: true, result: { status: 'pending' } });
            const pending = await mac.next('approval');
            const deliver = vi.spyOn(CloudMail.prototype, 'deliver').mockResolvedValue(undefined);
            try {
                if (change === 'signed out') {
                    mac.send({ type: 'sign_out_everything' });
                    await expect(mac.next('ready')).rejects.toThrow('closed 4001');
                    const next = await connectMac();
                    await next.next('ready');
                    await expect(next.next('approval_result')).resolves.toMatchObject({
                        id: pending.id,
                        status: 'denied',
                    });
                } else {
                    if (change === 'removed') {
                        mac.send({ type: 'remove_agent', id });
                        await mac.next('agents');
                    } else {
                        mac.send({
                            type: 'settings',
                            settings: {
                                ...settings,
                                paused: change === 'paused',
                                mailLevel: change === 'read only' ? 'read' : 'send',
                            },
                        });
                    }
                    mac.send({ type: 'approval_decision', id: pending.id, send: true });
                    await expect(mac.next('approval_result')).resolves.toMatchObject({
                        id: pending.id,
                        status: 'denied',
                    });
                }
                expect(deliver).not.toHaveBeenCalled();
            } finally {
                deliver.mockRestore();
            }
        },
    );

    it.each(['pause', 'require approval'])(
        'stops a pending automatic send on %s during build',
        async (change) => {
            const mac = await connectMac();
            await mac.next('ready');
            const settings = { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true, mailApproval: false };
            mac.send({ type: 'settings', settings, revision: 1 });
            await mac.next('settings_applied');
            let started = false;
            let released = false;
            const original = CloudMail.prototype.build;
            const build = vi.spyOn(CloudMail.prototype, 'build').mockImplementationOnce(async function (
                this: CloudMail,
                args,
            ) {
                started = true;
                while (!released) await new Promise((resolve) => setTimeout(resolve, 5));
                return original.call(this, args);
            });
            const sent: string[] = [];
            const deliver = vi.spyOn(CloudMail.prototype, 'deliver').mockImplementation(async (built) => {
                sent.push(built.message);
            });
            try {
                const outcome = hub(testEnv).call('mail_send', email, agent);
                while (!started) await new Promise((resolve) => setTimeout(resolve, 5));
                mac.send({
                    type: 'settings',
                    revision: 2,
                    settings: {
                        ...settings,
                        paused: change === 'pause',
                        mailApproval: change === 'require approval',
                    },
                });
                expect(await mac.next('settings_applied')).toMatchObject({ revision: 2 });
                released = true;
                await expect(outcome).resolves.toMatchObject({
                    ok: false,
                    error: expect.stringContaining('Access changed'),
                });
                expect(sent).toEqual([]);
            } finally {
                released = true;
                build.mockRestore();
                deliver.mockRestore();
            }
        },
    );

    it('rejects a rebuilt forward with changed source bytes despite identical display fields', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({
            type: 'settings',
            revision: 7,
            settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true },
        });
        await mac.next('settings_applied');
        const original = {
            message: 'fixture',
            messageId: '1',
            recipients: email.to,
            context: null,
            shown: {
                from: 'owner@icloud.com',
                to: email.to,
                cc: [],
                bcc: [],
                subject: email.subject,
                content: email.body,
                attachments: ['menu.pdf'],
            },
        };
        const build = vi
            .spyOn(CloudMail.prototype, 'build')
            .mockResolvedValueOnce({ ...original, originalDigest: 'old' })
            .mockResolvedValueOnce({ ...original, originalDigest: 'changed' });
        const deliver = vi.spyOn(CloudMail.prototype, 'deliver').mockResolvedValue(undefined);
        try {
            const result = await hub(testEnv).call('mail_send', { ...email, forward_of: 'fixture' }, agent);
            expect(result).toMatchObject({ ok: true, result: { status: 'pending' } });
            const { id } = await mac.next('approval');
            mac.send({ type: 'approval_decision', id, send: true });
            expect(await mac.next('approval_result')).toMatchObject({ id, status: 'failed' });
            expect(deliver).not.toHaveBeenCalled();
        } finally {
            build.mockRestore();
            deliver.mockRestore();
        }
    });

    it('blocks an overlapping edit until the card submission finishes', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({
            type: 'settings',
            settings: { ...DEFAULT_SETTINGS, cloudMail: true, mailLevel: 'send', mailApproval: false },
            revision: 7,
        });
        await mac.next('settings_applied');
        let started = false;
        let released = false;
        const sending = vi.spyOn(CloudMail.prototype, 'sendDraft').mockImplementation(async () => {
            started = true;
            while (!released) await new Promise((resolve) => setTimeout(resolve, 5));
            return { ok: true, result: { status: 'sent' } };
        });
        const operation = vi
            .spyOn(CloudMail.prototype, 'run')
            .mockResolvedValue({ ok: true, result: { status: 'saved' } });
        try {
            const args = { draft_id: '1' };
            const outcome = hub(testEnv).call('mail_send_draft', args, agent);
            while (!started) await new Promise((resolve) => setTimeout(resolve, 5));
            expect(await hub(testEnv).call('mail_update_draft', args, agent)).toMatchObject({
                ok: false,
                error: expect.stringContaining('already'),
            });
            released = true;
            await expect(outcome).resolves.toMatchObject({ ok: true });
            expect(await hub(testEnv).call('mail_update_draft', args, agent)).toMatchObject({ ok: true });
        } finally {
            released = true;
            sending.mockRestore();
            operation.mockRestore();
        }
    });

    it('offers the approval to a Mac that reconnects during recipient lookup', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const settings = { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true };
        mac.send({ type: 'settings', settings, revision: 30 });
        await mac.next('settings_applied');
        let started = false;
        let release = false;
        vi.mocked(CloudMail.prototype.newRecipients).mockImplementationOnce(async () => {
            started = true;
            while (!release) await new Promise((r) => setTimeout(r, 5));
            return [];
        });
        const request = hub(testEnv).call('mail_send', email, agent);
        try {
            for (let i = 0; !started && i < 200; i++) await new Promise((r) => setTimeout(r, 5));
            expect(started).toBe(true);
            mac.ws.close();
            const next = await connectMac();
            await next.next('ready');
            next.send({ type: 'settings', settings, revision: 31 });
            await next.next('settings_applied');
            release = true;
            const asked = await request;
            const approval = await next.next('approval');
            expect(asked).toMatchObject({ ok: true, result: { approval_id: approval.id } });
            expect(approval.expiresAt).toBeGreaterThan(Date.now());
            next.send({ type: 'approval_decision', id: approval.id, send: false });
            await next.next('approval_result');
        } finally {
            release = true;
        }
    });

    it('invalidates a pending forward after redaction is enabled', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const settings = { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true, redaction: false };
        mac.send({ type: 'settings', settings, revision: 32 });
        await mac.next('settings_applied');
        const { epoch, policy } = await hub(testEnv).status(agent.id);
        const build = vi.spyOn(CloudMail.prototype, 'build').mockResolvedValue({
            message: 'test',
            messageId: 'id',
            recipients: email.to,
            context: null,
            shown: {
                from: 'owner@icloud.com',
                to: email.to,
                cc: [],
                bcc: [],
                subject: email.subject,
                content: email.body,
                attachments: [],
            },
        });
        const deliver = vi.spyOn(CloudMail.prototype, 'deliver').mockResolvedValue(undefined);
        try {
            expect(
                await hub(testEnv).call(
                    'mail_send',
                    { ...email, forward_of: 'original' },
                    agent,
                    epoch,
                    policy,
                ),
            ).toMatchObject({ ok: true });
            const { id } = await mac.next('approval');
            mac.send({ type: 'settings', settings: { ...settings, redaction: true }, revision: 33 });
            await mac.next('settings_applied');
            mac.send({ type: 'approval_decision', id, send: true });
            expect(await mac.next('approval_result')).toMatchObject({ id, status: 'denied' });
            expect(deliver).not.toHaveBeenCalled();
        } finally {
            build.mockRestore();
            deliver.mockRestore();
        }
    });

    it('cancels a pending email when routing changes even if the Mac loses its denial', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const settings = { ...DEFAULT_SETTINGS, cloudMail: true, mailLevel: 'send' };
        mac.send({ type: 'settings', settings, revision: 40 });
        await mac.next('settings_applied');
        expect(await hub(testEnv).call('mail_send', email, agent)).toMatchObject({ ok: true });
        const { id } = await mac.next('approval');
        mac.send({ type: 'settings', settings: DEFAULT_SETTINGS, revision: 41 });
        await mac.next('settings_applied');
        mac.send({ type: 'settings', settings, revision: 42 });
        await mac.next('settings_applied');
        expect(await hub(testEnv).call('approval_status', { approval_id: id }, agent)).toMatchObject({
            result: { status: 'denied' },
        });
    });

    // Last: the limit it reaches holds for the rest of the minute.
    it('refuses an agent that would make iCloud lock the owner out by signing in too often', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true } });
        // Earlier tests in this file count toward the same minute.
        for (let allowed = 0; ; allowed++) {
            const outcome = await hub(testEnv).call('mail_send', email, agent);
            if (!outcome.ok) {
                expect(outcome.error).toBe('iCloud Mail is busy. Try again in a minute.');
                break;
            }
            expect(allowed).toBeLessThan(15);
            mac.send({ type: 'approval_decision', id: (await mac.next('approval')).id, send: false });
        }
    });
});

it('reports an interrupted approval as uncertain after restart', async () => {
    const mac = await connectMac();
    await mac.next('ready');
    mac.send({
        type: 'settings',
        settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', cloudMail: true },
        revision: 23,
    });
    await mac.next('settings_applied');
    const { runInDurableObject } = await import('cloudflare:test');
    await runInDurableObject(hub(testEnv), async (_, state) => {
        await state.storage.put('send:c-stale', { created: Date.now() - 600_000, status: 'sending' });
    });
    const result = await hub(testEnv).call('approval_status', { approval_id: 'c-stale' }, agent);
    expect(result).toMatchObject({ ok: true, result: { status: 'unconfirmed' } });
});

it('cancels a calendar update planned across a pause', async () => {
    const { CloudCalendar } = await import('../src/cloud/calendar');
    const icloud = fakeICloud();
    const id = `${CALENDAR}paused.ics`;
    icloud.store(
        id,
        ics('UID:paused', 'DTSTART:20261215T140000Z', 'DTEND:20261215T150000Z', 'SUMMARY:Original'),
    );
    const mac = await connectMac();
    await mac.next('ready');
    const settings = { ...DEFAULT_SETTINGS, cloudMail: true, calendarLevel: 'edit', calendarApproval: false };
    mac.send({ type: 'settings', settings, revision: 25 });
    await mac.next('settings_applied');
    const { policy, epoch } = await hub(testEnv).status(agent.id);
    let started = false,
        release = false;
    const original = CloudCalendar.prototype.plan;
    const spy = vi.spyOn(CloudCalendar.prototype, 'plan').mockImplementationOnce(async function (
        this: InstanceType<typeof CloudCalendar>,
        op,
        args,
    ) {
        const change = await original.call(this, op, args);
        started = true;
        while (!release) await new Promise((r) => setTimeout(r, 5));
        return change;
    });
    try {
        const call = hub(testEnv).call(
            'calendar_update_event',
            { event_id: id, title: 'Changed' },
            agent,
            epoch,
            policy,
        );
        for (let i = 0; !started && i < 200; i++) await new Promise((r) => setTimeout(r, 5));
        expect(started).toBe(true);
        for (const paused of [true, false]) {
            mac.send({ type: 'settings', settings: { ...settings, paused }, revision: paused ? 26 : 27 });
            await mac.next('settings_applied');
        }
        release = true;
        await call;
        expect(icloud.events.get(id)?.ics).toContain('SUMMARY:Original');
    } finally {
        release = true;
        spy.mockRestore();
        icloud.restore();
    }
});

it.each(['calendar_update_event', 'calendar_delete_event'])(
    'reports an approved %s with a lost reply as unconfirmed',
    async (op) => {
        const icloud = fakeICloud();
        try {
            const eventId = `${CALENDAR}review.ics`;
            icloud.store(
                eventId,
                ics('UID:review', 'DTSTART:20261215T140000Z', 'DTEND:20261215T150000Z', 'SUMMARY:Original'),
            );
            const mac = await connectMac();
            await mac.next('ready');
            mac.send({
                type: 'settings',
                settings: {
                    ...DEFAULT_SETTINGS,
                    cloudMail: true,
                    calendarLevel: 'edit',
                    calendarApproval: true,
                },
                revision: 28,
            });
            await mac.next('settings_applied');
            const asked = await hub(testEnv).call(op, { event_id: eventId, title: 'Changed' }, agent);
            expect(asked).toMatchObject({ ok: true, result: { status: 'pending' } });
            const { id } = await mac.next('approval');
            icloud.loseNextReply();
            mac.send({ type: 'approval_decision', id, send: true });
            expect(await mac.next('approval_result')).toMatchObject({ id, status: 'unconfirmed' });
            if (op === 'calendar_update_event')
                expect(icloud.events.get(eventId)?.ics).toContain('SUMMARY:Changed');
            else expect(icloud.events.has(eventId)).toBe(false);
            expect(await hub(testEnv).call('approval_status', { approval_id: id }, agent)).toMatchObject({
                ok: true,
                result: { status: 'unconfirmed', message: expect.stringContaining('Check Calendar') },
            });
        } finally {
            icloud.restore();
        }
    },
);

it('accepts text and decoded iCloud bindings and rejects malformed configurations', () => {
    const account = {
        name: 'Owner',
        address: 'owner@example.com',
        password: 'fixture',
        attempt: crypto.randomUUID(),
    };
    expect(parseCloudAccount(account)).toEqual(account);
    expect(parseCloudAccount(JSON.stringify(account))).toEqual(account);
    expect(parseCloudAccount(undefined)).toBe('absent');
    expect(parseCloudAccount('bad json')).toBe('malformed');
    expect(parseCloudAccount({ ...account, password: '' })).toBe('incomplete');
    expect(parseCloudAccount({ ...account, address: 'missing' })).toBe('incomplete');
});

it('reports effective iCloud calendar access to agents when global access changes', async () => {
    const icloud = fakeICloud();
    try {
        const id = `${CALENDAR}read.ics`;
        icloud.store(
            id,
            ics('UID:read', 'DTSTART:20261215T140000Z', 'DTEND:20261215T150000Z', 'SUMMARY:Test'),
        );
        const mac = await connectMac();
        await mac.next('ready');
        for (const calendarLevel of ['read', 'edit'] as const) {
            const editable = calendarLevel === 'edit';
            const settings = { ...DEFAULT_SETTINGS, cloudMail: true, calendarLevel };
            mac.send({ type: 'settings', settings, revision: editable ? 2 : 1 });
            await mac.next('settings_applied');
            expect(await hub(testEnv).call('calendar_list_calendars', {}, agent)).toMatchObject({
                ok: true,
                result: {
                    calendars: expect.arrayContaining([
                        expect.objectContaining({ id: CALENDAR, writable: editable }),
                    ]),
                },
            });
            expect(await hub(testEnv).call('calendar_read_event', { event_id: id }, agent)).toMatchObject({
                ok: true,
                result: { can_change: editable },
            });
        }
    } finally {
        icloud.restore();
    }
});
