import { vi } from 'vitest';

// A CalDAV server shaped like iCloud's: discovery starts at caldav.icloud.com and hands over to a
// partition host, which holds a writable calendar, a read-only one and a reminders list.
export const HOST = 'https://p42-caldav.icloud.com';
export const HOME = '/1234/calendars/';
export const CALENDAR = `${HOME}home/`;

type Stored = { ics: string; etag: string };

const multistatus = (responses: string[]) =>
    `<?xml version="1.0"?><multistatus xmlns="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">${responses.join('')}</multistatus>`;
const response = (href: string, props: string) =>
    `<response><href>${href}</href><propstat><prop>${props}</prop><status>HTTP/1.1 200 OK</status></propstat></response>`;
// Servers differ in how they quote attributes and whether they prefix names; both forms appear.
const collection = (name: string, components: string[], privileges: string[], quote = '"') =>
    `<displayname>${name}</displayname><resourcetype><collection/><calendar xmlns="urn:ietf:params:xml:ns:caldav"/></resourcetype>` +
    `<C:supported-calendar-component-set>${components.map((c) => `<C:comp name=${quote}${c}${quote}/>`).join('')}</C:supported-calendar-component-set>` +
    `<current-user-privilege-set>${privileges.map((p) => `<privilege><${p}/></privilege>`).join('')}</current-user-privilege-set>`;
const escapeXml = (text: string) => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// `shared`: the account also has a writable calendar shared with others.
export function fakeICloud({ shared = false, absoluteHrefs = false } = {}) {
    const events = new Map<string, Stored>();
    const requests: { method: string; url: string; headers: Headers; body: string }[] = [];
    let version = 0;
    let loseReply = false;
    const committed = (status: number) => {
        if (loseReply) {
            loseReply = false;
            throw new Error('Lost write reply');
        }
        return new Response(null, { status });
    };
    const store = (path: string, ics: string) => {
        events.set(path, { ics, etag: `"${++version}"` });
    };

    const spy = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
        const request = new Request(input, init);
        const url = new URL(request.url);
        const body = await request.text();
        requests.push({ method: request.method, url: request.url, headers: request.headers, body });
        const xml = (text: string) => new Response(text, { status: 207 });
        if (request.headers.get('Authorization') !== `Basic ${btoa('owner@icloud.com:test')}`) {
            return new Response(null, { status: 401 });
        }
        if (request.method === 'PROPFIND' && request.url === 'https://caldav.icloud.com/') {
            return xml(
                multistatus([
                    response(
                        '/',
                        '<current-user-principal><href>/1234/principal/</href></current-user-principal>',
                    ),
                ]),
            );
        }
        if (request.method === 'PROPFIND' && url.pathname === '/1234/principal/') {
            return xml(
                multistatus([
                    response(
                        '/1234/principal/',
                        `<C:calendar-home-set><href>${HOST}${HOME}</href></C:calendar-home-set>`,
                    ),
                ]),
            );
        }
        if (url.origin !== HOST) return new Response(null, { status: 404 });
        if (request.method === 'PROPFIND' && url.pathname === HOME) {
            return xml(
                multistatus([
                    response(HOME, '<resourcetype><collection/></resourcetype>'),
                    response(CALENDAR, collection('Home', ['VEVENT'], ['read', 'write'])),
                    response(`${HOME}holidays/`, collection('Holidays', ['VEVENT'], ['read'], "'")),
                    response(`${HOME}tasks/`, collection('Reminders', ['VTODO'], ['read', 'write'])),
                    ...(shared
                        ? [response(`${HOME}family/`, collection('Family', ['VEVENT'], ['read', 'write']))]
                        : []),
                ]),
            );
        }
        if (request.method === 'REPORT') {
            const found = [...events].filter(([path]) => path.startsWith(url.pathname));
            return xml(
                multistatus(
                    found.map(([path, { ics, etag }]) =>
                        response(
                            absoluteHrefs ? HOST + path : path,
                            `<getetag>${etag}</getetag><C:calendar-data>${escapeXml(ics)}</C:calendar-data>`,
                        ),
                    ),
                ),
            );
        }
        const stored = events.get(url.pathname);
        const ifMatch = request.headers.get('If-Match');
        if (request.method === 'GET') {
            return stored
                ? // As Cloudflare passes it on after decompressing: marked weak.
                  new Response(stored.ics, { headers: { ETag: `W/${stored.etag}` } })
                : new Response(null, { status: 404 });
        }
        if (request.method === 'PUT') {
            if (request.headers.get('If-None-Match') === '*' && stored)
                return new Response(null, { status: 412 });
            if (ifMatch && ifMatch !== stored?.etag) return new Response(null, { status: 412 });
            store(url.pathname, body);
            return committed(stored ? 204 : 201);
        }
        if (request.method === 'DELETE') {
            if (!stored || (ifMatch && ifMatch !== stored.etag)) return new Response(null, { status: 412 });
            events.delete(url.pathname);
            return committed(204);
        }
        return new Response(null, { status: 405 });
    });
    return {
        events,
        requests,
        store,
        loseNextReply: () => {
            loseReply = true;
        },
        restore: () => spy.mockRestore(),
    };
}

/** A one-event iCalendar file with `lines` inside its VEVENT. */
export const ics = (...lines: string[]) =>
    ['BEGIN:VCALENDAR', 'VERSION:2.0', 'BEGIN:VEVENT', ...lines, 'END:VEVENT', 'END:VCALENDAR', ''].join(
        '\r\n',
    );
