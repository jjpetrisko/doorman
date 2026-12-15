import { DurableObject } from 'cloudflare:workers';
import type { GrantSummary } from '@cloudflare/workers-oauth-provider';
import { CloudCalendar, type EventChange } from './cloud/calendar';
import { type CalEvent, formatTime } from './cloud/ical';
import { type Built, type CloudAccount, CloudMail, verify as verifyCloudMail } from './cloud/mail';
import { Unconfirmed } from './cloud/smtp';
import { randomInt, randomToken, sha256, shuffle, verifyDeviceSignature } from './crypto';
import { type Env, OWNER } from './env';
import { oauthApi } from './oauth';
import {
    type Agent,
    type AgentSummary,
    type ApprovalEmail,
    type ApprovalEvent,
    DEFAULT_SETTINGS,
    type HubMessage,
    type MacMessage,
    macMessageSchema,
    type Settings,
} from './protocol';

const MAC = 'mac';
const CALL_TIMEOUT_MS = 30_000;
const PAIRING_WINDOW_MS = 5 * 60_000;
const PAIRING_REQUEST_TTL_MS = 2 * 60_000;
const AUTHORIZE_LIMIT = { max: 10, windowMs: 60_000 };
// A waiting connect page asks every 2 seconds; more than that is someone polling for the window.
const WAITING_LIMIT = { max: 40, windowMs: 60_000 };

export type PairingStatus = 'pending' | 'approved' | 'denied' | 'expired';

type Pairing = {
    id: string;
    handleHash: string;
    browserHash: string;
    code: number;
    expiresAt: number;
    status: PairingStatus;
    // site: where a web app returns to; null for an app on someone's computer (a loopback address).
    client: { name: string; domain: string | null; site: string | null };
};

type Attachment = { authed: boolean; nonce: string; opened: number; ip: string };
// Anyone can open a relay socket; the Mac signs its challenge within moments of connecting. Kept
// per address, so a stranger's sockets crowd out only their own.
const UNSIGNED_PER_IP = 2;
const UNSIGNED_MS = 10_000;
// Agents' iCloud Mail calls, each one to three sign-ins: iCloud locks out an account that signs
// in too often. The owner's own approved sends aren't counted.
const ICLOUD_MAIL_LIMIT = { max: 15, windowMs: 60_000 };
// What lets one draft card send its draft, stored under the hash of the card's token.
type CardSend = {
    text?: boolean;
    epoch: number;
    agentId: string;
    draftId: string;
    expiresAt: number;
    sent: boolean;
};
const CARD_TTL_MS = 24 * 60 * 60_000;
const CARD_GONE = 'This draft can’t be sent from here anymore. It’s in Drafts in Mail.';
// An email or event change through iCloud waiting for the owner's approval on the Mac. An email's
// arguments are kept, not the built message, which can be megabytes; it is built again and compared
// before sending. An event change is checked against the event as it is before it's made.
type CloudSend =
    | {
          epoch: number;
          agentId: string;
          account: string;
          args: Record<string, unknown>;
          email?: ApprovalEmail;
          originalDigest?: string;
          policy?: string;
          change?: EventChange;
          event?: ApprovalEvent;
          agent: string;
          created: number;
          status: 'pending';
      }
    | {
          created: number;
          status: 'unconfirmed' | 'sending' | 'sent' | 'denied' | 'failed' | 'expired';
          message?: string;
          notify?: boolean;
      };
const CLOUD_SEND_TTL_MS = 24 * 60 * 60_000;
const MAC_OFF_FOR_APPROVAL =
    'The owner’s Mac is off, so they can’t approve this email now. Save it with mail_create_draft instead, and they can send it from Drafts in Mail.';
const MAC_OFF_FOR_EVENT =
    'The owner’s Mac is off, so they can’t approve a change to their own event now. Agents can change events they added at any time.';
// Server agents' access keys by hash, each valid only in the epoch it was added in.
type ServerKeys = Record<string, { id: string; name: string; epoch: number; created: number }>;

export type AuthorizationClient = {
    clientName: string;
    clientDomain: string | null;
    redirectHost: string;
    loopback: boolean;
};

export type StartAuthorization =
    | { ok: true; code: number }
    | { ok: false; reason: 'mac_offline' | 'window_closed' | 'conflict' | 'rate_limited' };

export const MAC_OFFLINE = 'Your Mac is offline. Open Doorman on your Mac and try again.';

export type CallResult = { ok: true; result: unknown } | { ok: false; error: string };

export function parseCloudAccount(binding: unknown): CloudAccount | 'absent' | 'malformed' | 'incomplete' {
    if (binding == null) return 'absent';
    let value = binding;
    try {
        if (typeof value === 'string') value = JSON.parse(value);
    } catch {
        return 'malformed';
    }
    const account = value as Partial<CloudAccount> | null;
    if (
        typeof account?.address !== 'string' ||
        !/^[^\s@]+@[^\s@]+$/.test(account.address) ||
        typeof account.password !== 'string' ||
        !account.password.trim() ||
        typeof account.name !== 'string' ||
        (account.attempt !== undefined && typeof account.attempt !== 'string')
    )
        return 'incomplete';
    return {
        address: account.address,
        password: account.password,
        name: account.name,
        attempt: account.attempt,
    };
}

// One instance per deployment. It holds the Mac's socket, pairing state and settings.
export class Hub extends DurableObject<Env> {
    private listedAgents = new WeakMap<WebSocket, Set<string>>();
    private calls = new Map<string, (result?: CallResult) => void>();
    private activeSends = new Set<string>();
    private busyDrafts = new Set<string>();
    private authorizeHits = new Map<string, number[]>();
    private waitingHits = new Map<string, number[]>();
    private iCloudMailHits = new Map<string, number[]>();
    private checkPhase: 'incoming' | 'outgoing' = 'incoming';
    private checking = false;

    async fetch(request: Request): Promise<Response> {
        if (request.headers.get('Upgrade') !== 'websocket') {
            return new Response('Expected a WebSocket', { status: 426 });
        }
        const ip = request.headers.get('CF-Connecting-IP') ?? 'unknown';
        this.closeUnsignedSockets(ip);
        // Closes this one if it never signs in, even if no other socket opens to sweep it.
        await this.schedule(Date.now() + UNSIGNED_MS);
        const { 0: client, 1: server } = new WebSocketPair();
        const nonce = randomToken();
        this.ctx.acceptWebSocket(server, [MAC]);
        server.serializeAttachment({ authed: false, nonce, opened: Date.now(), ip } satisfies Attachment);
        this.send(server, { type: 'challenge', nonce });
        return new Response(null, { status: 101, webSocket: client });
    }

    private async schedule(at: number) {
        const alarm = await this.ctx.storage.getAlarm();
        if (alarm === null || alarm > at) await this.ctx.storage.setAlarm(at);
    }

    async alarm(): Promise<void> {
        const next = this.closeUnsignedSockets();
        if (next !== null) await this.schedule(next + UNSIGNED_MS);
        await this.sweepApprovals();
    }

    private async sweepApprovals(revoked?: Set<string> | 'all' | 'route') {
        const now = Date.now();
        let next = Infinity;
        const sends = await this.ctx.storage.list<CloudSend>({ prefix: 'send:' });
        for (const [key, send] of sends) {
            const expiry = send.created + CLOUD_SEND_TTL_MS;
            if (expiry <= now) {
                const ws = this.macSocket();
                if (ws && send.status === 'pending')
                    this.send(ws, { type: 'approval_result', id: key.slice(5), status: 'expired' });
                await this.ctx.storage.delete(key);
                continue;
            }
            if (
                send.status === 'pending' &&
                (revoked === 'all' || revoked === 'route' || revoked?.has(send.agentId))
            ) {
                const socket = revoked === 'all' ? null : this.macSocket();
                await this.ctx.storage.put(key, { created: send.created, status: 'denied', notify: !socket });
                if (socket)
                    this.send(socket, { type: 'approval_result', id: key.slice(5), status: 'denied' });
            }
            next = Math.min(next, expiry);
        }
        if (Number.isFinite(next)) await this.schedule(next);
    }

    // A persisted claim without a live operation survived an interrupted Worker.
    private async readSend(id: string): Promise<CloudSend | undefined> {
        const key = `send:${id}`;
        const stored = await this.ctx.storage.get<CloudSend>(key);
        if (stored?.status !== 'sending' || this.activeSends.has(id)) return stored;
        const result = {
            created: stored.created,
            status: 'unconfirmed' as const,
            message: 'The connector restarted before confirming this action. Verify it before repeating.',
        };
        await this.ctx.storage.put(key, result);
        return result;
    }

    private async reportResult(ws: WebSocket, id: string) {
        const send = await this.readSend(id);
        if (send?.status === 'pending' || send?.status === 'sending') return;
        this.send(ws, {
            type: 'approval_result',
            id,
            status: send?.status ?? 'unconfirmed',
            message: send?.message,
        });
    }

    // Those that haven't signed in time, and `ip`'s oldest beyond a few, so they can't pile up.
    // Returns when the oldest left open was opened.
    private closeUnsignedSockets(ip?: string): number | null {
        const now = Date.now();
        const unsigned = this.ctx
            .getWebSockets(MAC)
            .map((ws) => ({ ws, attachment: ws.deserializeAttachment() as Attachment }))
            .filter(({ attachment }) => !attachment.authed)
            .sort((a, b) => a.attachment.opened - b.attachment.opened);
        const fromIp = unsigned.filter(({ attachment }) => attachment.ip === ip);
        const excess = new Set(fromIp.slice(0, fromIp.length - (UNSIGNED_PER_IP - 1)).map(({ ws }) => ws));
        let oldest: number | null = null;
        for (const { ws, attachment } of unsigned) {
            if (excess.has(ws) || now - attachment.opened >= UNSIGNED_MS) ws.close(4008, 'Didn’t sign in');
            else oldest ??= attachment.opened;
        }
        return oldest;
    }

    async webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
        let message: MacMessage;
        try {
            message = macMessageSchema.parse(JSON.parse(typeof raw === 'string' ? raw : ''));
        } catch {
            ws.close(4000, 'Malformed message');
            return;
        }
        const attachment = ws.deserializeAttachment() as Attachment;
        if (!attachment.authed) {
            await this.authenticate(ws, attachment, message);
            return;
        }
        switch (message.type) {
            case 'settings': {
                const previous = await this.settings();
                if (message.scopedCalendar && Object.keys(message.settings.calendarRules ?? {}).length)
                    message.settings.calendar = true;
                if (JSON.stringify(previous) !== JSON.stringify(message.settings))
                    await this.ctx.storage.put({ settings: message.settings, policy: crypto.randomUUID() });
                if (previous.cloudMail && !message.settings.cloudMail) await this.sweepApprovals('route');
                for (const id of message.resume ?? []) await this.reportResult(ws, id);
                if (message.revision !== undefined)
                    this.send(ws, { type: 'settings_applied', revision: message.revision });
                return;
            }
            case 'response':
                this.calls.get(message.id)?.(
                    message.ok
                        ? { ok: true, result: message.result }
                        : { ok: false, error: message.error ?? 'The Mac could not complete this request.' },
                );
                return;
            case 'open_pairing':
                await this.ctx.storage.put('pairingWindowUntil', Date.now() + PAIRING_WINDOW_MS);
                await this.ctx.storage.delete('pairing');
                return;
            case 'pairing_decision':
                await this.decidePairing(message.id, message.code);
                return;
            case 'sign_out_everything':
                await this.signOutEverything();
                return;
            case 'add_key': {
                const keys = await this.serverKeys();
                keys[message.hash] = {
                    id: message.id,
                    name: message.name,
                    epoch: await this.epoch(),
                    created: Date.now(),
                };
                await this.ctx.storage.put('keys', keys);
                this.send(ws, { type: 'key_added', id: message.id });
                await this.sendAgents(ws);
                return;
            }
            case 'remove_agent':
                await this.removeAgent(message.id);
                this.send(ws, { type: 'agent_removed', id: message.id });
                await this.sendAgents(ws);
                return;
            case 'list_calendars': {
                const account = await this.cloudInUse();
                const settings = await this.settings();
                const list =
                    account && settings.calendar
                        ? await new CloudCalendar(
                              account,
                              this.ctx.storage,
                              settings.timeZone,
                              async () => false,
                          ).run('calendar_list_calendars', {})
                        : null;
                this.send(ws, {
                    type: 'calendars',
                    id: message.id,
                    calendars: list?.ok
                        ? (
                              list.result as {
                                  calendars: {
                                      id: string;
                                      title: string;
                                      account: string;
                                      writable: boolean;
                                  }[];
                              }
                          ).calendars
                        : null,
                });
                return;
            }
            case 'check_cloud_mail': {
                const binding = this.env.ICLOUD_ACCOUNT;
                const parsed = parseCloudAccount(binding);
                const account = typeof parsed === 'string' ? null : parsed;
                if (typeof parsed === 'string') this.send(ws, { type: 'cloud_check', phase: parsed });
                else if (typeof binding !== 'string')
                    this.send(ws, { type: 'cloud_check', phase: 'decoded' });
                // The Mac asks again until it hears back; one sign-in at a time keeps iCloud calm.
                let error: string | undefined;
                if (account) {
                    if (!this.checking) this.checkPhase = 'incoming';
                    this.send(ws, { type: 'cloud_check', phase: this.checkPhase });
                    if (this.checking) return;
                    this.checking = true;
                    try {
                        await verifyCloudMail(account, () => {
                            this.checkPhase = 'outgoing';
                            if (ws.readyState === WebSocket.OPEN)
                                this.send(ws, { type: 'cloud_check', phase: this.checkPhase });
                        });
                    } catch (e) {
                        error = e instanceof Error ? e.message : 'iCloud didn’t accept the sign-in.';
                    } finally {
                        this.checking = false;
                    }
                }
                if (ws.readyState !== WebSocket.OPEN) return;
                this.send(ws, {
                    type: 'cloud_mail',
                    address: account?.address ?? null,
                    attempt: account?.attempt,
                    ...(error ? { error } : {}),
                });
                return;
            }
            case 'approval_decision':
                await this.decideCloudSend(message.id, message.send);
                return;
            case 'auth':
                return;
        }
    }

    async webSocketClose(ws: WebSocket): Promise<void> {
        if (this.macSocket() === null) this.failCalls();
        ws.close();
    }

    private async authenticate(ws: WebSocket, attachment: Attachment, message: MacMessage) {
        const valid =
            message.type === 'auth' &&
            (await verifyDeviceSignature(this.env.DEVICE_PUBLIC_KEY, attachment.nonce, message.signature));
        if (!valid) {
            ws.close(4003, 'Authentication failed');
            return;
        }
        this.failCalls();
        for (const other of this.ctx.getWebSockets(MAC)) {
            if (other !== ws) other.close(4009, 'Another Mac connected');
        }
        ws.serializeAttachment({ ...attachment, authed: true } satisfies Attachment);
        this.send(ws, { type: 'ready', cloudPasswordPresent: this.env.ICLOUD_ACCOUNT != null });
        await this.sendAgents(ws);
        await this.offerPendingSends(ws);
    }

    private macSocket(): WebSocket | null {
        return (
            this.ctx
                .getWebSockets(MAC)
                .find(
                    (ws) =>
                        (ws.deserializeAttachment() as Attachment).authed && ws.readyState === WebSocket.OPEN,
                ) ?? null
        );
    }

    private send(ws: WebSocket, message: HubMessage) {
        ws.send(JSON.stringify(message));
    }

    private failCalls() {
        for (const resolve of this.calls.values()) resolve();
        this.calls.clear();
    }

    // RPC: relay one typed operation to the Mac and wait for its answer. Failures are returned,
    // not thrown, so they cross the RPC boundary as data.
    // A timed-out save may still succeed. Keep only bounded fingerprints across hibernation.
    private async reserveDraft(agent: string, epoch: number, fields: Record<string, unknown>) {
        const values = Object.keys(fields)
            .sort()
            .map((key) => [key, fields[key]]);
        const fingerprint = await sha256(JSON.stringify([agent, epoch, values]));
        return this.ctx.storage.transaction(async (txn) => {
            const now = Date.now();
            const recent = (await txn.get<Record<string, number>>('recentDrafts')) ?? {};
            for (const [key, end] of Object.entries(recent)) if (end <= now) delete recent[key];
            if (recent[fingerprint])
                return 'An identical draft was just requested. Check Drafts before trying again.';
            if (Object.keys(recent).length >= 512) return 'Too many recent drafts. Try again later.';
            recent[fingerprint] = now + 90_000;
            await txn.put('recentDrafts', recent);
            return null;
        });
    }

    async call(
        op: string,
        args: unknown,
        agent: Agent,
        expectedEpoch?: number,
        policy?: string,
    ): Promise<CallResult> {
        // A newly paired grant may have been absent from the first eventually consistent KV listing.
        const socket = this.macSocket();
        if (socket && expectedEpoch !== undefined && !this.listedAgents.get(socket)?.has(agent.id))
            await this.sendAgents(socket);
        const { epoch, removed, settings, policy: currentPolicy } = await this.status(agent.id);
        if (policy !== undefined && policy !== currentPolicy)
            return { ok: false, error: 'Access settings changed. Request cancelled.' };
        if (removed || (expectedEpoch !== undefined && epoch !== expectedEpoch))
            return { ok: false, error: 'This agent was disconnected.' };
        const account = settings.cloudMail ? this.cloudAccount() : null;
        const fields = (args ?? {}) as Record<string, unknown>;
        const throughCloud =
            op.startsWith('mail_') ||
            op.startsWith('calendar_') ||
            String(fields.approval_id).startsWith('c-');
        if (settings.cloudMail && throughCloud && !account)
            return { ok: false, error: 'Reconnect iCloud in Doorman or explicitly switch to Mac access.' };
        if (account && throughCloud) {
            if (
                op.startsWith('mail_') &&
                this.rateLimited(this.iCloudMailHits, 'agents', ICLOUD_MAIL_LIMIT)
            ) {
                return { ok: false, error: 'iCloud Mail is busy. Try again in a minute.' };
            }
            if (op === 'mail_create_draft') {
                const error = await this.reserveDraft(agent.id, epoch, fields);
                if (error) return { ok: false, error };
            }
            await this.touch(agent.id);
            const mail = new CloudMail(account, this.ctx.storage, (operation) =>
                this.cloudWriteAllowed(agent.id, epoch, account.address, operation, false, policy),
            );
            const lock =
                op === 'mail_send_draft' || op === 'mail_update_draft' ? String(fields.draft_id) : undefined;
            if (lock && this.busyDrafts.has(lock))
                return { ok: false, error: 'This draft is already being changed or sent. Check Mail.' };
            if (lock) this.busyDrafts.add(lock);
            try {
                const outcome =
                    op === 'mail_send'
                        ? await this.cloudSend(mail, fields, agent, epoch, account.address, policy)
                        : op === 'approval_status'
                          ? await this.cloudSendStatus(String(fields.approval_id))
                          : op === 'mail_send_draft'
                            ? await mail.sendDraft(String(fields.draft_id))
                            : op.startsWith('calendar_')
                              ? await this.cloudCalendar(account, op, fields, agent, epoch, policy)
                              : await mail.run(op, fields);
                // The Mac logs what agents did, as it does for mail it serves; an approval logs itself.
                const mac = this.macSocket();
                const waiting = outcome.ok && (outcome.result as { approval_id?: string }).approval_id;
                if (
                    mac &&
                    outcome.ok &&
                    !waiting &&
                    (outcome.result as { status?: string }).status !== 'unconfirmed'
                )
                    this.send(mac, { type: 'activity', op, agent: agent.name });
                return outcome;
            } finally {
                if (lock) this.busyDrafts.delete(lock);
            }
        }
        const mac = this.macSocket();
        if (!mac) return { ok: false, error: MAC_OFFLINE };
        if (op === 'mail_create_draft') {
            const error = await this.reserveDraft(agent.id, epoch, fields);
            if (error) return { ok: false, error };
        }
        await this.touch(agent.id);
        const id = crypto.randomUUID();
        const mutation = [
            'mail_send',
            'messages_send',
            'messages_send_draft',
            'mail_send_draft',
            'mail_create_draft',
            'mail_update_draft',
            'messages_draft',
            'calendar_create_event',
            'calendar_update_event',
            'calendar_delete_event',
        ].includes(op);
        const outcome = new Promise<CallResult>((resolve) =>
            this.calls.set(id, (result) =>
                resolve(
                    result ??
                        (mutation
                            ? {
                                  ok: true,
                                  result: {
                                      status: 'unconfirmed',
                                      message:
                                          'The Mac did not confirm this action. Check the destination before repeating it.',
                                  },
                              }
                            : { ok: false, error: MAC_OFFLINE }),
                ),
            ),
        );
        const timer = setTimeout(() => this.calls.get(id)?.(), CALL_TIMEOUT_MS);
        try {
            this.send(mac, { type: 'request', id, op, args, agent: agent.name, agentId: agent.id });
            return await outcome;
        } finally {
            clearTimeout(timer);
            this.calls.delete(id);
        }
    }

    // cloudMail: whether the connector holds an iCloud password, for mail and calendars alike.
    // removed: whether `agentId` was disconnected, which its tokens can outlive in OAuth's
    // eventually consistent storage, and a refresh there can even bring back.
    async status(agentId?: string): Promise<{
        macOnline: boolean;
        policy: string;
        cloudMail: boolean;
        settings: Settings;
        epoch: number;
        removed: boolean;
    }> {
        return {
            macOnline: this.macSocket() !== null,
            policy: (await this.ctx.storage.get<string>('policy')) ?? '',
            cloudMail: this.cloudAccount() !== null,
            settings: (await this.ctx.storage.get<Settings>('settings')) ?? DEFAULT_SETTINGS,
            epoch: await this.epoch(),
            removed: agentId !== undefined && (await this.removedAgents()).includes(agentId),
        };
    }

    private async removedAgents(): Promise<string[]> {
        return (await this.ctx.storage.get<string[]>('removed')) ?? [];
    }

    private async revoke(
        grants: Pick<GrantSummary, 'id' | 'metadata'>[],
        disconnected: string[] = [],
    ): Promise<void> {
        const ids = grants.map(
            (grant) => ((grant.metadata ?? {}) as { agentId?: string }).agentId ?? grant.id,
        );
        await this.ctx.storage.put('removed', [
            ...new Set([...(await this.removedAgents()), ...ids, ...disconnected]),
        ]);
        await this.sweepApprovals(new Set([...ids, ...disconnected]));
        const oauth = oauthApi(this.env);
        await Promise.all(grants.map((grant) => oauth.revokeGrant(grant.id, OWNER)));
    }

    // The server agent a key belongs to and the epoch it was added in, or null for an unknown key.
    async serverKey(hash: string): Promise<{ agent: Agent; epoch: number } | null> {
        const key = (await this.serverKeys())[hash];
        return key ? { agent: { id: key.id, name: key.name }, epoch: key.epoch } : null;
    }

    // RPC: redaction hid something from an agent, which the owner sees in Doorman's activity.
    async hid(agent: Agent): Promise<void> {
        const mac = this.macSocket();
        if (mac) this.send(mac, { type: 'hidden', agent: agent.name });
    }

    // RPC: a web app signing in again replaces its earlier sign-ins, which it has forgotten. Apps
    // such as Claude register anew each time, so they are matched by name and the site they return
    // to, which only the owner's pick on the Mac lets through. An app on a computer returns to
    // itself, so copies on two computers look alike: each keeps its own sign-in.
    async previousSignIns(name: string, site: string) {
        const earlier = (await this.grants()).filter((grant) => {
            const meta = (grant.metadata ?? {}) as { name?: string; site?: string | null };
            return meta.name === name && meta.site === site;
        });
        return earlier.map((grant) => ({
            id: grant.id,
            metadata: { agentId: (grant.metadata as { agentId?: string }).agentId ?? grant.id },
        }));
    }

    // Snapshot before authorization, revoke only after success. Concurrent sign-ins keep their grants.
    async replaceSignIns(earlier: { id: string; metadata: { agentId: string } }[]): Promise<void> {
        await this.revoke(earlier);
    }

    // RPC: an agent finished signing in.
    async agentsChanged(): Promise<void> {
        const mac = this.macSocket();
        if (mac) await this.sendAgents(mac);
    }

    // RPC: whether an agent's app shows email cards, as it declared when it connected.
    async showsCards(agentId: string): Promise<boolean> {
        return (await this.ctx.storage.get<Record<string, boolean>>('cards'))?.[agentId] ?? false;
    }

    async setShowsCards(agentId: string, shows: boolean): Promise<void> {
        const cards = (await this.ctx.storage.get<Record<string, boolean>>('cards')) ?? {};
        if ((cards[agentId] ?? false) === shows) return;
        await this.ctx.storage.put('cards', { ...cards, [agentId]: shows });
    }

    // RPC: a token that lets one draft card send its draft once, for a day.
    async mintCard(draftId: string, agentId: string, epoch: number, text = false): Promise<string> {
        const now = Date.now();
        const cards = await this.ctx.storage.list<CardSend>({ prefix: 'card:' });
        const expired = [...cards].filter(([, card]) => card.expiresAt < now).map(([key]) => key);
        if (expired.length) await this.ctx.storage.delete(expired.slice(0, 128));
        const token = randomToken();
        const card: CardSend = { text, epoch, agentId, draftId, expiresAt: now + CARD_TTL_MS, sent: false };
        await this.ctx.storage.put(`card:${await sha256(token)}`, card);
        return token;
    }

    // RPC: the owner clicked Send on an email card. Marked sent before the Mac is asked, so a
    // lost response must never make a second click send the same draft again.
    async sendFromCard(
        token: string,
        draftId: string,
        agent: Agent,
        policy?: string,
        text = false,
    ): Promise<CallResult> {
        const key = `card:${await sha256(token)}`;
        const epoch = await this.epoch();
        const error = await this.ctx.storage.transaction(async (txn) => {
            const card = await txn.get<CardSend>(key);
            if (
                !card ||
                !!card.text !== text ||
                card.draftId !== draftId ||
                card.expiresAt <= Date.now() ||
                card.agentId !== agent.id ||
                card.epoch !== epoch
            )
                return text ? 'This text card is unavailable.' : CARD_GONE;
            if (card.sent)
                return text
                    ? 'Send was already requested. Check Messages before trying again.'
                    : 'Send was already requested. Check Sent before trying again.';
            await txn.put(key, { ...card, sent: true });
            return null;
        });
        if (error) return { ok: false, error };
        return this.call(
            text ? 'messages_send_draft' : 'mail_send_draft',
            { draft_id: draftId },
            agent,
            epoch,
            policy,
        );
    }

    // MARK: Cloud mail

    private cloudAccount(): CloudAccount | null {
        const result = parseCloudAccount(this.env.ICLOUD_ACCOUNT);
        return typeof result === 'string' ? null : result;
    }

    // The owner can switch iCloud off and keep the password, to turn it back on later.
    private async cloudInUse(): Promise<CloudAccount | null> {
        return (await this.settings()).cloudMail ? this.cloudAccount() : null;
    }

    private async settings(): Promise<Settings> {
        return (await this.ctx.storage.get<Settings>('settings')) ?? DEFAULT_SETTINGS;
    }

    // Events agents added change at once, as do the owner's if they let agents decide; otherwise
    // the Mac asks them. Mirrors CalendarActions.
    private async cloudCalendar(
        account: CloudAccount,
        op: string,
        args: Record<string, unknown>,
        agent: Agent,
        epoch: number,
        policy?: string,
    ): Promise<CallResult> {
        const settings = await this.settings();
        const calendar = new CloudCalendar(
            account,
            this.ctx.storage,
            settings.timeZone,
            (needsApproval) =>
                this.cloudWriteAllowed(agent.id, epoch, account.address, 'calendar', !needsApproval, policy),
            settings.calendarRules,
            settings.calendarLevel === 'edit',
        );
        if (op !== 'calendar_update_event' && op !== 'calendar_delete_event') return calendar.run(op, args);
        const plan = await calendar.plan(op, args);
        if (!plan.ok) return plan;
        if (plan.change.added || !settings.calendarApproval) return calendar.apply(plan.change);
        if (!this.macSocket()) return { ok: false, error: MAC_OFF_FOR_EVENT };
        const id = `c-${crypto.randomUUID()}`;
        const shown = (event: CalEvent) => ({
            title: event.title,
            calendar: event.calendar,
            start: formatTime(event.start, settings.timeZone),
            end: formatTime(event.end, settings.timeZone),
            all_day: event.allDay,
            ...(event.location ? { location: event.location } : {}),
            ...(event.notes ? { notes: event.notes } : {}),
        });
        const event: ApprovalEvent = {
            before: shown(plan.change.before),
            after: plan.change.after && shown(plan.change.after),
        };
        const send: CloudSend = {
            epoch,
            agentId: agent.id,
            account: account.address,
            args,
            change: plan.change,
            policy,
            event,
            agent: agent.name,
            created: Date.now(),
            status: 'pending',
        };
        return this.requestApproval(id, send);
    }

    // Sends at once if the owner lets agents send without asking; otherwise asks the Mac, which
    // must be on to ask them. Mirrors MailActions.requestSend.
    private async cloudSend(
        cloud: CloudMail,
        args: Record<string, unknown>,
        agent: Agent,
        epoch: number,
        account: string,
        policy?: string,
    ): Promise<CallResult> {
        const settings = await this.settings();
        let built: Built;
        try {
            built = await cloud.build(args);
        } catch (error) {
            return {
                ok: false,
                error: error instanceof Error ? error.message : 'iCloud Mail couldn’t build this email.',
            };
        }
        if (!settings.mailApproval) {
            try {
                await cloud.requireWrite('send');
                await cloud.deliver(built);
                return { ok: true, result: { status: 'sent' } };
            } catch (error) {
                if (error instanceof Unconfirmed)
                    return { ok: true, result: { status: 'unconfirmed', message: error.message } };
                return {
                    ok: false,
                    error: error instanceof Error ? error.message : 'iCloud Mail couldn’t send the email.',
                };
            }
        }
        if (!this.macSocket()) return { ok: false, error: MAC_OFF_FOR_APPROVAL };
        const id = `c-${crypto.randomUUID()}`;
        const email: ApprovalEmail = {
            ...built.shown,
            context: built.context,
            new_recipients: await this.unfamiliar(cloud, built.recipients),
        };
        const send: CloudSend = {
            epoch,
            agentId: agent.id,
            account,
            args,
            originalDigest: built.originalDigest,
            policy: policy ?? (await this.status(agent.id)).policy,
            email,
            agent: agent.name,
            created: Date.now(),
            status: 'pending',
        };
        return this.requestApproval(id, send);
    }

    private async requestApproval(
        id: string,
        send: Extract<CloudSend, { status: 'pending' }>,
    ): Promise<CallResult> {
        if (!send.email && !send.event) return { ok: false, error: 'Missing approval preview.' };
        if (!(await this.stillAllowed(send)))
            return { ok: false, error: 'Access changed. Request cancelled.' };
        await this.schedule(send.created + CLOUD_SEND_TTL_MS);
        if (!this.macSocket())
            return { ok: false, error: send.change ? MAC_OFF_FOR_EVENT : MAC_OFF_FOR_APPROVAL };
        await this.ctx.storage.put(`send:${id}`, send);
        const mac = this.macSocket();
        if (!mac) {
            await this.ctx.storage.delete(`send:${id}`);
            return { ok: false, error: send.change ? MAC_OFF_FOR_EVENT : MAC_OFF_FOR_APPROVAL };
        }
        this.send(mac, {
            type: 'approval',
            expiresAt: send.created + CLOUD_SEND_TTL_MS,
            id,
            agent: send.agent,
            agentId: send.agentId,
            ...(send.event ? { event: send.event } : { email: send.email as ApprovalEmail }),
        });
        return {
            ok: true,
            result: {
                approval_id: id,
                status: 'pending',
                message: send.event
                    ? 'Waiting for the owner to approve this change on their Mac.'
                    : 'Waiting for the owner to approve this email on their Mac.',
            },
        };
    }

    // Recipients to warn about. Only the first 20 are looked up; the rest, or all if the lookup
    // fails, are shown as new rather than passed as known.
    private async unfamiliar(cloud: CloudMail, recipients: string[]): Promise<string[]> {
        const checked = recipients.slice(0, 20);
        const fresh = await cloud.newRecipients(checked).catch(() => checked);
        return [...fresh, ...recipients.slice(20)];
    }

    private async cloudSendStatus(id: string): Promise<CallResult> {
        const send = await this.readSend(id);
        if (!send) return { ok: false, error: 'Unknown approval_id.' };
        if (send.status === 'pending' && Date.now() - send.created >= CLOUD_SEND_TTL_MS) {
            await this.ctx.storage.put(`send:${id}`, { created: send.created, status: 'expired' });
            return { ok: true, result: { status: 'expired' } };
        }
        return {
            ok: true,
            result: {
                status: send.status,
                ...(send.status !== 'pending' && send.message ? { message: send.message } : {}),
            },
        };
    }

    // The owner approved or denied on the Mac. An approved email is built again and sent only if
    // it comes out exactly as they saw it; an event changes only if it's as it was when they were asked.
    private async decideCloudSend(id: string, approved: boolean) {
        const key = `send:${id}`;
        const send = await this.ctx.storage.get<CloudSend>(key);
        const tell = (status: 'sent' | 'denied' | 'failed' | 'expired' | 'unconfirmed', message?: string) => {
            const mac = this.macSocket();
            if (mac) this.send(mac, { type: 'approval_result', id, status, ...(message ? { message } : {}) });
        };
        if (send?.status !== 'pending') return;
        if (Date.now() - send.created >= CLOUD_SEND_TTL_MS) {
            await this.ctx.storage.put(key, { created: send.created, status: 'expired' });
            return tell('expired');
        }
        if (!approved || !(await this.stillAllowed(send))) {
            await this.ctx.storage.put(key, { created: send.created, status: 'denied' });
            return tell('denied');
        }
        if (this.activeSends.has(id)) return;
        this.activeSends.add(id);
        try {
            await this.ctx.storage.put(key, { created: send.created, status: 'sending' });
            let outcome: { status: 'sent' | 'failed' | 'unconfirmed'; message?: string };
            try {
                await this.carryOut(send);
                outcome = { status: 'sent' };
            } catch (error) {
                outcome = {
                    status: error instanceof Unconfirmed ? 'unconfirmed' : 'failed',
                    message: error instanceof Error ? error.message : 'It couldn’t be done.',
                };
            }
            await this.ctx.storage.put(key, { created: send.created, ...outcome });
            tell(outcome.status, outcome.message);
        } finally {
            this.activeSends.delete(id);
        }
    }

    // IMAP, SMTP and CalDAV may have awaited network I/O since the initial access check.
    private async cloudWriteAllowed(
        agentId: string,
        epoch: number,
        account: string,
        operation: 'calendar' | 'send' | 'draft',
        approvalSatisfied: boolean,
        policy?: string,
    ): Promise<boolean> {
        const current = await this.status(agentId);
        if (policy !== undefined && current.policy !== policy) return false;
        const { settings } = current;
        if (!agentId || epoch !== current.epoch || current.removed || settings.paused || !settings.cloudMail)
            return false;
        if (!account || account !== this.cloudAccount()?.address) return false;
        if (operation === 'calendar')
            return (
                settings.calendar &&
                settings.calendarLevel === 'edit' &&
                (approvalSatisfied || !settings.calendarApproval)
            );
        if (!settings.mail) return false;
        if (operation === 'draft') return settings.mailLevel === 'draft' || settings.mailLevel === 'send';
        return settings.mailLevel === 'send' && (approvalSatisfied || !settings.mailApproval);
    }

    private async stillAllowed(send: Extract<CloudSend, { status: 'pending' }>): Promise<boolean> {
        if (send.args?.forward_of && send.policy === undefined) return false;
        const allowed = await this.cloudWriteAllowed(
            send.agentId,
            send.epoch,
            send.account,
            send.change ? 'calendar' : 'send',
            true,
            send.policy,
        );
        return allowed && Date.now() - send.created < CLOUD_SEND_TTL_MS;
    }

    private async carryOut(send: Extract<CloudSend, { status: 'pending' }>) {
        const account = await this.cloudInUse();
        if (!account) throw new Error('iCloud was turned off in Doorman, so nothing was done.');
        if (send.change) {
            const { timeZone, calendarRules } = await this.settings();
            const done = await new CloudCalendar(
                account,
                this.ctx.storage,
                timeZone,
                () => this.stillAllowed(send),
                calendarRules,
            ).apply(send.change);
            if (!done.ok) throw new Error(done.error);
            const result = done.result as { status?: string; message?: string };
            if (result.status === 'unconfirmed') throw new Unconfirmed(result.message);
            return;
        }
        const cloud = new CloudMail(account, this.ctx.storage, () => this.stillAllowed(send));
        const built = await cloud.build(send.args);
        if (
            built.originalDigest !== send.originalDigest ||
            JSON.stringify({ ...send.email, ...built.shown }) !== JSON.stringify(send.email)
        ) {
            throw new Error('The email came out different from the one approved, so nothing was sent.');
        }
        if (!(await this.stillAllowed(send))) throw new Error('Access changed. The email was not sent.');
        await cloud.deliver(built);
    }

    // Emails and event changes still waiting, offered again whenever the Mac connects.
    private async offerPendingSends(ws: WebSocket) {
        const sends = await this.ctx.storage.list<CloudSend>({ prefix: 'send:' });
        const stale: string[] = [];
        for (const [key, send] of sends) {
            if (Date.now() - send.created >= CLOUD_SEND_TTL_MS) {
                stale.push(key);
                continue;
            }
            if (send.status !== 'pending') {
                if (send.status === 'denied' && send.notify) {
                    this.send(ws, { type: 'approval_result', id: key.slice(5), status: 'denied' });
                    await this.ctx.storage.put(key, { created: send.created, status: 'denied' });
                }
                continue;
            }
            if (!(await this.stillAllowed(send))) {
                await this.ctx.storage.put(key, { created: send.created, status: 'denied' });
                this.send(ws, { type: 'approval_result', id: key.slice('send:'.length), status: 'denied' });
                continue;
            }
            const what = send.event ? { event: send.event } : send.email ? { email: send.email } : null;
            if (what)
                this.send(ws, {
                    type: 'approval',
                    expiresAt: send.created + CLOUD_SEND_TTL_MS,
                    id: key.slice('send:'.length),
                    agent: send.agent,
                    agentId: send.agentId,
                    ...what,
                });
        }
        if (stale.length) await this.ctx.storage.delete(stale.slice(0, 128));
    }

    // Last use is kept to the minute, so a busy agent doesn't write on every call.
    private async touch(id: string) {
        const lastActive = (await this.ctx.storage.get<Record<string, number>>('lastActive')) ?? {};
        if (Date.now() - (lastActive[id] ?? 0) < 60_000) return;
        lastActive[id] = Date.now();
        await this.ctx.storage.put('lastActive', lastActive);
    }

    // Without any a refresh brought back after its agent was disconnected.
    private async grants(): Promise<GrantSummary[]> {
        const oauth = oauthApi(this.env);
        const grants: GrantSummary[] = [];
        let cursor: string | undefined;
        do {
            const page = await oauth.listUserGrants(OWNER, { cursor });
            grants.push(...page.items);
            cursor = page.cursor;
        } while (cursor);
        const removed = await this.removedAgents();
        return grants.filter(
            (grant) =>
                !removed.includes(((grant.metadata ?? {}) as { agentId?: string }).agentId ?? grant.id),
        );
    }

    // The Mac shows what the Worker holds, so a removal lost on the way is never shown as done.
    private async sendAgents(ws: WebSocket) {
        const lastActive = (await this.ctx.storage.get<Record<string, number>>('lastActive')) ?? {};
        const signedIn = new Map<string, AgentSummary>();
        for (const grant of await this.grants()) {
            const meta = (grant.metadata ?? {}) as {
                agentId?: string;
                name?: string;
                domain?: string | null;
            };
            const id = meta.agentId ?? grant.id;
            if (signedIn.has(id)) continue;
            signedIn.set(id, {
                id,
                name: meta.name ?? 'An agent',
                kind: 'signin',
                detail: meta.domain ?? null,
                created: grant.createdAt * 1000,
                lastActive: lastActive[id] ?? null,
            });
        }
        const keys = Object.values(await this.serverKeys()).map(
            ({ id, name, created }): AgentSummary => ({
                id,
                name,
                kind: 'key',
                detail: null,
                created,
                lastActive: lastActive[id] ?? null,
            }),
        );
        const removed = new Set(await this.removedAgents());
        const agents = [...signedIn.values(), ...keys].filter((agent) => !removed.has(agent.id));
        this.send(ws, { type: 'agents', agents });
        this.listedAgents.set(ws, new Set(agents.map((agent) => agent.id)));
    }

    private async removeAgent(id: string) {
        const keys = await this.serverKeys();
        await this.ctx.storage.put(
            'keys',
            Object.fromEntries(Object.entries(keys).filter(([, key]) => key.id !== id)),
        );
        await this.revoke(
            (await this.grants()).filter(
                (grant) => ((grant.metadata ?? {}) as { agentId?: string }).agentId === id || grant.id === id,
            ),
            [id],
        );
    }

    private async serverKeys(): Promise<ServerKeys> {
        return (await this.ctx.storage.get<ServerKeys>('keys')) ?? {};
    }

    async epoch(): Promise<number> {
        return (await this.ctx.storage.get<number>('epoch')) ?? 1;
    }

    // RPC: why a sign-in can't start now, if it can't, checked before the page stores anything.
    // A waiting page asks again every few seconds, so asking while nothing can pair has its own,
    // looser limit; pairing keeps the strict one.
    async pairingClosed(ip: string): Promise<'rate_limited' | 'mac_offline' | 'window_closed' | null> {
        if (this.rateLimited(this.waitingHits, ip, WAITING_LIMIT)) return 'rate_limited';
        if (!this.macSocket()) return 'mac_offline';
        const windowUntil = (await this.ctx.storage.get<number>('pairingWindowUntil')) ?? 0;
        return Date.now() > windowUntil ? 'window_closed' : null;
    }

    async startAuthorization(
        handleHash: string,
        browserHash: string,
        client: AuthorizationClient,
        ip: string,
    ): Promise<StartAuthorization> {
        const mac = this.macSocket();
        if (!mac) return { ok: false, reason: 'mac_offline' };
        const windowUntil = (await this.ctx.storage.get<number>('pairingWindowUntil')) ?? 0;
        if (Date.now() > windowUntil) return { ok: false, reason: 'window_closed' };
        if (this.rateLimited(this.authorizeHits, ip, AUTHORIZE_LIMIT))
            return { ok: false, reason: 'rate_limited' };

        const existing = await this.ctx.storage.get<Pairing>('pairing');
        if (existing && existing.status === 'pending' && existing.expiresAt > Date.now()) {
            // A second request while one is pending: someone else has the link. Refuse both.
            await this.ctx.storage.put('pairing', { ...existing, status: 'denied' } satisfies Pairing);
            await this.ctx.storage.put('pairingWindowUntil', 0);
            this.send(mac, { type: 'pairing_notice', notice: 'someone_else_tried' });
            return { ok: false, reason: 'conflict' };
        }

        const code = randomInt(10, 100);
        const codes = new Set([code]);
        while (codes.size < 3) codes.add(randomInt(10, 100));
        const pairing: Pairing = {
            id: crypto.randomUUID(),
            handleHash,
            browserHash,
            code,
            expiresAt: Date.now() + PAIRING_REQUEST_TTL_MS,
            status: 'pending',
            client: {
                name: client.clientName,
                domain: client.clientDomain,
                site: client.loopback ? null : client.redirectHost,
            },
        };
        await this.ctx.storage.put('pairing', pairing);
        this.send(mac, {
            type: 'pairing_request',
            id: pairing.id,
            ...client,
            codes: shuffle([...codes]),
        });
        return { ok: true, code };
    }

    // RPC: the sign-in page asks whether the owner has decided. Only the browser that started the
    // sign-in may ask, the code comes from here (never the URL), and approval is handed out once.
    async takeAuthorization(
        handleHash: string,
        browserHash: string,
    ): Promise<{ status: PairingStatus; code?: number; client?: Pairing['client']; epoch?: number }> {
        const pairing = await this.ctx.storage.get<Pairing>('pairing');
        if (!pairing || pairing.handleHash !== handleHash || pairing.browserHash !== browserHash) {
            return { status: 'expired' };
        }
        if (pairing.status === 'pending') {
            return pairing.expiresAt > Date.now()
                ? { status: 'pending', code: pairing.code }
                : { status: 'expired' };
        }
        await this.ctx.storage.delete('pairing');
        if (pairing.expiresAt <= Date.now()) return { status: 'expired' };
        return { status: pairing.status, client: pairing.client, epoch: await this.epoch() };
    }

    private async decidePairing(id: string, code: number | null) {
        const pairing = await this.ctx.storage.get<Pairing>('pairing');
        if (!pairing || pairing.id !== id || pairing.status !== 'pending') return;
        const status: PairingStatus =
            pairing.expiresAt <= Date.now() ? 'expired' : code === pairing.code ? 'approved' : 'denied';
        await this.ctx.storage.put('pairing', { ...pairing, status } satisfies Pairing);
        await this.ctx.storage.put('pairingWindowUntil', 0);
        const mac = this.macSocket();
        if (mac) this.send(mac, { type: 'pairing_notice', notice: status });
    }

    private async signOutEverything() {
        await this.ctx.storage.put('epoch', (await this.epoch()) + 1);
        await this.sweepApprovals('all');
        await this.ctx.storage.delete(['pairing', 'pairingWindowUntil', 'keys', 'lastActive', 'removed']);
        const oauth = oauthApi(this.env);
        let cursor: string | undefined;
        do {
            const page = await oauth.listUserGrants(OWNER, { cursor });
            await Promise.all(page.items.map((grant) => oauth.revokeGrant(grant.id, OWNER)));
            cursor = page.cursor;
        } while (cursor);
        for (const ws of this.ctx.getWebSockets(MAC)) ws.close(4001, 'Signed out everything');
        this.failCalls();
    }

    private rateLimited(
        log: Map<string, number[]>,
        ip: string,
        limit: { max: number; windowMs: number },
    ): boolean {
        const now = Date.now();
        // Insertion order tracks the last hit, so stale IPs are a prefix.
        for (const [key, times] of log) {
            if (now - (times.at(-1) ?? 0) < limit.windowMs) break;
            log.delete(key);
        }
        const hits = (log.get(ip) ?? []).filter((t) => now - t < limit.windowMs);
        if (hits.length >= limit.max) return true;
        log.delete(ip);
        hits.push(now);
        log.set(ip, hits);
        return false;
    }
}
