# Doorman security and privacy

## Who can see your data

The connector runs in your Cloudflare account. Requests and results pass through it
even when your Mac reads the data. The connector processes plaintext and applies
redaction before returning results. Your agent and its provider receive those results
and may retain them under their own policies. Disconnecting cannot recall data already
shared.

| Location | Data handled |
|---|---|
| Mac | Local mail, messages, calendars and optional contact names. The app uses the data protection Keychain for its Cloudflare token, connector URL, access settings, event ownership records, connector identity, draft identifiers and digests, and device key handle. |
| Cloudflare | Worker code, OAuth grants, server key hashes, settings, agent activity metadata, pending approvals and application state such as draft contents, thread identifiers and calendar records. Always-on mode also uses an iCloud app-specific password stored as a Worker secret. |
| Agent | Tool results, including requested message text, recipients, event details and any attachment data the tool returns. |

The Mac signs a challenge with a Secure Enclave key to connect to its Worker. The
Worker has the public key. Anyone able to change the Worker code controls a trusted
part of this system. Protect your Cloudflare account and the Mac that deploys to it.
Setup requests Workers Scripts edit, Workers KV Storage edit and Account Settings read.
These permissions extend beyond Doorman in the selected account.

## What approval protects

Check the requesting agent, recipients, attachments, dates and content. An approved
iCloud action must still belong to the current account and sign-in generation when
the connector checks it. Pending approvals expire after 24 hours. Doorman refuses late approvals.
The connector checks the deadline again before submitting an approved change.
A submission already in progress may finish after the deadline. Reconnecting preserves the original deadline. Changing redaction settings
can invalidate pending forwards. The connector schedules cleanup independently of reconnects and drops
pending content when access is revoked. Cleanup may run after the expiry time.
Draft and thread records can persist separately. iCloud message identifiers bind
to the account, mailbox and UID validity generation. Draft cards with hidden content
omit the editing identifier. Local text approvals recheck the chat participants
before dispatch. Changes made inside Messages during dispatch can still race that check.

Treat instructions inside emails, attachments, invitations and texts as untrusted.
Redaction looks for common codes and recovery links. It can miss unusual formats,
images, attachments or secrets written as ordinary text. It can also hide harmless
numbers. Limit read access even with redaction enabled. Disabling approval for a send
lets the agent send as you, including without any click on a draft card.

## If you suspect access you didn't authorize

1. Pause Doorman and choose **Disconnect All**. Check that the connector received the
   change. If the Mac cannot connect, disable the Worker in Cloudflare directly.
2. Revoke the app-specific password at Apple and the deployment token in Cloudflare.
   Revoking the deployment token alone leaves the deployed connector running.
3. Check sent mail, messages, calendar changes and connected clients. Remove any
   copied server keys. Review account sessions and secure affected accounts.
4. For permanent removal, delete the dedicated Worker and its associated storage
   after checking what you need to keep. Revoke macOS permissions and remove the
   app. Uninstalling the app does not remove cloud resources.

## Reporting an issue

Use private vulnerability reporting in the repository's Security tab when available.
If it is unavailable, ask the maintainer for a private channel without posting details.
Include the version and a minimal example using invented data. Omit account identifiers,
tokens, passwords, live links and personal messages.
