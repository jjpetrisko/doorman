import { getOAuthApi, OAuthProvider, type OAuthProviderOptions } from '@cloudflare/workers-oauth-provider';
import { allowedRedirect, authorizeHandler, SCOPES } from './authorize';
import type { Env } from './env';
import { mcpHandler } from './mcp';

export { SCOPES };

// The resource URL must be known when the provider is built, and it comes from the deployment's
// ORIGIN, so the provider is built per origin rather than at module load.
function options(env: Env): OAuthProviderOptions<Env> {
    return {
        apiRoute: '/mcp',
        apiHandler: mcpHandler,
        defaultHandler: authorizeHandler,
        authorizeEndpoint: '/authorize',
        tokenEndpoint: '/oauth/token',
        scopesSupported: SCOPES,
        requiredScopes: ['mcp'],
        resourceMetadata: {
            resource: `${env.ORIGIN}/mcp`,
            authorization_servers: [env.ORIGIN],
            resource_name: 'Doorman',
        },
        clientIdMetadataDocumentEnabled: true,
        // For agents without metadata documents. Registering grants nothing: every connection still
        // needs the owner's approval on the Mac.
        clientRegistrationEndpoint: '/register',
        // Unused registrations expire; ones in use are renewed.
        clientRegistrationTTL: 30 * 24 * 60 * 60,
        clientRegistrationCallback: async ({ clientMetadata, request }) => {
            const ip = request.headers.get('CF-Connecting-IP') ?? 'unknown';
            if (!(await env.REGISTRATIONS.limit({ key: ip })).success) {
                return {
                    code: 'access_denied',
                    description: 'Too many registrations. Try again in a minute.',
                    status: 429,
                };
            }
            const body = await request.text();
            const name = clientMetadata.client_name;
            if (
                body.length > 4096 ||
                (name !== undefined && (typeof name !== 'string' || name.length > 100))
            ) {
                return { description: 'Registration is too large.' };
            }
            const uris = clientMetadata.redirect_uris;
            const allowed =
                Array.isArray(uris) &&
                uris.length > 0 &&
                uris.every((u) => typeof u === 'string' && allowedRedirect(u));
            if (!allowed) return { description: 'Doorman doesn’t connect to this app.' };
        },
    };
}

const providers = new Map<string, OAuthProvider<Env>>();

export function provider(env: Env): OAuthProvider<Env> {
    let p = providers.get(env.ORIGIN);
    if (!p) {
        p = new OAuthProvider(options(env));
        providers.set(env.ORIGIN, p);
    }
    return p;
}

export function oauthApi(env: Env) {
    return getOAuthApi(options(env), env);
}
