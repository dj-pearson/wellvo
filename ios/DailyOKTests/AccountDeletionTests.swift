import XCTest
@testable import DailyOK

/// Deleting an account (TOP-026): what the confirmation says, and that a failure
/// changes nothing on the phone. Telling the owner happens on the server, see
/// supabase/tests/test_00069_departure_notices.sql.
@MainActor
final class AccountDeletionTests: XCTestCase {
    private struct ServerDown: Error {}

    private final class Steps {
        var log: [String] = []
        var serverIsDown = false
    }

    private func makeViewModel(_ steps: Steps) -> AuthViewModel {
        let viewModel = AuthViewModel(bootstrap: false)
        viewModel.accountDeletionDependencies = AccountDeletionDependencies(
            deleteOnServer: {
                steps.log.append("delete")
                if steps.serverIsDown { throw ServerDown() }
            },
            clearReminders: { steps.log.append("reminders") }
        )
        viewModel.signOutDependencies = SignOutDependencies(
            deactivatePushToken: { steps.log.append("push token") },
            revokeServerSession: { throw ServerDown() }, // The account is gone by now.
            resetBiometric: { steps.log.append("biometric") },
            stopHeartbeat: { steps.log.append("heartbeat") },
            resetReconcileLatch: { steps.log.append("latch") },
            clearSharedSession: { steps.log.append("shared session") }
        )
        viewModel.authState = .authenticated
        viewModel.email = "someone@example.com"
        return viewModel
    }

    func testDeletingSignsOutAndClearsReminders() async {
        let steps = Steps()
        let viewModel = makeViewModel(steps)

        await viewModel.deleteAccount()

        XCTAssertEqual(steps.log, ["delete", "reminders", "push token", "biometric", "heartbeat", "latch", "shared session"])
        XCTAssertEqual(viewModel.authState, .unauthenticated)
        XCTAssertNil(viewModel.accountDeletionError)
        XCTAssertFalse(viewModel.isDeletingAccount)
    }

    func testAFailureIsShownAndLeavesThePersonSignedIn() async {
        let steps = Steps()
        steps.serverIsDown = true
        let viewModel = makeViewModel(steps)

        await viewModel.deleteAccount()

        XCTAssertEqual(steps.log, ["delete"], "nothing on this phone may change")
        XCTAssertEqual(viewModel.authState, .authenticated)
        XCTAssertEqual(viewModel.email, "someone@example.com")
        XCTAssertEqual(viewModel.accountDeletionError?.contains("still signed in"), true)
        XCTAssertFalse(viewModel.isDeletingAccount)

        steps.serverIsDown = false
        await viewModel.deleteAccount()
        XCTAssertEqual(viewModel.authState, .unauthenticated)
        XCTAssertNil(viewModel.accountDeletionError)
    }

    func testOnlyTheWholeWordConfirms() {
        for text in ["DELETE", "delete", " Delete \n"] {
            XCTAssertTrue(AccountDeletion.isConfirmed(text), text)
        }
        for text in ["", " ", "DELET", "DELETE it", "YES"] {
            XCTAssertFalse(AccountDeletion.isConfirmed(text), text)
        }
    }

    func testEachWarningSaysWhatItMeansForTheFamily() {
        let warnings = AccountDeletion.allCases.map { $0.warning(hasSubscription: false) }
        XCTAssertEqual(Set(warnings).count, AccountDeletion.allCases.count)
        for warning in warnings {
            XCTAssertTrue(warning.contains("permanently delete your account"), warning)
            XCTAssertTrue(warning.contains("Type DELETE to confirm"), warning)
            XCTAssertFalse(warning.contains("subscription"), warning)
        }
        let receiver = AccountDeletion.receiver.warning(hasSubscription: false)
        XCTAssertTrue(receiver.contains("your family won't be alerted if something is wrong"), receiver)
        for who in [AccountDeletion.receiver, .viewer] {
            let warning = who.warning(hasSubscription: false)
            XCTAssertTrue(warning.contains("you have left Daily OK"), warning)
        }
        let owner = AccountDeletion.owner.warning(hasSubscription: false)
        XCTAssertTrue(owner.contains("remove all members"), owner)
        XCTAssertFalse(owner.contains("We'll tell"), owner)
    }

    func testWhoeverPaysIsToldThatBillingGoesOn() {
        for who in AccountDeletion.allCases {
            let warning = who.warning(hasSubscription: true)
            XCTAssertTrue(warning.contains("does NOT cancel your App Store subscription"), warning)
        }
    }
}
