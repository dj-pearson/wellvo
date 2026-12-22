import Foundation
import Supabase

/// The signed-in user's choice about alert emails, and where they would go.
struct AlertEmailSettings: Equatable {
    var isOn: Bool
    /// nil when the account has no confirmed address, so no email can be sent.
    var address: String?
}

/// Reads and writes `email_preferences.safety_alerts` (migration 00062).
enum AlertEmailService {
    private struct Row: Decodable {
        let safety_alerts: Bool
    }

    /// Without `lifecycle`, so the upsert leaves the other category as it is.
    private struct Change: Encodable {
        let user_id: String
        let safety_alerts: Bool
        let updated_at: String
    }

    private struct ServerHealth: Decodable {
        /// Missing on servers from before this field.
        let alert_emails: Bool?
    }

    /// Whether the server has an email provider. Without one the switch would promise
    /// emails that never come.
    static func serverSendsEmails() async throws -> Bool {
        let health: ServerHealth = try await EdgeFunctionsClient.invoke("health")
        return health.alert_emails == true
    }

    /// nil when the server can't send alert emails, or has no `email_preferences`
    /// table yet.
    static func load() async throws -> AlertEmailSettings? {
        guard try await serverSendsEmails() else { return nil }
        let client = SupabaseService.shared.client
        let session = try await client.auth.session
        let rows: [Row]
        do {
            rows = try await client
                .from("email_preferences")
                .select("safety_alerts")
                .eq("user_id", value: session.user.id.uuidString)
                .execute()
                .value
        } catch let error as PostgrestError where isMissingTable(code: error.code) {
            return nil
        }
        // Asks the server: the session can hold the user as they were at sign-in,
        // before they confirmed an address.
        let user = (try? await client.auth.user()) ?? session.user
        return AlertEmailSettings(
            // No row means the default, which is off.
            isOn: rows.first?.safety_alerts ?? false,
            address: confirmedAddress(email: user.email, confirmedAt: user.emailConfirmedAt)
        )
    }

    static func save(_ isOn: Bool) async throws {
        let client = SupabaseService.shared.client
        let session = try await client.auth.session
        try await client
            .from("email_preferences")
            .upsert(
                Change(
                    user_id: session.user.id.uuidString,
                    safety_alerts: isOn,
                    updated_at: ISO8601DateFormatter().string(from: Date())
                ),
                onConflict: "user_id"
            )
            .execute()
    }

    /// PostgREST's and Postgres's codes for "no such table".
    static func isMissingTable(code: String?) -> Bool {
        code == "PGRST205" || code == "42P01"
    }

    /// The rule of `email_address_for()` in 00062. Not `users.email`, which the app
    /// can set to anything, and not `confirmedAt`, which a phone number also sets.
    static func confirmedAddress(email: String?, confirmedAt: Date?) -> String? {
        guard confirmedAt != nil,
              let email = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return email
    }
}
