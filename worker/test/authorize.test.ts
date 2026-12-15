import { createExecutionContext } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { describe, expect, it } from 'vitest';
import { allowedRedirect, displayName } from '../src/authorize';
import type { Env } from '../src/env';
import worker from '../src/index';

describe('allowedRedirect', () => {
    it.each([
        ['https://claude.ai/api/mcp/auth_callback', true],
        ['https://claude.com/api/mcp/auth_callback', true],
        ['http://localhost:51234/callback', true],
        ['http://127.0.0.1:8080/callback', true],
        ['https://chatgpt.com/connector_platform_oauth_redirect', true],
        ['https://chatgpt.com/connector/oauth/abc-123', true],
        ['https://chatgpt.com/connector/oauth/abc/../../evil', false],
        ['https://oauth-redirect.googleusercontent.com/r/user_bound_custom-mcp-abc123', true],
        ['https://oauth-redirect.googleusercontent.com/r/someones-project', false],
        ['https://oauth-redirect.googleusercontent.com/r/user_bound_custom-mcp-a/../x', false],
        ['https://evil.googleusercontent.com/r/abc', false],
        ['not a url', false],
        ['https://evil.example/api/mcp/auth_callback', false],
        ['https://claude.ai.evil.example/api/mcp/auth_callback', false],
        ['https://localhost/callback', false],
    ])('%s → %s', (uri, allowed) => {
        expect(allowedRedirect(uri)).toBe(allowed);
    });
});

describe('displayName', () => {
    it('flattens a name onto one short line', () => {
        expect(displayName('Claude\n✓ Published by claude.ai\u202e')).toBe('Claude ✓ Published by claude.ai');
        expect(displayName('x'.repeat(500))).toHaveLength(60);
        expect(displayName(`${'x'.repeat(58)}🎵more`)).toBe(`${'x'.repeat(58)}…`);
        expect(displayName('\n\t')).toBe('An app');
    });
});

describe('client registration', () => {
    const register = (redirect_uris: string[], client_name = 'Agent') =>
        worker.fetch(
            new Request('https://doorman.example/register', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({
                    client_name,
                    redirect_uris,
                    token_endpoint_auth_method: 'none',
                }),
            }),
            env as unknown as Env,
            createExecutionContext(),
        );

    it('registers an agent that returns to this computer', async () => {
        expect((await register(['http://127.0.0.1:8123/callback'])).status).toBe(201);
    });

    it('refuses an oversized name', async () => {
        expect((await register(['http://127.0.0.1:8123/callback'], 'x'.repeat(101))).status).toBe(400);
    });

    it('refuses an agent that returns anywhere else', async () => {
        expect((await register(['https://evil.example/callback'])).status).toBe(400);
    });
});
