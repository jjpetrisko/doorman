// Keeps one-time codes and account-recovery links out of the agent's context, so a fooled
// agent has nothing worth stealing. Applied to every tool result, whichever backend it came from.

export const CODE_PLACEHOLDER = '[code hidden by Doorman]';
export const LINK_PLACEHOLDER = '[sign-in link hidden by Doorman]';

const CODE_WORDS = `(?:code|codes|passcode|verification|verify|otp|one[- ]time|security|pin|2fa|login|sign[- ]in)`;
// Digit groups may be split by any space or line break a mail client might show as one.
const SEPARATOR = String.raw`(?:[ \-\u2010-\u2014\t\n\r\u00a0\u1680\u2000-\u200a\u202f\u205f\u3000]{1,3})`;
// Invisible characters between two letters or digits, which would split a code only for matching.
const INVISIBLE = /(?<=[\p{L}\p{N}])(?:\p{Cf}|\u034f)+(?=[\p{L}\p{N}])/gu;
const DIGITS = String.raw`(?<!\d)\d(?:${SEPARATOR}?\d){3,7}(?!\d)`;
// Letter-and-digit codes such as 4G7KP: 4–10 letters and digits, at least one a digit.
const MIXED = String.raw`(?<![A-Za-z0-9])(?=[A-Za-z]{0,9}\d)[A-Za-z0-9]{4,10}(?![A-Za-z0-9])`;
// Some services' codes are letters only (Steam Guard's often are).
const CAPITALS = '(?<![A-Za-z0-9])[A-Z]{5,8}(?![A-Za-z0-9])';
// CUT_MARGIN must cover this plus the longest code word.
const NEAR = 40;
// The Mac sends this many characters past each cut and flags the field `<name>_truncated`; they
// are dropped only after redaction (Excerpt.redactionMargin in mac/, which must equal this).
export const CUT_MARGIN = 64;
// A text this short that mentions a code is treated as a code message throughout.
const SHORT_TEXT = 300;

// “code” also ends compounds such as Bestätigungscode and verificatiecode; the rest are common
// translations, and CJK terms have no word boundaries to match.
const FOREIGN_CODE_WORDS = '(?:código|codice|kód|kod|kode|koodi|pinkode)';
const CJK_CODE_WORDS = '(?:验证码|驗證碼|認証コード|確認コード|인증번호|인증 코드)';
const codeWord = new RegExp(
    String.raw`\b${CODE_WORDS}\b|code\b|\b${FOREIGN_CODE_WORDS}\b|${CJK_CODE_WORDS}`,
    'gi',
);
// Two short halves joined by a hyphen, such as 3W8-FDH.
const PAIRED = '(?<![A-Za-z0-9-])[A-Z0-9]{3,4}-[A-Z0-9]{3,4}(?![A-Za-z0-9-])';
const strictToken = new RegExp(`${DIGITS}|${PAIRED}|${MIXED}|${CAPITALS}`, 'g');

export function mentionsCode(text: string): boolean {
    return new RegExp(codeWord.source, 'i').test(text);
}

const url = /https?:\/\/[^\s<>"')\]]+/gi;

// The wording of account-security email: sign-ins, resets, verification and their codes (in
// compounds like Bestätigungscode, but not plain “code”, which is too common). Broad on purpose; it decides what may never be passed on, and where every token-bearing link is hidden.
const securityWording = new RegExp(
    String.raw`\b(?:password|passcode|reset|recover|recovery|verify|verification|sign(?:ing)?[- ]?in|log(?:ging)?[- ]?in|2fa|two[- ]factor|one[- ]time|otp|magic link|new device|authenticat\w*|(?:security|access|confirmation|login) code)\b|${CJK_CODE_WORDS}|\b${FOREIGN_CODE_WORDS}\b|\Bcode\b`,
    'i',
);

// Judged on the text's own words: a link's path ("/login", "/reset") says nothing about the message.
export function isAboutAccountSecurity(text: string): boolean {
    return securityWording.test(text.replace(url, ' '));
}

// String.replace that also finds where position `at` of `text` lands in the result. A position
// inside a replaced part lands before its replacement, so a cut there drops all of it.
function replaceAt(
    text: string,
    pattern: RegExp,
    replace: (match: string, offset: number) => string,
    at: number,
): { text: string; at: number } {
    let out = '';
    let last = 0;
    let moved: number | null = null;
    for (const match of text.matchAll(pattern)) {
        const start = match.index;
        if (moved === null && at <= start) moved = out.length + (at - last);
        out += text.slice(last, start);
        const replacement = replace(match[0], start);
        if (moved === null && at < start + match[0].length) {
            moved = out.length + (replacement === match[0] ? at - start : 0);
        }
        out += replacement;
        last = start + match[0].length;
    }
    return { text: out + text.slice(last), at: moved ?? out.length + (at - last) };
}

function redactCodes(text: string, at: number): { text: string; at: number } {
    const windows = [...text.matchAll(codeWord)].map((m) => [m.index - NEAR, m.index + m[0].length + NEAR]);
    if (windows.length === 0) return { text, at };
    if (at <= SHORT_TEXT) return replaceAt(text, strictToken, () => CODE_PLACEHOLDER, at);
    // Windows arrive sorted by start and tokens by offset, so one forward pass over the merged
    // windows keeps this linear on text full of code words and tokens.
    const merged: number[][] = [];
    for (const [from = 0, to = 0] of windows) {
        const last = merged.at(-1);
        if (last && from <= (last[1] ?? 0)) last[1] = Math.max(last[1] ?? 0, to);
        else merged.push([from, to]);
    }
    let i = 0;
    return replaceAt(
        text,
        strictToken,
        (token, offset) => {
            while (i < merged.length && (merged[i]?.[1] ?? 0) < offset) i++;
            const window = merged[i];
            return window && offset + token.length >= (window[0] ?? 0) ? CODE_PLACEHOLDER : token;
        },
        at,
    );
}

// Hosts whose links sign someone in or reset an account. Matched by suffix.
const RECOVERY_HOSTS = [
    'iforgot.apple.com',
    'appleid.apple.com',
    'account.apple.com',
    'accounts.google.com',
    'account.live.com',
    'login.live.com',
    'login.microsoftonline.com',
];
const RECOVERY_PATH = /(reset|recover|forgot|verify|confirm|magic|signin|sign-in|login|auth|password)/i;
const RECOVERY_PARAM = /[?&#]([\w-]*(token|code|otp|key|ticket|nonce)|t|k)=/i;
// A path segment or parameter value that looks like a secret: a run of 16+ URL-safe characters
// (dots included, as in tracking and signed tokens) with a digit. Checked run by run, so the cost stays linear in the link's length.
function hasLongToken(value: string): boolean {
    return value.split(/[^\w.~-]+/).some((run) => run.length >= 16 && /\d/.test(run));
}

// In account-security wording, any link with more than a host counts, since click trackers and
// short links hide the reset path; elsewhere only links that look like recovery links do. Hash
// routes count as paths.
function isRecoveryLink(link: string, security: boolean, depth = 0): boolean {
    let parsed: URL;
    try {
        parsed = new URL(link);
    } catch {
        return false;
    }
    const host = parsed.hostname.toLowerCase();
    if (RECOVERY_HOSTS.some((h) => host === h || host.endsWith(`.${h}`))) return true;
    if (security && (parsed.pathname.length > 1 || parsed.search || parsed.hash)) return true;
    const path = parsed.pathname + parsed.hash;
    const values = [...path.split(/[/#?&=]/), ...parsed.searchParams.values()];
    // Redirectors and link scanners (Safe Links, trackers) carry the real link in a parameter.
    if (depth < 3 && values.some((v) => /^https?:\/\//i.test(v) && isRecoveryLink(v, security, depth + 1))) {
        return true;
    }
    if (!RECOVERY_PATH.test(path)) return false;
    return RECOVERY_PARAM.test(link) || values.some(hasLongToken);
}

// Short-code senders (5–6 digit numbers) are banks and services; everything numeric they send is treated as a code.
export function isShortCodeSender(sender: string | undefined): boolean {
    return sender !== undefined && /^\d{5,6}$/.test(sender.replace(/\s/g, ''));
}

// `strict` marks text from a code message (a short-code sender, or a subject that mentions a
// code): every code-like token in it is hidden.
// `cut` marks text sent with a margin: its last CUT_MARGIN characters are dropped once redaction
// has seen them, wherever its replacements moved them. `security` marks text from an
// account-security email, even if the text itself doesn't say so.
export function redactText(
    text: string,
    options: { strict?: boolean; cut?: boolean; security?: boolean } = {},
): string {
    const shown = shownAt(text, options.cut);
    const security = options.security || options.strict || isAboutAccountSecurity(shown.text);
    const linked = replaceAt(
        shown.text,
        url,
        (link) => (isRecoveryLink(link, security ?? false) ? LINK_PLACEHOLDER : link),
        shown.at,
    );
    const out = options.strict
        ? replaceAt(linked.text, strictToken, () => CODE_PLACEHOLDER, linked.at)
        : redactCodes(linked.text, linked.at);
    // A longer digit run can look like a valid code when only its prefix is visible.
    if (options.cut && /\d/.test(out.text.charAt(out.at))) {
        while (out.at > 0 && /\d/.test(out.text.charAt(out.at - 1))) out.at--;
    }
    return cutAt(out);
}

/** The text with no invisible characters inside words, as redaction returns it, cut as it cuts. */
export function visible(text: string, cut = false): string {
    return cutAt(shownAt(text, cut));
}

function shownAt(text: string, cut = false) {
    return replaceAt(text, INVISIBLE, () => '', cut ? Math.max(0, text.length - CUT_MARGIN) : text.length);
}

// Without a split surrogate pair at the end.
function cutAt({ text, at }: { text: string; at: number }): string {
    return text.slice(0, at).replace(/[\uD800-\uDBFF]$/, '');
}

/** `text` cut to `length` characters, with CUT_MARGIN more for redaction to see before dropping them.
 * `wasCut`: the text was already cut, so its end is dropped all the same. */
export function excerpt(text: string, length: number, wasCut = false): { text: string; cut: boolean } {
    return wasCut || text.length > length
        ? { text: text.slice(0, length + CUT_MARGIN), cut: true }
        : { text, cut: false };
}

export function containsSensitive(text: string, options: { strict?: boolean } = {}): boolean {
    return redactText(text, options) !== visible(text);
}

// A search hit counts only if the query still matches once codes and links are hidden;
// otherwise an agent could rebuild a code digit by digit from which searches return results.
export function matchesQuery(redacted: string, query: string): boolean {
    const haystack = redacted.toLowerCase();
    return query
        .toLowerCase()
        .split(/\s+/)
        .filter(Boolean)
        .every((term) => haystack.includes(term));
}
