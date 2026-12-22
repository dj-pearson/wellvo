# Compliance Audit — Wellvo / Daily OK

**Audit date:** 2026-07-23
**Scope:** Required legal documents & pages, ADA/WCAG 2.1 AA accessibility, and GDPR + US state privacy law (CCPA/CPRA and equivalents), across the website (`website/`), edge functions (`edge-functions/`), Supabase schema (`supabase/migrations/`), and the iOS/Android apps.
**Prepared on branch:** `claude/compliance-audit-docs-accessibility-ts5wp7`

> This document records the state of compliance at audit time, the fixes applied in this branch, and the remaining items that require a business/legal decision or real data before they can be closed. Severity legend: 🔴 Critical · 🟠 Serious · 🟡 Moderate · 🟢 Minor / informational.

---

## 1. Executive summary

The product is in **good overall shape**: a full set of legal pages exists, the privacy program is thoughtfully written (data minimization, no ad SDKs, SMS/A2P disclosures, US multi-state rights), and the core data-subject-rights plumbing (data export RPC, in-app account deletion on both platforms, retention cron jobs, thorough RLS) is largely built.

However, the audit found **one critical legal contradiction** and **two material backend defects** that should be resolved before claiming "full compliance":

| # | Issue | Area | Severity | Status |
|---|-------|------|----------|--------|
| A | **Google Analytics (GA4) loaded on every page with no consent banner**, contradicting the Privacy Policy & Cookie Notice | GDPR / ePrivacy / FTC | 🔴→✅ | **Fixed:** GA now opt-in behind a consent banner (§6.1) |
| B | **Account deletion never deleted the `auth.users` identity row** — email, phone, password hash, and OAuth identities survived "deletion" | GDPR Art. 17 / CCPA | 🔴→✅ | **Fixed:** migration `00049` (§5.1) |
| C | **Data export omitted location history, care notes, and wellness signals** | GDPR Art. 15/20 | 🟠→✅ | **Fixed:** migration `00049` (§5.2) |
| D | Primary-button and link **color contrast failed WCAG AA** site-wide (2.1:1 / 3.1:1) | ADA / WCAG 1.4.3 | 🔴→✅ | **Fixed** (§4) |
| E | **Placeholder business address** (`1234 Example Street`) in Privacy, Terms, DMCA, and footer | GDPR Art. 13 / CCPA | 🟠 Serious | **Needs real data** (§6.2) |
| F | Nested `<main>` landmarks, missing reduced-motion, SPA focus, heading skips | ADA / WCAG | 🟡→✅ | **Fixed** (§4) |
| G | Undisclosed processors: Google Analytics, **Sentry** | GDPR Art. 13 transparency | 🟠→✅ | **Both now disclosed** in the Privacy Policy |
| H | **No age gate / COPPA enforcement** despite Kid Mode and family targeting | COPPA | 🟠 | **Needs decision** (§6.3) |
| I | No EU/UK **Article 27 representative** appointed | GDPR Art. 27 | 🟡 | **Needs decision** (§6.4) |

---

## 2. Required documents & pages — inventory

All of the documents a consumer app of this type is expected to publish **exist and are routed** (`website/src/App.tsx`):

| Document | Route | Present | Notes |
|----------|-------|:-------:|-------|
| Privacy Policy | `/privacy` | ✅ | Thorough; GDPR + CCPA/CPRA + 20-state disclosures, legal bases, retention, sub-processors, SMS/A2P. See gaps A, E, G. |
| Terms of Use | `/terms` | ✅ | Arbitration + class-action waiver + opt-out, Apple EULA terms, subscription/auto-renew disclosures. See gap E. |
| Cookie Notice | `/cookies` | ✅ | Claims cookieless analytics — **contradicted by GA** (gap A). |
| Accessibility Statement | `/accessibility` | ✅ | Claims WCAG AA + reduced motion; brought into line with reality this branch. |
| DMCA / Copyright Policy | `/dmca` | ✅ | §512 agent, counter-notice, repeat-infringer. See gap E. |
| Support / Contact | `/support` | ✅ | Email + FAQ; account deletion & cancellation documented. |
| Child & Teen Safety | `/child-safety` | ✅ | Policy text only; no technical age enforcement (gap H). |

**Verdict:** No required document is *missing*. The gaps are in **accuracy** (GA contradiction, placeholder address, undisclosed processors) and **backing mechanisms** (deletion/export completeness), not in coverage.

---

## 3. Methodology

- Manual read of every legal page, the layout/header/footer, the HTML shell generator (`pages/+onRenderHtml.tsx`), `_headers` (CSP/security), and global CSS.
- Two parallel deep-dive audits:
  - **Accessibility** — component-by-component WCAG 2.1 AA review of the marketing site.
  - **Privacy/GDPR mechanisms** — traced deletion, export, consent, retention, processors, COPPA, and security across edge functions, migrations, and both mobile apps.
- Contrast ratios computed against WCAG relative-luminance formula.

---

## 4. Accessibility (ADA / WCAG 2.1 AA)

### 4.1 What was already correct
`<html lang>` set · compliant viewport (zoomable, no `maximum-scale`) · skip link wired to `#main-content` · global `:focus-visible` ring · per-page `<title>`/meta · nav `aria-current`/`aria-label` · emoji decorations use `role="img"` + label · correct `<a>` vs `<button>` semantics · no public-facing forms (Support/Pricing use `mailto:` + native `<details>`), so labeling SC 3.3.2 does not apply.

### 4.2 Findings and fixes applied in this branch

| ID | SC | Issue | Fix |
|----|----|-------|-----|
| C1 🔴 | 1.4.3 | Primary button: white on `#2ECC71` ≈ **2.1:1** (every CTA site-wide) | Added `--green-accessible: #157F43` (**5.06:1** with white); applied to `.btn-primary`, `.btn-secondary`, and the `ErrorBoundary` button. |
| S1 🟠 | 1.4.3 | Body links: `#22a85c` on white ≈ **3.1:1** | Global `a` color → `--green-accessible`. |
| S2 🟠 | 1.3.1 / 4.1.2 | Nested/duplicate `<main>` (Layout's `<main>` + a second `<main>` in Privacy/Terms/Cookies/DMCA/Accessibility) | Inner `<main>` → `<div>` on all five legal pages. |
| M1 🟡 | 2.4.3 | SPA route change didn't move focus or scroll | Added `RouteFocusManager` in `App.tsx` (scroll-to-top + focus `#main-content`, `tabIndex=-1`) on navigation. |
| M2 🟡 | 2.3.3 | `prefers-reduced-motion` honored nowhere, contradicting the statement | Global reduced-motion media query in `index.css`. |
| M3 🟡 | 1.3.1 / 2.4.10 | Heading skips (Pricing h1→h3, Support h1→h3, Home h2→h4) | Reordered headings + matching CSS selectors on Home/Pricing/Support. |
| M4 🟡 | 1.4.3 | Footer secondary text ≈ 3.7:1; admin link dimmed to ~2:1 | `.footer-note`/`.footer-admin-link` → `--gray-400`; removed opacity. |
| m1 🟢 | 4.1.2 | Menu toggle had no `aria-controls` | Added `id="primary-navigation"` + `aria-controls`. |
| m2 🟢 | 1.1.1 | Blog hero `alt=""` on a meaningful image | `alt={post.title}`. |
| m3 🟢 | — | Statement overstated site conformance (contrast, "dark mode" on web) | Scoped dark-mode claim to the app; other claims now true post-fix. |

### 4.3 Remaining / recommended (not blocking)
- **Mobile-app WCAG** (VoiceOver labels, Dynamic Type to 200%, Voice Control) is asserted in the statement but was **not independently verified** in this pass. Recommend a device pass with VoiceOver + largest Dynamic Type before renewing the claim.
- Consider adding an automated a11y gate (axe-core in Vitest / Playwright) to CI to prevent regressions.

---

## 5. GDPR / CCPA — data-subject-rights mechanisms

### 5.1 🔴→✅ Account deletion did not delete the authentication identity (Right to Erasure) — FIXED (`00049`)
`delete_user_account()` (`supabase/migrations/00018_security_hardening.sql:139`) deletes from `push_tokens`, `checkins`, `notification_log`, `family_members`, owned `families`, and `public.users`. Child PII tables cascade correctly via `ON DELETE CASCADE`.

**Defect:** the FK is `public.users.id → auth.users(id) ON DELETE CASCADE`, which cascades **auth → public**, *not* public → auth. The RPC only touches `public.users`, so the Supabase **Auth row survives**: email, phone number, bcrypt password hash, Google/Apple OAuth identities, and sign-in metadata persist indefinitely after a user "deletes" their account. This is the most material erasure defect (GDPR Art. 17 / CCPA §1798.105).

**Fix applied:** migration `00049_gdpr_erasure_and_export_completeness.sql` adds `DELETE FROM auth.users WHERE id = p_user_id;` to the end of `delete_user_account` (`SECURITY DEFINER`, unchanged signature — backward-compatible `CREATE OR REPLACE`). Deleting the auth row also cascades away any residual `public.users` row. Runs with the migration/admin role's privileges on the `auth` schema.

### 5.2 🟠→✅ Data export was incomplete (Right to Access / Portability) — FIXED (`00049`)
`export_user_data()` (`00010_gdpr_export_completeness.sql`, hardened in `00018`) returns profile, memberships, check-ins, requests, notification log, invite tokens (redacted), alerts, receiver settings, and push tokens. It was **never updated** for PII tables added later:
- `location_updates` (00012) — location history
- `care_notes` (00041) — free-text notes about receivers
- `wellness_signals` (00042) — health-derived signals

**Fix applied:** migration `00049` extends `export_user_data` with `location_updates` (subject's coordinates), `care_notes` (notes about or authored by the subject), and `wellness_signals` (the subject's activity signals). Additive JSON keys, backward-compatible `CREATE OR REPLACE`.

### 5.3 Consent management — 🟡 partial
- **Location:** OS permission on-device + server gate `receiver_settings.location_tracking_enabled` (default `false`). Coordinates coarsened to ~110 m before upload (good minimization). *But* the enable toggle is owner-controlled, not held by the data subject being located, and there is **no stored consent record/timestamp**.
- **Analytics:** iOS uses TelemetryDeck (anonymous, hashed) — but there is **no in-app analytics opt-out** and no consent capture.
  Correction, 2026-12-22: no iPhone build has sent analytics, because `TELEMETRY_APP_ID` isn't set anywhere in the project or its workflows. The rest applies once it is.
- **Declared to Apple:** location rounded to 110 m counts as Precise Location in Apple's definition, and battery level was undeclared. Both are corrected in `PrivacyInfo.xcprivacy` for 1.0.9 (`docs/release/ios-1.0.9.md`). The website's privacy policy still has to mention the battery level.
- **No consent-ledger / versioned ToS-&-Privacy acceptance** table anywhere in the schema.

### 5.4 Retention & minimization — ✅ mostly present
- `enforce_data_retention()` daily — check-ins per family `data_retention_days`, notification log > 90 days, expired invites (`00005`).
- `cleanup_old_location_data()` daily — deletes `location_updates` > 7 days (`00012`). Strong minimization on the most sensitive data.
- **Gap:** `care_notes` (free text) and `users.last_battery_level` / `last_seen_at` have **no purge** — they persist until account deletion.

### 5.5 Third-party processors — identified vs. disclosed
In use: Supabase, Contabo/Coolify, Cloudflare, TelemetryDeck, APNs, FCM, Twilio, Apple/Google billing, **Sentry**, **Google Analytics**, and since December 2026 **Resend** (§5.7).
- **Sentry** — now added to the Privacy Policy sub-processor list in this branch.
- **Google Analytics** — still undisclosed and, more importantly, contradicts the policy outright (§6.1). Also note the `_headers` CSP allows GA endpoints but **omits the Sentry ingest host** (`*.ingest.us.sentry.io`), so browser error reporting is currently blocked by CSP — worth reconciling.

### 5.6 Security of processing — ✅ largely solid
RLS enabled on all core + newer PII tables; `SECURITY DEFINER` functions re-check `auth.uid()`; strict CORS/JWT/webhook-secret auth + rate limiting on the edge server; iOS cert pinning; SMS "STOP"; token secrets redacted in export. Encryption-at-rest is deployment config (not in-repo) and could not be independently confirmed; care-note bodies and phone numbers are stored in plaintext columns.

---

### 5.7 Email provider: Resend (added 2026-12-22, TOP-012 and TOP-025)
Resend delivers alert emails and setup reminders (`edge-functions/shared/email.ts`). Nothing is sent
to it until the server has `RESEND_API_KEY`, `EMAIL_FROM` and `EMAIL_LINK_SECRET`.
- **What it receives, per email:** the recipient's confirmed address from `auth.users`, the subject, the text, the unsubscribe link, and an idempotency key made of internal ids. An alert names the person it is about and says they missed a check-in or asked for help, with a one-time "I've got this" link. It has no location, mood or note. A setup reminder names the invited person and has their invite link and setup code.
- **Choice:** alert emails are opt in (`email_preferences.safety_alerts`, a switch in the owner's and the viewer's settings). Setup reminders are opt out (`lifecycle`). Every email has an unsubscribe link for its own category.
- **Kept by us:** one `email_events` row per email for 90 days, without the address or the text. Both tables are in `export_user_data()` and go with the account (`00062`).
- **Disclosed:** Privacy Policy, under Sub-processors, How We Use Your Information and Data Retention.
- **Not verified here:** Resend's own retention of messages and a signed data processing agreement with it.

---

## 6. Items requiring a business / legal decision or real data

### 6.1 🔴→✅ Google Analytics vs. the "no-tracking" promise — FIXED (consent-gated)
Previously `pages/+onRenderHtml.tsx` unconditionally loaded GA4 (`G-J2H67EW9JY`) on every prerendered page while the Cookie Notice/Privacy Policy promised cookieless, no-consent analytics — an ePrivacy/GDPR prior-consent violation and a false published statement.

**Fix applied (per the "keep GA, add consent" decision):**
- GA removed from the prerendered `<head>`; it is now injected client-side **only after opt-in** via `src/lib/consent.ts` + `src/components/CookieConsent.tsx` (mounted in `Layout`).
- Banner offers **Accept analytics / Decline**; choice persisted in `localStorage`. GA is not loaded until Accept, never after Decline, and never when the browser sends a **Global Privacy Control** signal (auto-declined). IP anonymization is enabled.
- Prerender verified: 0 of 39 static HTML pages contain GA; the banner is client-only (not in SSR HTML).
- Cookie Notice and Privacy Policy updated to disclose GA + Google LLC as a processor and describe the opt-in.

**Remaining (deploy config, not code):** the Cloudflare Web Analytics beacon is emitted only when `VITE_CF_ANALYTICS_TOKEN` is set at build time (US-SEO004) — set it in the Cloudflare Pages build environment so cookieless analytics actually reports. Until it is set no beacon ships at all, which means /privacy and /cookies currently describe analytics that is not running; both statements become accurate the moment the token is configured.

### 6.2 🟠 Placeholder business address — **REAL DATA NEEDED**
`1234 Example Street, Salt Lake City, UT 84101` appears in `Privacy.tsx`, `Terms.tsx`, `DMCA.tsx`, and `Footer.tsx` (each flagged *"update as required when finalized"*). GDPR Art. 13 and CCPA require the controller's real identity/contact; the DMCA agent address must be real to be effective. Provide the registered business address (and confirm the legal entity — pages say **Pearson Media LLC d/b/a Daily OK**).

### 6.3 🟠 COPPA / age gating — **DECISION NEEDED**
No birthdate field, age gate, or age verification exists, yet **Kid Mode** (`00014`) implies under-18 (potentially under-13) receivers are onboarded by a parent, with optional location + free-text notes about them. Policies state "13+", but nothing enforces it. Decide: add an age gate / parental-consent capture, or formally restrict onboarding to 13+ with an attestation.

### 6.4 🟡 EU/UK Article 27 representative — **DECISION NEEDED**
The Privacy Policy states no EU/UK establishment and relies on SCCs. If EEA/UK residents are actually served, GDPR/UK-GDPR Art. 27 requires **appointing** a representative (naming them in the policy), not merely stating none exists. Either appoint one, or (if not targeting the EEA/UK) make that explicit and reconsider the EEA-facing language.

---

## 7. Prioritized remediation roadmap

**Done in this branch:** ✅ GA consent-gating + disclosure (§6.1) · ✅ `auth.users` deletion migration (§5.1) · ✅ export-completeness migration (§5.2) · ✅ Sentry disclosure · ✅ all WCAG fixes (§4).

**Still open — needs data / a decision (see §6):**
1. Replace the **placeholder business address** everywhere (§6.2) — needs the real registered address.
2. Decide **COPPA** posture and add enforcement/attestation (§6.3).
3. Appoint (or formally decline) an **EU/UK Art. 27 representative** (§6.4).

**Next (recommended follow-ups):**
4. Add an **in-app analytics opt-out** and a **consent-record** table (§5.3).
5. Add **retention** for `care_notes` / battery / last-seen (§5.4).
6. Set the real **Cloudflare beacon token**; decide whether to allow the **Sentry ingest host** in CSP or remove the Sentry integration (§5.5, §6.1).

**Ongoing:**
7. Device-level **mobile a11y verification** (§4.3) and an **automated a11y CI gate**.

> ⚠️ **Migration release note (per `CLAUDE.md`):** `00049` is backward-compatible (both functions are `CREATE OR REPLACE` with unchanged signatures; export only *adds* JSON keys). It still must ride the normal `develop → release → main` path with production-environment approval and a pre-migration backup — it does not run from this feature branch.

---

## 8. Changes applied in this branch

**Accessibility (website):** `src/index.css` (accessible green tokens for buttons/links, reduced-motion query, focus-target rule), `src/components/Footer.css` (contrast), `src/components/ErrorBoundary.tsx` (button color), `src/components/Layout.tsx` (focusable main), `src/components/Header.tsx` (`aria-controls`), `src/App.tsx` (`RouteFocusManager`), nested-`<main>`→`<div>` on `Privacy/Terms/Cookies/DMCA/Accessibility`, heading order on `Home/Pricing/Support` (+ CSS), `BlogPost.tsx` (image `alt`).

**Google Analytics consent-gating:** new `src/lib/consent.ts` + `src/components/CookieConsent.tsx` (+ `.css`); GA removed from `pages/+onRenderHtml.tsx`; banner mounted in `Layout.tsx`.

**Legal accuracy:** `Privacy.tsx` (disclosed **Sentry** + **Google Analytics** processors, GA consent language), `Cookies.tsx` (GA opt-in section, corrected "no consent" wording), `Accessibility.tsx` (scoped dark-mode claim to the app).

**Backend GDPR:** `supabase/migrations/00049_gdpr_erasure_and_export_completeness.sql` (auth-identity erasure + export completeness).

**Docs:** this report.

**Verification:** `tsc -b` ✅, `vite build` ✅, `vike prerender` ✅ (39 pages, 0 with GA), targeted ESLint on changed files clean (pre-existing admin/BlogPost data-effect lint warnings are unrelated to these changes).

*Not changed here (require the data/decisions in §6): placeholder business address, COPPA enforcement, Art. 27 representative.*
