# Doorman user guide

[Back to Doorman](../README.md) · [Privacy and security](../SECURITY.md)

## Choose where requests run

| | Through your Mac | Always on, through iCloud |
|---|---|---|
| Mail | Accounts in Apple Mail | iCloud Mail only |
| Calendar | Calendars available on the Mac | iCloud calendars only |
| Messages | Requires an awake Mac | Still requires an awake Mac |
| Mac asleep or offline | Local tools unavailable | Mail and calendar tools can work. Actions requiring approval still need your Mac. |

Both modes use Cloudflare. Always on replaces the Mac route for mail and calendars,
so other accounts on your Mac become unavailable to agents while it is on.
If the iCloud password is missing, mail and calendar requests stop. Reconnect
iCloud or explicitly disable **Always on** to use accounts on this Mac. Changing
routes cancels pending mail and calendar approvals.

## Connect an agent

<details>
<summary>See the setup screen</summary>

<img width="480" src="images/setup.png" alt="Create a Cloudflare token and paste it into Doorman.">

</details>

You'll need a Mac with macOS 26 or later and a Secure Enclave, a Cloudflare account,
and an agent that supports remote MCP. A dedicated Cloudflare account is best because
the deployment token can manage other Workers and KV data in that account.

1. Open the signed Doorman app. Choose **Open Cloudflare**, review the token permissions
   and create the token for one account. Paste it into Doorman and choose **Set Up**.
   If setup stops, check the failed step and confirm the token permissions before replacing it.
   Doorman deploys a Worker named `doorman`. A fresh setup requires an account without
   a Worker of that name. Manage an existing connector from the Mac that set it up.
   If an older build lost its setup credentials, use a separate account for a new
   connector. The old connector can still serve agents until you disable it.
2. Open Doorman from the menu bar. Turn off services you don't need. Allow the macOS
   permissions for those you use. Local Mail and Messages reads require Full Disk Access.
   Calendar uses calendar access. Automation lets Doorman ask Mail or Messages to act.
3. Choose **Add an agent** and follow the [instructions for your client](#choose-your-client).
   The browser pairing window closes after five minutes. Reject any unexpected request.
4. Ask the agent to run `status`. Confirm the services and access levels match the menu.
   Try a search for a harmless test message before enabling more access.

If a previously connected agent reports insufficient permissions after upgrading,
reconnect it with the `mcp` scope. For a text draft or send, specify exactly one
destination, either an existing conversation or a recipient address.

## Choose your client

We’ve tested Claude end to end. The other examples below describe compatible connection methods. Availability varies by client and account.

Use the address shown by **Add an agent**. It ends in `/mcp`. Your client handles the model, so you can switch models within a client as long as it still supports MCP tools. Even a locally running agent connects through your Cloudflare Worker.

### Browser sign-in

| Client | Where to add Doorman |
|---|---|
| [Claude](https://support.claude.com/en/articles/11176164-use-connectors-to-extend-claude-s-capabilities) | On desktop or web, open **Customize → Connectors → Add → Custom → Web**. Name it Doorman and paste the address. |
| [ChatGPT](https://developers.openai.com/api/docs/guides/custom-mcp-server) | If your account allows custom MCP apps, create one in developer mode. Enter the address and choose OAuth. |
| [Gemini](https://support.google.com/gemini/answer/17209137?hl=en) | On the web, add a custom connected app using the MCP address. Google restricts this feature by account and region. |

Connect, then select the number shown in the browser on your Mac. Finish the sign-in in your browser. Check the agent appears in Doorman before granting more access.

Local clients can also use browser sign-in if they return to HTTP on `localhost` or `127.0.0.1`. Doorman restricts hosted sign-in to [recognized callback URLs](../worker/src/authorize.ts).

### Server key

In **Add an agent → Agent on a server?**, name the client and choose **Create Key**. This also works for agents running locally. Use a separate key per client so you can disconnect one without affecting the others.

| Client | Where to put the URL and key |
|---|---|
| [Hermes Agent](https://hermes-agent.nousresearch.com/docs/user-guide/features/mcp) | Add a remote server under `mcp_servers` in `~/.hermes/config.yaml`. See the example below. |
| [Gemini CLI](https://geminicli.com/docs/tools/mcp-server/) | Set `httpUrl` and the `Authorization` header under `mcpServers` in the client configuration. |
| [Grok via the xAI API](https://docs.grok.com/developers/tools/remote-mcp) | Configure a remote MCP tool with the server URL and bearer authorization. This is an API integration. A Grok chat may not offer custom connectors. |

For Hermes, set `DOORMAN_URL` to the server URL and `DOORMAN_KEY` to just the key after `Bearer` in the agent’s private environment. Merge this entry into your existing configuration.

```yaml
mcp_servers:
  doorman:
    url: "${DOORMAN_URL}"
    headers:
      Authorization: "Bearer ${DOORMAN_KEY}"
```

Doorman shows each key once. Never paste a key into chat or commit it to Git. Anyone with the key can use your enabled tools until you disconnect it. After connecting, ask the agent to run `status` and compare the result with your Mac’s menu.

## Choosing access

**Calendar → Choose Calendars** starts with every available calendar selected,
including shared, subscribed and newly added calendars. Uncheck one to hide
its events from searches and direct lookups. With global Edit enabled, each
writable calendar can be limited to Read. A calendar you reselect starts at Read.
Global Off and Read always take precedence. The Mac and iCloud use different
calendar identifiers. Review the checklist when switching between them.

**Messages → Show Names** allows contact lookup with macOS Contacts permission.
At Read or higher, `messages_lookup_contact` returns names, phone numbers and
email addresses for up to ten matching contacts, including people with no chat.
Turning Messages off disables lookup.

Clients supporting interactive cards can show a text from `messages_draft`
in chat. Send requires Messages Send access and follows the Mac approval setting.
The one-use draft expires after a day or when Doorman quits. Clients without
cards still open Messages on the Mac.

In Mac mode, Doorman starts Mail in the background when a request needs to read,
compose or send email. Quitting Mail leaves it closed until needed again. It checks Sent
for a newly filed matching copy. An unconfirmed result can still mean the email
went out. Check Sent before retrying. The connector blocks identical draft
creation attempts by the same agent for 90 seconds, including after timeouts.
It keeps a bounded set of fingerprints and expiry times for this check.

<details>
<summary><strong>See the calendar picker</strong></summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/chooser-dark.png">
    <img width="340" src="images/chooser-light.png" alt="Calendar picker grouped by account with Work hidden, School limited to Read and Home set to Edit">
  </picture>
</p>

The main Calendar setting is the most access an agent can have. A locked calendar is read-only for your account. With Edit enabled, agents can create events and change events they added. Changes to your other events require approval by default. Recurring events and events with guests can’t be edited through Doorman.

</details>

## Optional iCloud access

Enable **Always on, through iCloud** and follow the prompts to create an app-specific
password. Enter that password and your iCloud email in Doorman. Keep your primary Apple
Account password out of Doorman. Your connector stores the app-specific password as a
Cloudflare secret. Turning the switch off keeps the password for reuse. Choose
**Remove Password** to remove it, and revoke it at Apple when you no longer need it.
Doorman requests removal of only the iCloud secret. If Cloudflare returns a server error,
it rechecks the connector and retries once if the password is still saved.
Doorman checks the connector after removal. If the password is still saved, **Try Again**
repeats removal. If Cloudflare didn’t answer, **Check Status** only checks the result.

After an interrupted upload, Doorman checks whether the connector saved the password.
If the connector repeatedly reports a missing account while Cloudflare holds the
password, Doorman refreshes the connector once without resubmitting the password.
**Check Again** retries verification. **Replace Password** lets you correct a rejected
sign-in. A timeout leaves the saved password in place. Restarting Doorman keeps your
access switch unchanged. You can choose **Remove Password** while cloud access is off.

## Stay in control

Open older drafts and drafts you edited yourself directly in Mail. Doorman checks
the saved draft before replacing or sending it. The Mac keeps verification records
for up to 48 recent drafts. After upgrading, search again for iCloud messages and
finish older drafts in Mail. Open redacted drafts in Mail to see and edit the original.
Download the whole message and its attachments before replying or forwarding.

Doorman checks each group member before texting and uses direct conversations
to identify previous recipients. If Messages is still syncing, try again after
all participants appear. Doorman makes one text send attempt. New conversations use iMessage. If delivery
is uncertain, check Messages or Mail’s Sent folder before trying again. A matching
Sent copy confirms the local send, but cannot prove delivery to the recipient.
If a connection drops after a request goes out, check the destination before
repeating it. Doorman rechecks an iCloud draft just before submission. Avoid
editing or sending it in another app at the same time, since the mail server
handles draft storage and sending separately. A missing Sent copy alone cannot
rule out delivery. Verify with the recipient before repeating an uncertain send.

If a draft save or calendar change is unconfirmed, check Drafts or Calendar
before repeating it. A lost reply can mean the change already took effect.
If Mail warns that a sent draft remains, avoid sending that draft again.

Changing time zones can cancel a pending calendar change. Request a fresh preview
in the new zone. If a partially downloaded email contains multiple attachments
with the same name, open the files directly in Mail.

- All connected agents share the access levels you choose. Keep approvals on if you enable
  sending. Read the full recipient list and content before approving.
- With Calendar editing on, agents can create events and change events they added without
  asking. Changes to your other events require approval by default. Events with guests
  and recurring events cannot be changed through Doorman. Search again for
  recurring events if you have an older series ID. Each occurrence now has its
  own ID on the Mac.
- Pause stops new local requests immediately. While a change is pending, the
  connector can still allow always-on access under the previous settings. **Disconnect** removes one agent. **Disconnect All** ends
  all sign-ins and server keys once the connector receives the request. Quitting the
  Mac app alone leaves always-on access running.
