# Releases

## Release checklist

1. Configure the release environment with a required reviewer. Set the repository variable
   `SPARKLE_PUBLIC_KEY` and the signing and notarization secrets named in the release workflow.
   Keep the signing keys out of the checkout.
2. Review the source, test results and release workflow before creating a version tag.
   The workflow publishes the notarized ZIP and signed update metadata as GitHub release assets.
3. For public GitHub hosting, leave `UPDATE_BASE_URL` unset. If using a separate HTTPS
   host, upload the ZIP to `<base>/<tag>/Doorman.zip`, verify the download, then publish
   the feed at `<base>/appcast.xml`. Preserve prior versioned downloads.
4. Verify the extracted app with Gatekeeper and test an automatic update from the previous
   signed version. Confirm that the installed app retained the existing permissions.

## First-run test

Use a separate Mac or fresh macOS account on Apple silicon with macOS 26 or later.
Use a dedicated Cloudflare account and test data. Record any step that needs help.

1. Download the approved ZIP, extract it, move Doorman to Applications and launch it.
   Stop if macOS warns that the developer or app cannot be verified.
2. Choose **Open Cloudflare** and review the permissions. Create the token and paste it
   directly into Doorman. Choose **Set Up**. Keep the token out of chat and screenshots.
3. Click the door in the menu bar. Disable services you don't want to share. Review
   **Choose Calendars** before pairing. All calendars start selected.
4. Choose **Add an agent**. Add the address as a custom connector in Claude and connect.
   Match the browser number on the Mac. Decline any unexpected request.
5. Ask Claude which services and permissions it sees. Verify that Read prevents edits.
   Create a test draft and confirm only one copy appears. Leave send approval enabled.
6. Optionally enable **Always on** with an app-specific password. Review the iCloud
   calendar selection separately. With the Mac asleep, verify a send requiring approval
   stays blocked. Wake the Mac, remove the password, then revoke it at Apple.
7. Relaunch Doorman and confirm the access levels persist. Disconnect the test agent
   and confirm it loses access. Report the step and exact error with private data removed.
