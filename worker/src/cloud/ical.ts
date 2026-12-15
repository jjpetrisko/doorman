// The slice of iCalendar (RFC 5545) and time zone handling that iCloud events need: reading
// VEVENTs, rewriting their times and text, and writing new ones. Times agents see and give are in
// the owner's time zone, as on the Mac; all-day events are dates, ending on their last day.

import { excerpt } from '../redact';

export class UnsupportedTimeZone extends Error {}

export type Guest = { name?: string; address?: string; response: string };

export type CalEvent = {
    id: string;
    calendarId: string;
    calendar: string;
    title: string;
    start: number;
    end: number;
    allDay: boolean;
    location?: string;
    notes?: string;
    repeats: boolean;
    guests: Guest[];
    writable: boolean;
};

type Property = { name: string; params: Record<string, string>; value: string };

const DAY_MS = 86_400_000;

export function unfold(ics: string): string[] {
    return ics.replace(/\r?\n[ \t]/g, '').split(/\r?\n/);
}

function property(line: string): Property | null {
    let quoted = false;
    for (let i = 0; i < line.length; i++) {
        if (line[i] === '"') quoted = !quoted;
        if (line[i] !== ':' || quoted) continue;
        const [name = '', ...params] = line.slice(0, i).split(';');
        return {
            name: name.toUpperCase(),
            params: Object.fromEntries(
                params.map((p) => {
                    const [k = '', v = ''] = p.split('=');
                    return [k.toUpperCase(), v.replace(/^"|"$/g, '')];
                }),
            ),
            value: line.slice(i + 1),
        };
    }
    return null;
}

/** Each VEVENT's own properties, its alarms left out. */
export function vevents(ics: string): Property[][] {
    const events: Property[][] = [];
    let current: Property[] | null = null;
    let nested = 0;
    for (const line of unfold(ics)) {
        const prop = property(line);
        if (!prop) continue;
        if (prop.name === 'BEGIN' && prop.value.toUpperCase() === 'VEVENT') current = [];
        else if (prop.name === 'END' && prop.value.toUpperCase() === 'VEVENT' && current) {
            events.push(current);
            current = null;
        } else if (current && prop.name === 'BEGIN') nested++;
        else if (current && prop.name === 'END') nested--;
        else if (current && nested === 0) current.push(prop);
    }
    return events;
}

export function unescapeText(text: string): string {
    return text.replace(/\\([\\;,nN])/g, (_, c: string) => (c === 'n' || c === 'N' ? '\n' : c));
}

// A bare CR, or any other control character, could end the line and start another property,
// such as an ATTENDEE, so every line break becomes \n and other controls are dropped.
export function escapeText(text: string): string {
    return text
        .replace(/[\\;,]/g, (c) => `\\${c}`)
        .replace(/\r\n|[\r\n\u2028\u2029]/g, '\\n')
        .replace(/(?!\t)\p{Cc}/gu, '');
}

// MARK: Time zones

const formatters = new Map<string, Intl.DateTimeFormat>();

/** Minutes `zone` is ahead of UTC at `instant`. */
export function offsetMinutes(instant: number, zone: string): number {
    let format = formatters.get(zone);
    if (!format) {
        format = new Intl.DateTimeFormat('en-US', {
            timeZone: zone,
            hourCycle: 'h23',
            year: 'numeric',
            month: 'numeric',
            day: 'numeric',
            hour: 'numeric',
            minute: 'numeric',
            second: 'numeric',
        });
        formatters.set(zone, format);
    }
    const parts = Object.fromEntries(format.formatToParts(instant).map((p) => [p.type, Number(p.value)]));
    const local = Date.UTC(
        parts.year ?? 0,
        (parts.month ?? 1) - 1,
        parts.day,
        parts.hour,
        parts.minute,
        parts.second,
    );
    return Math.round((local - Math.floor(instant / 1000) * 1000) / 60_000);
}

/** The instant a wall-clock time in `zone` names. */
export function zonedInstant(
    [year, month, day, hour = 0, minute = 0, second = 0]: number[],
    zone: string,
): number {
    const wall = Date.UTC(year ?? 0, (month ?? 1) - 1, day, hour, minute, second);
    const first = wall - offsetMinutes(wall, zone) * 60_000;
    return wall - offsetMinutes(first, zone) * 60_000;
}

const pad = (n: number, width = 2) => String(Math.abs(n)).padStart(width, '0');

/** YYYY-MM-DDTHH:MM:SS with the zone's offset, or Z where it is UTC. */
export function formatTime(instant: number, zone: string): string {
    const offset = offsetMinutes(instant, zone);
    const local = new Date(instant + offset * 60_000);
    const sign = offset < 0 ? '-' : '+';
    const suffix =
        offset === 0 ? 'Z' : `${sign}${pad(Math.floor(Math.abs(offset) / 60))}:${pad(Math.abs(offset) % 60)}`;
    return `${formatDay(local.getTime())}T${pad(local.getUTCHours())}:${pad(local.getUTCMinutes())}:${pad(local.getUTCSeconds())}${suffix}`;
}

/** YYYY-MM-DD of a UTC instant. */
function formatDay(utc: number): string {
    const date = new Date(utc);
    return `${date.getUTCFullYear()}-${pad(date.getUTCMonth() + 1)}-${pad(date.getUTCDate())}`;
}

/** The owner's calendar day an instant falls on. */
export function dayIn(instant: number, zone: string): string {
    return formatDay(instant + offsetMinutes(instant, zone) * 60_000);
}

/** A date or time as agents write them; local times are in `zone`. */
export function parseMoment(text: string, zone: string): { instant: number; dateOnly: boolean } | null {
    const match = text.match(
        /^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2}))?(Z|[+-]\d{2}:\d{2})?)?$/,
    );
    if (!match) return null;
    const parts = match.slice(1, 7).map((p) => (p === undefined ? 0 : Number(p)));
    const [year = 0, month = 0, day = 0, hour = 0, minute = 0, second = 0] = parts;
    if (year < 1000 || second > 59) return null;
    const check = new Date(Date.UTC(year, month - 1, day, hour, minute, second));
    if (check.getUTCMonth() !== month - 1 || check.getUTCDate() !== day || hour > 23 || minute > 59)
        return null;
    const offset = match[7];
    if (offset && offset !== 'Z' && (Number(offset.slice(1, 3)) > 18 || Number(offset.slice(4)) > 59))
        return null;
    const instant =
        offset === undefined
            ? zonedInstant(parts, zone)
            : check.getTime() -
              (offset === 'Z'
                  ? 0
                  : (offset.startsWith('-') ? -1 : 1) *
                    (Number(offset.slice(1, 3)) * 60 + Number(offset.slice(4)))) *
                  60_000;
    if (!offset && instant + offsetMinutes(instant, zone) * 60_000 !== check.getTime()) return null;
    return { instant, dateOnly: match[4] === undefined };
}

// MARK: Reading events

/** An iCalendar date or date-time; floating times and dates are in `zone`. */
function instantOf(
    prop: Property,
    zone: string,
): { instant: number; dateOnly: boolean; zone: string } | null {
    const m = prop.value.match(/^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z)?)?$/);
    if (!m) return null;
    const parts = m.slice(1, 7).map((p) => (p === undefined ? 0 : Number(p)));
    if (m[4] === undefined) return { instant: zonedInstant(parts, zone), dateOnly: true, zone };
    if (m[7]) {
        const [y = 0, mo = 1, d = 1, h = 0, mi = 0, s = 0] = parts;
        return { instant: Date.UTC(y, mo - 1, d, h, mi, s), dateOnly: false, zone: 'UTC' };
    }
    const tz = prop.params.TZID ?? zone;
    try {
        offsetMinutes(0, tz);
    } catch {
        throw new UnsupportedTimeZone('Unsupported calendar time zone. Open the event in Calendar.');
    }
    return { instant: zonedInstant(parts, tz), dateOnly: false, zone: tz };
}

const RESPONSES: Record<string, string> = {
    ACCEPTED: 'accepted',
    DECLINED: 'declined',
    TENTATIVE: 'maybe',
    'NEEDS-ACTION': 'no reply',
};

/** One VEVENT as agents see it, or null if it has no usable start. */
export function readEvent(
    props: Property[],
    base: Pick<CalEvent, 'id' | 'calendarId' | 'calendar' | 'writable'>,
    owner: string,
    zone: string,
): CalEvent | null {
    const get = (name: string) => props.find((p) => p.name === name);
    const startProp = get('DTSTART');
    const start = startProp && instantOf(startProp, zone);
    if (!start) return null;
    const endProp = get('DTEND');
    let end = endProp ? instantOf(endProp, zone)?.instant : undefined;
    if (end === undefined) {
        const duration = get('DURATION')?.value.match(
            /^P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$/,
        );
        const [w, d, h, m, s] = (duration?.slice(1) ?? []).map((n) => Number(n ?? 0));
        const days = duration ? (w ?? 0) * 7 + (d ?? 0) : start.dateOnly ? 1 : 0;
        const local = new Date(
            start.instant + offsetMinutes(start.instant, start.zone) * 60_000 + days * DAY_MS,
        );
        const base = days
            ? zonedInstant(
                  [
                      local.getUTCFullYear(),
                      local.getUTCMonth() + 1,
                      local.getUTCDate(),
                      local.getUTCHours(),
                      local.getUTCMinutes(),
                      local.getUTCSeconds(),
                  ],
                  start.zone,
              )
            : start.instant;
        end = base + ((h ?? 0) * 3600 + (m ?? 0) * 60 + (s ?? 0)) * 1000;
    }
    const text = (name: string) => {
        const value = get(name)?.value;
        return value ? unescapeText(value) : undefined;
    };
    const address = (value: string) => (/^mailto:/i.test(value) ? value.slice(7) : undefined);
    const isOwner = (p: Property) => address(p.value)?.toLowerCase() === owner.toLowerCase();
    // Someone else's ORGANIZER makes it an invitation: changing it would reply to them.
    const guests = props
        .filter((p) => p.name === 'ATTENDEE' || p.name === 'ORGANIZER')
        .filter((p) => !isOwner(p))
        .filter((p, i, all) => all.findIndex((q) => address(q.value) === address(p.value)) === i)
        .map((p) => ({
            ...(p.params.CN ? { name: p.params.CN } : {}),
            ...(address(p.value) ? { address: address(p.value) } : {}),
            response: RESPONSES[(p.params.PARTSTAT ?? '').toUpperCase()] ?? 'unknown',
        }));
    return {
        ...base,
        title: text('SUMMARY') ?? '',
        start: start.instant,
        end,
        allDay: start.dateOnly,
        location: text('LOCATION'),
        notes: text('DESCRIPTION'),
        repeats: props.some((p) => p.name === 'RRULE' || p.name === 'RECURRENCE-ID' || p.name === 'RDATE'),
        guests,
    };
}

/** An event in the shape the Mac gives agents. */
export function eventJson(event: CalEvent, zone: string, detail: boolean): Record<string, unknown> {
    const json: Record<string, unknown> = {
        id: event.id,
        calendar_id: event.calendarId,
        calendar: event.calendar,
        title: event.title,
        all_day: event.allDay,
        start: event.allDay ? dayIn(event.start, zone) : formatTime(event.start, zone),
        end: event.allDay ? dayIn(event.end - 1000, zone) : formatTime(event.end, zone),
    };
    if (event.location) json.location = event.location;
    if (event.repeats) json.repeats = true;
    if (detail) {
        if (event.notes) {
            const notes = excerpt(event.notes, 10_000);
            json.notes = notes.text;
            if (notes.cut) json.notes_truncated = true;
        }
        json.guests = event.guests;
    } else if (event.guests.length) {
        json.has_guests = true;
    }
    return json;
}

// MARK: Writing events

const icsTime = (instant: number) => new Date(instant).toISOString().replace(/[-:]|\.\d{3}/g, '');
const icsDay = (instant: number, zone: string) => dayIn(instant, zone).replace(/-/g, '');

/** The lines that say when an event is: all-day events as dates, ending (exclusively) the day after the last. */
function timeLines(event: Pick<CalEvent, 'start' | 'end' | 'allDay'>, zone: string): string[] {
    return event.allDay
        ? [`DTSTART;VALUE=DATE:${icsDay(event.start, zone)}`, `DTEND;VALUE=DATE:${icsDay(event.end, zone)}`]
        : [`DTSTART:${icsTime(event.start)}`, `DTEND:${icsTime(event.end)}`];
}

function textLines(event: Pick<CalEvent, 'title' | 'location' | 'notes'>): string[] {
    return [
        `SUMMARY:${escapeText(event.title)}`,
        ...(event.location ? [`LOCATION:${escapeText(event.location)}`] : []),
        ...(event.notes ? [`DESCRIPTION:${escapeText(event.notes)}`] : []),
    ];
}

const encoder = new TextEncoder();

/** Lines folded at 75 octets, as RFC 5545 requires, never inside a character. */
function folded(lines: string[]): string {
    const out: string[] = [];
    for (const line of lines) {
        let rest = line;
        let first = true;
        while (encoder.encode(rest).length > (first ? 75 : 74)) {
            let cut = first ? 75 : 74;
            while (encoder.encode(rest.slice(0, cut)).length > (first ? 75 : 74)) cut--;
            // Never between the halves of a surrogate pair, which would encode as two U+FFFD.
            if (/[\uD800-\uDBFF]/.test(rest.charAt(cut - 1))) cut--;
            out.push((first ? '' : ' ') + rest.slice(0, cut));
            rest = rest.slice(cut);
            first = false;
        }
        out.push((first ? '' : ' ') + rest);
    }
    return `${out.join('\r\n')}\r\n`;
}

export function newEventIcs(uid: string, event: CalEvent, zone: string): string {
    return folded([
        'BEGIN:VCALENDAR',
        'VERSION:2.0',
        'PRODID:-//Doorman//EN',
        'BEGIN:VEVENT',
        `UID:${uid}`,
        `DTSTAMP:${icsTime(Date.now())}`,
        ...timeLines(event, zone),
        ...textLines(event),
        'END:VEVENT',
        'END:VCALENDAR',
    ]);
}

const REWRITTEN = new Set(['DTSTART', 'DTEND', 'DURATION', 'SUMMARY', 'LOCATION', 'DESCRIPTION', 'DTSTAMP']);

/** The event's file with its times and text replaced, keeping everything else (alarms, links). */
export function rewriteIcs(ics: string, event: CalEvent, zone: string, before?: CalEvent): string {
    const replace = new Set(REWRITTEN);
    if (before) {
        if (before.start === event.start && before.end === event.end && before.allDay === event.allDay) {
            for (const field of ['DTSTART', 'DTEND', 'DURATION']) replace.delete(field);
        }
        if (before.title === event.title) replace.delete('SUMMARY');
        if (before.location === event.location) replace.delete('LOCATION');
        if (before.notes === event.notes) replace.delete('DESCRIPTION');
    }
    const out: string[] = [];
    let depth = 0;
    let inEvent = false;
    let alarmIndex: number | undefined;
    for (const line of unfold(ics)) {
        const prop = property(line);
        const name = prop?.name;
        const value = prop?.value.toUpperCase();
        if (name === 'BEGIN' && value === 'VEVENT') inEvent = true;
        else if (inEvent && name === 'BEGIN') {
            if (depth === 0) alarmIndex ??= out.length;
            depth++;
        } else if (inEvent && name === 'END' && value !== 'VEVENT') depth--;
        if (inEvent && name === 'END' && value === 'VEVENT') {
            out.splice(
                alarmIndex ?? out.length,
                0,
                `DTSTAMP:${icsTime(Date.now())}`,
                ...(replace.has('DTSTART') ? timeLines(event, zone) : []),
                ...textLines(event).filter((line) => replace.has(line.slice(0, line.indexOf(':')))),
            );
            alarmIndex = undefined;
            inEvent = false;
        }
        if (inEvent && depth === 0 && name && replace.has(name)) continue;
        if (line !== '') out.push(line);
    }
    return folded(out);
}
