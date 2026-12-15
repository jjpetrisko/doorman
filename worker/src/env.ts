import type { OAuthHelpers } from '@cloudflare/workers-oauth-provider';
import type { Hub } from './hub';

export interface Env {
    HUB: DurableObjectNamespace<Hub>;
    OAUTH_KV: KVNamespace;
    REGISTRATIONS: RateLimit;
    // The deployment's own origin, e.g. https://doorman.<subdomain>.workers.dev
    ORIGIN: string;
    // The Mac app's Secure Enclave public key (x9.63, base64url), set by the app at setup.
    DEVICE_PUBLIC_KEY: string;
    // Cloud mail's iCloud address, app-specific password and display name (JSON), set by the app
    // when the owner turns cloud mail on. A missing account blocks requests in iCloud mode.
    ICLOUD_ACCOUNT?: string;
    OAUTH_PROVIDER: OAuthHelpers;
}

export const OWNER = 'owner';

export function hub(env: Env): DurableObjectStub<Hub> {
    return env.HUB.get(env.HUB.idFromName(OWNER));
}
