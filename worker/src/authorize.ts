import { randomToken, sha256 } from './crypto';
import { type Env, hub, OWNER } from './env';

export const SCOPES = ['mcp', 'offline_access'];

// Where a sign-in may return: hosted agents' own callbacks, or an agent on the owner's computer.
const AGENT_CALLBACKS = new Set([
    'https://claude.ai/api/mcp/auth_callback',
    'https://claude.com/api/mcp/auth_callback',
    'https://chatgpt.com/connector_platform_oauth_redirect',
]);
const AGENT_CALLBACK_PATTERNS = [
    /^https:\/\/chatgpt\.com\/connector\/oauth\/[\w-]+$/,
    // Gemini returns through Google's OAuth relay, which any Google Cloud project can also use; only
    // Gemini's custom-connector paths are allowed (project IDs can't contain underscores).
    /^https:\/\/oauth-redirect\.googleusercontent\.com\/r\/user_bound_custom-mcp-[\w-]+$/,
];

// An app names itself, so its name reaches the Mac as one short plain line.
export function displayName(name: string): string {
    const plain = name.replace(/[\p{C}\p{Z}]+/gu, ' ').trim();
    return plain.length > 60
        ? `${plain
              .slice(0, 59)
              .replace(/[\uD800-\uDBFF]$/, '')
              .trimEnd()}…`
        : plain || 'An app';
}

// Host and the start of the path: enough to identify an agent, too little to carry a message.
function returnSite(uri: string): string {
    if (!URL.canParse(uri)) return 'an unreadable address';
    const { host, pathname } = new URL(uri);
    return `${host}${pathname.slice(0, 40)}`;
}

export function allowedRedirect(uri: string): boolean {
    if (AGENT_CALLBACKS.has(uri) || AGENT_CALLBACK_PATTERNS.some((p) => p.test(uri))) return true;
    if (!URL.canParse(uri)) return false;
    const parsed = new URL(uri);
    return parsed.protocol === 'http:' && ['localhost', '127.0.0.1'].includes(parsed.hostname);
}

// Binds the waiting page to the browser that started the sign-in, so a link to it opened anywhere
// else can't show someone else's code to the owner.
const BROWSER_COOKIE = '__Host-doorman-pair';

function browserSecret(request: Request): string | null {
    const cookie = request.headers.get('Cookie') ?? '';
    const match = cookie.match(new RegExp(`(?:^|;\\s*)${BROWSER_COOKIE}=([^;]+)`));
    return match?.[1] ?? null;
}

const escapeHtml = (value: string) => value.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

function page(
    title: string,
    body: string,
    init: { headers?: Headers; refresh?: string; status?: number } = {},
) {
    const headers = new Headers(init.headers);
    headers.set('Content-Type', 'text/html; charset=utf-8');
    headers.set('Cache-Control', 'no-store');
    headers.set(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
    );
    headers.set('X-Frame-Options', 'DENY');
    headers.set('Referrer-Policy', 'no-referrer');
    const refresh = init.refresh
        ? `<meta http-equiv="refresh" content="2;url=${escapeHtml(init.refresh)}">`
        : '';
    const html = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">${refresh}
<title>${escapeHtml(title)}</title>
<style>body{font:17px/1.5 -apple-system,system-ui,sans-serif;max-width:32rem;margin:15vh auto;padding:0 1.5rem;color:#1d1d1f}
.code{font-size:4rem;font-weight:700;letter-spacing:.1em;margin:.5rem 0}.muted{color:#6e6e73}</style>
<h1>${escapeHtml(title)}</h1>${body}`;
    return new Response(html, { status: init.status ?? 200, headers });
}

// Refusals the owner fixes on the Mac, so the page waits and tries again by itself.
const WAITS = {
    mac_offline: 'Open Doorman on your Mac and click Add an agent. This page continues by itself.',
    window_closed: 'In Doorman on your Mac, click Add an agent. This page continues by itself.',
} as const;

const REFUSALS = {
    conflict: 'Someone else tried to connect at the same time, so both requests were refused. Try again.',
    rate_limited: 'Too many attempts. Wait a minute and try again.',
} as const;

async function start(request: Request, env: Env): Promise<Response> {
    const ip = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    // Before anything is fetched or stored (reading the request can fetch and store the app's
    // description), so a page left waiting, or anyone at all, costs nothing.
    const closed = await hub(env).pairingClosed(ip);
    if (closed) return refused(closed, request);
    const oauth = env.OAUTH_PROVIDER;
    const authRequest = await oauth.parseAuthRequest(request);
    if (!allowedRedirect(authRequest.redirectUri)) {
        return page(
            'Not allowed',
            `<p>Doorman doesn’t connect to this app.</p><p class="muted">It asked to return to ${escapeHtml(returnSite(authRequest.redirectUri))}</p>`,
            { status: 400 },
        );
    }
    if (authRequest.scope.length === 0) authRequest.scope = ['mcp'];
    if (!authRequest.scope.includes('mcp') || authRequest.scope.some((scope) => !SCOPES.includes(scope)))
        return page('Unsupported permissions', '<p>Connect with the mcp scope.</p>', { status: 400 });
    const details = await oauth.describeConsent(authRequest);
    const consent = await oauth.beginConsent(authRequest);
    const secret = randomToken();
    consent.headers.append(
        'Set-Cookie',
        `${BROWSER_COOKIE}=${secret}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=300`,
    );
    const result = await hub(env).startAuthorization(
        await sha256(consent.handle),
        await sha256(secret),
        {
            clientName: displayName(details.clientName),
            clientDomain: details.clientDomain ?? null,
            redirectHost: details.redirectHost,
            loopback: details.redirectIsLoopback,
        },
        ip,
    );
    return result.ok
        ? waiting(consent.handle, result.code, consent.headers)
        : refused(result.reason, request);
}

function refused(reason: keyof typeof WAITS | keyof typeof REFUSALS, request: Request): Response {
    if (reason === 'mac_offline' || reason === 'window_closed') {
        return page('Waiting for your Mac', `<p>${WAITS[reason]}</p>`, { refresh: request.url });
    }
    return page('Can’t connect yet', `<p>${REFUSALS[reason]}</p>`, { status: 403 });
}

function waiting(handle: string, code: number, headers?: Headers): Response {
    const next = `/authorize/wait?h=${encodeURIComponent(handle)}`;
    return page(
        'Confirm on your Mac',
        `<p>Doorman on your Mac is showing three numbers. Click this one:</p><p class="code">${code}</p>
<p class="muted">If your Mac isn’t asking, don’t continue: someone else may have started this.</p>`,
        { headers, refresh: next },
    );
}

async function wait(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const handle = url.searchParams.get('h') ?? '';
    const secret = browserSecret(request);
    if (!secret) {
        return page('Start again', '<p>Start the sign-in again from your app in this browser.</p>', {
            status: 403,
        });
    }
    const { status, code, client, epoch } = await hub(env).takeAuthorization(
        await sha256(handle),
        await sha256(secret),
    );
    if (status === 'pending' && code !== undefined) return waiting(handle, code);

    const oauth = env.OAUTH_PROVIDER;
    if (status !== 'approved' || epoch === undefined) {
        const denied = await oauth.denyConsent(request, handle);
        return new Response(null, { status: 302, headers: denied.headers });
    }
    const approved = await oauth.approveConsent(request, handle);
    const name = client?.name ?? 'An agent';
    const earlier = client?.site ? await hub(env).previousSignIns(name, client.site) : [];
    const agentId = crypto.randomUUID();
    const { redirectTo } = await oauth.completeAuthorization({
        request: approved.request,
        userId: OWNER,
        metadata: { agentId, name, domain: client?.domain ?? null, site: client?.site ?? null },
        scope: approved.request.scope,
        // Hub retires hosted agents and their pending approvals together. Local clients can share an ID.
        revokeExistingGrants: false,
        props: { epoch, agentId, name },
    });
    if (earlier.length) await hub(env).replaceSignIns(earlier);
    await hub(env).agentsChanged();
    approved.headers.set('Location', redirectTo);
    return new Response(null, { status: 302, headers: approved.headers });
}

export const authorizeHandler = {
    async fetch(request: Request, env: Env): Promise<Response> {
        const { pathname } = new URL(request.url);
        if (pathname === '/relay') return hub(env).fetch(request);
        if (request.method !== 'GET') return new Response('Method not allowed', { status: 405 });
        if (pathname === '/authorize') return start(request, env);
        if (pathname === '/authorize/wait') return wait(request, env);
        return new Response('Not found', { status: 404 });
    },
};
