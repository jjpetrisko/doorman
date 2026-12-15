import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { CloudCalendar } from '../src/cloud/calendar';
import { eventJson, formatTime, parseMoment, readEvent, rewriteIcs, vevents } from '../src/cloud/ical';
import { CALENDAR, fakeICloud, HOME, HOST, ics } from './fake-icloud';

const account = { address: 'owner@icloud.com', password: 'test', name: 'Owner' };
const zone = 'America/New_York';

function memory() {
    const map = new Map<string, unknown>();
    return {
        get: async (key: string) => map.get(key),
        put: async (key: string, value: unknown) => void map.set(key, value),
        delete: async (key: string) => map.delete(key),
    } as unknown as ConstructorParameters<typeof CloudCalendar>[1];
}

it('rejects years that cannot round-trip through the relay', () => {
    expect(parseMoment('0025-02-01', zone)).toBeNull();
    expect(parseMoment('0999-02-01', zone)).toBeNull();
    expect(parseMoment('2026-12-15T09:00+99:00', zone)).toBeNull();
});

it('retains context for a code at the end of calendar notes', () => {
    const event = eventJson(
        {
            id: 'id',
            calendarId: 'home',
            calendar: 'Home',
            title: 'Trip',
            start: 0,
            end: 1000,
            allDay: false,
            guests: [],
            repeats: false,
            writable: true,
            notes: `${' '.repeat(9994)}123456 code${' '.repeat(100)}`,
        },
        zone,
        true,
    );
    expect(event.notes_truncated).toBe(true);
    expect(event.notes).toHaveLength(10064);
    expect(event.notes).toContain('123456 code');
});

describe('iCloud calendar', () => {
    let icloud: ReturnType<typeof fakeICloud>;
    let storage: ReturnType<typeof memory>;
    const calendar = () => new CloudCalendar(account, storage, zone, async () => true);
    const ok = async (promise: Promise<{ ok: boolean; result?: unknown; error?: string }>) => {
        const outcome = await promise;
        if (!outcome.ok) throw new Error(outcome.error);
        return outcome.result as Record<string, unknown>;
    };

    beforeEach(() => {
        icloud = fakeICloud();
        storage = memory();
        icloud.store(
            `${CALENDAR}dentist.ics`,
            ics(
                'UID:dentist',
                'DTSTART;TZID=Europe/Paris:20261215T150000',
                'DTEND;TZID=Europe/Paris:20261215T160000',
                'SUMMARY:Dentist\\, Dr. Lee',
                'BEGIN:VALARM',
                'TRIGGER:-PT30M',
                'ACTION:DISPLAY',
                'END:VALARM',
            ),
        );
        icloud.store(
            `${CALENDAR}trip.ics`,
            ics('UID:trip', 'DTSTART;VALUE=DATE:20261216', 'DTEND;VALUE=DATE:20261218', 'SUMMARY:Trip'),
        );
        icloud.store(
            `${CALENDAR}standup.ics`,
            ics(
                'UID:standup',
                'DTSTART:20261215T140000Z',
                'DURATION:PT15M',
                'SUMMARY:Standup',
                'ATTENDEE;CN=Ana;PARTSTAT=ACCEPTED:mailto:ana@example.com',
                'ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@icloud.com',
            ),
        );
    });
    afterEach(() => icloud.restore());

    it('preserves the approved date when switching zones', async () => {
        const id = `${CALENDAR}dentist.ics`;
        const plan = await calendar().plan('calendar_update_event', {
            event_id: id,
            all_day: true,
            start: '2026-12-17',
            end: '2026-12-17',
        });
        if (!plan.ok) throw new Error(plan.error);
        const target = new CloudCalendar(account, storage, 'America/Los_Angeles', async () => true);
        const result = await target.apply(plan.change);
        if (result.ok) expect(icloud.events.get(id)?.ics).toContain('DTSTART;VALUE=DATE:20261217');
    });

    it('refuses to reinterpret an unsupported time zone', async () => {
        const id = `${CALENDAR}custom.ics`;
        icloud.store(
            id,
            ics('UID:custom', 'SUMMARY:Test', 'DTSTART;TZID=Custom/Unknown:20261215T090000', 'DURATION:PT1H'),
        );
        expect(await calendar().plan('calendar_update_event', { event_id: id, title: 'New' })).toMatchObject({
            ok: false,
            error: expect.stringContaining('time zone'),
        });
    });

    it('retains floating times on a title-only change', async () => {
        const id = `${CALENDAR}floating.ics`;
        icloud.store(
            id,
            ics('UID:floating', 'SUMMARY:Early', 'DTSTART:20261215T090000', 'DTEND:20261215T100000'),
        );
        const plan = await calendar().plan('calendar_update_event', { event_id: id, title: 'Late' });
        if (!plan.ok) throw new Error(plan.error);
        await ok(calendar().apply(plan.change));
        expect(icloud.events.get(id)?.ics).toContain('DTSTART:20261215T090000');
    });

    it('preserves location and notes metadata during a title change', async () => {
        const id = CALENDAR.concat('metadata.ics');
        const location = 'LOCATION;LANGUAGE=fr:Paris';
        const notes = 'DESCRIPTION;ALTREP="https://example.org/note":Read me';
        icloud.store(
            id,
            ics('UID:meta', 'SUMMARY:Old', 'DTSTART:20261215T100000Z', 'DURATION:PT1H', location, notes),
        );
        const plan = await calendar().plan('calendar_update_event', { event_id: id, title: 'New' });
        if (!plan.ok) throw new Error(plan.error);
        await ok(calendar().apply(plan.change));
        const saved = icloud.events.get(id)?.ics;
        expect(saved).toContain('SUMMARY:New');
        expect(saved).toContain(location);
        expect(saved).toContain(notes);
    });

    it('reports a lost response after a committed calendar write as uncertain', async () => {
        icloud.loseNextReply();
        const result = await calendar().run('calendar_create_event', {
            title: 'Lost reply',
            start: '2026-12-19T09:00',
            end: '2026-12-19T10:00',
        });
        expect([...icloud.events.values()].filter((v) => v.ics.includes('SUMMARY:Lost reply'))).toHaveLength(
            1,
        );
        expect(result).toMatchObject({
            ok: true,
            result: { status: 'unconfirmed', message: expect.stringContaining('Check Calendar') },
        });
    });

    it('distinguishes accepted creation from bookkeeping failure', async () => {
        const put = storage.put.bind(storage);
        storage.put = (async (key: string, value: unknown) => {
            if (key.startsWith('cal:added:')) throw new Error('storage unavailable');
            return put(key, value);
        }) as typeof storage.put;
        const result = await calendar().run('calendar_create_event', {
            title: 'Call',
            start: '2026-12-19T09:00',
            end: '2026-12-19T10:00',
        });
        expect([...icloud.events.values()].some((item) => item.ics.includes('SUMMARY:Call'))).toBe(true);
        expect(result).toMatchObject({ ok: true });
    });

    it('opens search results returned with absolute CalDAV hrefs', async () => {
        icloud.restore();
        icloud = fakeICloud({ absoluteHrefs: true });
        const path = `${CALENDAR}absolute.ics`;
        icloud.store(path, ics('UID:absolute', 'DTSTART:20261215T110000Z', 'SUMMARY:Review'));
        const found = await ok(
            calendar().run('calendar_search_events', { since: '2026-12-15', before: '2026-12-16' }),
        );
        const [event] = found.events as { id: string }[];
        expect(event?.id).toBe(path);
        const detail = await ok(calendar().run('calendar_read_event', { event_id: event?.id }));
        expect(detail.title).toBe('Review');
    });

    it('audit distinct calendar occurrences stay addressable', async () => {
        const path = `${CALENDAR}meeting.ics`;
        const one = ics('UID:meeting', 'DTSTART:20261216T120000Z', 'DURATION:PT30M', 'SUMMARY:Review');
        const two = ics(
            'UID:meeting',
            'RECURRENCE-ID:20261217T120000Z',
            'DTSTART:20261217T150000Z',
            'DURATION:PT30M',
            'SUMMARY:Review',
        );
        icloud.store(path, one.replace('END:VCALENDAR', two.slice(two.indexOf('BEGIN:VEVENT'))));
        const result = await ok(
            calendar().run('calendar_search_events', { since: '2026-12-15', before: '2026-12-20' }),
        );
        const meetings = (result.events as { title: string; id: string; start: string }[]).filter(
            (e) => e.title === 'Review',
        );
        expect(meetings).toHaveLength(2);
        const selected = meetings[1];
        if (!selected) throw new Error('Missing occurrence');
        const detail = await ok(calendar().run('calendar_read_event', { event_id: selected.id }));
        expect(detail.start).toBe(selected.start);
    });

    it('reads recurring point events with no end or duration', async () => {
        const path = `${CALENDAR}meeting.ics`;
        const one = ics('UID:meeting', 'DTSTART:20261216T120000Z', 'SUMMARY:Review');
        const two = ics(
            'UID:meeting',
            'RECURRENCE-ID:20261217T120000Z',
            'DTSTART:20261217T150000Z',

            'SUMMARY:Review',
        );
        icloud.store(path, one.replace('END:VCALENDAR', two.slice(two.indexOf('BEGIN:VEVENT'))));
        const result = await ok(
            calendar().run('calendar_search_events', { since: '2026-12-15', before: '2026-12-20' }),
        );
        const meetings = (result.events as { title: string; id: string; start: string }[]).filter(
            (e) => e.title === 'Review',
        );
        expect(meetings).toHaveLength(2);
        const selected = meetings[1];
        if (!selected) throw new Error('Missing occurrence');
        const detail = await ok(calendar().run('calendar_read_event', { event_id: selected.id }));
        expect(detail.start).toBe(selected.start);
    });

    it('excludes hidden calendars from discovery, event lookups and edits', async () => {
        const hidden = new CloudCalendar(account, storage, zone, async () => true, { [CALENDAR]: 'off' });
        const calendars = await ok(hidden.run('calendar_list_calendars', {}));
        expect(calendars.calendars).toEqual([
            { id: `${HOME}holidays/`, title: 'Holidays', account: 'iCloud', writable: false },
        ]);
        const args = { event_id: `${CALENDAR}dentist.ics` };
        expect((await hidden.run('calendar_read_event', args)).ok).toBe(false);
        const found = await ok(
            hidden.run('calendar_search_events', {
                since: '2026-12-15',
                before: '2026-12-20',
                calendar_id: CALENDAR,
            }),
        );
        expect(found.events).toEqual([]);
        const limited = new CloudCalendar(account, storage, zone, async () => true, { [CALENDAR]: 'read' });
        expect((await ok(limited.run('calendar_read_event', args))).can_change).toBe(false);
        expect((await limited.plan('calendar_delete_event', args)).ok).toBe(false);
    });

    it('finds the calendars on the partition iCloud names, once, keeping only event calendars', async () => {
        const listed = await ok(calendar().run('calendar_list_calendars', {}));
        expect(listed.calendars).toEqual([
            { id: CALENDAR, title: 'Home', account: 'iCloud', writable: true },
            { id: `${HOME}holidays/`, title: 'Holidays', account: 'iCloud', writable: false },
        ]);
        await calendar().run('calendar_list_calendars', {});
        expect(icloud.requests.filter((r) => r.url === 'https://caldav.icloud.com/')).toHaveLength(1);
    });

    it('lists events in the owner’s time zone, all-day events as days, guests flagged', async () => {
        const found = await ok(
            calendar().run('calendar_search_events', { since: '2026-12-15', before: '2026-12-20' }),
        );
        expect(found.events).toEqual([
            expect.objectContaining({
                title: 'Dentist, Dr. Lee',
                start: '2026-12-15T09:00:00-05:00',
                all_day: false,
            }),

            expect.objectContaining({
                title: 'Standup',
                start: '2026-12-15T09:00:00-05:00',
                end: '2026-12-15T09:15:00-05:00',
                has_guests: true,
            }),
            expect.objectContaining({ title: 'Trip', start: '2026-12-16', end: '2026-12-17', all_day: true }),
        ]);
    });

    it('checks the current account and UID before treating an event as agent-owned', async () => {
        const added = await ok(
            calendar().run('calendar_create_event', {
                title: 'Gym',
                start: '2026-12-15T07:00',
                end: '2026-12-15T08:00',
            }),
        );
        const key = `cal:added:${added.id}`;
        const owner = await storage.get<{ account: string; uid: string }>(key);
        await storage.put(key, { ...owner, account: 'other@icloud.com' });
        expect(await calendar().plan('calendar_delete_event', { event_id: added.id })).toMatchObject({
            change: { added: false },
        });
        await storage.put(key, owner);
        icloud.store(String(added.id), ics('UID:replacement', 'DTSTART:20261215T120000Z', 'SUMMARY:Owner'));
        expect(await calendar().plan('calendar_delete_event', { event_id: added.id })).toMatchObject({
            change: { added: false },
        });
    });

    it('keeps updated event properties before reminders', async () => {
        const id = `${CALENDAR}dentist.ics`;
        const plan = await calendar().plan('calendar_update_event', { event_id: id, title: 'Visit' });
        if (!plan.ok) throw new Error(plan.error);
        await ok(calendar().apply(plan.change));
        const saved = icloud.events.get(id)?.ics;
        expect(saved).toMatch(/DTSTAMP:[\s\S]*SUMMARY:Visit[\s\S]*BEGIN:VALARM[\s\S]*END:VALARM/);
    });

    it('adds events that agents may then change at once, keeping what it doesn’t rewrite', async () => {
        const added = await ok(
            calendar().run('calendar_create_event', {
                title: 'Gym',
                start: '2026-12-15T07:00',
                end: '2026-12-15T08:00',
            }),
        );
        const put = icloud.requests.find((r) => r.method === 'PUT');
        expect(put?.headers.get('If-None-Match')).toBe('*');
        expect(put?.url.startsWith(`${HOST}${CALENDAR}`)).toBe(true);
        expect(put?.body).toContain('DTSTART:20261215T120000Z');

        const plan = await calendar().plan('calendar_update_event', { event_id: added.id, title: 'Run' });
        expect(plan).toMatchObject({ ok: true, change: { added: true } });
        const owners = await calendar().plan('calendar_delete_event', { event_id: `${CALENDAR}dentist.ics` });
        expect(owners).toMatchObject({ ok: true, change: { added: false, after: null } });
    });

    it.each(['calendar_update_event', 'calendar_delete_event'])(
        'blocks %s for RDATE-only series',
        async (op) => {
            const id = `${CALENDAR}series.ics`;
            icloud.store(
                id,
                ics(
                    'UID:series',
                    'DTSTART:20261215T140000Z',
                    'RDATE:20261220T140000Z',
                    'DURATION:PT1H',
                    'SUMMARY:Run',
                ),
            );
            await expect(calendar().plan(op, { event_id: id, title: 'Gym' })).resolves.toMatchObject({
                ok: false,
                error: expect.stringContaining('Repeating'),
            });
        },
    );

    it.each(['calendar_update_event', 'calendar_delete_event'])(
        'refuses %s when the event loses its version',
        async (op) => {
            const id = `${CALENDAR}dentist.ics`;
            const args = { event_id: id, title: 'Moved' };
            const plan = await calendar().plan(op, args);
            if (!plan.ok) throw new Error(plan.error);
            const original = icloud.events.get(id);
            if (!original) throw new Error('Expected a stored event');
            icloud.events.set(id, { ...original, etag: '' });
            await expect(calendar().apply(plan.change)).resolves.toMatchObject({ ok: false });
            await expect(calendar().plan(op, args)).resolves.toMatchObject({ ok: false });
            expect(icloud.requests.filter((r) => r.method === 'DELETE' || r.method === 'PUT')).toEqual([]);
        },
    );

    it('stops create, edit and delete when the final access check refuses them', async () => {
        const blocked = new CloudCalendar(account, storage, zone, async () => false);
        const event = { title: 'Gym', start: '2026-12-15T07:00', end: '2026-12-15T08:00' };
        await expect(blocked.run('calendar_create_event', event)).resolves.toMatchObject({
            ok: false,
            error: expect.stringContaining('Access changed'),
        });
        for (const op of ['calendar_update_event', 'calendar_delete_event']) {
            const plan = await blocked.plan(op, { event_id: `${CALENDAR}dentist.ics`, title: 'Moved' });
            if (!plan.ok) throw new Error(plan.error);
            await expect(blocked.apply(plan.change)).resolves.toMatchObject({
                ok: false,
                error: expect.stringContaining('Access changed'),
            });
        }
        expect(icloud.requests.filter((r) => r.method === 'DELETE' || r.method === 'PUT')).toEqual([]);
    });

    it('changes an event only if it’s still as it was planned, and only through its ETag', async () => {
        const id = `${CALENDAR}dentist.ics`;
        const plan = await calendar().plan('calendar_update_event', {
            event_id: id,
            start: '2026-12-18T09:00',
            end: '2026-12-18T10:00',
        });
        if (!plan.ok) throw new Error(plan.error);
        await ok(calendar().apply(plan.change));
        const saved = icloud.events.get(id)?.ics ?? '';
        expect(saved).toContain('DTSTART:20261218T140000Z');
        expect(saved).toContain('TRIGGER:-PT30M');
        expect(saved).not.toContain('TZID=Europe/Paris');
        expect(icloud.requests.find((r) => r.method === 'PUT')?.headers.get('If-Match')).toBe('"1"');

        const stale = await calendar().plan('calendar_delete_event', { event_id: id });
        if (!stale.ok) throw new Error(stale.error);
        icloud.store(id, saved.replace('SUMMARY:Dentist', 'SUMMARY:Moved by the owner'));
        await expect(calendar().apply(stale.change)).resolves.toMatchObject({ ok: false });
        expect(icloud.events.has(id)).toBe(true);
    });

    // iCloud doesn't say which is the owner's default, and a guess could share a private event.
    it('asks which calendar when more than one could take a new event', async () => {
        icloud.restore();
        icloud = fakeICloud({ shared: true });
        const event = { title: 'Gym', start: '2026-12-15T07:00', end: '2026-12-15T08:00' };
        await expect(calendar().run('calendar_create_event', event)).resolves.toEqual({
            ok: false,
            error: 'Choose a calendar_id from calendar_list_calendars: Home, Family.',
        });
        await ok(calendar().run('calendar_create_event', { ...event, calendar_id: CALENDAR }));
    });

    it('keeps an agent’s text inside its own property, whatever line breaks it holds', async () => {
        await ok(
            calendar().run('calendar_create_event', {
                title: 'Gym\rATTENDEE:mailto:x@example.com\u2028ATTENDEE:mailto:y@example.com',
                notes: 'a\r\nb\nc\u0000',
                start: '2026-12-15T07:00',
                end: '2026-12-15T08:00',
                cursor: '-5',
            }),
        );
        const put = icloud.requests.find((r) => r.method === 'PUT')?.body ?? '';
        expect(put.split('\r\n').filter((line) => line.startsWith('ATTENDEE'))).toEqual([]);
        expect(put).toContain('DESCRIPTION:a\\nb\\nc\r\n');
        const found = await ok(
            calendar().run('calendar_search_events', {
                since: '2026-12-15',
                before: '2026-12-16',
                cursor: '-5',
            }),
        );
        expect((found.events as unknown[]).length).toBe(3);
    });

    it('refuses events with guests or from someone else, and ids that lead outside a calendar', async () => {
        icloud.store(
            `${CALENDAR}invite.ics`,
            ics(
                'UID:invite',
                'DTSTART:20261215T170000Z',
                'DURATION:PT1H',
                'SUMMARY:Lunch',
                'ORGANIZER:mailto:sam@example.com',
                'ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:owner@icloud.com',
            ),
        );
        for (const id of ['standup', 'invite']) {
            await expect(
                calendar().plan('calendar_delete_event', { event_id: `${CALENDAR}${id}.ics` }),
            ).resolves.toMatchObject({ ok: false, error: expect.stringContaining('guests') });
        }
        for (const id of [
            `${CALENDAR}../holidays/x.ics`,
            `${CALENDAR}%2e%2e/holidays/x.ics`,
            '/elsewhere/x.ics',
        ]) {
            await expect(calendar().run('calendar_read_event', { event_id: id })).resolves.toMatchObject({
                ok: false,
                error: 'No event with that event_id.',
            });
        }
    });
});

describe('iCalendar times', () => {
    it('reads agents’ times in the owner’s zone, across a daylight saving change, and refuses impossible dates', () => {
        expect(formatTime(parseMoment('2026-03-08T03:30', zone)?.instant ?? 0, zone)).toBe(
            '2026-03-08T03:30:00-04:00',
        );
        expect(formatTime(parseMoment('2026-12-15T09:00Z', zone)?.instant ?? 0, 'UTC')).toBe(
            '2026-12-15T09:00:00Z',
        );
        expect(parseMoment('2026-02-30', zone)).toBeNull();
    });

    it.each(['é'.repeat(60), `${'a'.repeat(64)}${'😀'.repeat(20)}`])(
        'folds long lines at 75 octets without splitting a character: %s',
        (title) => {
            const event = {
                id: '',
                calendarId: '',
                calendar: '',
                title,
                start: 0,
                end: 3_600_000,
                allDay: false,
                repeats: false,
                guests: [],
                writable: true,
            };
            const lines = rewriteIcs(ics('UID:x', 'DTSTART:19700101T000000Z'), event, zone).split('\r\n');
            for (const line of lines) expect(new TextEncoder().encode(line).length).toBeLessThanOrEqual(75);
            const sent = new TextDecoder().decode(new TextEncoder().encode(lines.join('\r\n')));
            expect(sent).not.toContain('�');
        },
    );
});

it('audit all day event on daylight saving start', () => {
    const event = readEvent(
        vevents(ics('UID:one', 'SUMMARY:Day', 'DTSTART;VALUE=DATE:20260308'))[0] ?? [],
        { id: 'one', calendarId: 'one', calendar: 'Test', writable: true },
        account.address,
        zone,
    );
    if (!event) throw new Error('Missing event');
    expect(eventJson(event, zone, true).end).toBe('2026-03-08');
});
it('audit spring gap cannot change the requested time', () => {
    const m = parseMoment('2026-03-08T02:30', zone);
    if (m) expect(formatTime(m.instant, zone).slice(0, 16)).toBe('2026-03-08T02:30');
});

it('keeps a UTC day at 24 hours across the viewer’s spring transition', () => {
    const event = readEvent(
        vevents(ics('UID:one', 'SUMMARY:Test', 'DTSTART:20260307T170000Z', 'DURATION:P1D'))[0] ?? [],
        { id: 'one', calendarId: 'one', calendar: 'Test', writable: true },
        account.address,
        zone,
    );
    if (!event) throw new Error('Missing event');
    expect(new Date(event.end).toISOString()).toEqual('2026-03-08T17:00:00.000Z');
});
