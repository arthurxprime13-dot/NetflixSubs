# NXExpiry

A small dylib for sideloaded apps that reminds you before the signature runs out. The
expiry date is read from the app's `embedded.mobileprovision`.

- When the app is opened or left, it books two local notifications: **1 day** and
  **2 hours** before expiry. iOS delivers them by itself, with the app closed.
- In the last 24 hours it also shows one alert each time the app is started.
- Otherwise it shows nothing.

Open each app **once after every install**: nothing can be booked before the app has run.
Allow notifications when iOS asks. It hooks nothing and sends nothing off the phone.

## Add it to an IPA

    python tools/inject.py <source.ipa> <NXExpiry.dylib> <new.ipa>

The source IPA must not already contain it. The dylib is built by GitHub Actions
(`NXExpiry` artifact). Sign the new IPA as usual.
