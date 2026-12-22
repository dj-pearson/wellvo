# Changelog

What changed in Daily OK, by release. Entries come from `git log`, with the commit
that made each change. "Needs" names what the server or database must have first.

## iOS 1.0.9 (not released yet)

From `git log --no-merges fd610d9..HEAD` on 2026-12-22. `fd610d9` (2026-07-21) is the
commit the App Store's 1.0.8 was built from; how that was worked out is in
[docs/release/ios-1.0.9.md](docs/release/ios-1.0.9.md#version-and-build-number).

### Added

- An "I need help" button on the check-in screen, in every mode, before and after
  today's check-in, with "Call me" and Call 911. It says "sent" only when someone in
  the family was reached (59a17b3, 2bd6964). Needs 1ce31a1 on the server.
- "For myself": check in for yourself and have a friend told if you miss one
  (cccf5b5, c0aa391). Needs migrations 00065 and 00066.
- Owners can invite friends and family who only get the alerts (5fb4e76, 37a85e1,
  e4d594f). Needs migration 00066.
- Someone who already uses Daily OK can accept such an invite, and sees everyone they
  get alerts about (57a4028, 4bcb15b). Needs the edge route `/preview-invite`.
- Receivers, viewers and people without a family can delete their account in the app,
  and the owner is told who left (7c4fd77, dcce3d8). Needs migration 00069 and the
  edge route `/member-left`.
- A switch for alert emails (e4d594f, 26f99e0). Hidden until the server can send email
  (TOP-018). Needs migration 00062 and an email provider.
- A forgotten password is reset with the code in the email (6b15b51). The link in that
  email had never worked.
- "Call Now" on the owner's missed check-in alert (4d07d4c), and it dials (fcdffd2).
- Setup of a receiver led by the owner, with an invite link and a setup code (5d248a1,
  cc3aca7, 83627d9).

### Changed

- With several check-ins a day, "I'm OK" comes back for each one, and a late answer
  counts for the one that asked (a480a84, 109f9a0).
- An owner is told when a check-in request reached no phone, and is offered a call
  (a480a84). Needs 982176f on the server.
- "Stand down" says whether the alert was stood down (aabcb31).
- The plans page shows prices, trials and renewal terms from the App Store, the real
  number of people in each plan, and no invented testimonial (3ca0a71, a0094a8).
- Restore Purchases and Delete Account say what happened, and Delete Account warns that
  the subscription goes on (ac0eaf2, 4c3ba98).
- Purchases are sent with Apple's signature so the server can check them (fd72503).
  Needs migration 00058.
- An owner's iPhone and iPad both get alerts (1781182).
- The check-in button and other main buttons fit at the largest text sizes (a33056f,
  8e886ac), and iPad screens have a readable width (0ec3fdb).
- The App Store rating prompt comes only after a good week, and never to someone who
  only checks in for others (TOP-018; 6a4857d had removed it from their screen).

### Fixed

- Check-ins made without signal are kept, sent later with the time they were made, and
  never replayed as today's (9eef7fb, 23ff3e0, a94a51b, 1c5584f, eb83d52).
- Opening the app without signal no longer signs people out (62211cb), and the app and
  its widgets no longer sign each other out (5c8d211).
- Answers from the Lock Screen no longer fail without a word (fcdffd2, dffe356), and
  one tap on the notification is enough (6a4857d).
- Check-ins the watch said it had sent are no longer thrown away (9fa6b66).
- The owner's widget no longer shows yesterday's check-ins as today's (927ec3f).
- Printed reports use the receiver's time zone (28f526e).
- Signing out works when the server can't be reached (ad784cc), and signing in on a
  shared phone no longer mixes up whose alerts it gets (35a7258).
- Going back during setup no longer creates a second family (aa7064f).
- A failed removal of a family member is reported (a01ad4a).

### Privacy

- The App Switcher picture is covered while the Face ID lock is on (56ee083).
- A deleted app leaves no sign-in behind for the next install (1cc42b2, d0e565b).
- The app and its extensions carry their privacy manifests; the app's had never been in
  the build (921407e). Photos were taken off the list and unused reasons removed
  (61f763e). Activity from Apple Health is declared (6de16bb).
- Location is declared as precise, by Apple's definition, and the battery level is
  declared (TOP-018).

### On the server since 1.0.8, for every app version

- Prompts and alerts are sent again until the server confirms them (b19ac17, c2a0409,
  95140ca). Needs migrations 00056 and 00057.
- A receiver's prompts follow their own time zone, and an evening check-in no longer
  counts for the next day (d093519, d3092f9). Migrations 00052 and 00053.
- A check-in closes the request it answers, so owners stop getting false alerts
  (1e812f8, 9b4450b).
- Renewals reach the server from Apple without the app being opened (1ca7ae8). Needs
  migration 00059 and the notification addresses in App Store Connect.
- Invited people can delete their account (354a0f4). Migration 00050.
- An alarm when check-ins stop going out (6736d9a). Needs migration 00060.
- Built but switched off: alert emails (ded2b3f) and check-ins by text (5a65464).
