import { z } from 'zod';

export const MAIL_LEVELS = ['read', 'draft', 'send'] as const;
export type MailLevel = (typeof MAIL_LEVELS)[number];
export const CALENDAR_LEVELS = ['read', 'edit'] as const;
export type CalendarLevel = (typeof CALENDAR_LEVELS)[number];

export const PROTOCOL_VERSION = 1;

export const settingsSchema = z.object({
    mail: z.boolean(),
    mailLevel: z.enum(MAIL_LEVELS),
    messages: z.boolean(),
    messagesLevel: z.enum(MAIL_LEVELS).default('read'),
    calendar: z.boolean().default(true),
    calendarRules: z.record(z.string(), z.enum(['off', 'read'])).optional(),
    calendarLevel: z.enum(CALENDAR_LEVELS).default('read'),
    redaction: z.boolean(),
    // Off: an agent's mail_send, or messages_send, sends at once, with nothing to approve on the Mac.
    mailApproval: z.boolean().default(true),
    messagesApproval: z.boolean().default(true),
    // Off: an agent changes or deletes the owner's own events at once, with nothing to approve.
    calendarApproval: z.boolean().default(true),
    // The owner's time zone, which event times are read and written in.
    timeZone: z.string().max(64).default('UTC'),
    // Paused on the Mac: nothing runs, including mail the connector reaches through iCloud.
    paused: z.boolean().default(false),
    // Mail and calendars go through iCloud from the connector, using the password it holds, not the Mac.
    cloudMail: z.boolean().default(false),
});
export type Settings = z.infer<typeof settingsSchema>;

export const DEFAULT_SETTINGS: Settings = {
    mail: true,
    mailLevel: 'draft',
    messages: true,
    messagesLevel: 'read',
    calendar: true,
    calendarLevel: 'read',
    redaction: true,
    mailApproval: true,
    messagesApproval: true,
    calendarApproval: true,
    timeZone: 'UTC',
    paused: false,
    cloudMail: false,
};

// Messages the Mac sends. Anything that fails these schemas is dropped.
export const macMessageSchema = z.discriminatedUnion('type', [
    z.object({ type: z.literal('auth'), version: z.literal(PROTOCOL_VERSION), signature: z.string() }),
    z.object({
        type: z.literal('settings'),
        settings: settingsSchema,
        scopedCalendar: z.literal(true).optional(),
        revision: z.number().int().nonnegative().optional(),
        resume: z.array(z.string().max(40)).optional(),
    }),
    z.object({
        type: z.literal('response'),
        id: z.string(),
        ok: z.boolean(),
        result: z.unknown().optional(),
        error: z.string().max(500).optional(),
    }),
    z.object({ type: z.literal('open_pairing') }),
    z.object({ type: z.literal('pairing_decision'), id: z.string(), code: z.number().int().nullable() }),
    z.object({ type: z.literal('sign_out_everything') }),
    // A server agent's access key, sent only as its SHA-256 hash.
    z.object({
        type: z.literal('add_key'),
        id: z.uuid(),
        name: z.string().min(1).max(60),
        hash: z.string().regex(/^[\w-]{43}$/),
    }),
    // Ends an agent's access: a signed-in agent's grants, or a server agent's key.
    z.object({ type: z.literal('remove_agent'), id: z.uuid() }),
    // Asks the Worker to sign in to iCloud with the cloud mail password the app just stored.
    z.object({ type: z.literal('list_calendars'), id: z.uuid() }),
    z.object({ type: z.literal('check_cloud_mail') }),
    // The owner's answer to a cloud mail email waiting for approval.
    z.object({ type: z.literal('approval_decision'), id: z.string().max(40), send: z.boolean() }),
]);
export type MacMessage = z.infer<typeof macMessageSchema>;

export type PairingRequest = {
    id: string;
    clientName: string;
    clientDomain: string | null;
    redirectHost: string;
    loopback: boolean;
    codes: number[];
};

// Messages the Worker sends to the Mac.
export type HubMessage =
    | { type: 'challenge'; nonce: string }
    | { type: 'ready'; cloudPasswordPresent: boolean }
    | { type: 'agent_removed'; id: string }
    | { type: 'settings_applied'; revision: number }
    | { type: 'request'; id: string; op: string; args: unknown; agent: string; agentId: string }
    | ({ type: 'pairing_request' } & PairingRequest)
    | { type: 'pairing_notice'; notice: 'someone_else_tried' | 'expired' | 'approved' | 'denied' }
    | { type: 'key_added'; id: string }
    | { type: 'agents'; agents: AgentSummary[] }
    | { type: 'hidden'; agent: string }
    // The iCloud address the connector holds (null: none), and why it couldn't sign in.
    | {
          type: 'calendars';
          id: string;
          calendars: { id: string; title: string; account: string; writable: boolean }[] | null;
      }
    | {
          type: 'cloud_check';
          phase: 'incoming' | 'outgoing' | 'absent' | 'malformed' | 'incomplete' | 'decoded';
      }
    | { type: 'cloud_mail'; address: string | null; error?: string; attempt?: string }
    | ({ type: 'approval'; expiresAt: number; id: string; agent: string; agentId: string } & (
          | { email: ApprovalEmail }
          | { event: ApprovalEvent }
      ))
    // An agent used mail or a calendar through iCloud; `mail_send` here went out without asking.
    | { type: 'activity'; op: string; agent: string }
    | {
          type: 'approval_result';
          id: string;
          status: 'sent' | 'denied' | 'failed' | 'expired' | 'unconfirmed';
          message?: string;
      };

// A cloud mail email exactly as it would go out, for the owner to approve on the Mac.
export type ApprovalEmail = {
    from: string;
    to: string[];
    cc: string[];
    bcc: string[];
    subject: string;
    content: string;
    attachments: string[];
    context: string | null;
    new_recipients: string[];
};

// A change to one of the owner's events through iCloud, for them to approve on the Mac. Times are
// instants with the owner's offset; an all-day event ends at the start of the day after its last.
export type ApprovalEvent = { before: ShownEvent; after: ShownEvent | null };
export type ShownEvent = {
    title: string;
    calendar: string;
    start: string;
    end: string;
    all_day: boolean;
    location?: string;
    notes?: string;
};

// An agent with access, as the Mac lists it. `detail` is a signed-in agent's verified domain.
export type AgentSummary = {
    id: string;
    name: string;
    kind: 'signin' | 'key';
    detail: string | null;
    created: number;
    lastActive: number | null;
};

// Who a request comes from: a signed-in agent's grant, or a server agent's key.
export type Agent = { id: string; name: string };
