import { env } from 'cloudflare:workers';
import { afterEach } from 'vitest';
import { base64url } from '../src/crypto';
import { hub } from '../src/env';
import type { HubMessage } from '../src/protocol';

export const testEnv = env as unknown as Parameters<typeof hub>[0] & { TEST_DEVICE_PRIVATE_JWK: string };

export const client = {
    clientName: 'Claude',
    clientDomain: 'claude.ai',
    redirectHost: 'claude.ai',
    loopback: false,
};

export async function sign(nonce: string, jwk = testEnv.TEST_DEVICE_PRIVATE_JWK): Promise<string> {
    const key = await crypto.subtle.importKey(
        'jwk',
        JSON.parse(jwk),
        { name: 'ECDSA', namedCurve: 'P-256' },
        false,
        ['sign'],
    );
    const signature = await crypto.subtle.sign(
        { name: 'ECDSA', hash: 'SHA-256' },
        key,
        new TextEncoder().encode(nonce),
    );
    return base64url(new Uint8Array(signature));
}

const openSockets: WebSocket[] = [];

afterEach(async () => {
    for (const ws of openSockets.splice(0)) ws.close();
    while ((await hub(testEnv).status()).macOnline) await new Promise((r) => setTimeout(r, 5));
});

// A stand-in for the Mac app: connects, answers the challenge, and records what the hub sends.
export async function connectMac(options: { signWith?: string } = {}) {
    const response = await hub(testEnv).fetch('https://doorman.test/relay', {
        headers: { Upgrade: 'websocket' },
    });
    const ws = response.webSocket;
    if (!ws) throw new Error('no websocket');
    openSockets.push(ws);
    const inbox: HubMessage[] = [];
    const waiters: Array<() => void> = [];
    let closeCode: number | undefined;
    ws.addEventListener('message', (e) => {
        inbox.push(JSON.parse(e.data as string));
        for (const w of waiters.splice(0)) w();
    });
    ws.addEventListener('close', (e) => {
        closeCode = e.code;
        for (const w of waiters.splice(0)) w();
    });
    ws.accept();

    const next = async <T extends HubMessage['type']>(type: T) => {
        for (;;) {
            const i = inbox.findIndex((m) => m.type === type);
            if (i >= 0) return inbox.splice(i, 1)[0] as Extract<HubMessage, { type: T }>;
            if (closeCode !== undefined) throw new Error(`closed ${closeCode}`);
            await new Promise<void>((resolve) => waiters.push(resolve));
        }
    };
    const send = (message: unknown) => ws.send(JSON.stringify(message));

    const { nonce } = await next('challenge');
    const signature = options.signWith ? await sign(nonce, options.signWith) : await sign(nonce);
    send({ type: 'auth', version: 1, signature });
    return { ws, next, send, closed: () => closeCode };
}
