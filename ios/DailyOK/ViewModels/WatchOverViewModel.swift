import SwiftUI

/// Holds the alert a tapped notification is about until there is a home to open it
/// over. On a cold start the tap arrives before the user is known.
@MainActor
final class AlertTapInbox: ObservableObject {
    static let shared = AlertTapInbox()
    @Published var pending: AlertTap?
}

struct WatchOverDependencies {
    var people: @MainActor () async throws -> [WatchedPerson]
    /// nil when they never checked in.
    var lastCheckIn: @MainActor (_ person: WatchedPerson) async throws -> Date?

    @MainActor
    static var live: WatchOverDependencies {
        WatchOverDependencies(
            people: { try await FamilyService.shared.watchedPeople() },
            lastCheckIn: { person in try await FamilyService.shared.lastCheckIn(of: person) }
        )
    }
}

/// Who this user gets alerts about, in every family where they are a viewer.
@MainActor
final class WatchOverViewModel: ObservableObject {
    enum LastCheckIn: Equatable {
        case never
        case at(Date)
    }

    /// nil until it has loaded. Never read it as "nobody".
    @Published private(set) var people: [WatchedPerson]?
    /// By `WatchedPerson.id`. Missing while loading and when it couldn't be read.
    @Published private(set) var lastCheckIns: [String: LastCheckIn] = [:]
    @Published private(set) var failed = false
    /// The person a tapped alert is about.
    @Published private(set) var alertAbout: UUID?
    /// An alert opened the list over the home screen.
    @Published private(set) var isAlertOpen = false

    private let dependencies: WatchOverDependencies

    init(dependencies: WatchOverDependencies? = nil) {
        self.dependencies = dependencies ?? .live
    }

    /// The person the alert is about first.
    var ordered: [WatchedPerson] {
        let all = people ?? []
        return all.filter { $0.userId == alertAbout } + all.filter { $0.userId != alertAbout }
    }

    func load() async {
        failed = false
        do {
            people = try await dependencies.people()
        } catch {
            people = nil
            failed = true
            return
        }
        await loadLastCheckIns()
    }

    /// Opens on the person the alert is about when this user watches over them. An alert
    /// about someone in their own family leaves the home screen, which shows them.
    func open(_ tap: AlertTap, role: UserRole) async {
        close()
        alertAbout = tap.receiverId
        let found: [WatchedPerson]?
        do {
            found = try await dependencies.people()
        } catch {
            found = nil
        }
        // Signed out, or another alert was tapped, in the meantime.
        guard alertAbout == tap.receiverId else { return }
        guard let found else {
            failed = true
            isAlertOpen = tap.opensWhenUnknown(role: role)
            return
        }
        guard found.contains(where: { $0.userId == tap.receiverId }) else {
            close()
            return
        }
        people = found
        isAlertOpen = true
        await loadLastCheckIns()
    }

    func close() {
        isAlertOpen = false
        alertAbout = nil
        people = nil
        lastCheckIns = [:]
        failed = false
    }

    private func loadLastCheckIns() async {
        for person in people ?? [] {
            do {
                if let date = try await dependencies.lastCheckIn(person) {
                    lastCheckIns[person.id] = .at(date)
                } else {
                    lastCheckIns[person.id] = .never
                }
            } catch {
                // Say nothing about when, rather than something wrong.
            }
        }
    }
}
