// Builds the plain-text emails cloud mail saves and sends (RFC 5322, MIME), with CRLF endings.

export type Attachment = { name: string; type: string; data: Uint8Array };

export type Email = {
    from: { name: string; address: string };
    to: string[];
    cc: string[];
    subject: string;
    body: string;
    messageId: string;
    date: Date;
    inReplyTo?: string;
    references?: string;
    attachments: Attachment[];
};

const encoder = new TextEncoder();
const isAscii = (text: string) => /^[\x20-\x7e]*$/.test(text);

function base64(bytes: Uint8Array): string {
    let binary = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
        binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    }
    return btoa(binary);
}

// Encoded words of at most 45 UTF-8 bytes each, never splitting a character, so each stays
// within the 75-character limit of RFC 2047.
export function encodedWords(text: string): string {
    // Literal encoded-word syntax must survive a recipient's MIME decoding unchanged.
    if (isAscii(text) && !text.includes('=?') && text === text.trim()) return text;
    const words: string[] = [];
    let chunk = '';
    for (const char of text) {
        if (encoder.encode(chunk + char).length > 45) {
            words.push(chunk);
            chunk = '';
        }
        chunk += char;
    }
    if (chunk) words.push(chunk);
    return words.map((word) => `=?UTF-8?B?${base64(encoder.encode(word))}?=`).join('\r\n ');
}

// Quoted-printable (RFC 2045 6.7) of UTF-8 text, lines at most 76 characters.
export function quotedPrintable(text: string): string {
    const lines = text.replace(/\r\n?/g, '\n').split('\n');
    return lines
        .map((line) => {
            const bytes = encoder.encode(line);
            let out = '';
            let length = 0;
            bytes.forEach((byte, index) => {
                const last = index === bytes.length - 1;
                const plain =
                    (byte >= 33 && byte <= 126 && byte !== 61) || ((byte === 32 || byte === 9) && !last);
                const piece = plain
                    ? String.fromCharCode(byte)
                    : `=${byte.toString(16).toUpperCase().padStart(2, '0')}`;
                if (length + piece.length > 75) {
                    out += '=\r\n';
                    length = 0;
                }
                out += piece;
                length += piece.length;
            });
            return out;
        })
        .join('\r\n');
}

function wrapped(text: string): string {
    return text.replace(/.{1,76}/g, '$&\r\n');
}

function address(name: string, mailbox: string): string {
    if (!name) return mailbox;
    const display = isAscii(name) ? `"${name.replace(/["\\]/g, '\\$&')}"` : encodedWords(name);
    return `${display} <${mailbox}>`;
}

function date(when: Date): string {
    const days = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    const pad = (n: number) => String(n).padStart(2, '0');
    return `${days[when.getUTCDay()]}, ${when.getUTCDate()} ${months[when.getUTCMonth()]} ${when.getUTCFullYear()} ${pad(when.getUTCHours())}:${pad(when.getUTCMinutes())}:${pad(when.getUTCSeconds())} +0000`;
}

// An attachment's filename: plain if ASCII, else RFC 2231, as Mail itself writes it.
function filename(name: string): string {
    if (name.includes('=?') || /[\p{Cc}]/u.test(name))
        throw new Error('Rename the attachment in Mail before forwarding.');
    const value = filenameParameter(name);
    if (value.length + 'Content-Disposition: attachment; '.length > 998)
        throw new Error('Shorten the attachment name in Mail before forwarding.');
    return value;
}

function filenameParameter(name: string): string {
    if (isAscii(name) && !/["\\]/.test(name)) return `filename="${name}"`;
    const encoded = Array.from(encoder.encode(name), (b) =>
        /[A-Za-z0-9._-]/.test(String.fromCharCode(b))
            ? String.fromCharCode(b)
            : `%${b.toString(16).toUpperCase().padStart(2, '0')}`,
    ).join('');
    return `filename*=UTF-8''${encoded}`;
}

// Only well-formed message ids from an email someone else wrote, so none can break a header.
function messageIds(value: string | undefined): string {
    const ids = (value ?? '').split(/\s+/).filter((id) => /^<[\x21-\x3b\x3d\x3f-\x7e]{1,250}>$/.test(id));
    // The first reference identifies the thread, even when older replies have to be dropped.
    if (ids.length > 20) ids.splice(1, ids.length - 20);
    return ids.join(' ');
}

function foldedHeader(name: string, values: string[], separator: string): string {
    let line = `${name}:`;
    const lines: string[] = [];
    for (const [index, value] of values.entries()) {
        const next = ` ${value}${index === values.length - 1 ? '' : separator}`;
        if (line.length + next.length > 78 && index > 0) {
            lines.push(line);
            line = '';
        }
        line += next;
        if (encoder.encode(line).length > 998) throw new Error('Email header is too long.');
    }
    return [...lines, line].join('\r\n');
}

export function sentCopy(message: string, bcc: string[]): string {
    return bcc.length ? `${foldedHeader('Bcc', bcc, ',')}\r\n${message}` : message;
}

export function compose(email: Email): string {
    const headers = [
        `Date: ${date(email.date)}`,
        `From: ${address(email.from.name, email.from.address)}`,
        foldedHeader('To', email.to, ','),
        ...(email.cc.length ? [foldedHeader('Cc', email.cc, ',')] : []),
        `Subject: ${encodedWords(email.subject.replace(/[\r\n]/g, ' '))}`,
        `Message-ID: ${email.messageId}`,
        ...(messageIds(email.inReplyTo) ? [`In-Reply-To: ${messageIds(email.inReplyTo)}`] : []),
        ...(messageIds(email.references)
            ? [foldedHeader('References', messageIds(email.references).split(' '), '')]
            : []),
        'MIME-Version: 1.0',
    ];
    const text = [
        'Content-Type: text/plain; charset=utf-8',
        'Content-Transfer-Encoding: quoted-printable',
        '',
        quotedPrintable(email.body),
    ];
    if (!email.attachments.length) return [...headers, ...text, ''].join('\r\n');
    const boundary = `doorman-${crypto.randomUUID()}`;
    const parts = email.attachments.map((attachment) =>
        [
            `--${boundary}`,
            `Content-Type: ${attachment.type.replace(/[^\w.+/-]/g, '') || 'application/octet-stream'}`,
            'Content-Transfer-Encoding: base64',
            `Content-Disposition: attachment; ${filename(attachment.name)}`,
            '',
            wrapped(base64(attachment.data)),
        ].join('\r\n'),
    );
    return [
        ...headers,
        `Content-Type: multipart/mixed; boundary="${boundary}"`,
        '',
        `--${boundary}`,
        ...text,
        ...parts,
        `--${boundary}--`,
        '',
    ].join('\r\n');
}
