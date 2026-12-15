import { sha256 } from './crypto';
import { type Env, hub } from './env';
import { invalidToken, serveMcp } from './mcp';
import { provider } from './oauth';

export { Hub } from './hub';

// Server agents send the access key their owner made on the Mac; everything else is OAuth.
const SERVER_KEY = /^Bearer (dmn_[\w-]{43})$/;

async function withServerKey(request: Request, env: Env, key: string): Promise<Response> {
    const found = await hub(env).serverKey(await sha256(key));
    return found ? serveMcp(request, env, found.epoch, found.agent) : invalidToken();
}

export default {
    fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
        const key = request.headers.get('Authorization')?.match(SERVER_KEY)?.[1];
        if (key && new URL(request.url).pathname === '/mcp') return withServerKey(request, env, key);
        return provider(env).fetch(request, env, ctx);
    },
} satisfies ExportedHandler<Env>;
