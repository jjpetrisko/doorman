// iCloud Calendar over CalDAV, for when the Mac is off. It follows the Mac's rules (CalendarActions)
// and answers in the same shapes, so agents see no difference: events with guests or repeats never
// change, and the owner's own events change only once they approve, which the Hub arranges.
import {
    type CalEvent,
    dayIn,
    eventJson,
    newEventIcs,
    parseMoment,
    readEvent,
    rewriteIcs,
    UnsupportedTimeZone,
    vevents,
} from './ical';
import type { CloudAccount } from './mail';

type Result = { ok: true; result: unknown } | { ok: false; error: string };
type Calendar = { id: string; url: string; title: string; writable: boolean };
/** An update or delete, worked out before the owner is asked: `after` is null to delete. */
export type EventChange = {
    zone: string;
    uid?: string;
    before: CalEvent;
    after: CalEvent | null;
    added: boolean;
    etag: string;
};

const ROOT = 'https://caldav.icloud.com/';
const PAGE_LIMIT = 50;
const YEAR_MS = 366 * 86_400_000;
const NO_VERSION = 'iCloud didn’t give a version for this event, so it can’t be changed.';
const NO_EVENT = 'No event with that event_id.';

export class CalendarError extends Error {}

class LostWriteReply extends Error {}

function calendarFailure(error: unknown): Result {
    if (error instanceof LostWriteReply)
        return {
            ok: true,
            result: {
                status: 'unconfirmed',
                message: 'The calendar change may have been saved. Check Calendar before trying again.',
            },
        };
    return { ok: false, error: message(error) };
}

const xmlTag = (name: string) => `<(?:[\\w-]+:)?${name}(?:\\s[^>]*)?`;

/** The text inside the first `name` element, entities decoded. */
function inner(xml: string, name: string): string | undefined {
    const match = xml.match(new RegExp(`${xmlTag(name)}>([\\s\\S]*?)</(?:[\\w-]+:)?${name}>`));
    if (!match) return undefined;
    const text = (match[1] ?? '').replace(/^\s*<!\[CDATA\[([\s\S]*)\]\]>\s*$/, '$1');
    return text
        .replace(/&#(\d+);/g, (_, n: string) => String.fromCodePoint(Number(n)))
        .replace(/&#x([\da-f]+);/gi, (_, n: string) => String.fromCodePoint(Number.parseInt(n, 16)))
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"')
        .replace(/&apos;/g, "'")
        .replace(/&amp;/g, '&');
}

const has = (xml: string, name: string) => new RegExp(`${xmlTag(name)}/?>`).test(xml);

/** A multistatus's responses: each one's href and the rest of its XML. */
function responses(xml: string): { href: string; body: string }[] {
    return xml
        .split(new RegExp(`${xmlTag('response')}>`))
        .slice(1)
        .map((body) => ({ href: inner(body, 'href') ?? '', body }));
}

const PROPFIND = (props: string) =>
    `<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop>${props}</d:prop></d:propfind>`;

const utc = (instant: number) => new Date(instant).toISOString().replace(/[-:]|\.\d{3}/g, '');

function belongsTo(path: string, calendar: string): boolean {
    const folder = calendar.endsWith('/') ? calendar : `${calendar}/`;
    if (!path.startsWith(folder)) return false;
    const leaf = path.slice(folder.length);
    return !!leaf && !/[\\/]|%2f|%5c/i.test(leaf);
}

export class CloudCalendar {
    private calendarsCache?: Promise<Calendar[]>;

    constructor(
        private readonly account: CloudAccount,
        private readonly storage: Pick<DurableObjectStorage, 'get' | 'put' | 'delete'>,
        private readonly zone: string,
        private readonly mayWrite: (needsApproval: boolean) => Promise<boolean>,
        private readonly rules: Record<string, 'off' | 'read'> = {},
        private readonly allowEditing = true,
    ) {}

    async run(op: string, args: Record<string, unknown>): Promise<Result> {
        try {
            switch (op) {
                case 'calendar_list_calendars':
                    return {
                        ok: true,
                        result: {
                            calendars: (await this.calendars()).map((c) => ({
                                id: c.id,
                                title: c.title,
                                account: 'iCloud',
                                writable: c.writable,
                            })),
                        },
                    };
                case 'calendar_search_events':
                    return { ok: true, result: await this.search(args) };
                case 'calendar_read_event': {
                    const { event, etag, uid } = await this.read(String(args.event_id ?? ''));
                    const problem = changeProblem(event, etag);
                    return {
                        ok: true,
                        result: {
                            ...eventJson(event, this.zone, true),
                            can_change: problem === null,
                            ...(problem ? { why_not: problem } : {}),
                            added_by_agent: await this.added(event.id, uid),
                        },
                    };
                }
                case 'calendar_create_event':
                    return { ok: true, result: await this.create(args) };
                default:
                    return { ok: false, error: 'Unknown operation.' };
            }
        } catch (error) {
            return calendarFailure(error);
        }
    }

    /** What an update or delete would do, without doing it. */
    async plan(
        op: string,
        args: Record<string, unknown>,
    ): Promise<{ ok: true; change: EventChange } | { ok: false; error: string }> {
        try {
            const { event, etag, uid } = await this.read(String(args.event_id ?? ''));
            const problem = changeProblem(event, etag);
            if (problem || !etag) return { ok: false, error: problem ?? NO_VERSION };
            const after =
                op === 'calendar_update_event' ? { ...event, ...fields(args, event, this.zone) } : null;
            return {
                ok: true,
                change: {
                    zone: this.zone,
                    uid,
                    before: event,
                    after,
                    etag,
                    added: await this.added(event.id, uid),
                },
            };
        } catch (error) {
            return { ok: false, error: message(error) };
        }
    }

    /** Carries out a change, unless the event changed since it was planned. */
    async apply(change: EventChange): Promise<Result> {
        try {
            if (change.zone !== this.zone)
                throw new CalendarError('The time zone changed. Request a new calendar preview.');
            const { event, etag, ics, url, uid } = await this.read(change.before.id);
            if (
                uid !== change.uid ||
                !etag ||
                etag !== change.etag ||
                JSON.stringify(event) !== JSON.stringify(change.before)
            ) {
                return { ok: false, error: 'The event changed after the agent asked, so nothing was done.' };
            }
            if (change.added && !(await this.added(event.id, uid)))
                throw new CalendarError('Event ownership changed. Request a new preview.');
            if (!(await this.mayWrite(!change.added)))
                throw new CalendarError('Access changed. The event was not changed.');
            const condition = { 'If-Match': etag };
            if (!change.after) {
                // No reply to an organizer, should an invitation ever get this far.
                await this.dav('DELETE', url, { headers: { ...condition, 'Schedule-Reply': 'F' } });
                try {
                    await this.storage.delete(`cal:added:${event.id}`);
                } catch {
                    return {
                        ok: true,
                        result: {
                            status: 'deleted',
                            warning: 'The event was deleted but its tracking record could not be removed.',
                        },
                    };
                }
                return { ok: true, result: { status: 'deleted' } };
            }
            await this.dav('PUT', url, {
                body: rewriteIcs(ics, change.after, this.zone, event),
                headers: { ...condition, 'Content-Type': 'text/calendar; charset=utf-8' },
            });
            return { ok: true, result: eventJson(change.after, this.zone, false) };
        } catch (error) {
            return calendarFailure(error);
        }
    }

    private async added(id: string, uid?: string): Promise<boolean> {
        if (!uid) return false;
        const owner = await this.storage.get<{ account: string; uid: string }>(`cal:added:${id}`);
        return owner?.account === this.account.address && owner.uid === uid;
    }

    private async search(args: Record<string, unknown>) {
        const since = parseMoment(String(args.since ?? ''), this.zone);
        const before = parseMoment(String(args.before ?? ''), this.zone);
        if (!since?.dateOnly || !before?.dateOnly)
            throw new CalendarError('Give since and before as YYYY-MM-DD.');
        if (before.instant <= since.instant || before.instant - since.instant > YEAR_MS) {
            throw new CalendarError('before must come after since, and at most a year after it.');
        }
        const wanted = typeof args.calendar_id === 'string' ? args.calendar_id : null;
        const calendars = (await this.calendars()).filter((c) => wanted === null || c.id === wanted);
        const found = await Promise.all(
            calendars.map((c) => this.expanded(c, since.instant, before.instant)),
        );
        const matches = found.flat().sort((a, b) => a.start - b.start || a.title.localeCompare(b.title));
        const offset = Math.max(0, Math.floor(Number(args.cursor ?? 0)) || 0);
        const limit = Math.min(Math.max(Number(args.limit ?? PAGE_LIMIT) || PAGE_LIMIT, 1), PAGE_LIMIT);
        const page = matches.slice(offset, offset + limit);
        return {
            events: page.map((e) => eventJson(e, this.zone, false)),
            ...(offset + page.length < matches.length ? { next_cursor: String(offset + page.length) } : {}),
        };
    }

    private async expanded(calendar: Calendar, since: number, before: number) {
        const range = `<c:time-range start="${utc(since)}" end="${utc(before)}"/>`;
        const body = `<?xml version="1.0" encoding="utf-8"?><c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><c:calendar-data><c:expand start="${utc(since)}" end="${utc(before)}"/></c:calendar-data></d:prop><c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">${range}</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>`;

        const xml = await (await this.dav('REPORT', calendar.url, { body, depth: '1' })).text();
        const collection = new URL(calendar.url);
        return responses(xml).flatMap(({ href, body }) => {
            const resource = new URL(href, collection);
            if (resource.origin !== collection.origin || !belongsTo(resource.pathname, calendar.id))
                return [];
            return vevents(inner(body, 'calendar-data') ?? '').flatMap((props) => {
                const event = readEvent(
                    props,
                    this.base(resource.pathname, calendar),
                    this.account.address,
                    this.zone,
                );
                const recurrence = props.find((p) => p.name === 'RECURRENCE-ID');
                if (event && recurrence)
                    event.id += `#occ=${event.start}:${encodeURIComponent(recurrence.value)}`;
                return event &&
                    (event.end > since || (event.end === event.start && event.start === since)) &&
                    event.start < before
                    ? [event]
                    : [];
            });
        });
    }

    private async create(args: Record<string, unknown>) {
        const calendars = await this.calendars();
        const wanted = typeof args.calendar_id === 'string' ? args.calendar_id : null;
        // iCloud doesn't say which calendar is the owner's default, and guessing could put a private
        // event on one shared with others.
        const writable = calendars.filter((c) => c.writable);
        if (!wanted && writable.length > 1) {
            throw new CalendarError(
                `Choose a calendar_id from calendar_list_calendars: ${writable.map((c) => c.title).join(', ')}.`,
            );
        }
        const calendar = wanted ? calendars.find((c) => c.id === wanted) : writable[0];
        if (!calendar)
            throw new CalendarError(
                wanted ? 'No calendar with that calendar_id.' : 'No calendar can take new events.',
            );
        if (!calendar.writable) throw new CalendarError('Events can’t be added to that calendar.');
        const uid = crypto.randomUUID().toUpperCase();
        const url = new URL(`${uid}.ics`, calendar.url).href;
        const id = new URL(url).pathname;
        const event: CalEvent = {
            ...this.base(id, calendar),
            ...fields(args, null, this.zone),
            repeats: false,
            guests: [],
        };
        if (!(await this.mayWrite(false)))
            throw new CalendarError('Access changed. The event was not created.');
        await this.dav('PUT', url, {
            body: newEventIcs(uid, event, this.zone),
            headers: { 'If-None-Match': '*', 'Content-Type': 'text/calendar; charset=utf-8' },
        });
        try {
            await this.storage.put(`cal:added:${id}`, { account: this.account.address, uid });
        } catch {
            return {
                ...eventJson(event, this.zone, false),
                warning: 'Event created. Further changes may require approval.',
            };
        }
        return eventJson(event, this.zone, false);
    }

    private async read(
        id: string,
    ): Promise<{ event: CalEvent; uid?: string; etag: string | null; ics: string; url: string }> {
        const calendar = (await this.calendars()).find((c) => id.startsWith(c.id));
        // On the server that holds the calendar, which is rarely the one discovery starts at. Dot
        // segments, encoded or not, could otherwise lead outside it.
        const occurrence = id.match(/#occ=(-?\d+):[^#]+$/);
        const path = occurrence ? id.slice(0, occurrence.index) : id;
        const url = calendar && new URL(path, calendar.url);
        if (
            !calendar ||
            !url ||
            !path.endsWith('.ics') ||
            url.pathname !== path ||
            !belongsTo(path, calendar.id)
        ) {
            throw new CalendarError(NO_EVENT);
        }
        if (occurrence) {
            const start = Number(occurrence[1]);
            if (!Number.isSafeInteger(start) || Math.abs(start) > 253402300799000)
                throw new CalendarError(NO_EVENT);
            const events = await this.expanded(calendar, start, start + 1000);
            const event = events.find((e) => e.id === id);
            if (!event) throw new CalendarError(NO_EVENT);
            return { event, etag: null, ics: '', url: url.href };
        }
        const response = await this.dav('GET', url.href, { missingOk: true });
        if (response.status === 404) throw new CalendarError(NO_EVENT);
        const ics = await response.text();
        const all = vevents(ics);
        const master = all.find((props) => !props.some((p) => p.name === 'RECURRENCE-ID')) ?? all[0];
        const event = master && readEvent(master, this.base(id, calendar), this.account.address, this.zone);
        if (!event) throw new CalendarError(NO_EVENT);
        // Overrides of single occurrences make this a repeating event, even without an RRULE.
        if (all.length > 1) event.repeats = true;
        // Cloudflare marks an ETag weak when it decompresses a response, and If-Match needs it strong.
        const etag = response.headers.get('ETag')?.match(/^(?:W\/)?("[^"]*")$/)?.[1] ?? null;
        const ids = master?.filter((p) => p.name === 'UID');
        const uid = ids?.length === 1 ? ids[0]?.value : undefined;
        return { event, uid, etag, ics, url: url.href };
    }

    private base(id: string, calendar: Calendar) {
        return { id, calendarId: calendar.id, calendar: calendar.title, writable: calendar.writable };
    }

    private calendars(): Promise<Calendar[]> {
        this.calendarsCache ??= this.loadCalendars();
        return this.calendarsCache;
    }

    private async loadCalendars(): Promise<Calendar[]> {
        const home = await this.home();
        const xml = await (
            await this.dav('PROPFIND', home, {
                depth: '1',
                body: PROPFIND(
                    '<d:displayname/><d:resourcetype/><c:supported-calendar-component-set/><d:current-user-privilege-set/>',
                ),
            })
        ).text();
        const calendars = responses(xml)
            .filter(({ body }) => {
                const kind = inner(body, 'resourcetype') ?? '';
                const components = inner(body, 'supported-calendar-component-set');
                return (
                    has(kind, 'calendar') && (!components?.trim() || /name=["']VEVENT["']/i.test(components))
                );
            })
            .map(({ href, body }) => ({
                id: new URL(href, home).pathname,
                url: new URL(href, home).href,
                title: inner(body, 'displayname') ?? 'Calendar',
                writable: /<(?:[\w-]+:)?(?:write|write-content|all)[\s/>]/.test(
                    inner(body, 'current-user-privilege-set') ?? '',
                ),
            }));
        // Only the reply's element names and attributes' names, so a format this doesn't expect
        // can be seen in the Worker's logs without showing anyone's calendars.
        if (!calendars.length) {
            console.warn(
                'No calendars in iCloud’s reply:',
                (xml.match(/<\/?[\w:.-]+/g) ?? []).join('').slice(0, 4000),
            );
        }
        return calendars
            .filter((c) => this.rules[c.id] !== 'off')
            .map((c) => ({ ...c, writable: this.allowEditing && c.writable && this.rules[c.id] !== 'read' }));
    }

    /** The account's calendar home, found once and kept. */
    private async home(): Promise<string> {
        const key = 'cal:home';
        const cached = await this.storage.get<{ address: string; url: string }>(key);
        if (cached?.address === this.account.address) return cached.url;
        const find = async (url: string, prop: string, name: string) => {
            const xml = await (await this.dav('PROPFIND', url, { depth: '0', body: PROPFIND(prop) })).text();
            const href = inner(inner(xml, name) ?? '', 'href');
            if (!href) throw new CalendarError('iCloud didn’t say where this account’s calendars are.');
            return new URL(href.trim(), url).href;
        };
        const principal = await find(ROOT, '<d:current-user-principal/>', 'current-user-principal');
        const url = await find(principal, '<c:calendar-home-set/>', 'calendar-home-set');
        await this.storage.put(key, { address: this.account.address, url });
        return url;
    }

    private async dav(
        method: string,
        url: string,
        options: {
            body?: string;
            depth?: string;
            headers?: Record<string, string>;
            missingOk?: boolean;
        } = {},
    ): Promise<Response> {
        const credentials = new TextEncoder().encode(`${this.account.address}:${this.account.password}`);
        const response = await fetch(url, {
            method,
            body: options.body,
            headers: {
                Authorization: `Basic ${btoa(String.fromCharCode(...credentials))}`,
                ...(options.body && !options.headers?.['Content-Type']
                    ? { 'Content-Type': 'application/xml; charset=utf-8' }
                    : {}),
                ...(options.depth ? { Depth: options.depth } : {}),
                // Uncompressed, so the ETag of an event read arrives as iCloud sent it.
                'Accept-Encoding': 'identity',
                ...options.headers,
            },
            signal: AbortSignal.timeout(20_000),
        }).catch((error: unknown) => {
            if (method === 'PUT' || method === 'DELETE') throw new LostWriteReply();
            throw error;
        });
        if ((method === 'PUT' || method === 'DELETE') && (response.status >= 500 || response.status === 408))
            throw new LostWriteReply();
        if (response.status === 401 || response.status === 403) {
            throw new CalendarError('iCloud refused the password for Calendar.');
        }
        if (response.status === 412)
            throw new CalendarError('The event changed meanwhile, so nothing was done.');
        if (!response.ok && !(options.missingOk && response.status === 404)) {
            throw new CalendarError('Doorman couldn’t reach iCloud Calendar.');
        }
        return response;
    }
}

/** Why agents can't change `event`, as the Mac says it; null if they can. */
function changeProblem(event: CalEvent, etag: string | null): string | null {
    if (event.guests.length)
        return 'Events with guests can’t be changed by agents: it would notify the guests.';
    if (event.repeats) return 'Repeating events can’t be changed by agents.';
    if (!etag) return NO_VERSION;
    if (!event.writable) return 'This event’s calendar can’t be changed.';
    return null;
}

function message(error: unknown): string {
    return error instanceof CalendarError || error instanceof UnsupportedTimeZone
        ? error.message
        : 'Doorman couldn’t reach iCloud Calendar.';
}

/** The fields an agent gave, checked against the event they change, if any: as EventFormat.fields. */
function fields(args: Record<string, unknown>, event: CalEvent | null, zone: string) {
    const string = (key: string) => (typeof args[key] === 'string' ? (args[key] as string) : undefined);
    const title = string('title')?.trim() ?? event?.title;
    if (!title) throw new CalendarError('Give the event a title.');
    const givenAllDay = typeof args.all_day === 'boolean' ? args.all_day : undefined;
    const allDay = givenAllDay ?? event?.allDay ?? false;
    const read = (key: string) => {
        const text = string(key);
        if (text === undefined) return undefined;
        const moment = parseMoment(text, zone);
        if (!moment) throw new CalendarError(`${key} must be YYYY-MM-DDTHH:MM or YYYY-MM-DD.`);
        return moment;
    };
    const start = read('start');
    const end = read('end');
    if (!event && (!start || !end)) throw new CalendarError('Give start and end.');
    let from: number;
    let to: number;
    if (allDay) {
        const startDay = start ? dayIn(start.instant, zone) : dayIn(event?.start ?? 0, zone);
        const lastDay = end ? dayIn(end.instant, zone) : dayIn((event?.end ?? 0) - 1000, zone);
        const first = parseMoment(startDay, zone);
        const final = parseMoment(lastDay, zone);
        if (!first || !final) throw new CalendarError('Invalid calendar day.');
        from = first.instant;
        const last = final.instant;
        if (last < from) throw new CalendarError('The last day can’t come before the first.');
        // Ends at the start of the day after the last, as all-day events read from iCloud do.
        const next = parseMoment(dayIn(last + 36 * 3_600_000, zone), zone);
        if (!next) throw new CalendarError('Invalid calendar end date.');
        to = next.instant;
    } else {
        if (start?.dateOnly || end?.dateOnly) {
            throw new CalendarError('Give times, like 2026-12-15T09:00, or set all_day.');
        }
        if (givenAllDay === false && event?.allDay && (!start || !end)) {
            throw new CalendarError('Give start and end times for an event that’s no longer all day.');
        }
        from = start?.instant ?? event?.start ?? 0;
        to = end?.instant ?? event?.end ?? 0;
        if (to <= from) throw new CalendarError('The event must end after it starts.');
    }
    if (to - from > YEAR_MS) throw new CalendarError('Events can last at most a year.');
    const location = string('location') ?? event?.location;
    const notes = string('notes') ?? event?.notes;
    return {
        title,
        start: from,
        end: to,
        allDay,
        location: location || undefined,
        notes: notes || undefined,
    };
}
