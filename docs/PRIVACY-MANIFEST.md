# iOS Privacy Manifest — SDK Status Checklist

**Purpose.** Apple requires every iOS app submitted to App Store Connect to
include a `PrivacyInfo.xcprivacy` file. Additionally, every third-party SDK on
Apple's **commonly-used SDKs list** must ship its own manifest **and** be
code-signed. If any dependency is missing its manifest or signature, App Store
Connect will block the upload with an `ITMS-91061` / `ITMS-91065` error.

This file is the standing record of which SDKs we depend on, which have
shipped a manifest, and what follow-up is required before the next release.

Last verified: 2026-12-22, against the source (not against an archive).

---

## App-level manifests (owned by us)

| Target | Path | Status |
|---|---|---|
| Main app | `ios/DailyOK/PrivacyInfo.xcprivacy` | ✅ Committed |
| Notification Service Extension | `ios/DailyOKNotificationService/PrivacyInfo.xcprivacy` | ✅ Committed |
| Widgets | `ios/DailyOKWidgets/PrivacyInfo.xcprivacy` | ✅ Committed |
| Watch app | `ios/DailyOKWatch/PrivacyInfo.xcprivacy` | ✅ Committed |
| Watch widgets | `ios/DailyOKWatchWidgets/PrivacyInfo.xcprivacy` | ✅ Committed |

All five are in their target's Copy Bundle Resources phase in `project.pbxproj`.

**Before a release:** archive a release build (**Product > Archive**), then in the Organizer
right-click it and choose **Generate Privacy Report**. Every declared type and reason must be in
the report, and the report must match the **App Privacy** answers in App Store Connect. The
answers for 1.0.9 are in `docs/release/ios-1.0.9.md`.

---

## Third-party iOS SDK status

These are the Swift packages referenced by `ios/DailyOK.xcodeproj` (XCRemoteSwiftPackageReference). Each row
tracks whether the SDK ships a privacy manifest at the version we pin.

| SDK | Purpose | Ships `PrivacyInfo.xcprivacy`? | Code-signed? | Notes |
|---|---|---|---|---|
| `supabase-swift` | Auth, database, realtime | ✅ (since 2.3.x) | ✅ | Verify at bump; manifest is inside the built `.xcframework`. |
| `TelemetryDeck/SwiftSDK` | Aggregate hashed analytics | ✅ (since 2.1.x) | ✅ | No configuration required; SDK one-way hashes the user identifier before send. Starts only in release builds that have `TELEMETRY_APP_ID` in Info.plist. No build sets it (checked 2026-12-22), so the iPhone app sends no analytics today. |

> **Historical note — PostHog.** The iOS project briefly pulled in
> `posthog-ios`, but the SDK was never imported or initialized in Swift
> code. It was removed from `Package.swift` and `project.pbxproj` on
> 2026-04-13 to eliminate the unused compliance surface. If PostHog (or
> any similar product-analytics SDK) is ever added back, the Privacy
> Policy sub-processor list and the Google Play Data safety form both
> need to be updated in the same commit, and the SDK must be configured
> with session replay off and the EU host (`eu.i.posthog.com`).

**Verification command (run locally when bumping SDK versions):**

```bash
# Generate a privacy report after an archive. Xcode 15.2+ required.
xcodebuild -exportArchive \
  -archivePath build/DailyOK.xcarchive \
  -exportOptionsPlist ExportOptions.plist \
  -exportPath build/Export

# After Export, Xcode prints any SDK missing a manifest. Treat warnings as
# blocking — App Store Connect treats them as blocking at upload time.
```

---

## Required-Reason APIs declared

Declared in `ios/DailyOK/PrivacyInfo.xcprivacy`:

| API category | Reason code | Why we use it |
|---|---|---|
| `NSPrivacyAccessedAPICategoryUserDefaults` | `CA92.1` | The app's own settings. |
| `NSPrivacyAccessedAPICategoryUserDefaults` | `1C8F.1` | App Group settings shared with the widgets, watch app and notification extension. |

The four extensions declare only `1C8F.1`. FileTimestamp, SystemBootTime and DiskSpace were
removed in `61f763e`: our code calls none of those APIs, and SDKs carry their own manifests.

**Audit cadence.** Before every App Store submission, check that each reason is still used by
our own code, and that no new required-reason API is.

## Data types that are easy to get wrong

- **Location is Precise.** Coordinates are rounded to three decimals (about 110 m) before upload.
  Apple counts "three or more decimal places" as Precise Location
  (https://developer.apple.com/app-store/app-privacy-details/). Declared as Coarse until 1.0.9.
- **Battery level is Other Data Types.** Sent with check-ins and heartbeats. Undeclared until 1.0.9.
- **Fitness** is the yes/no "active today" from Apple Health. No step count leaves the phone.
- **No photos.** `avatar_url` is only displayed; the app has no picker, camera or upload.

---

## Android — Google Play Data safety

Android does not use Apple's manifest format. The equivalent is the **Data
safety** form in the Google Play Console. Keep it in sync with:

- `website/src/pages/Privacy.tsx`
- `android/app/src/main/AndroidManifest.xml` permission declarations
- The in-app prominent-disclosure dialog for location

### Third-party Android SDK status

| SDK | Purpose | Notes |
|---|---|---|
| `supabase-kt` (auth, postgrest, realtime, functions) | Backend | No cross-app tracking; declare under "Personal info / User IDs" and "App activity". |
| `ktor-client-okhttp` | HTTP | No data collection. |
| `firebase-messaging` | Push (FCM) | Declare "Device or other IDs" (the FCM registration token). Google auto-populates some fields; review before submit. |
| `play-services-location` | Foreground / background location | Declare "Approximate location", Optional. Requires runtime permission + prominent disclosure. |
| `billing-ktx` | In-app billing | Declare "Purchase history" if you surface it — we do. Payment card data is never seen by the app. |
| `room-runtime`, `sqlcipher`, `security-crypto` | On-device storage | No data collection. Used for encrypted local cache. |
| `credentials` / `credentials-play-services-auth` / `googleid` | Sign in with Google | Declare collection of email and name via Google Sign-In. |
| `telemetry-deck` | Aggregate hashed analytics | Identifiers hashed before send; declare "App activity / App interactions" with purpose Analytics. |

---

## Change log

- **2026-12-22**: listed all five manifests and the current reasons; location changed from Coarse to
  Precise; battery level added; noted that no iPhone build has analytics switched on (TOP-018).
- **2026-04-13** — Initial manifest added for both iOS targets. TelemetryDeck
  added to the Privacy Policy sub-processor list after the audit found it in
  `Package.swift` and `build.gradle.kts` but not previously disclosed.
  `posthog-ios` was declared in `Package.swift` and linked in the Xcode
  project, but a source-level audit showed it was never imported or
  initialized — so it was removed in the same pass rather than disclosed.

---

## When to update this file

- Any time a new Swift Package is added or removed from the Xcode project (`ios/DailyOK.xcodeproj`, XCRemoteSwiftPackageReference).
- Any time a new dependency is added or removed from `android/app/build.gradle.kts`.
- Whenever Apple publishes a new required-reason API category or code.
- Before every App Store submission, as a final cross-check.
