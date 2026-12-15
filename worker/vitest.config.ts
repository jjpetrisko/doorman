import { webcrypto } from 'node:crypto';
import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

// A throwaway device key standing in for the Mac's Secure Enclave key.
const pair = await webcrypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
const publicKey = Buffer.from(await webcrypto.subtle.exportKey('raw', pair.publicKey)).toString('base64url');
const privateJwk = JSON.stringify(await webcrypto.subtle.exportKey('jwk', pair.privateKey));

const project = (name: string, include: string[], exclude: string[], extra: Record<string, string> = {}) => ({
    plugins: [
        cloudflareTest({
            wrangler: { configPath: './wrangler.jsonc' },
            miniflare: {
                bindings: { DEVICE_PUBLIC_KEY: publicKey, TEST_DEVICE_PRIVATE_JWK: privateJwk, ...extra },
            },
        }),
    ],
    test: { name, include, exclude },
});

// Cloud mail tests run in a deployment that holds an iCloud account; the rest in one that doesn't.
const cloudHub = ['test/cloud-hub.test.ts'];
export default defineConfig({
    test: {
        projects: [
            project('worker', ['test/**/*.test.ts'], cloudHub),
            project('cloud mail', cloudHub, [], {
                ICLOUD_ACCOUNT: JSON.stringify({ address: 'owner@icloud.com', password: 'test', name: 'Owner' }),
            }),
        ],
    },
});
