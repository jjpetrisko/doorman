import { createExecutionContext, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { CARD_MIME, CARD_URI, SEND_TOKEN_KEY } from '../src/card';
import { randomToken, sha256 } from '../src/crypto';
import { hub, OWNER } from '../src/env';
import { MAC_OFFLINE } from '../src/hub';
import worker from '../src/index';
import { serveMcp } from '../src/mcp';
import { oauthApi } from '../src/oauth';
import { DEFAULT_SETTINGS } from '../src/protocol';
import { client, connectMac, testEnv } from './mac';

describe('Mac connection', () => {
    it('opens the scoped calendar route only when rules are present', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const settings = { ...DEFAULT_SETTINGS, calendar: false };
        mac.send({ type: 'settings', revision: 1, scopedCalendar: true, settings });
        await mac.next('settings_applied');
        expect((await hub(testEnv).status()).settings.calendar).toBe(false);
        mac.send({
            type: 'settings',
            revision: 2,
            scopedCalendar: true,
            settings: { ...settings, calendarRules: { work: 'off' } },
        });
        await mac.next('settings_applied');
        expect((await hub(testEnv).status()).settings).toMatchObject({
            calendar: true,
            calendarRules: { work: 'off' },
        });
    });

    it('acknowledges the saved settings revision after applying pause', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'settings', revision: 7, settings: { ...DEFAULT_SETTINGS, paused: true } });
        expect(await mac.next('settings_applied')).toMatchObject({ revision: 7 });
        expect((await hub(testEnv).status()).settings.paused).toBe(true);
        mac.send({ type: 'settings', revision: 8, settings: DEFAULT_SETTINGS });
        expect(await mac.next('settings_applied')).toMatchObject({ revision: 8 });
        expect((await hub(testEnv).status()).settings.paused).toBe(false);
    });

    it('refreshes an incomplete agent list and rejects stale sign-ins', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const agent = { id: 'new', name: 'New' };
        const epoch = await hub(testEnv).epoch();
        const pending = hub(testEnv).call('mail_list_folders', {}, agent, epoch);
        expect((await mac.next('agents')).agents).toEqual([]);
        const request = await mac.next('request');
        mac.send({ type: 'response', id: request.id, ok: true, result: {} });
        expect((await pending).ok).toBe(true);
        expect((await hub(testEnv).call('mail_list_folders', {}, agent, epoch - 1)).ok).toBe(false);
    });

    it('accepts the device key and relays calls to the Mac', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const pending = hub(testEnv).call('mail_list_folders', {}, { id: 'a1', name: 'Claude' });
        const request = await mac.next('request');
        expect(request).toMatchObject({ op: 'mail_list_folders', agent: 'Claude', agentId: 'a1' });
        mac.send({ type: 'response', id: request.id, ok: true, result: { folders: [] } });
        await expect(pending).resolves.toEqual({ ok: true, result: { folders: [] } });
    });

    it('refuses any other key', async () => {
        const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, [
            'sign',
            'verify',
        ]);
        const otherKey = JSON.stringify(
            await crypto.subtle.exportKey('jwk', (pair as CryptoKeyPair).privateKey),
        );
        const mac = await connectMac({ signWith: otherKey });
        await expect(mac.next('ready')).rejects.toThrow('closed 4003');
        await expect(
            hub(testEnv).call('mail_list_folders', {}, { id: 'a1', name: 'Claude' }),
        ).resolves.toEqual({
            ok: false,
            error: MAC_OFFLINE,
        });
    });

    it('keeps a sweep scheduled while any socket is still waiting to sign in', async () => {
        const ws = (
            await hub(testEnv).fetch('https://doorman.test/relay', { headers: { Upgrade: 'websocket' } })
        ).webSocket as WebSocket;
        ws.accept();
        await runDurableObjectAlarm(hub(testEnv));
        const next = await runInDurableObject(hub(testEnv), (_, state) => state.storage.getAlarm());
        expect(next).toBeGreaterThan(Date.now());
        ws.close();
    });

    it('closes a stranger’s extra sockets without touching the Mac’s', async () => {
        const closed: number[] = [];
        const strangers: WebSocket[] = [];
        for (let i = 0; i < 3; i++) {
            const ws = (
                await hub(testEnv).fetch('https://doorman.test/relay', {
                    headers: { Upgrade: 'websocket', 'CF-Connecting-IP': '203.0.113.7' },
                })
            ).webSocket as WebSocket;
            ws.addEventListener('close', () => {
                closed.push(i);
            });
            ws.accept();
            strangers.push(ws);
        }
        const mac = await connectMac();
        await mac.next('ready');
        expect(closed).toEqual([0]);
        for (const ws of strangers) ws.close();
    });
});

describe('adding an agent', () => {
    it('refuses sign-in unless the owner opened Add an agent', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await expect(hub(testEnv).startAuthorization('h1', 'browser-h1', client, '1.1.1.1')).resolves.toEqual(
            {
                ok: false,
                reason: 'window_closed',
            },
        );
    });

    it('approves only when the owner picks the matching code, and only once', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'open_pairing' });
        const started = await hub(testEnv).startAuthorization('h1', 'browser-h1', client, '1.1.1.1');
        if (!started.ok) throw new Error(started.reason);
        const prompt = await mac.next('pairing_request');
        expect(prompt.codes).toHaveLength(3);
        expect(prompt.codes).toContain(started.code);

        await expect(hub(testEnv).takeAuthorization('h1', 'browser-h1')).resolves.toEqual({
            status: 'pending',
            code: started.code,
        });
        // A link to the waiting page opened in any other browser learns nothing.
        await expect(hub(testEnv).takeAuthorization('h1', 'another-browser')).resolves.toEqual({
            status: 'expired',
        });
        mac.send({ type: 'pairing_decision', id: prompt.id, code: started.code });
        await mac.next('pairing_notice');
        expect((await hub(testEnv).takeAuthorization('h1', 'browser-h1')).status).toBe('approved');
        expect((await hub(testEnv).takeAuthorization('h1', 'browser-h1')).status).toBe('expired');
    });

    it('denies a wrong code', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'open_pairing' });
        const started = await hub(testEnv).startAuthorization('h1', 'browser-h1', client, '1.1.1.1');
        if (!started.ok) throw new Error(started.reason);
        const prompt = await mac.next('pairing_request');
        const wrong = prompt.codes.find((c) => c !== started.code);
        mac.send({ type: 'pairing_decision', id: prompt.id, code: wrong });
        await mac.next('pairing_notice');
        expect((await hub(testEnv).takeAuthorization('h1', 'browser-h1')).status).toBe('denied');
    });

    it('refuses both requests when a second one arrives while the first is pending', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        mac.send({ type: 'open_pairing' });
        const first = await hub(testEnv).startAuthorization('owner', 'browser-owner', client, '1.1.1.1');
        expect(first.ok).toBe(true);
        await expect(
            hub(testEnv).startAuthorization('attacker', 'browser-attacker', client, '2.2.2.2'),
        ).resolves.toEqual({
            ok: false,
            reason: 'conflict',
        });
        expect((await hub(testEnv).takeAuthorization('owner', 'browser-owner')).status).toBe('denied');
        expect((await mac.next('pairing_notice')).notice).toBe('someone_else_tried');
    });
});

describe('signing in from an app', () => {
    const callback = 'https://claude.ai/api/mcp/auth_callback';
    const localEnv = { ...testEnv, ORIGIN: 'https://doorman.test' };
    const fetchWorker = (path: string, init?: RequestInit) =>
        worker.fetch(new Request(`https://doorman.test${path}`, init), localEnv, createExecutionContext());

    async function register(redirect = callback): Promise<string> {
        const response = await fetchWorker('/register', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
                client_name: 'Claude',
                redirect_uris: [redirect],
                token_endpoint_auth_method: 'none',
            }),
        });
        return ((await response.json()) as { client_id: string }).client_id;
    }

    const authorize = (clientId: string, redirect = callback, scope?: string) =>
        fetchWorker(
            `/authorize?${new URLSearchParams({
                response_type: 'code',
                client_id: clientId,
                redirect_uri: redirect,
                code_challenge: 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
                code_challenge_method: 'S256',
                state: 'state',
                ...(scope === undefined ? {} : { scope }),
            })}`,
        );

    // Goes through the browser pages and the owner's pick on the Mac, as a person would.
    async function pair(mac: Awaited<ReturnType<typeof connectMac>>, clientId: string, redirect = callback) {
        mac.send({ type: 'open_pairing' });
        const page = await authorize(clientId, redirect);
        const html = await page.text();
        const cookie = page.headers
            .getSetCookie()
            .map((c) => c.split(';')[0])
            .join('; ');
        const code = Number(html.match(/class="code">(\d+)</)?.[1]);
        const next = html.match(/url=([^"]+)"/)?.[1]?.replaceAll('&amp;', '&') ?? '';
        const prompt = await mac.next('pairing_request');
        mac.send({ type: 'pairing_decision', id: prompt.id, code });
        await mac.next('pairing_notice');
        const done = await fetchWorker(next, { headers: { Cookie: cookie }, redirect: 'manual' });
        expect(done.headers.get('Location')).toMatch(/code=/);
        return {
            agents: (await mac.next('agents')).agents,
            code: new URL(done.headers.get('Location') ?? '').searchParams.get('code') ?? '',
        };
    }

    const signIn = async (...args: Parameters<typeof pair>) => (await pair(...args)).agents;

    it('defaults an omitted scope to mcp through token exchange and a status call', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const clientId = await register();
        const { code } = await pair(mac, clientId);
        const response = await fetchWorker('/oauth/token', {
            method: 'POST',
            body: new URLSearchParams({
                grant_type: 'authorization_code',
                client_id: clientId,
                code,
                redirect_uri: callback,
                code_verifier: 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk',
            }),
        });
        expect(response.status).toBe(200);
        const token = (await response.json()) as { access_token: string; scope: string };
        expect(token.scope).toBe('mcp');
        const status = await fetchWorker('/mcp', {
            method: 'POST',
            headers: {
                Authorization: 'Bearer '.concat(token.access_token),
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
        expect(status.status).toBe(200);
        expect(await status.text()).toContain('mac_online');
    });

    it('refuses a request without the necessary scope before pairing', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const id = await register();
        mac.send({ type: 'open_pairing' });
        expect((await authorize(id, callback, 'offline_access')).status).toBe(400);
        expect((await authorize(id, callback, 'mcp unexpected')).status).toBe(400);
    });

    it('retires the original agent and its approvals on a repeat hosted sign-in', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const id = await register();
        const first = (await signIn(mac, id))[0];
        if (!first) throw new Error('Expected a sign-in');
        await runInDurableObject(hub(testEnv), async (_, state) => {
            await state.storage.put('send:c-old', {
                created: Date.now(),
                status: 'pending',
                agentId: first.id,
            });
        });
        const second = await signIn(mac, id);
        expect(second).toHaveLength(1);
        expect(second[0]?.id).not.toBe(first.id);
        expect((await hub(testEnv).status(first.id)).removed).toBe(true);
        await runInDurableObject(hub(testEnv), async (_, state) => {
            const retired = await state.storage.get('send:c-old');
            await state.storage.delete('send:c-old');
            expect(retired).toMatchObject({ status: 'denied' });
        });
    });

    it('replaces an app’s earlier sign-in when it signs in again', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const first = await signIn(mac, await register());
        expect(first).toEqual([expect.objectContaining({ name: 'Claude', kind: 'signin' })]);
        // Claude registers again each time it connects.
        const second = await signIn(mac, await register());
        expect(second).toHaveLength(1);
        expect(second[0]?.id).not.toBe(first[0]?.id);
    });

    it('keeps the sign-ins of an app on two computers, which return to themselves', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const local = 'http://localhost:33418/callback';
        const id = await register(local);
        const first = await signIn(mac, id, local);
        expect(await signIn(mac, id, local)).toHaveLength(first.length + 1);
    });

    // Its waiting page asks again every few seconds, and anyone can open it.
    it('stores nothing for a sign-in while Add an agent isn’t open', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const clientId = await register();
        const stored = async () => (await testEnv.OAUTH_KV.list()).keys.length;
        const before = await stored();
        expect(await (await authorize(clientId)).text()).toContain('Waiting for your Mac');
        expect(await stored()).toBe(before);
    });

    // OAuth's storage is eventually consistent, so its tokens can outlive a removal for a while.
    it('refuses a disconnected agent at once, whatever its token', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        await mac.next('agents');
        const signedIn = await signIn(mac, await register());
        const id = signedIn.find((a: { name: string }) => a.name === 'Claude')?.id ?? '';
        const granted = async () =>
            (await oauthApi(testEnv).listUserGrants(OWNER, {})).items.some(
                (grant) => (grant.metadata as { agentId?: string } | undefined)?.agentId === id,
            );
        expect(await granted()).toBe(true);
        mac.send({ type: 'remove_agent', id });
        expect((await mac.next('agents')).agents.map((a: { id: string }) => a.id)).not.toContain(id);
        expect(await granted()).toBe(false);
        const epoch = await hub(testEnv).epoch();
        const call = new Request('https://doorman.test/mcp', { method: 'POST', body: '{}' });
        expect((await serveMcp(call, testEnv, epoch, { id, name: 'Claude' })).status).toBe(401);
    });
});

describe('sign out everything', () => {
    it('moves to a new epoch and disconnects the Mac', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const before = await hub(testEnv).epoch();
        mac.send({ type: 'sign_out_everything' });
        await expect(mac.next('ready')).rejects.toThrow('closed 4001');
        expect(await hub(testEnv).epoch()).toBe(before + 1);
    });
});

describe('server keys', () => {
    const askMcp = (key: string) =>
        worker.fetch(
            new Request('https://doorman.test/mcp', {
                method: 'POST',
                headers: {
                    Authorization: `Bearer ${key}`,
                    'Content-Type': 'application/json',
                    Accept: 'application/json, text/event-stream',
                },
                body: JSON.stringify({
                    jsonrpc: '2.0',
                    id: 1,
                    method: 'initialize',
                    params: {
                        protocolVersion: '2025-11-25',
                        capabilities: {},
                        clientInfo: { name: 'Agent', version: '1' },
                    },
                }),
            }),
            testEnv,
            createExecutionContext(),
        );

    async function addKey(mac: Awaited<ReturnType<typeof connectMac>>) {
        const key = `dmn_${randomToken()}`;
        const id = crypto.randomUUID();
        mac.send({ type: 'add_key', id, name: 'Hermes', hash: await sha256(key) });
        expect((await mac.next('key_added')).id).toBe(id);
        return { key, id };
    }

    it('serves an agent with a key the Mac added, until the Mac removes it', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        expect((await mac.next('agents')).agents).toEqual([]);
        const { key, id } = await addKey(mac);
        expect((await askMcp(key)).status).toBe(200);
        expect((await askMcp(`dmn_${randomToken()}`)).status).toBe(401);

        expect((await mac.next('agents')).agents).toEqual([
            expect.objectContaining({ id, name: 'Hermes', kind: 'key', lastActive: null }),
        ]);

        mac.send({ type: 'remove_agent', id });
        expect((await mac.next('agents')).agents).toEqual([]);
        expect((await askMcp(key)).status).toBe(401);
        expect(await mac.next('agent_removed')).toMatchObject({ id });
        mac.send({ type: 'remove_agent', id });
        expect(await mac.next('agent_removed')).toMatchObject({ id });
        expect((await hub(testEnv).status(id)).removed).toBe(true);
    });

    it('names the agent in each request and tells the Mac when redaction hid something', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const { key } = await addKey(mac);
        const call = worker.fetch(
            new Request('https://doorman.test/mcp', {
                method: 'POST',
                headers: {
                    Authorization: `Bearer ${key}`,
                    'Content-Type': 'application/json',
                    Accept: 'application/json, text/event-stream',
                },
                body: JSON.stringify({
                    jsonrpc: '2.0',
                    id: 2,
                    method: 'tools/call',
                    params: { name: 'messages_list_chats', arguments: {} },
                }),
            }),
            testEnv,
            createExecutionContext(),
        );
        const request = await mac.next('request');
        expect(request.agent).toBe('Hermes');
        mac.send({
            type: 'response',
            id: request.id,
            ok: true,
            result: { chats: [{ name: '72975', last: 'Your code is 482913' }] },
        });
        expect((await mac.next('hidden')).agent).toBe('Hermes');
        await call;
    });

    describe('the email card', () => {
        const rpc = async (key: string, method: string, params: unknown) => {
            const response = await worker.fetch(
                new Request('https://doorman.test/mcp', {
                    method: 'POST',
                    headers: {
                        Authorization: `Bearer ${key}`,
                        'Content-Type': 'application/json',
                        Accept: 'application/json, text/event-stream',
                    },
                    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
                }),
                testEnv,
                createExecutionContext(),
            );
            const text = await response.text();
            const data = text.startsWith('{') ? text : (text.match(/^data: (.*)$/m)?.[1] ?? 'null');
            return JSON.parse(data).result;
        };
        const connect = (key: string, capabilities: unknown) =>
            rpc(key, 'initialize', {
                protocolVersion: '2025-11-25',
                capabilities,
                clientInfo: { name: 'Agent', version: '1' },
            });
        const showsCards = { extensions: { 'io.modelcontextprotocol/ui': { mimeTypes: [CARD_MIME] } } };
        const draft = {
            draft_id: '6',
            status: 'saved',
            draft: { to: ['ana@example.com'], subject: 'Agenda', body: 'Hi' },
        };

        // Saves a draft through the agent, answering for the Mac, and returns the tool result.
        async function saveDraft(mac: Awaited<ReturnType<typeof connectMac>>, key: string) {
            const call = rpc(key, 'tools/call', {
                name: 'mail_create_draft',
                arguments: { to: ['ana@example.com'], subject: 'Agenda', body: 'Hi' },
            });
            const request = await mac.next('request');
            mac.send({ type: 'response', id: request.id, ok: true, result: draft });
            return call;
        }

        it.each(['Your code is 482913', 'می‌خواهم بیایم.'])(
            'withholds editing when card text differs (%s)',
            async (body) => {
                const mac = await connectMac();
                await mac.next('ready');
                mac.send({
                    type: 'settings',
                    settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', mailApproval: false },
                });
                const { key } = await addKey(mac);
                await connect(key, showsCards);
                const call = rpc(key, 'tools/call', { name: 'mail_create_draft', arguments: draft.draft });
                const request = await mac.next('request');
                mac.send({
                    type: 'response',
                    id: request.id,
                    ok: true,
                    result: { ...draft, draft: { ...draft.draft, body } },
                });
                const result = await call;
                expect(result.structuredContent).toMatchObject({ draft_id: null, redacted: true });
                expect(result._meta?.[SEND_TOKEN_KEY]).toBeUndefined();
                expect(JSON.stringify(result)).not.toContain('482913');
            },
        );

        it('keeps an unaddressed draft editable without granting Send', async () => {
            const mac = await connectMac();
            await mac.next('ready');
            mac.send({
                type: 'settings',
                settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', mailApproval: false },
            });
            const { key } = await addKey(mac);
            await connect(key, showsCards);
            const empty = { ...draft.draft, to: [], cc: [] };
            const call = rpc(key, 'tools/call', { name: 'mail_create_draft', arguments: empty });
            const request = await mac.next('request');
            mac.send({ type: 'response', id: request.id, ok: true, result: { ...draft, draft: empty } });
            const result = await call;
            expect(result.structuredContent.draft_id).toBe('6');
            expect(result._meta?.[SEND_TOKEN_KEY]).toBeUndefined();
        });

        it('binds a draft card to its agent and sign-in generation', async () => {
            const epoch = await hub(testEnv).epoch();
            const agent = { id: 'owner', name: 'App' };
            const other = await hub(testEnv).mintCard('6', 'other', epoch);
            const stale = await hub(testEnv).mintCard('6', agent.id, epoch - 1);
            for (const token of [other, stale]) {
                await expect(hub(testEnv).sendFromCard(token, '6', agent)).resolves.toMatchObject({
                    ok: false,
                    error: expect.stringContaining('anymore'),
                });
            }
        });

        it('keeps a send request consumed after an offline failure', async () => {
            const agent = { id: 'owner', name: 'App' };
            const token = await hub(testEnv).mintCard('6', agent.id, await hub(testEnv).epoch());
            expect((await hub(testEnv).sendFromCard(token, '6', agent)).ok).toBe(false);
            expect(await hub(testEnv).sendFromCard(token, '6', agent)).toMatchObject({
                ok: false,
                error: expect.stringContaining('already requested'),
            });
        });

        it('sends a one-use text card through Mac approval with the token outside the agent result', async () => {
            const mac = await connectMac();
            await mac.next('ready');
            mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, messagesLevel: 'send' } });
            const { key } = await addKey(mac);
            await connect(key, showsCards);
            const args = { to: ['+15555550100'], text: 'Meet at 8' };
            const creating = rpc(key, 'tools/call', { name: 'messages_draft', arguments: args });
            const draftRequest = await mac.next('request');
            expect(draftRequest.args).toEqual({ ...args, card: true });
            const id = crypto.randomUUID();
            mac.send({
                type: 'response',
                id: draftRequest.id,
                ok: true,
                result: {
                    status: 'ready',
                    draft_id: id,
                    draft: { kind: 'text', to: args.to, body: args.text },
                },
            });
            const result = await creating;
            const token = result._meta[SEND_TOKEN_KEY];
            expect(token).toBeTruthy();
            expect(JSON.stringify(result.content)).not.toContain(token);
            const send = () =>
                rpc(key, 'tools/call', { name: 'messages_send_draft', arguments: { draft_id: id, token } });
            const sending = Promise.all([send(), send()]);
            const action = await mac.next('request');
            expect(action).toMatchObject({ op: 'messages_send_draft', args: { draft_id: id } });
            mac.send({
                type: 'response',
                id: action.id,
                ok: true,
                result: { status: 'pending', approval_id: 'approval' },
            });
            const results = await sending;
            expect(results.filter((r) => r.isError)).toHaveLength(1);
            expect(results.find((r) => !r.isError)?.structuredContent.status).toBe('pending');
            expect((await send()).isError).toBe(true);
        });

        it('refuses a repeated draft request after the first save', async () => {
            const mac = await connectMac();
            await mac.next('ready');
            const { key } = await addKey(mac);
            await connect(key, showsCards);
            await saveDraft(mac, key);
            const result = await rpc(key, 'tools/call', {
                name: 'mail_create_draft',
                arguments: { to: ['ana@example.com'], subject: 'Agenda', body: 'Hi' },
            });
            expect(result.isError).toBe(true);
            expect(result.content[0].text).toContain('identical draft');
        });

        it('lets the card in an app that shows it send its draft once', async () => {
            const mac = await connectMac();
            await mac.next('ready');
            mac.send({
                type: 'settings',
                settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', mailApproval: false },
            });
            const { key } = await addKey(mac);
            await connect(key, showsCards);
            const { tools } = await rpc(key, 'tools/list', {});
            const meta = (name: string) => tools.find((t: { name: string }) => t.name === name)._meta;
            expect(meta('mail_create_draft').ui.resourceUri).toBe(CARD_URI);
            expect(meta('mail_send_draft').ui.visibility).toEqual(['app']);
            const saved = await saveDraft(mac, key);
            expect(saved.structuredContent).toEqual(draft);
            const token = saved._meta[SEND_TOKEN_KEY];
            expect(JSON.stringify(saved.content)).not.toContain(token);

            const send = () =>
                rpc(key, 'tools/call', { name: 'mail_send_draft', arguments: { draft_id: '6', token } });
            const sending = send();
            const request = await mac.next('request');
            expect(request).toMatchObject({ op: 'mail_send_draft', args: { draft_id: '6' } });
            mac.send({ type: 'response', id: request.id, ok: true, result: { status: 'sent' } });
            expect((await sending).isError).toBeUndefined();

            const again = await send();
            expect(again.isError).toBe(true);
            const forged = await rpc(key, 'tools/call', {
                name: 'mail_send_draft',
                arguments: { draft_id: '6', token: randomToken() },
            });
            expect(forged.isError).toBe(true);
        });

        // While Doorman asks before sending, a card's Send could be its agent's own call.
        it.each([
            { mailLevel: 'draft' as const, mailApproval: false },
            { mailLevel: 'send' as const, mailApproval: true },
        ])(
            'gives no way to send from the card when the owner hasn’t allowed it unasked: %o',
            async (settings) => {
                const mac = await connectMac();
                await mac.next('ready');
                mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, ...settings } });
                const { key } = await addKey(mac);
                await connect(key, showsCards);
                expect((await saveDraft(mac, key))._meta?.[SEND_TOKEN_KEY]).toBeUndefined();
                const refused = await rpc(key, 'tools/call', {
                    name: 'mail_send_draft',
                    arguments: { draft_id: '6', token: randomToken() },
                });
                expect(refused.isError).toBe(true);
            },
        );

        it('sends only when the app asking shows cards, not the agent behind it', async () => {
            const mac = await connectMac();
            await mac.next('ready');
            mac.send({
                type: 'settings',
                settings: { ...DEFAULT_SETTINGS, mailLevel: 'send', mailApproval: false },
            });
            const { key } = await addKey(mac);
            await connect(key, {});
            const token = (await saveDraft(mac, key))._meta[SEND_TOKEN_KEY];
            const refused = await rpc(key, 'tools/call', {
                name: 'mail_send_draft',
                arguments: { draft_id: '6', token },
            });
            expect(refused.isError).toBe(true);
        });
    });

    it('revokes every key on sign out everything', async () => {
        const mac = await connectMac();
        await mac.next('ready');
        const { key } = await addKey(mac);
        mac.send({ type: 'sign_out_everything' });
        await expect(mac.next('ready')).rejects.toThrow('closed 4001');
        expect((await askMcp(key)).status).toBe(401);
    });
});

it('reports uncertainty when the socket drops after dispatch', async () => {
    const mac = await connectMac();
    await mac.next('ready');
    const pending = hub(testEnv).call('messages_send', { text: 'Example' }, { id: 'a1', name: 'Demo' });
    await mac.next('request');
    mac.ws.close();
    expect(await pending).toMatchObject({ ok: true, result: { status: 'unconfirmed' } });
});

it('rejects later batches after a policy change even when settings revert', async () => {
    const mac = await connectMac();
    await mac.next('ready');
    const { epoch, policy } = await hub(testEnv).status();
    for (const paused of [true, false]) {
        mac.send({ type: 'settings', settings: { ...DEFAULT_SETTINGS, paused }, revision: 1 });
        await mac.next('settings_applied');
    }
    expect(
        await hub(testEnv).call('mail_search', {}, { id: 'a1', name: 'Demo' }, epoch, policy),
    ).toMatchObject({ ok: false, error: expect.stringContaining('settings changed') });
});

it('purges expired payloads without a poll or reconnect and schedules the next one', async () => {
    const now = Date.now();
    await runInDurableObject(hub(testEnv), async (_, state) => {
        await state.storage.put({
            'send:expired': { status: 'pending', created: now - 90_000_000, args: { body: 'old' } },
            'send:current': { status: 'pending', created: now },
        });
        await state.storage.setAlarm(now + 10000);
    });
    await runDurableObjectAlarm(hub(testEnv));
    await runInDurableObject(hub(testEnv), async (_, state) => {
        expect(await state.storage.get('send:expired')).toBeUndefined();
        expect(await state.storage.get('send:current')).toBeDefined();
        expect(await state.storage.getAlarm()).toBe(now + 86_400_000);
        await state.storage.delete('send:current');
        await state.storage.deleteAlarm();
    });
});

it('recovers terminal approval status when the Mac reconnects', async () => {
    await runInDurableObject(hub(testEnv), async (_, state) => {
        await state.storage.put('send:c-test', { created: Date.now(), status: 'unconfirmed' });
    });
    const mac = await connectMac();
    await mac.next('ready');
    mac.send({ type: 'settings', revision: 1, settings: DEFAULT_SETTINGS, resume: ['c-test'] });
    expect(await mac.next('approval_result')).toMatchObject({ id: 'c-test', status: 'unconfirmed' });
});

it('blocks mail and calendar when iCloud is selected without a credential until Mac mode is chosen', async () => {
    const mac = await connectMac();
    await mac.next('ready');
    mac.send({ type: 'settings', revision: 1, settings: { ...DEFAULT_SETTINGS, cloudMail: true } });
    await mac.next('settings_applied');
    const state = await hub(testEnv).status();
    expect(state.cloudMail).toBe(false);
    const agent = { id: 'fixture', name: 'Local test' };
    for (const op of ['mail_list_folders', 'calendar_list_calendars', 'mail_send', 'calendar_delete_event']) {
        await expect(hub(testEnv).call(op, {}, agent, state.epoch, state.policy)).resolves.toMatchObject({
            ok: false,
            error: expect.stringContaining('Reconnect iCloud'),
        });
    }
    mac.send({ type: 'settings', revision: 2, settings: DEFAULT_SETTINGS });
    await mac.next('settings_applied');
    const call = hub(testEnv).call('mail_list_folders', {}, agent);
    const req = await mac.next('request');
    mac.send({ type: 'response', id: req.id, ok: true, result: { folders: [] } });
    await expect(call).resolves.toMatchObject({ ok: true });
});
