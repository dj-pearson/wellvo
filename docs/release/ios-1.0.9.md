# Daily OK for iPhone, version 1.0.9

Written 2026-12-22 for TOP-018. Changes with their commits: [CHANGELOG.md](../../CHANGELOG.md).

## Gate: do not submit until every line is ticked

The production database has none of migrations 00055 to 00069 yet. A build sent to users
before that shows screens that can't work, among them "For myself" and inviting a friend.

- [ ] [Issue #291](https://github.com/dj-pearson/wellvo/issues/291) is finished: parts A, B
      and D, and part C if GitHub is to check deploys. The issue was written before
      migration 00069, so in its step 12 the list must end with
      `00069_tell_owner_on_account_deletion.sql`, not 00068. If it ends with 00068, the
      newest code is not on `main` yet: stop.
- [ ] The latest **Run Supabase Migrations** run is green, and its **Plan** step, run once
      more with *plan_only* ticked and *baseline* empty, says nothing is pending.
- [ ] https://functions.dailyok.net/health shows a `commit`, and the text `alert_emails`
      with true or false after it. If `alert_emails` is not there, the server is older than
      this app. Deploy it first.
- [ ] The latest **Dispatch Health Probe** run is green.
- [ ] Screens that need the server were tried on a phone after the points above (list below).

| In the app | Needs |
| --- | --- |
| "I need help" and "Call me" | The current server; migration 00055 |
| "For myself" | Migrations 00065 and 00066 |
| Inviting a friend who gets the alerts | Migration 00066, edge route `/family-viewers` |
| Accepting an invite when you already use Daily OK | Edge route `/preview-invite` |
| "We'll tell the person who set up the family" when an account is deleted | Migration 00069, edge route `/member-left` |
| Checked purchases, renewals without opening the app | Migrations 00058 and 00059, both notification addresses (part D) |

## What's New text

Paste this into App Store Connect. Every line is true once the gate is ticked.

```
I NEED HELP
A new button on the check-in screen asks your family for help or a call, any time of day. It tells you whether someone was reached. If not, you can call them from the same screen.

FOR MYSELF
Live alone? Check in for yourself, and choose a friend who is told if you miss one.

MORE PEOPLE CAN WATCH OVER
Invite family and friends who get the alerts without checking in themselves. People who already use Daily OK can accept too.

ALSO NEW
- Several check-ins a day: the button comes back for each one.
- If a check-in request didn't reach a phone, the app says so and offers a call.
- Forgot your password? Reset it with the code we email you.
- Anyone can delete their account in the app.

FIXED
- Check-ins made without signal are kept and sent later, with the time you made them.
- Opening the app without signal no longer signs you out.
- Buttons fit the screen at the largest text sizes.
```

### Leave these out

They are built, but depend on setup that issue #291 does not do. Don't mention them in
What's New, the description, the promotional text or screenshots until they are on.

| Feature | Off until | In this app |
| --- | --- | --- |
| Alert emails | `RESEND_API_KEY`, `EMAIL_FROM` and `EMAIL_LINK_SECRET` are set on the server | The switch is hidden until `/health` says `"alert_emails": true` |
| Check-ins by text | `TEXT_CHECKINS_ENABLED=true` and the number set up (`coolify/README-DEPLOYMENT.md`) | No screen adds such a person |

The older **SMS Fallback** switch (Family > a person > settings) was in 1.0.8 too. It works
only while the server has its Twilio settings. Whether production has them was not checked;
step 4 below does.

## Version and build number

- **Version:** 1.0.9 in all 14 build configurations (app, notification extension, widgets,
  watch app, watch widgets and both test targets). `CURRENT_PROJECT_VERSION` is 6 in all of
  them and is only a placeholder for builds on a Mac.
- **Build number:** the run number of the **iOS Build & Deploy to App Store** workflow. The
  shared workflow passes it to the whole build, so every target gets the same one. The
  shared file could not be read here; this comes from the logs of runs 171 and 172.
- **On TestFlight now:** 1.0.9 (172), made from `9ae875d` on 2026-12-22. It has none of the
  work after that commit. **Don't submit it.**
- **Next build:** 173, if no other run starts first. Every push to `main` that touches
  `ios/**` or the workflow file takes a number, and so does a failed or manual run. The
  build to submit has the number of the newest green run.
- **1.0.8 in the store (2026-07-23):** built from `fd610d9`, build 162. `MARKETING_VERSION`
  became 1.0.8 in `1a064af` on 2026-07-21 at 23:49 UTC, `fd610d9` merged it, and run 162
  built that at 23:56. The next build was 1.0.9 in August.
  I'm sure of the code and nearly sure of the number. Run 161, started by hand at 23:49 on
  the commit before, could also have been labelled 1.0.8, and its log has expired. The two
  commits differ only in the version number, so the changelog is the same either way. App
  Store Connect shows the real build number under version 1.0.8.

## Privacy answers

`ios/DailyOK/PrivacyInfo.xcprivacy` was compared with what the code sends. What is entered in
App Store Connect today can't be seen from the repo, so go through the whole table. Tracking
is **No** for every line.

| Data type | Answer | Purpose | Linked | Since 1.0.8 |
| --- | --- | --- | --- | --- |
| Name, Email Address, Phone Number | Yes | App Functionality | Yes | Same. Now also the name and phone number of an invited friend |
| **Precise Location** | **Yes** | App Functionality | Yes | **Changed.** Turn Coarse Location off |
| **Fitness** | **Yes** | App Functionality | Yes | **New.** One yes/no "active today", if they turn it on. No step count |
| **Other Data Types** | **Yes** | App Functionality | Yes | **New.** Battery level, with check-ins and every 15 minutes while the app is open |
| **Photos or Videos** | **No** | | | **Removed.** The app never takes or uploads any |
| Customer Support, Other User Content | Yes | App Functionality | Yes | Same (support messages, care notes, moods) |
| User ID | Yes | App Functionality, Analytics | Yes | Same |
| Device ID | Yes | App Functionality | Yes | Same (push token) |
| Purchase History | Yes | App Functionality | Yes | Same type; now with Apple's signed receipt |
| Product Interaction | Yes | App Functionality, Analytics | Yes | Same |
| Crash Data, Performance Data | Yes | App Functionality, Analytics | No | Same |

- **Why Precise.** The app rounds to three decimals, about 110 m. Apple's definition of Precise
  is "the same or greater resolution as a latitude and longitude with three or more decimal
  places" (https://developer.apple.com/app-store/app-privacy-details/). The wording people
  see, "approximate location", is still right. Rounding to two decimals would make it Coarse,
  but about 1 km is too rough for "in their usual area".
- **Analytics.** The iPhone app sends none today: TelemetryDeck starts only with
  `TELEMETRY_APP_ID`, which no build sets. The answers say Analytics anyway, so that turning
  it on needs no new answers. There is no crash reporting SDK either.
- **Email provider.** Resend gets an address and an alert text once alert emails are on. That is
  still Email Address for App Functionality, so no answer changes (`docs/COMPLIANCE_AUDIT.md`
  section 5.7).
- **Open:** the privacy policy on the website doesn't mention the battery level. It needs a
  sentence, under the notice rules the policy sets for itself.

## Notes for the reviewer

Two demo accounts are used. Look the values up in Infisical, project `dailyok`, environment
`prod`, and type them only into App Store Connect:

- Owner: `APPLE_OWNER_DEMO_EMAIL`, `APPLE_OWNER_DEMO_PASS`
- Receiver: `APPLE_RECEIVER_DEMO_EMAIL`, `APPLE_RECEIVER_DEMO_PASS`

Paste this, with the receiver's sign-in where it says so:

```
Daily OK is a daily check-in between family members or friends.

The sign-in above is the OWNER, who gets the alerts. This is the RECEIVER, who checks in:
Email: [receiver demo email]
Password: [receiver demo password]
On both, choose to sign in with email.

1. Receiver: tap "I'm OK". The owner's dashboard shows the check-in.
2. Receiver: tap "I need help" at the bottom, then "I need help" or "Call me". Only the demo owner is alerted. The app says "sent" only if a device was reached, so with nobody signed in as the owner on a phone with notifications on, "Not sent" is correct.
3. "For myself" is offered after creating a new account. You set a daily time and invite a friend by text message. Without a friend the app warns that nobody will be alerted.
4. Account deletion (5.1.1(v)). Owner: Settings > Delete Account. Receiver: the menu at the top right > Delete Account. Please use a new account, not the demo accounts.
5. Location and Apple Health are optional and off by default. Health data stays on the phone; only a yes/no "active today" is shared, if the user turns it on.
6. Critical Alerts are used only for a missed check-in or a request for help.
```

## Screens to look at on a phone

Nobody has looked at these on a real phone. Use the TestFlight build you will submit, on a
small iPhone and a normal one. "Largest text" is iPhone Settings > Accessibility > Display &
Text Size > Larger Text, all the way up.

| Story | Look at |
| --- | --- |
| TOP-005, "I need help" | The check-in screen in standard, Simple and Kid mode; small iPhone; largest text; VoiceOver on. Send one to a test family and check that it arrives. Then in airplane mode: it must say "Not sent" and offer a call |
| TOP-017, "For myself" | The first choice, setup, the friends screen and the home screen, at largest text. Force-quit at the friend step and open the app again |
| TOP-025, alert emails and friends | Settings has **no** "Alert Emails" switch while `/health` says false. Family tab > friends who get alerts: invite, then remove |
| TOP-026, delete account | As a receiver, a friend and someone without a family, on throwaway accounts. The owner is told who left |
| TOP-027, a second family | Someone who already uses the app opens an invite, accepts, and sees who they watch over. Also open an invite and an alert while another screen is up |

The rating prompt can't be tried here: Apple says it "has no effect in apps that you
distribute for beta testing using TestFlight"
(https://developer.apple.com/documentation/storekit/requestreviewaction).

## Submission steps

You need: App Store Connect with permission to submit, Infisical (`dailyok`, `prod`), GitHub,
Coolify, an iPhone with TestFlight, and a second phone. Allow time for the phone checks.

1. Tick every line of the gate at the top. If one can't be ticked, stop.
2. Open https://github.com/dj-pearson/wellvo/actions/workflows/ios-build-deploy.yml. Click the
   newest run on `main`. It must be green. Write down its number, for example #173. That is the
   build number.
3. In App Store Connect open **Apps > Daily OK > TestFlight** and find 1.0.9 with that build
   number. New builds take a while to finish processing. If it says 172, it is too old: go
   back to step 2.
4. In Coolify, open the Daily OK edge functions resource, then **Environment Variables**. Check
   that `TWILIO_ACCOUNT_SID` and `TWILIO_AUTH_TOKEN` are filled in, and either
   `TWILIO_MESSAGING_SERVICE_SID` or `TWILIO_FROM_NUMBER`. If not, the SMS Fallback switch does
   nothing: tell the developer before going on.
5. Install that build from TestFlight and go through the table of screens above. Take a
   screenshot of anything that looks wrong and stop there.
6. Sign in to the app with each demo account from Infisical. Both must work, and the owner must
   see the receiver on the dashboard.
7. In App Store Connect open **Apps > Daily OK > App Privacy**, click **Edit** and make the
   answers match the table above. Four need attention: Precise Location on and Coarse Location
   off, Fitness on, Other Data Types on, Photos or Videos off. Click **Publish**.
8. Go to **Distribution** and click **+** next to **iOS App**. Enter `1.0.9`. If 1.0.9 is
   already there, open it.
9. Paste the What's New text. Read the description and the promotional text too, and remove
   anything from the "Leave these out" list.
10. Under **Build**, click **+** and choose the build number from step 2.
11. Under **App Review Information**, tick **Sign-in required** and enter the owner demo account.
    Paste the reviewer notes with the receiver demo account filled in.
12. Under **Version Release**, choose **Manually release this version**. Under **Phased Release**,
    choose the 7-day release.
13. Click **Save**, **Add for Review**, then **Submit to App Review**.
14. When the status is **Pending Developer Release**, open https://functions.dailyok.net/health
    again. If it answers with `"status":"ok"`, click **Release This Version**.
15. Tell the developer, who tags the commit of that build `v1.0.9` and merges `main` back into
    `develop`.

Menu names in App Store Connect and Coolify can change. They were not checked on the live
accounts.

## The rating prompt

Rules, in `ios/DailyOK/Services/ReviewPromptService.swift`:

- **Asked:** an owner on the dashboard, or a "For myself" user on their home, after a 7-day
  streak or a week in which every scheduled day was answered (at least 3).
- **Never asked:** someone who only checks in, or a viewer, who can't read missed requests.
- **Not asked** when anyone in the family missed a check-in in the last 7 days (with alerts off
  or stood down too), asked for help or a call in that time, or is being waited for; for a day
  after an error; for 7 days after a request for help from this phone, sent or not; while a
  check-in can still be undone; or when the week can't be read.
- **When:** after 10 calm seconds with no other screen open, never from a tap. Once per version,
  at least 122 days apart. Apple shows it at most three times in 365 days.
