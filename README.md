<p align="center">
  <img src="docs/images/doorman.svg" width="100%" alt="Doorman — MCP for iCloud and macOS">
</p>

<p align="center">
  <strong>Connect your AI agents to Apple Mail, iMessage and Apple Calendar.</strong><br>
  Free. Open source. Self-hosted.
</p>

**iCloud Mail and Calendar work even when your Mac is closed.** Enable [Always on](docs/guide.md#optional-icloud-access) to ask your agent about your schedule from your phone or have it draft replies overnight. iMessage and approvals still need your Mac awake.

<p align="center">
  <a href="https://github.com/jjpetrisko/doorman/releases/latest/download/Doorman.zip"><strong>↓ Download Doorman for Mac</strong></a><br>
  <sub>Apple silicon · macOS 26 or later · Signed and notarized</sub>
</p>

## Why Doorman?

- **Easy setup.** The Mac app sets up your MCP server. No Terminal or coding required.
- **Your infrastructure.** The server runs in your own Cloudflare account. [See what’s shared](SECURITY.md).
- **Your rules.** Use the menu bar to choose what agents can read, draft, send or edit.
- **Your choice of agent.** Claude, ChatGPT, Gemini, Hermes, Grok via API and [other compatible MCP clients](docs/guide.md#choose-your-client).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/default-dark.png">
    <img width="320" alt="Doorman with Claude connected, Mail set to Draft, Messages and Calendar set to Read, and recent activity below" src="docs/images/default-light.png">
  </picture>
</p>

## Get started

1. **Connect Cloudflare.** Click **Open Cloudflare** in Doorman, review the permissions, create a token and paste it into the app.
2. **Choose access.** Select your apps and calendars. Sending and calendar editing start off.
3. **Add your agent.** Click **Add an agent** and follow the [instructions for your client](docs/guide.md#choose-your-client).

[User guide](docs/guide.md) · [Build from source](docs/development.md) · [GPLv3](LICENSE)
