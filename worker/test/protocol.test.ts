import { describe, expect, it } from 'vitest';
import redaction from '../../fixtures/redaction.json';
import hubMessages from '../../fixtures/relay/hub-messages.json';
import macMessages from '../../fixtures/relay/mac-messages.json';
import { type HubMessage, macMessageSchema } from '../src/protocol';
import { CUT_MARGIN } from '../src/redact';
import { TOOLS } from '../src/tools';

it.each(['messages_send', 'messages_draft'])('%s requires exactly one destination', (name) => {
    const input = TOOLS.find((tool) => tool.name === name)?.input;
    const chat = { chat_id: 'existing', text: 'Hi' };
    expect(input?.safeParse(chat).success).toBe(true);
    expect(input?.safeParse({ ...chat, to: ['+15555550199'] }).success).toBe(false);
    expect(input?.safeParse({ text: 'Hi' }).success).toBe(false);
});

// The Mac's tests encode and decode the same fixtures, so the two sides can't drift apart.
describe('relay protocol fixtures', () => {
    it.each(macMessages)('accepts what the Mac sends: $type', (message) => {
        expect(macMessageSchema.parse(message)).toEqual(message);
    });

    it('covers every message the hub sends', () => {
        const types = new Set((hubMessages as HubMessage[]).map((m) => m.type));
        expect([...types].sort()).toEqual([
            'activity',
            'agent_removed',
            'agents',
            'approval',
            'approval_result',
            'calendars',
            'challenge',
            'cloud_check',
            'cloud_mail',
            'hidden',
            'key_added',
            'pairing_notice',
            'pairing_request',
            'ready',
            'request',
            'settings_applied',
        ]);
    });
});

it('cuts with the same margin as the Mac', () => {
    expect(CUT_MARGIN).toBe(redaction.cut_margin);
});
