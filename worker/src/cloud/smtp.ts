import { connect } from 'cloudflare:sockets';

// iCloud accepts mail for sending only on 587, upgraded to TLS with STARTTLS before signing in.
const HOST = 'smtp.mail.me.com';
const PORT = 587;
const TIMEOUT_MS = 30_000;

export type Account = { address: string; password: string };

// A socket as the client sees it, so tests can play the server.
export interface Connection {
    readable: ReadableStream<Uint8Array>;
    writable: WritableStream<Uint8Array>;
    startTls(): Connection;
    close(): Promise<void>;
}

export class SmtpError extends Error {}
export class Unconfirmed extends SmtpError {}
class Rejected extends SmtpError {}

function open(): Connection {
    return connect(
        { hostname: HOST, port: PORT },
        { secureTransport: 'starttls', allowHalfOpen: false },
    ) as unknown as Connection;
}

class Session {
    private reader: ReadableStreamDefaultReader<Uint8Array>;
    private writer: WritableStreamDefaultWriter<Uint8Array>;
    private buffer = '';
    private readonly decoder = new TextDecoder();
    private readonly encoder = new TextEncoder();

    constructor(private connection: Connection) {
        this.reader = connection.readable.getReader();
        this.writer = connection.writable.getWriter();
    }

    async upgrade(): Promise<void> {
        this.reader.releaseLock();
        this.writer.releaseLock();
        this.connection = this.connection.startTls();
        this.reader = this.connection.readable.getReader();
        this.writer = this.connection.writable.getWriter();
        this.buffer = '';
    }

    async write(text: string | Uint8Array): Promise<void> {
        await this.writer.write(typeof text === 'string' ? this.encoder.encode(text) : text);
    }

    private async line(): Promise<string> {
        for (;;) {
            const end = this.buffer.indexOf('\r\n');
            if (end >= 0) {
                const line = this.buffer.slice(0, end);
                this.buffer = this.buffer.slice(end + 2);
                return line;
            }
            const { value, done } = await this.reader.read();
            if (done) throw new SmtpError('The mail server closed the connection.');
            this.buffer += this.decoder.decode(value, { stream: true });
        }
    }

    // A reply's code, after reading every line of it ("250-..." continues, "250 ..." ends).
    async reply(expected: number): Promise<number> {
        let continued: number | undefined;
        for (;;) {
            const line = await this.line();
            const code = Number(line.slice(0, 3));
            if (!/^[2-5][0-5]\d(?:[ -]|$)/.test(line) || (continued !== undefined && code !== continued))
                throw new SmtpError('Invalid mail server response.');
            if (line[3] === '-') {
                continued = code;
                continue;
            }
            if (code >= 400) {
                throw new Rejected(
                    code === 535 ? 'iCloud refused the password.' : `iCloud answered ${code}.`,
                );
            }
            if (Math.floor(code / 100) !== Math.floor(expected / 100))
                throw new SmtpError('Unexpected mail server response.');
            return code;
        }
    }

    async command(text: string, expected: number): Promise<void> {
        await this.write(`${text}\r\n`);
        await this.reply(expected);
    }

    async close(): Promise<void> {
        await this.connection.close().catch(() => {});
    }
}

async function login(account: Account, smtp: Session): Promise<void> {
    await smtp.reply(220);
    await smtp.command('EHLO doorman', 250);
    await smtp.command('STARTTLS', 220);
    await smtp.upgrade();
    await smtp.command('EHLO doorman', 250);
    const credentials = btoa(
        String.fromCharCode(...new TextEncoder().encode(`\0${account.address}\0${account.password}`)),
    );
    await smtp.command(`AUTH PLAIN ${credentials}`, 235);
}

async function timed(work: Promise<void>, smtp: Session): Promise<void> {
    let timer = 0;
    const timeout = new Promise<never>((_, reject) => {
        timer = setTimeout(() => {
            reject(new SmtpError('iCloud took too long to answer.'));
        }, TIMEOUT_MS);
    });
    try {
        return await Promise.race([work, timeout]);
    } finally {
        clearTimeout(timer);
        void smtp.close();
    }
}

// Signs in and out without sending, to check the address and password.
export async function verify(account: Account, connection: Connection = open()): Promise<void> {
    const smtp = new Session(connection);
    await timed(login(account, smtp), smtp);
}

// Lines starting with "." get another, so none ends the message early (RFC 5321 4.5.2).
export function dotStuffed(message: string): string {
    return message.replace(/(^|\r\n)\./g, '$1..');
}

// `message` is a complete RFC 5322 message with CRLF line endings, as `compose` builds it.
export async function send(
    account: Account,
    recipients: string[],
    message: string,
    connection: Connection = open(),
    beforeSubmit?: () => Promise<void>,
): Promise<void> {
    const smtp = new Session(connection);
    let submitting = false;
    const work = (async () => {
        await login(account, smtp);
        await smtp.command(`MAIL FROM:<${account.address}>`, 250);
        for (const recipient of recipients) await smtp.command(`RCPT TO:<${recipient}>`, 250);
        await smtp.command('DATA', 354);
        const body = dotStuffed(message);
        await beforeSubmit?.();
        submitting = true;
        await smtp.write(`${body}${body.endsWith('\r\n') ? '' : '\r\n'}.\r\n`);
        // This reply commits delivery. Waiting for QUIT could turn success into a retry.
        await smtp.reply(250);
    })();
    try {
        await timed(work, smtp);
    } catch (error) {
        if (submitting && !(error instanceof Rejected)) {
            throw new Unconfirmed(
                'Delivery is uncertain. Check whether the email arrived before sending again.',
            );
        }
        throw error;
    }
}
