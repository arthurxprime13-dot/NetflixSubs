# NXExpiry device tests

A result is recorded only when it was reported from the phone.

**Status:** ✅ passed · ❌ failed · ⏳ not reported yet

## Reminder version (add-on `e811a98`, made 2026-12-09)

| App | File |
| --- | --- |
| Netflix | `Netflix_26.7.0_NXSubs_LATEST_2026-12-09_expiry-reminder.ipa` |
| X | `NeoFreeBird-X_7.4.0_12.46.1+SwipeSeek+ExpiryReminder.ipa` |
| YouTube | `YTKACE_1.2.1_YouTube_21.49.5+ExpiryReminder.ipa` |

Updated apps, 2026-12-14 (same add-on):

| App | File |
| --- | --- |
| Netflix 26.9.0 | `Netflix_26.9.0_NXSubs_LATEST_2026-12-14_netflix-26.9.ipa` |
| X 12.51 | `NeoFreeBird-X_7.4.2_12.51+SwipeSeek+ExpiryReminder.ipa` |
| X 12.53 (2026-12-20) | `NeoFreeBird-X_7.5.0_12.53+SwipeSeek+ExpiryReminder.ipa` |
| YouTube 21.50.4 | `YTKACE_1.2.2_YouTube_21.50.4+ExpiryReminder.ipa` |

Open each app once after installing it.

| # | Check | Netflix | X | YouTube |
| --- | --- | --- | --- | --- |
| R1 | Opening the app shows no box | ⏳ | ⏳ | ⏳ |
| R2 | A notification arrives 1 day before expiry, app not opened since | ⏳ | ⏳ | — |
| R3 | A notification arrives 2 hours before expiry | ⏳ | ⏳ | — |
| R4 | In the last 24 hours, starting the app shows the time left | ⏳ | ⏳ | ⏳ |

## Test version builds (add-on `8fc9e44`, made 2026-12-08)

| App | File |
| --- | --- |
| Netflix | `Netflix_26.7.0_NXSubs_LATEST_2026-12-08_notify-test.ipa` |
| X, full (7 App IDs) | `NeoFreeBird-X_7.4.0_12.46.1+SwipeSeek+NotifyTest.ipa` |
| X, no extensions (1 App ID) | `NeoFreeBird-X_7.4.0_12.46.1+SwipeSeek+NotifyTest-noext.ipa` |
| YouTube | `YTKACE_1.2.1_YouTube_21.49.5+NotifyTest.ipa` |

## Local notification test

Install over the existing app with the same Apple ID and settings (do not delete it
first). Open the app, tap **Allow** if iOS asks, read the alert, then go to the Home
Screen straight away. A Focus mode can hide the notification: turn it off for the test.

| # | Check | Netflix | X | YouTube |
| --- | --- | --- | --- | --- |
| N1 | The app opens and shows the "Notification test" alert | ⏳ | ✅ | ✅ |
| N2 | The alert says "Allowed" | ✅ | ✅ | ❌ |
| N3 | About 15 seconds later a notification arrives on the Home Screen | ✅ | ✅ | ❌ |
| N4 | The alert and the notification show an expiry date about 7 days ahead | ✅ | ✅ | ✅ |

The alert comes back each time the app is started from closed. If a check fails, a
screenshot of the alert is the most useful thing to send.

**X, 2026-12-09** (full version, installed over the old one: still logged in, one icon).
The alert appeared but was closed before it could be read, so N2 and N4 are open. No
notification arrived. The cause is not known yet.

**Netflix, 2026-12-09:** the notification arrived with the right expiry date.

**YouTube, 2026-12-09:** the alert says notifications are not allowed (`UNErrorDomain`
error 1) and YouTube is not listed under Settings > Notifications. The expiry date is
right. X also got no notification, although it is listed there as allowed.

Later the same night X's notification arrived too, so its first miss was not a refusal.
Suspected for YouTube only, not proven: `YTKACE.dylib` changes the bundle ID the app
reports, so iOS refuses the request.
