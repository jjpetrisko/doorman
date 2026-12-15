const encoder = new TextEncoder();

export function base64url(bytes: Uint8Array): string {
    let binary = '';
    for (const b of bytes) binary += String.fromCharCode(b);
    return btoa(binary).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
}

export function fromBase64url(value: string): Uint8Array<ArrayBuffer> {
    const padded = value.replaceAll('-', '+').replaceAll('_', '/');
    const binary = atob(padded + '='.repeat((4 - (padded.length % 4)) % 4));
    return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}

export function randomToken(bytes = 32): string {
    return base64url(crypto.getRandomValues(new Uint8Array(bytes)));
}

export async function sha256(value: string): Promise<string> {
    return base64url(new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(value))));
}

// The Mac's key is a P-256 Secure Enclave key: an uncompressed point (x9.63) and a raw r||s signature.
export async function verifyDeviceSignature(
    publicKey: string,
    message: string,
    signature: string,
): Promise<boolean> {
    try {
        const key = await crypto.subtle.importKey(
            'raw',
            fromBase64url(publicKey),
            { name: 'ECDSA', namedCurve: 'P-256' },
            false,
            ['verify'],
        );
        return await crypto.subtle.verify(
            { name: 'ECDSA', hash: 'SHA-256' },
            key,
            fromBase64url(signature),
            encoder.encode(message),
        );
    } catch {
        return false;
    }
}

export function shuffle<T>(items: T[]): T[] {
    const out = [...items];
    for (let i = out.length - 1; i > 0; i--) {
        const j = randomInt(0, i + 1);
        const tmp = out[i] as T;
        out[i] = out[j] as T;
        out[j] = tmp;
    }
    return out;
}

export function randomInt(min: number, maxExclusive: number): number {
    const range = maxExclusive - min;
    const limit = Math.floor(0x1_0000_0000 / range) * range;
    const buf = new Uint32Array(1);
    let value: number;
    do value = crypto.getRandomValues(buf)[0] ?? limit;
    while (value >= limit);
    return min + (value % range);
}
