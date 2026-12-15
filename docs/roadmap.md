# Roadmap

## Sign in with Cloudflare

Setup now asks the owner to create a scoped API token on a pre-filled Cloudflare page and
paste it into Doorman. Cloudflare's public OAuth clients would replace that with one Allow click.

- Register a public OAuth client (Authorization Code with PKCE, no secret) asking for the same
  permissions as the token page: Workers Scripts edit, Workers KV Storage edit, Account Settings read.
- Going public needs a domain verified by DNS TXT record and is permanent. Use a domain bought for
  the project, not a personal one.
- Confirm Cloudflare accepts a loopback redirect (`http://127.0.0.1:<port>`); if not, use an https
  page on the project domain that hands the code to the app.
- `CloudflareDeployer` takes any bearer token, so only how the token is obtained and refreshed changes.

## Distribution

The macOS app uses Developer ID signing, Apple notarization and Sparkle updates.
See the [release checklist](releases.md#release-checklist).

## Signing a build for setup

Doorman uses the macOS data protection Keychain. A build signed ad hoc can display the UI
but cannot store credentials or complete setup. For a working build, register the macOS app
ID `io.github.jjpetrisko.doorman` (or use your own bundle ID in `mac/Resources/Info.plist`).
Use an explicit macOS profile for that ID and the same team as the signing certificate.
Set `SIGN_IDENTITY` to the certificate name and `DOORMAN_PROFILE` to the profile path before
running `mac/bundle.sh`. For release signing, store the base64-encoded Developer ID profile
in the repository secret `DEVELOPER_ID_PROFILE`. Keep the profile outside the checkout.

Pre-release builds used the login Keychain. Run setup again after changing to the signed
build. Doorman intentionally ignores old items. Revoke the previous Cloudflare token,
remove obsolete credentials manually, and verify connected agents and permissions before use.
