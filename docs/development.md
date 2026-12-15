# Developing Doorman

## Build from source

Use Swift 6.2 or later with the macOS 26 SDK, Node 24 and pnpm 11.28.8. Run these commands from the repository root.

```sh
pnpm install --frozen-lockfile
pnpm --dir worker lint
pnpm --dir worker typecheck
pnpm --dir worker test
mac/test.sh
mac/bundle.sh
```

The bundle lands at `mac/.build/Doorman.app` with the Worker embedded. Building doesn’t deploy it.
The default ad hoc signature supports UI previews only. **To complete setup**, follow the
[Developer ID signing instructions](roadmap.md#signing-a-build-for-setup) before bundling.

## Explore the code

| Start here | What you’ll find |
|---|---|
| [Mac app](../mac/Sources/Doorman) | SwiftUI menu bar, onboarding and approval windows |
| [DoormanCore](../mac/Sources/DoormanCore) | Apple app integrations, permission checks and device signing |
| [Connector](../worker/src) | MCP server, pairing, iCloud access and approval routing |
| [Tool definitions](../worker/src/tools.ts) | Every operation an agent can request and its inputs |

For a change to permissions, test both the allowed and denied cases. Use synthetic fixtures in
[Swift tests](../mac/Tests/DoormanCoreTests) and [Worker tests](../worker/test). Keep tokens, private messages and real contact details out of bug reports.

Doorman is a personal project maintained on a best-effort basis. Issues and pull requests are welcome. Please [report security issues privately](../SECURITY.md#reporting-an-issue).
