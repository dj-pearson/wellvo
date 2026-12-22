import Foundation
import Supabase

actor FamilyService {
    static let shared = FamilyService()

    private var supabase: SupabaseClient { SupabaseService.shared.client }

    /// Idempotent: reuses the caller's earliest owned family (renaming it if
    /// the name changed) instead of inserting another `families` row, then
    /// makes sure the owner's membership row exists. Onboarding drives the
    /// same steps individually through `OnboardingFamilyDependencies`.
    func createFamily(name: String) async throws -> Family {
        let family: Family
        if let existing = try await ownedFamily() {
            if existing.name == name {
                family = existing
            } else {
                family = try await renameFamily(id: existing.id, name: name)
            }
        } else {
            family = try await insertFamily(name: name)
        }
        try await ensureOwnerMembership(familyId: family.id)
        return family
    }

    /// Inserts a new `families` row only. Callers must look for an existing
    /// owned family first (`ownedFamily()`) — a second row orphans every
    /// invite sent to it, because `getFamily()` resolves to the earliest one.
    func insertFamily(name: String) async throws -> Family {
        guard let session = try? await supabase.auth.session else {
            throw FamilyError.notAuthenticated
        }

        // Initial *unpaid* limits. We deliberately do NOT grant a paid tier here:
        // a new family starts with a single-receiver allowance, and the
        // subscription webhook upgrades `subscription_tier` / `max_receivers` /
        // `max_viewers` once a purchase is verified. (The `free` tier is the
        // grandfathered unpaid state; gating elsewhere checks the paid tiers via
        // SubscriptionService.hasAccess and the family's max_receivers.)
        let family: Family = try await supabase
            .from("families")
            .insert([
                "name": name,
                "owner_id": session.user.id.uuidString,
                "subscription_tier": SubscriptionTier.free.rawValue,
                "subscription_status": SubscriptionStatus.active.rawValue,
                "max_receivers": "1",
                "max_viewers": "0",
            ])
            .select()
            .single()
            .execute()
            .value

        return family
    }

    /// The earliest family the current user OWNS, or nil. Same ordering as
    /// `getFamily()` so onboarding reuses exactly the family every other screen
    /// resolves to. Deliberately ignores receiver/viewer memberships — those
    /// families belong to someone else.
    func ownedFamily() async throws -> Family? {
        guard let session = try? await supabase.auth.session else {
            throw FamilyError.notAuthenticated
        }
        let families: [Family] = try await supabase
            .from("families")
            .select()
            .eq("owner_id", value: session.user.id.uuidString)
            .order("created_at", ascending: true)
            .limit(1)
            .execute()
            .value
        return families.first
    }

    /// Renames a family the caller owns (RLS: "Owners can update own
    /// families"; the 00051 guard trigger leaves privileged columns untouched).
    func renameFamily(id: UUID, name: String) async throws -> Family {
        let family: Family = try await supabase
            .from("families")
            .update(["name": name])
            .eq("id", value: id.uuidString)
            .select()
            .single()
            .execute()
            .value
        return family
    }

    /// Inserts the owner's own `family_members` row unless it already exists.
    /// Safe to retry after a partial failure: `family_members` is
    /// UNIQUE(family_id, user_id), so a blind re-insert would fail forever.
    func ensureOwnerMembership(familyId: UUID) async throws {
        guard let session = try? await supabase.auth.session else {
            throw FamilyError.notAuthenticated
        }

        let existing: [FamilyMember] = try await supabase
            .from("family_members")
            .select()
            .eq("family_id", value: familyId.uuidString)
            .eq("user_id", value: session.user.id.uuidString)
            .limit(1)
            .execute()
            .value
        guard existing.isEmpty else { return }

        try await supabase
            .from("family_members")
            .insert([
                "family_id": familyId.uuidString,
                "user_id": session.user.id.uuidString,
                "role": UserRole.owner.rawValue,
                "status": MemberStatus.active.rawValue,
            ])
            .execute()
    }

    func getFamily() async throws -> Family? {
        guard let session = try? await supabase.auth.session else { return nil }

        // Pick the earliest-created family the user owns so both devices (owner
        // + receiver) deterministically resolve to the same family when stray
        // duplicates exist in the DB.
        let families: [Family] = try await supabase
            .from("families")
            .select()
            .eq("owner_id", value: session.user.id.uuidString)
            .order("created_at", ascending: true)
            .limit(1)
            .execute()
            .value

        if let family = families.first { return family }

        // Check if user is a member of a family — earliest join wins for the
        // same reason as above.
        let memberships: [FamilyMember] = try await supabase
            .from("family_members")
            .select()
            .eq("user_id", value: session.user.id.uuidString)
            .eq("status", value: MemberStatus.active.rawValue)
            .order("joined_at", ascending: true)
            .execute()
            .value

        guard let membership = WatchOver.homeMembership(memberships) else { return nil }

        let family: Family = try await supabase
            .from("families")
            .select()
            .eq("id", value: membership.familyId.uuidString)
            .single()
            .execute()
            .value

        return family
    }

    /// Returns the current user's role in their family, or nil if they have no
    /// membership. Used on every launch to route owners, receivers and viewers.
    ///
    /// THROWS when the lookup fails. It used to swallow errors with `try?` and
    /// return nil, and ContentView treats nil as "no family yet" — so a receiver
    /// who opened the app offline was shown the owner's screens. Only a
    /// successful, empty answer means nil now.
    func getCurrentUserRole() async throws -> UserRole? {
        try await getCurrentHome()?.role
    }

    /// `getCurrentUserRole()`, plus who checks in to the family of an owner.
    func getCurrentHome() async throws -> UserHome? {
        // A session that can't be loaded (offline with an expired access token)
        // is a failed lookup, not "no family".
        let session = try await supabase.auth.session

        // If the user owns any family, they are an owner. This takes precedence
        // over any receiver/viewer memberships they may also hold (e.g. if the
        // same account was invited into another family for testing).
        let ownedFamilies: [Family] = try await supabase
            .from("families")
            // Whole rows: `Family` can't be decoded from the id alone, so asking for
            // only that failed for every owner. The earliest, as in `getFamily()`.
            .select()
            .eq("owner_id", value: session.user.id.uuidString)
            .order("created_at", ascending: true)
            .limit(1)
            .execute()
            .value

        if let owned = ownedFamilies.first {
            return UserHome(role: .owner, familyMode: owned.mode ?? .family)
        }

        let members: [FamilyMember] = try await supabase
            .from("family_members")
            .select()
            .eq("user_id", value: session.user.id.uuidString)
            .eq("status", value: MemberStatus.active.rawValue)
            // The enum's order is owner, receiver, viewer. Someone who checks in to one
            // family and gets alerts about another needs the check-in screen.
            .order("role")
            .limit(1)
            .execute()
            .value

        return members.first.map { UserHome(role: $0.role) }
    }

    // MARK: - 'For myself' (solo families)

    private struct SetFamilyModeParams: Encodable {
        let p_family_id: String
        let p_mode: String
        let p_checkin_time: String?
        let p_timezone: String?
    }

    /// Owner only. Starting solo sets their own daily schedule, with alerts on;
    /// repeating it only changes the time. Leaving turns their check-ins off and
    /// removes the viewers the paid plan doesn't cover.
    func setFamilyMode(
        _ mode: FamilyMode, familyId: UUID, checkinTime: String? = nil, timezone: String? = nil
    ) async throws -> FamilyModeStatus {
        try await supabase
            .rpc("set_family_mode", params: SetFamilyModeParams(
                p_family_id: familyId.uuidString,
                p_mode: mode.rawValue,
                p_checkin_time: checkinTime,
                p_timezone: timezone
            ))
            .execute()
            .value
    }

    func familyModeStatus(familyId: UUID) async throws -> FamilyModeStatus {
        try await supabase
            .rpc("family_mode_status", params: ["p_family_id": familyId.uuidString])
            .execute()
            .value
    }

    /// The signed-in user's own check-in settings in this family.
    func ownReceiverSettings(familyId: UUID) async throws -> ReceiverSettings {
        let session = try await supabase.auth.session
        let members: [FamilyMember] = try await supabase
            .from("family_members")
            .select()
            .eq("user_id", value: session.user.id.uuidString)
            .eq("family_id", value: familyId.uuidString)
            .limit(1)
            .execute()
            .value
        guard let member = members.first else { throw FamilyError.familyNotFound }
        return try await supabase
            .from("receiver_settings")
            .select()
            .eq("family_member_id", value: member.id.uuidString)
            .single()
            .execute()
            .value
    }

    /// Returns the saved row, so an update that matched nothing throws instead of
    /// passing for a success.
    func updateReceiverSettings(id: UUID, updates: [String: String]) async throws -> ReceiverSettings {
        try await supabase
            .from("receiver_settings")
            .update(updates)
            .eq("id", value: id.uuidString)
            .select()
            .single()
            .execute()
            .value
    }

    // MARK: - People who get alerts (POST /family-viewers, owner only)

    func viewers(familyId: UUID) async throws -> FamilyViewerList {
        try await EdgeFunctionsClient.invoke(
            "family-viewers",
            body: ["action": "list", "family_id": familyId.uuidString]
        )
    }

    /// Records the invite and returns the text for the user's phone to send.
    func inviteViewer(familyId: UUID, name: String, phone: String) async throws -> InviteDetails {
        let response: ViewerInviteResponse = try await EdgeFunctionsClient.invoke(
            "family-viewers",
            body: ["action": "invite", "family_id": familyId.uuidString, "name": name, "phone": phone]
        )
        return InviteDetails(
            phone: phone,
            message: response.inviteMessage,
            pairingCode: response.pairingCode,
            inviteLink: response.inviteLink
        )
    }

    func revokeViewerInvite(familyId: UUID, inviteId: UUID) async throws {
        try await EdgeFunctionsClient.invoke(
            "family-viewers",
            body: ["action": "revoke_invite", "family_id": familyId.uuidString, "invite_id": inviteId.uuidString]
        )
    }

    func removeViewer(familyId: UUID, userId: UUID) async throws {
        try await EdgeFunctionsClient.invoke(
            "family-viewers",
            body: ["action": "remove", "family_id": familyId.uuidString, "user_id": userId.uuidString]
        )
    }

    // MARK: - Who this user watches over

    private struct FamilyIdRow: Decodable {
        let family_id: UUID
    }

    private struct CheckedInAtRow: Decodable {
        let checked_in_at: Date
    }

    /// Everyone this user gets alerts about, in every family where they are a viewer.
    func watchedPeople() async throws -> [WatchedPerson] {
        let me = try await supabase.auth.session.user.id
        let rows: [FamilyIdRow] = try await supabase
            .from("family_members")
            .select("family_id")
            .eq("user_id", value: me.uuidString)
            .eq("role", value: UserRole.viewer.rawValue)
            .eq("status", value: MemberStatus.active.rawValue)
            .execute()
            .value
        let ids = rows.map(\.family_id.uuidString)
        guard !ids.isEmpty else { return [] }

        let families: [Family] = try await supabase
            .from("families")
            .select()
            .in("id", values: ids)
            .execute()
            .value
        let members: [FamilyMember] = try await supabase
            .from("family_members")
            .select("*, users(*)")
            .in("family_id", values: ids)
            .eq("status", value: MemberStatus.active.rawValue)
            .execute()
            .value
        return WatchOver.people(me: me, families: families, members: members)
    }

    /// nil when they never checked in.
    func lastCheckIn(of person: WatchedPerson) async throws -> Date? {
        let rows: [CheckedInAtRow] = try await supabase
            .from("checkins")
            .select("checked_in_at")
            .eq("receiver_id", value: person.userId.uuidString)
            .eq("family_id", value: person.familyId.uuidString)
            .order("checked_in_at", ascending: false)
            .limit(1)
            .execute()
            .value
        return rows.first?.checked_in_at
    }

    func getFamilyMembers(familyId: UUID) async throws -> [FamilyMember] {
        let members: [FamilyMember] = try await supabase
            .from("family_members")
            .select("*, users(*)")
            .eq("family_id", value: familyId.uuidString)
            .execute()
            .value

        return members
    }

    /// Create a pending invite for a receiver and return everything the app
    /// needs to deliver it *natively* from the owner's own device.
    ///
    /// The invitation is no longer sent server-side via Twilio: an invite goes
    /// to someone who hasn't opted into our A2P 10DLC campaign, so it can't ride
    /// the approved sender (Twilio won't approve it). Instead the backend just
    /// records the invite (so phone-based auto-join works) and hands back a
    /// pre-composed message the caller drops into the iOS Messages composer, so
    /// the text comes from the owner's personal number. The Twilio campaign is
    /// reserved for escalation alerts only.
    @discardableResult
    func inviteReceiver(familyId: UUID, name: String, phone: String, checkinTime: String) async throws -> InviteDetails {
        let response: InviteResponse = try await EdgeFunctionsClient.invoke(
            "invite-receiver",
            body: [
                "family_id": familyId.uuidString,
                "name": name,
                "phone": phone,
                "checkin_time": checkinTime,
            ]
        )

        // Prefer the server-composed body (keeps the copy in one place), but
        // fall back to a locally-built message so an older backend that doesn't
        // return `invite_message` still produces a sendable invite.
        let message = response.inviteMessage ?? InviteDetails.fallbackMessage(
            name: name,
            pairingCode: response.pairingCode
        )

        return InviteDetails(
            phone: phone,
            message: message,
            pairingCode: response.pairingCode,
            inviteLink: response.inviteLink
        )
    }

    /// Invites to check in that nobody has used yet and that haven't expired:
    /// "waiting to join". Those to get alerts come with `viewers(familyId:)`.
    /// Read straight from invite_tokens (owners have RLS read on their own
    /// family's invites). A re-send expires the earlier invite server-side, so
    /// each person appears once.
    func pendingInvites(familyId: UUID) async throws -> [PendingInvite] {
        // Filtered here rather than with IS NULL / > filters so this only uses
        // query builders already exercised elsewhere in the app. Expired rows
        // are purged nightly (00005), so the recent window is small.
        let recent: [PendingInvite] = try await supabase
            .from("invite_tokens")
            .select("id, name, phone, role, checkin_time, pairing_code, created_at, expires_at, used_by")
            .eq("family_id", value: familyId.uuidString)
            .order("created_at", ascending: false)
            .limit(50)
            .execute()
            .value
        return PendingInvite.waitingToCheckIn(recent, now: Date())
    }

    /// Cancel an invite: its link and setup code stop working at once. Expires
    /// it rather than deleting it, so the record of what was sent remains.
    func cancelInvite(id: UUID) async throws {
        try await supabase
            .from("invite_tokens")
            .update(["expires_at": ISO8601DateFormatter().string(from: Date())])
            .eq("id", value: id.uuidString)
            .execute()
    }

    func removeMember(memberId: UUID) async throws {
        try await supabase
            .from("family_members")
            .update(["status": MemberStatus.deactivated.rawValue])
            .eq("id", value: memberId.uuidString)
            .execute()
    }

    /// Accept an invite link. Returns what the server says about the family
    /// joined (both fields are nil against an older backend).
    ///
    /// `accepts_viewer`, here and below: this build opens the viewer home for a viewer
    /// invite. Without it the server refuses those and asks for an app update.
    @discardableResult
    func acceptInvite(token: String) async throws -> JoinDetails {
        let response: JoinDetailsResponse = try await EdgeFunctionsClient.invoke(
            "invite-receiver",
            body: [
                "action": "accept",
                "token": token,
                "timezone": TimeZone.current.identifier,
                "accepts_viewer": "true",
            ]
        )
        return JoinDetails(
            checkinTime: response.checkinTime,
            ownerName: response.ownerName,
            role: UserRole(joinedAs: response.role)
        )
    }

    /// What an invite is for, before anyone accepts it. A server without this route
    /// answers 404 and joins nobody.
    func previewInvite(_ source: InviteSource) async throws -> InvitePreview {
        var body = ["accepts_viewer": "true"]
        switch source {
        case .link(let token): body["token"] = token
        case .code(let code): body["code"] = code
        }
        return try await EdgeFunctionsClient.invoke("preview-invite", body: body)
    }

    /// Redeem a 6-digit pairing code (iPad / alternate-device setup).
    /// Returns the join result from the server.
    func redeemPairingCode(_ code: String) async throws -> RedeemCodeResponse {
        try await EdgeFunctionsClient.invoke(
            "redeem-code",
            body: ["code": code, "timezone": TimeZone.current.identifier, "accepts_viewer": "true"]
        )
    }

    /// Check if the authenticated user's phone matches a pending invite and auto-join.
    /// Returns the auto-join result, or nil if no match found.
    func checkAutoJoin() async throws -> AutoJoinResult? {
        // The device zone lets the server schedule check-ins at the receiver's
        // local time from the first day (optional field; older servers ignore it).
        let data: AutoJoinResponse = try await EdgeFunctionsClient.invoke(
            "auto-join",
            body: ["timezone": TimeZone.current.identifier, "accepts_viewer": "true"]
        )

        // A match with no family_id is not actionable — emitting an empty string
        // would just make a downstream UUID(uuidString:) fail. Treat it as "no
        // match" instead.
        guard data.matched, let familyId = data.familyId, !familyId.isEmpty else { return nil }

        return AutoJoinResult(
            familyId: familyId,
            role: data.role ?? "receiver",
            checkinTime: data.checkinTime,
            ownerName: data.ownerName
        )
    }
}

/// Everything the UI needs to hand an invite to the native iOS Messages
/// composer. `Identifiable` so views can drive a `.sheet(item:)` from it.
struct InviteDetails: Identifiable {
    let id = UUID()
    /// Recipient phone number, as the owner typed it (the composer normalizes).
    let phone: String
    /// Pre-composed message body — App Store link + optional pairing code.
    let message: String
    let pairingCode: String?
    let inviteLink: String?

    /// Local fallback body used only when the backend doesn't return a
    /// server-composed `invite_message` (older edge-functions build). Kept in
    /// sync with the server copy in `invite-receiver`. No STOP/HELP footer — this
    /// is a person-to-person message from the owner's own number, not A2P.
    static func fallbackMessage(name: String, pairingCode: String?) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let greeting = trimmed.isEmpty ? "Hi!" : "Hi \(trimmed)!"
        var body =
            "\(greeting) I'd like to check in with you every day using Daily OK. " +
            "Download the app and sign in with this phone number and we'll be " +
            "connected automatically: https://apps.apple.com/app/daily-ok/id6742044109"
        if let code = pairingCode, !code.isEmpty {
            body += "\n\nSetting up on an iPad? Use this code: \(code)"
        }
        return body
    }
}

/// An invite that has been sent but not yet used.
struct PendingInvite: Decodable, Identifiable, Equatable {
    let id: UUID
    let name: String?
    let phone: String?
    let role: String?
    /// Postgres TIME, e.g. "08:30:00".
    let checkinTime: String?
    let pairingCode: String?
    let createdAt: Date
    let expiresAt: Date
    let usedBy: UUID?

    enum CodingKeys: String, CodingKey {
        case id, name, phone, role
        case checkinTime = "checkin_time"
        case pairingCode = "pairing_code"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case usedBy = "used_by"
    }

    static func waitingToCheckIn(_ invites: [PendingInvite], now: Date) -> [PendingInvite] {
        invites.filter { $0.usedBy == nil && $0.expiresAt > now && $0.role != UserRole.viewer.rawValue }
    }
}

/// Raw decode of the `invite-receiver` response.
struct InviteResponse: Decodable {
    let success: Bool?
    let inviteToken: String?
    let inviteLink: String?
    let pairingCode: String?
    let inviteMessage: String?

    enum CodingKeys: String, CodingKey {
        case success
        case inviteToken = "invite_token"
        case inviteLink = "invite_link"
        case pairingCode = "pairing_code"
        case inviteMessage = "invite_message"
    }
}

struct RedeemCodeResponse: Decodable {
    let success: Bool?
    let alreadyMember: Bool?
    let familyId: String?
    let role: String?
    let checkinTime: String?
    let name: String?
    let ownerName: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case success
        case alreadyMember = "already_member"
        case familyId = "family_id"
        case role
        case checkinTime = "checkin_time"
        case name
        case ownerName = "owner_name"
        case error
    }
}

struct AutoJoinResponse: Decodable {
    let matched: Bool
    let alreadyMember: Bool?
    let familyId: String?
    let role: String?
    let checkinTime: String?
    let ownerName: String?

    enum CodingKeys: String, CodingKey {
        case matched
        case alreadyMember = "already_member"
        case familyId = "family_id"
        case role
        case checkinTime = "checkin_time"
        case ownerName = "owner_name"
    }
}

struct AutoJoinResult {
    let familyId: String
    let role: String
    let checkinTime: String?
    var ownerName: String? = nil
}

/// What a successful join tells the onboarding screen.
struct JoinDetails {
    let checkinTime: String?
    let ownerName: String?
    let role: UserRole
}

/// Raw decode of a successful invite-receiver accept.
struct JoinDetailsResponse: Decodable {
    let checkinTime: String?
    let ownerName: String?
    let role: String?

    enum CodingKeys: String, CodingKey {
        case role
        case checkinTime = "checkin_time"
        case ownerName = "owner_name"
    }
}

/// "08:30" or "08:30:00" (the server sends Postgres TIME) → locale-aware short
/// time ("8:30 AM"). Falls back to the input if it can't be parsed.
func formatCheckinTimeForDisplay(_ time: String) -> String {
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "HH:mm"
    guard let date = parser.date(from: String(time.prefix(5))) else { return time }
    let display = DateFormatter()
    display.timeStyle = .short
    display.dateStyle = .none
    return display.string(from: date)
}

enum FamilyError: LocalizedError {
    case notAuthenticated
    case familyNotFound
    case memberLimitReached

    var errorDescription: String? {
        switch self {
        case .notAuthenticated: return "You must be signed in"
        case .familyNotFound: return "Family not found"
        case .memberLimitReached: return "You've reached the maximum number of members for your plan"
        }
    }
}
