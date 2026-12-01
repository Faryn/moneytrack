# ADR 0022: Push notifications for sharing

- Status: Implemented. Live delivery is enabled by deployment configuration.
- Date: 2026-11-17

## Decision

- Send optional visible notifications for new sharing invitations, new expenses shared with an accepted connection, and recorded repayments. Notify the other participant. Leave routine edits, private assignments, deletions, and email delivery to their existing flows.
- Register the app installation with an authenticated device session. Store the APNs environment and device token on the server. Renew the seven-day registration when the opted-in app obtains a token. Revoking the session or removing the registration cancels its queued notifications. Offline sign-out takes effect on the server when it receives revocation or the registration expires.
- Save notification jobs alongside the recipient change-feed event in the existing SQLite transaction. Preserve operation deduplication and send only after commit. One job per eligible device allows retries to affect just that device. Expire work after one day, bound retries, remove invalid registrations, and recheck access to pending invitations and new expenses before sending.
- Use English and German generic alert text and a record identifier. Opening an alert selects Shared and refreshes the signed-in ledger. Open an accepted expense or the person’s repayment history only if that ledger contains the item. Invitations open the Shared invitation list. Sync remains the source of financial data.

## Detailed previews

Devices capable of richer previews register a separate per-session key over HTTPS. The sender rechecks recipient access and encrypts the acting username and, for expenses and repayments, the exact EUR cents before including the preview in the APNs payload. The iOS notification service uses its dedicated shared Keychain group to decrypt and localize those details. This group contains only the preview key. Devices without a compatible registration or a readable preview receive the generic message. Sign-out and turning off Shared Alerts remove the local key.

This extends [ADR 0005](0005-shared-expenses-and-email-invitations.md), [ADR 0011](0011-record-only-settle-up.md), and [ADR 0018](0018-sharing-at-entry-and-once-per-person.md).

## Activation

1. Enable Push Notifications for the existing App ID and refresh signing profiles. Set `MONEYTRACK_PUSH_ENVIRONMENT` and `MONEYTRACK_PUSH_ENTITLEMENTS = Configuration/Push.entitlements` for the signed build. Use `development` for a development build and `production` for TestFlight. Check the entitlement of the distributed app.
2. Configure the matching Apple signing key, Key ID, Team ID, topic and environment in [private server settings](../../deploy/README.md#shared-push-notifications). Enable `MONEYTRACK_PUSH_REGISTRATION_ENABLED=true` to start both registration and delivery. Registration and the native push settings default to off.
3. The Phoenix sender uses HTTP/2, reuses a provider token for up to 50 minutes, and sends the original job ID and expiry. It retries Apple 5xx responses after 15 minutes. When Apple deactivates a device token, retire only the registration covered by its response.
4. Test on two physical devices and two accounts in TestFlight. Verify recipient-only delivery, tapping from a cold launch, permission denial, opt-out and sign-out. Review App Store Connect privacy answers for the device token and publish the updated privacy notices.

The notification service extension needs its own provisioning profile. Verify that the app and extension are signed for the same preview Keychain group, and open each updated app once to renew its registration before testing detailed previews.

Local tests exercise registration, job creation, signing, retries and cleanup with generated keys and a simulated APNs endpoint.

Apple references: [APNs registration](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns), [signing environments](https://developer.apple.com/documentation/bundleresources/entitlements/aps-environment), [response handling](https://developer.apple.com/documentation/usernotifications/handling-notification-responses-from-apns).
