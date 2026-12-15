import { describe, expect, it } from 'vitest';
import { CODE_PLACEHOLDER, LINK_PLACEHOLDER, matchesQuery, redactText } from '../src/redact';

describe('redactText', () => {
    it('hides codes in two hyphenated halves', () => {
        expect(redactText('3W8-FDH', { strict: true })).toBe(CODE_PLACEHOLDER);
    });

    it.each([
        ['Your verification code is 482913.', 'Your verification code is [code hidden by Doorman].'],
        ['482 913 is your Apple Account code', '[code hidden by Doorman] is your Apple Account code'],
        [
            'G-123456 is your Google verification code.',
            'G-[code hidden by Doorman] is your Google verification code.',
        ],
        [
            'Use one-time passcode 1234-5678 to sign in',
            'Use one-time passcode [code hidden by Doorman] to sign in',
        ],
        [
            'Your login code is 4\u200b8\u200b2\u200b9\u200b1\u200b3',
            'Your login code is [code hidden by Doorman]',
        ],
        ['Your code:\n4\n8\n2\n9\n1\n3', 'Your code:\n[code hidden by Doorman]'],
        ['Your code: 123 - 456', 'Your code: [code hidden by Doorman]'],
        ['Your code: 123\u2013456', 'Your code: [code hidden by Doorman]'],
        ['Your code:\n\n123\n\n456', 'Your code:\n\n[code hidden by Doorman]'],
        [
            'Your login code for account 5551234: 482913',
            'Your login code for account [code hidden by Doorman]: [code hidden by Doorman]',
        ],
    ])('hides codes near code words: %s', (input, expected) => {
        expect(redactText(input)).toBe(expected);
    });

    it.each([
        [
            'letters and digits',
            'Your Steam Guard code: 4G7KP',
            'Your Steam Guard code: [code hidden by Doorman]',
        ],
        ['a no-break space', 'Your code is 482\u00a0913.', 'Your code is [code hidden by Doorman].'],
        ['letters only, in a short message', 'Login code: KQXPT', 'Login code: [code hidden by Doorman]'],
        [
            'a compound code word',
            'Ihr Bestätigungscode lautet 482913',
            'Ihr Bestätigungscode lautet [code hidden by Doorman]',
        ],
        [
            'letters only, in a long email',
            `Here is the Steam Guard code you need to login to your account: FKQRT${' More text.'.repeat(40)}`,
            `Here is the Steam Guard code you need to login to your account: [code hidden by Doorman]${' More text.'.repeat(40)}`,
        ],
        ['a CJK code word', '您的验证码是 482913', '您的验证码是 [code hidden by Doorman]'],
    ])('hides codes written with %s', (_, input, expected) => {
        expect(redactText(input)).toBe(expected);
    });

    it.each(['Order 55123 has shipped.', 'See you at 1530 on the 14th.', 'Invoice 2026-0042 attached.'])(
        'keeps ordinary numbers: %s',
        (input) => {
            expect(redactText(input)).toBe(input);
        },
    );

    it('treats every number from a short-code sender as a code', () => {
        expect(redactText('Chase: 839201. Do not share.', { strict: true })).toBe(
            `Chase: ${CODE_PLACEHOLDER}. Do not share.`,
        );
    });

    it.each([
        'https://iforgot.apple.com/password/verify/appleid?key=abc',
        'https://accounts.google.com/signin/v2/challenge',
        'https://shop.example.com/account/reset-password?token=9f8e7d',
        'https://app.example.com/users/password/edit?reset_password_token=Zx81kQp3',
        'https://example.com/reset/MjQ/c4r0z0-8b8e1f2a3c4d5e6f7a8b/',
        'https://github.com/password_reset/aB3dE5gH7jK9mN1pQ3sT',
    ])('hides account-recovery links: %s', (link) => {
        expect(redactText(`Click ${link} now`)).toBe(`Click ${LINK_PLACEHOLDER} now`);
    });

    it.each([
        'https://example.com/blog/how-we-reset-our-roadmap',
        'https://shop.example.com/orders/123?ref=email',
    ])('keeps ordinary links: %s', (link) => {
        expect(redactText(link)).toBe(link);
    });
});

describe('links in account-security text', () => {
    it.each([
        ['a short link', 'Tap to reset your Instagram password: https://ig.me/1PaFgX8yZ2'],
        [
            'a hash-routed reset link',
            'Open https://example.com/#/reset-password/8f7a6b5c4d3e2f1a9b8c to continue',
        ],
    ])('hides %s', (_, text) => {
        expect(redactText(text)).not.toContain('https://');
    });

    it('hides a reset link wrapped by a link scanner, even in plain wording', () => {
        const inner = encodeURIComponent('https://example.com/reset?token=8f7a6b5c4d3e2f1a9b8c');
        expect(redactText(`Hi, see https://nam.safelinks.protection.outlook.com/?url=${inner}&data=05`)).toBe(
            `Hi, see ${LINK_PLACEHOLDER}`,
        );
    });

    it('hides a tracked link in a message about signing in', () => {
        expect(
            redactText(
                'Click to finish signing in: https://click.example.com/ls/click?upn=abcdefghijklmnop1234',
            ),
        ).toBe(`Click to finish signing in: ${LINK_PLACEHOLDER}`);
    });

    it('keeps a bare site link', () => {
        expect(redactText('Reset your password at https://example.com')).toContain('https://example.com');
    });
});

describe('the code-word window in long text', () => {
    const gap = ` ${'x'.repeat(38)} `;
    const filler = ' and more text'.repeat(30);

    it.each([
        [`code${gap}482913${filler}`, `code${gap}${CODE_PLACEHOLDER}${filler}`],
        [`482913${gap}code${filler}`, `${CODE_PLACEHOLDER}${gap}code${filler}`],
    ])('reaches exactly 40 characters', (input, expected) => {
        expect(redactText(input)).toBe(expected);
    });

    it('stops beyond 40 characters', () => {
        const input = `code${gap}x 482913${filler}`;
        expect(redactText(input)).toBe(input);
    });
});

describe('cost', () => {
    it('stays linear on long runs of letters and URL characters', () => {
        const long = 'a'.repeat(200_000);
        const started = performance.now();
        redactText(`Your code ${long} https://example.com/reset/${long}`);
        expect(performance.now() - started).toBeLessThan(500);
    });

    it('stays linear on text full of code words and tokens', () => {
        const hostile = `${'pin '.repeat(50_000)}${'A1B2 '.repeat(40_000)}`;
        const started = performance.now();
        redactText(hostile);
        expect(performance.now() - started).toBeLessThan(1000);
    });

    it('stays fast on the largest email the forward check reads', () => {
        const html = '<a href="https://shop.example/login/item?id=4G7KP2">Sign in code 4G7KP</a> '.repeat(
            5000,
        );
        const started = performance.now();
        redactText(html.slice(0, 400_000), { strict: true });
        expect(performance.now() - started).toBeLessThan(1000);
    });
});

describe('matchesQuery', () => {
    it('stops a search from confirming digits of a hidden code', () => {
        const redacted = redactText('Your verification code is 482913');
        expect(matchesQuery(redacted, 'code 48')).toBe(false);
        expect(matchesQuery(redacted, 'verification code')).toBe(true);
    });
});
