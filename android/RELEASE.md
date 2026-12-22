# Daily OK Android — Release Guide

## Which app to release

| Flavour | What it is | Bundle task |
|---|---|---|
| `receiver` | Joins a family from an invite, checks in, asks for help. No Play Billing, no paywall, no owner onboarding: someone who tries to start a family is offered a waitlist. | `bundleReceiverRelease` |
| `full` | Everything, including owner onboarding and subscriptions. | `bundleFullRelease` |

**The first Play release is `receiver`.** Both flavours have the applicationId `net.dailyok.android`:

- It's one Play listing. When the full app is ready, it goes out as an ordinary update and receivers keep their sign-in.
- Universal links (`assetlinks.json`), Firebase and the Play link in the edge functions already name that id.
- The cost: the two can't be installed side by side, and they share one `versionCode` sequence. The full app's first upload needs a higher `versionCode` than the last receiver upload.

### API level

`compileSdk` and `targetSdk` are 36 (Android 16). Google Play: "Starting August 31 2026: New apps and app updates must target Android 16 (API level 36) or higher to be submitted to Google Play." Source: https://developer.android.com/google/play/requirements/target-sdk, read 2026-12-22. Check it again before a release; it moves every year.

## Version Strategy

- **versionName**: Semantic versioning `MAJOR.MINOR.PATCH` (e.g., `1.0.0`)
  - `MAJOR` — Breaking changes, major redesigns
  - `MINOR` — New features, notable improvements
  - `PATCH` — Bug fixes, small tweaks
- **versionCode**: Monotonically increasing integer. Must increment on every Play Store upload.
  - Convention: `MAJOR * 10000 + MINOR * 100 + PATCH` (e.g., `1.0.0` → `10000`, `1.2.3` → `10203`)
  - For hotfixes within the same version, add 1 to the computed value

Both values are set in `app/build.gradle.kts` under `defaultConfig`.

## Release Signing

### Initial Keystore Generation (one-time)

```bash
keytool -genkeypair \
  -alias dailyok-release \
  -keyalg RSA -keysize 2048 \
  -validity 10000 \
  -keystore dailyok-release.jks \
  -storepass <STORE_PASSWORD> \
  -keypass <KEY_PASSWORD> \
  -dname "CN=Daily OK, O=Pearson Media LLC, L=City, ST=State, C=US"
```

**DO NOT** commit the keystore file. Store it securely (e.g., 1Password, Google Cloud Secret Manager).

### Configuration

Set these in `~/.gradle/gradle.properties` (local dev) or environment variables (CI). `local.properties` is not read:

```properties
KEYSTORE_PATH=/path/to/dailyok-release.jks
KEYSTORE_PASSWORD=<store_password>
KEY_ALIAS=dailyok-release
KEY_PASSWORD=<key_password>
```

The `signingConfigs.release` block in `app/build.gradle.kts` reads Gradle properties first, then environment variables. `SUPABASE_URL` and `SUPABASE_ANON_KEY` are read the same way.

If any of the six is missing, blank or still a placeholder, every `assemble...Release` and `bundle...Release` task fails and lists the missing names. To try the minified build without them, say so:

```bash
./gradlew bundleReceiverRelease -PtestRelease=true
```

With a value missing, that build is signed with the debug key and may point at a placeholder backend. Play rejects it. Before uploading an APK, check that its certificate is not `CN=Android Debug`:

```bash
apksigner verify --print-certs app/build/outputs/apk/receiver/release/app-receiver-release.apk
```

### Play App Signing

Enroll in [Play App Signing](https://play.google.com/console/about/app-signing/) (recommended). Google manages the app signing key; you upload with an upload key. If the upload key is compromised, Google can issue a new one without affecting existing users.

## Building a Release

For Play (AAB):

```bash
cd android
./gradlew bundleReceiverRelease
```

Output: `app/build/outputs/bundle/receiverRelease/app-receiver-release.aab`.

For a signed APK to install by hand, `./gradlew assembleReceiverRelease` writes `app/build/outputs/apk/receiver/release/app-receiver-release.apk`. The full app's tasks and paths say `Full`/`full` instead.

## Play Store Listing Assets

Located in `playstore-graphics/`:

| Asset | Size | File |
|-------|------|------|
| App icon (hi-res) | 512x512 | `icon-512.png` |
| Feature graphic | 1024x500 | `feature-graphic.png` |

Additional required assets (create manually or via screenshot tool):
- Phone screenshots: 2-8 images, 16:9 or 9:16, min 320px, max 3840px
- 7" tablet screenshots (optional): same requirements
- 10" tablet screenshots (optional): same requirements

## Play Console: what the operator has to do

None of this can be done from the repo. In order:

1. **Run migration `00061_android_owner_waitlist` in production** (Supabase migrations workflow, after its backup). Until then, joining the waitlist fails and the app says so.
2. **Create the app** at https://play.google.com/console, "Create app": name Daily OK, type App, Free. The package name is fixed by the first upload: `net.dailyok.android`. A new personal developer account also has to run a closed test before production; Play Console shows the current rule.
3. **Create the upload key** ("Initial Keystore Generation" above) and store it and its passwords in the password manager.
4. **Get the production `google-services.json`** from the Firebase console for package `net.dailyok.android` and put it in `android/app/` (gitignored). A placeholder builds, but no push arrives.
5. **Build** with `KEYSTORE_PATH`, `KEYSTORE_PASSWORD`, `KEY_ALIAS`, `KEY_PASSWORD`, `SUPABASE_URL` and `SUPABASE_ANON_KEY` set, and `GOOGLE_WEB_CLIENT_ID` for Google sign-in: `./gradlew bundleReceiverRelease`.
6. **Upload to Testing > Internal testing** and accept Play App Signing.
7. **Copy the app signing key's SHA-256** (search "App signing" in Play Console; not the upload key's) to two places, or invite links open the browser and Google sign-in fails: `website/public/.well-known/assetlinks.json` in place of `REPLACE_WITH_PLAY_APP_SIGNING_SHA256`, and the Firebase Android app's fingerprints. Google sign-in also wants the SHA-1 from the same page.
8. **Fill in App content**:
   - Privacy policy: https://dailyok.net/privacy
   - App access: a test receiver account and how to sign in, or the review can't get past the first screen.
   - Ads: none.
   - Data safety: name, email, phone number, location (approximate and precise, only when the family turns it on), check-ins, moods, push token, app activity, and joining the Android waitlist. Encrypted in transit; people can delete their account in the app (the three-dot menu, Settings for people who only get alerts, or the first screen after sign-in). Play also asks for a web page about deletion: https://dailyok.net/support has the answer.
   - Location permissions: `ACCESS_BACKGROUND_LOCATION` needs a declaration and a short video of the feature. This is the item most likely to hold up review.
   - Content rating, target audience (kid mode makes the under-13 questions matter), government, financial and health declarations.
9. **Fill in the store listing** with the assets below. Say plainly that this app is for joining a family, and that starting one takes an iPhone or iPad.
10. **Test on a physical phone from the internal track**: sign in, accept an invite, check in, receive a push, ask for help and see it arrive, join the waitlist. On Android 16, also look at the top and bottom edge of every screen: apps targeting it always draw behind the system bars.
11. **Test the invite through Play**: uninstall, open the link below on the phone with a real unused token, install from the page that opens, sign in. The app should go straight to joining the family.
12. **Promote** to closed testing or production.
13. **Turn on the Android button on the website** (story TOP-014) once the listing is public.

### The invite link that goes through Play

```
https://play.google.com/store/apps/details?id=net.dailyok.android&referrer=invite_token%3D<token>
```

`referrer` is the percent-encoded string `invite_token=<token>`; other parameters may be added inside it as `%26name%3Dvalue`. The app reads it once after install, keeps it encrypted until the person has signed in, redeems it, and deletes it. Whoever holds the token can join the family, so never put a real one in a ticket or a log.

### Reading the waitlist

Clients can only add themselves. In the Supabase SQL editor:

```sql
SELECT COUNT(*), MIN(created_at), MAX(created_at) FROM android_owner_waitlist;
```

## Pre-Release Checklist

- [ ] Increment `versionCode` and `versionName` in `app/build.gradle.kts`
- [ ] Verify `SUPABASE_URL` and `SUPABASE_ANON_KEY` point to production
- [ ] Verify `GOOGLE_WEB_CLIENT_ID` is set for production
- [ ] Replace placeholder `google-services.json` with production Firebase config
- [ ] Run `./gradlew test` — all tests pass, both flavours
- [ ] Run `./gradlew bundleReceiverRelease` — build succeeds
- [ ] Test the release build on a physical device
- [ ] Test ProGuard: sign-in, check-in, push notifications all work (and billing, in the full app)
- [ ] Upload AAB to Play Console (internal test track first)
