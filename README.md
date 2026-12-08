# NXExpiry

A small dylib for sideloaded apps. **This is the test version:** it only checks whether
a local notification works. Timed reminders before the signature runs out are not built
yet.

Each time the app is started, a few seconds after it opens:

1. it asks to send notifications (if iOS has not asked already),
2. schedules one local notification 15 seconds ahead,
3. shows an alert with the result and the expiry date, read from the app's
   `embedded.mobileprovision`.

Go to the Home Screen after the alert to see the notification arrive. It hooks nothing
and sends nothing off the phone.

## Add it to an IPA

    python tools/inject.py <source.ipa> <NXExpiry.dylib> <new.ipa>

The dylib is built by GitHub Actions (`NXExpiry` artifact). Sign the new IPA as usual.
