import { z } from 'zod';
import type { CalendarLevel, MailLevel, Settings } from './protocol';

const limit = z.number().int().min(1).max(20).default(20).describe('Results per page, at most 20.');
const cursor = z.string().optional().describe('Pass the previous page’s next_cursor.');
const date = z.iso.date().describe('YYYY-MM-DD');
const address = z.email();
// A local time in the owner's time zone, or a date for all-day events; an offset or Z is kept.
const when = z
    .string()
    .regex(/^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2})?(Z|[+-]\d{2}:\d{2})?)?$/)
    .describe('YYYY-MM-DDTHH:MM in the owner’s time zone, or YYYY-MM-DD for all-day events.');
const eventFields = {
    title: z.string().min(1).max(500),
    start: when,
    end: when.describe('For all-day events, the last day.'),
    all_day: z.boolean(),
    location: z.string().max(500),
    notes: z.string().max(10_000),
};
// At least seven digits past any leading zeros, so short codes (business numbers) never match.
const phone = z
    .string()
    .max(32)
    .regex(/^[+\d\s().-]+$/)
    .refine(
        (n) => /^\d{7,15}$/.test(n.replace(/\D/g, '').replace(/^0+/, '')),
        'Short codes can’t be texted.',
    );
const textInput = z
    .object({
        chat_id: z.string().min(1).max(200).optional().describe('A conversation from messages_list_chats.'),
        to: z
            .array(z.union([address, phone]))
            .length(1)
            .optional()
            .describe('Or one phone number or email address, for someone not in a conversation yet.'),
        text: z.string().min(1).max(2_000),
    })
    .refine((input) => (input.chat_id !== undefined) !== (input.to !== undefined), {
        message: 'Choose exactly one destination: chat_id or to.',
    });

export type ToolSpec = {
    name: string;
    // The app it works in; `any` for one that serves them all. Mail when unset.
    app?: 'messages' | 'calendar' | 'any';
    level: MailLevel | CalendarLevel | 'always';
    description: string;
    input: z.ZodObject;
    readOnly: boolean;
    destructive?: boolean;
    // Its result shows the email card, in apps that show MCP Apps.
    card?: boolean;
    // Only the email card calls it; agents aren't shown it.
    cardOnly?: boolean;
};

// Mac operations share these names. Every tool is always listed: agents keep the list they first
// fetched, so one that appeared only after a settings change would never reach them. What the owner
// hasn't allowed is refused when called, here and again on the Mac.
export const TOOLS: ToolSpec[] = [
    {
        name: 'status',
        level: 'always',
        description: 'Whether the owner’s Mac is online and what this connector is allowed to do.',
        input: z.object({}),
        readOnly: true,
    },
    {
        name: 'mail_list_folders',
        level: 'read',
        description:
            'List mail folders with their roles (inbox, sent, drafts, trash, junk) and message counts.',
        input: z.object({}),
        readOnly: true,
    },
    {
        name: 'mail_search',
        level: 'read',
        description:
            'Search mail, newest first. Each result has headers, a short snippet, an id for mail_read and, when available, a thread_id for mail_read_thread.',
        input: z.object({
            query: z
                .string()
                .max(200)
                .optional()
                .describe('Words that must all appear in the subject, sender or body.'),
            folder: z.string().max(20).optional().describe('A folder id from mail_list_folders.'),
            from: z.string().max(200).optional(),
            to: z.string().max(200).optional(),
            since: date.optional(),
            before: date.optional(),
            unread: z.boolean().optional(),
            limit,
            cursor,
        }),
        readOnly: true,
    },
    {
        name: 'mail_read',
        level: 'read',
        description: 'Read one message: headers, plain-text body and attachment names.',
        input: z.object({ id: z.string().max(64).describe('The id from mail_search.') }),
        readOnly: true,
    },
    {
        name: 'mail_get_attachment',
        level: 'read',
        description:
            'Get one attachment of a message, by its position in mail_read’s attachments list: text files as text, other files (PDFs, images, documents) as the file itself, up to 10 MB. When redaction is on, Doorman blocks attachments if it detects account-security content in the email.',
        input: z.object({
            id: z.string().max(64).describe('The id from mail_search.'),
            index: z.number().int().min(0).max(199).describe('0 for the first attachment.'),
        }),
        readOnly: true,
    },
    {
        name: 'mail_read_thread',
        level: 'read',
        description:
            'Read a conversation, oldest first: up to its 25 most recent messages, each as mail_read returns it.',
        input: z.object({
            thread_id: z.string().max(20).describe('The thread_id from mail_search or mail_read.'),
        }),
        readOnly: true,
    },
    {
        name: 'mail_create_draft',
        level: 'draft',
        description:
            'Save a plain-text draft in the owner’s Drafts folder. The owner reviews and sends it themselves, from Mail or, if they allow sending, with Send on the draft shown in the chat. In apps that show cards, the result is shown as Doorman’s email card, which can edit and send it: never show the draft again in another email viewer.',
        input: z.object({
            to: z.array(address).max(50),
            cc: z.array(address).max(50).default([]),
            subject: z.string().max(500),
            body: z.string().max(100_000),
            in_reply_to: z.string().max(64).optional().describe('Message id this draft replies to.'),
        }),
        readOnly: false,
        card: true,
    },
    {
        name: 'mail_update_draft',
        destructive: true,
        level: 'draft',
        description: 'Replace a draft this connector created. Drafts the owner wrote can’t be changed.',
        input: z.object({
            draft_id: z.string(),
            to: z.array(address).max(50),
            cc: z.array(address).max(50).default([]),
            subject: z.string().max(500),
            body: z.string().max(100_000),
        }),
        readOnly: false,
        card: true,
    },
    {
        name: 'mail_send_draft',
        level: 'send',
        description:
            'For the draft card’s Send button. Requires the owner to allow sending without Mac approval.',
        input: z.object({ draft_id: z.string().max(20), token: z.string().max(64) }),
        readOnly: false,
        destructive: true,
        cardOnly: true,
    },
    {
        name: 'mail_send',
        level: 'send',
        description:
            'Send a plain-text email, reply or forward. Unless the owner lets agents send without asking, nothing is sent until they approve this exact email on their Mac, and the call returns an approval_id to check with approval_status; otherwise it sends at once. When redaction is on, Doorman blocks forwarding if it detects account-security content.',
        input: z.object({
            to: z.array(address).min(1).max(50),
            cc: z.array(address).max(50).default([]),
            bcc: z.array(address).max(50).default([]),
            subject: z.string().max(500),
            body: z.string().max(100_000),
            in_reply_to: z.string().max(64).optional().describe('Message id to reply to.'),
            forward_of: z
                .string()
                .max(64)
                .optional()
                .describe('Message id to forward, with its attachments; the body goes above it.'),
        }),
        readOnly: false,
        destructive: true,
    },
    {
        name: 'approval_status',
        app: 'any',
        level: 'send',
        description:
            'Check whether the owner approved, denied or hasn’t yet answered a request from mail_send, messages_send, calendar_update_event or calendar_delete_event. Sent means it was done.',
        input: z.object({ approval_id: z.string() }),
        readOnly: true,
    },
    {
        name: 'messages_lookup_contact',
        app: 'messages',
        level: 'read',
        description:
            'Find contacts on the Mac by name, including phone numbers and email addresses even without a chat. Ask the owner to choose if there are several possible destinations.',
        input: z.object({ name: z.string().trim().min(2).max(100) }),
        readOnly: true,
    },
    {
        name: 'messages_list_chats',
        app: 'messages',
        level: 'read',
        description: 'List recent Messages conversations with participants and last activity.',
        input: z.object({ limit, cursor }),
        readOnly: true,
    },
    {
        name: 'messages_read_chat',
        app: 'messages',
        level: 'read',
        description: 'Read messages in one conversation, newest first.',
        input: z.object({
            chat_id: z.string(),
            since: date.optional(),
            before: date.optional(),
            limit,
            cursor,
        }),
        readOnly: true,
    },
    {
        name: 'messages_search',
        app: 'messages',
        level: 'read',
        description: 'Search Messages for words across conversations.',
        input: z.object({
            query: z.string().min(1).max(200),
            since: date.optional(),
            before: date.optional(),
            limit,
            cursor,
        }),
        readOnly: true,
    },
    {
        name: 'messages_draft',
        app: 'messages',
        level: 'draft',
        description:
            'Draft a text in a chat card where supported, otherwise open Messages on the Mac. The card can send only with Send access and still honors Mac approval. Use this whenever the owner wants a text drafted, rather than only showing the text in the chat. Give chat_id or to.',
        input: textInput,
        readOnly: false,
        card: true,
    },
    {
        name: 'messages_send_draft',
        app: 'messages',
        level: 'send',
        description: 'Send the exact text shown on this card, subject to the Mac approval setting.',
        input: z.object({ draft_id: z.uuid(), token: z.string().max(64) }),
        readOnly: false,
        destructive: true,
        cardOnly: true,
    },
    {
        name: 'messages_send',
        app: 'messages',
        level: 'send',
        description:
            'Send a text as the owner. Give chat_id or to. Unless the owner lets agents send without asking, nothing is sent until they approve this exact text on their Mac, and the call returns an approval_id to check with approval_status; otherwise it sends at once. Short codes can’t be texted.',
        input: textInput,
        readOnly: false,
        destructive: true,
    },
    {
        name: 'calendar_list_calendars',
        app: 'calendar',
        level: 'read',
        description: 'List calendars with their ids, accounts and whether events can be added to them.',
        input: z.object({}),
        readOnly: true,
    },
    {
        name: 'calendar_search_events',
        app: 'calendar',
        level: 'read',
        description:
            'List events from one date up to another, earliest first, each repeat of a repeating event on its own, in the owner’s time zone. Use it to find events or free time.',
        input: z.object({
            since: date,
            before: date.describe('YYYY-MM-DD, not included; at most a year after since.'),
            calendar_id: z.string().max(200).optional(),
            limit: z.number().int().min(1).max(50).default(50).describe('Results per page, at most 50.'),
            cursor,
        }),
        readOnly: true,
    },
    {
        name: 'calendar_read_event',
        app: 'calendar',
        level: 'read',
        description:
            'Read one event: time, place, notes, guests, whether it repeats and whether it can be changed.',
        input: z.object({ event_id: z.string().max(512).describe('The id from calendar_search_events.') }),
        readOnly: true,
    },
    {
        name: 'calendar_create_event',
        app: 'calendar',
        level: 'edit',
        description:
            'Add an event to the owner’s calendar. Agents can’t invite guests. Without calendar_id it goes in the owner’s default calendar; through iCloud, give calendar_id if the owner has more than one.',
        input: z.object({
            calendar_id: z.string().max(200).optional(),
            ...eventFields,
            all_day: eventFields.all_day.default(false),
            location: eventFields.location.optional(),
            notes: eventFields.notes.optional(),
        }),
        readOnly: false,
    },
    {
        name: 'calendar_update_event',
        destructive: true,
        app: 'calendar',
        level: 'edit',
        description:
            'Change an event; fields left out stay as they are. Events agents added change at once. Unless the owner lets agents change their events without asking, the owner’s own events wait for their approval on their Mac, and the call returns an approval_id to check with approval_status. Events with guests and repeating events can’t be changed.',
        input: z.object({
            event_id: z.string().max(512),
            ...Object.fromEntries(Object.entries(eventFields).map(([k, v]) => [k, v.optional()])),
        }),
        readOnly: false,
    },
    {
        name: 'calendar_delete_event',
        app: 'calendar',
        level: 'edit',
        description:
            'Delete an event. Events agents added are deleted at once; the owner’s own events wait for their approval as calendar_update_event describes. Events with guests and repeating events can’t be deleted.',
        input: z.object({ event_id: z.string().max(512) }),
        readOnly: false,
        destructive: true,
    },
];

const RANK: Record<MailLevel | CalendarLevel, number> = { read: 0, draft: 1, edit: 1, send: 2 };
const APPS = { mail: 'Mail', messages: 'Messages', calendar: 'Calendar' } as const;
type App = keyof typeof APPS;

// Why the owner's settings refuse a tool, in words an agent can pass on; null if allowed.
const DRAFT_NEEDS_MAIL =
    'Doorman asks the owner before emails are sent, so this draft can’t be sent from here. It’s in Drafts in Mail.';

export function refusal(tool: ToolSpec, settings: Settings): string | null {
    if (tool.level === 'always') return null;
    if (settings.paused) return 'The owner paused Doorman on their Mac.';
    // The card's Send click can't be told apart from its agent's own call, so it isn't approval.
    if (tool.name === 'mail_send_draft' && settings.mailApproval) return DRAFT_NEEDS_MAIL;
    const level = tool.level;
    if (tool.app === 'any') {
        // Approvals: allowed wherever something can wait for one.
        const reasons = [
            appRefusal('mail', 'send', settings),
            appRefusal('messages', 'send', settings),
            appRefusal('calendar', 'edit', settings),
        ];
        return reasons.includes(null) ? null : (reasons[0] ?? null);
    }
    return appRefusal(tool.app ?? 'mail', level, settings);
}

function appRefusal(app: App, level: MailLevel | CalendarLevel, settings: Settings): string | null {
    const [on, allowed] =
        app === 'mail'
            ? [settings.mail, settings.mailLevel]
            : app === 'messages'
              ? [settings.messages, settings.messagesLevel]
              : [settings.calendar, settings.calendarLevel];
    if (!on) return `The owner turned off ${APPS[app]} in Doorman on their Mac.`;
    if (RANK[level] <= RANK[allowed]) return null;
    const choice = level.charAt(0).toUpperCase() + level.slice(1);
    return `The owner hasn't allowed this. They can choose ${choice} for ${APPS[app]} in Doorman on their Mac, then ask again.`;
}
