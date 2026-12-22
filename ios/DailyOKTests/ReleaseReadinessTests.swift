import XCTest
@testable import DailyOK

/// Unit coverage for the safety-critical encode/decode/retry paths hardened in
/// the iOS release-readiness pass (US-IOS110). These are pure and runnable
/// without a device, StoreKit, or the network.
final class ReleaseReadinessTests: XCTestCase {

    private func isoDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - TOP-018: one version and build number

    /// App Store Connect refuses an app whose widgets, extension or watch app carry
    /// another version than the app.
    func testEverythingInsideTheAppHasTheAppsVersionAndBuild() throws {
        let app = Bundle.main.bundleURL
        let folders = ["PlugIns", "Watch"].map { app.appendingPathComponent($0) }
        var embedded: [URL] = []
        for folder in folders {
            let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            embedded += found.filter { ["appex", "app"].contains($0.pathExtension) }
        }
        XCTAssertFalse(embedded.isEmpty, "The app should hold its widgets and notification extension")

        for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
            let expected = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            for url in embedded {
                let bundle = try XCTUnwrap(Bundle(url: url))
                XCTAssertEqual(bundle.object(forInfoDictionaryKey: key) as? String, expected, "\(url.lastPathComponent) \(key)")
            }
        }
    }

    // MARK: - US-IOS078: numeric request fields serialize as JSON numbers

    func testJSONValueSerializesNumbersUnquoted() throws {
        let body: [String: JSONValue] = [
            "latitude": .double(37.7759),
            "battery_level": .double(0.5),
            "family_id": .string("abc-123"),
        ]
        let data = try JSONEncoder().encode(body)
        let json = String(data: data, encoding: .utf8)!
        // Numbers must NOT be quoted (the server validators require typeof number).
        XCTAssertTrue(json.contains("37.7759"))
        XCTAssertFalse(json.contains("\"37.7759\""))
        XCTAssertFalse(json.contains("\"0.5\""))
        // Strings stay quoted.
        XCTAssertTrue(json.contains("\"abc-123\""))
    }

    func testJSONValueDoubleValueParsesAllForms() {
        XCTAssertEqual(JSONValue.int(3).doubleValue, 3)
        XCTAssertEqual(JSONValue.double(2.5).doubleValue, 2.5)
        XCTAssertEqual(JSONValue.string("4.5").doubleValue, 4.5)
        XCTAssertNil(JSONValue.string("nope").doubleValue)
        XCTAssertNil(JSONValue.bool(true).doubleValue)
    }

    // MARK: - US-IOS087: forgiving CheckIn enum decoding

    func testCheckInDecodesUnknownSourceAndResponseTypeWithoutThrowing() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "receiver_id": "\(UUID().uuidString)",
          "family_id": "\(UUID().uuidString)",
          "checked_in_at": "2026-06-10T08:00:00Z",
          "source": "some_future_surface",
          "response_type": "brand_new_type"
        }
        """.data(using: .utf8)!
        let checkIn = try isoDecoder().decode(CheckIn.self, from: json)
        XCTAssertEqual(checkIn.source, .app)            // unknown -> safe default
        XCTAssertEqual(checkIn.responseType, .ok)       // unknown -> success, not failure
    }

    func testCheckInDecodesKnownNewSurfaceSources() throws {
        for raw in ["widget", "control", "siri"] {
            let json = """
            {"id":"\(UUID().uuidString)","receiver_id":"\(UUID().uuidString)",
             "family_id":"\(UUID().uuidString)","checked_in_at":"2026-06-10T08:00:00Z",
             "source":"\(raw)"}
            """.data(using: .utf8)!
            let checkIn = try isoDecoder().decode(CheckIn.self, from: json)
            XCTAssertEqual(checkIn.source.rawValue, raw)
        }
    }

    // MARK: - US-IOS101: Mood unknown decode

    func testMoodDecodesUnknownToUnknownNotNeutral() throws {
        let value = try JSONDecoder().decode(Mood.self, from: "\"telepathic\"".data(using: .utf8)!)
        XCTAssertEqual(value, .unknown)
        let known = try JSONDecoder().decode(Mood.self, from: "\"happy\"".data(using: .utf8)!)
        XCTAssertEqual(known, .happy)
    }

    // MARK: - US-IOS079: forgiving DailyOKAlert.data decoding

    func testAlertDecodesHeterogeneousDataWithStringAndNumber() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "family_id": "\(UUID().uuidString)",
          "receiver_id": "\(UUID().uuidString)",
          "type": "low_battery",
          "title": "Low battery",
          "message": "Phone battery is low",
          "is_read": false,
          "created_at": "2026-06-10T08:00:00Z",
          "data": { "battery_level": 0.12, "last_seen_at": "2026-06-10T07:55:00Z" }
        }
        """.data(using: .utf8)!
        let alert = try isoDecoder().decode(DailyOKAlert.self, from: json)
        XCTAssertEqual(alert.data?["battery_level"]?.doubleValue, 0.12)
        XCTAssertEqual(alert.data?["last_seen_at"]?.stringValue, "2026-06-10T07:55:00Z")
    }

    func testAlertArrayDecodeSurvivesOneMalformedDataPayload() throws {
        // One alert with a non-object `data` must not blank the whole array.
        let id1 = UUID().uuidString, id2 = UUID().uuidString
        let fam = UUID().uuidString, rec = UUID().uuidString
        let json = """
        [
          {"id":"\(id1)","family_id":"\(fam)","receiver_id":"\(rec)","type":"low_battery",
           "title":"A","message":"a","is_read":false,"created_at":"2026-06-10T08:00:00Z",
           "data": 42},
          {"id":"\(id2)","family_id":"\(fam)","receiver_id":"\(rec)","type":"time_drift",
           "title":"B","message":"b","is_read":false,"created_at":"2026-06-10T08:00:00Z",
           "data": {"drift_hours": 2.0}}
        ]
        """.data(using: .utf8)!
        let alerts = try isoDecoder().decode([DailyOKAlert].self, from: json)
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(alerts[1].data?["drift_hours"]?.doubleValue, 2.0)
    }

    // MARK: - US-IOS088: retry classification

    func testHTTP4xxIsNonRetryableExcept408And429() {
        XCTAssertTrue(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 400, body: "")))
        XCTAssertTrue(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 403, body: "")))
        XCTAssertTrue(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 404, body: "")))
        XCTAssertFalse(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 408, body: "")))
        XCTAssertFalse(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 429, body: "")))
        // 5xx are transient -> retryable.
        XCTAssertFalse(NetworkRetry.isNonRetryable(EdgeFunctionsClient.HTTPError(status: 503, body: "")))
    }

    func testCancelledURLErrorIsNonRetryable() {
        let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertTrue(NetworkRetry.isNonRetryable(err))
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertFalse(NetworkRetry.isNonRetryable(timeout))
    }

    // MARK: - Durable sync disposition (offline queue + StoreKit)

    private func disposition(_ status: Int) -> SyncDisposition {
        SyncDisposition(for: EdgeFunctionsClient.HTTPError(status: status, body: ""))
    }

    /// Validation failures are about the payload itself and will fail forever,
    /// so the queued check-in / StoreKit transaction is dead-lettered.
    func testValidationRejectionsAreDroppedPermanently() {
        for status in [400, 403, 404, 409, 410, 422] {
            XCTAssertEqual(disposition(status), .dropPermanently, "HTTP \(status) should drop")
        }
    }

    /// The edge server returns 401 for transient auth-service failures and
    /// expired sessions. Dropping on 401 lost real check-ins / paid entitlements.
    func test401IsRetriedLaterNotDropped() {
        XCTAssertEqual(disposition(401), .retryLater)
    }

    /// 426 is force-update: the data must survive until the user updates.
    func test426ForceUpdateIsRetriedLaterNotDropped() {
        XCTAssertEqual(disposition(426), .retryLater)
        // The exact shape EdgeFunctionsClient throws for a 426.
        XCTAssertEqual(
            SyncDisposition(for: EdgeFunctionsClient.HTTPError(status: 426, body: "update_required")),
            .retryLater
        )
    }

    func testTimeoutAndRateLimitAreRetriedLater() {
        XCTAssertEqual(disposition(408), .retryLater)
        XCTAssertEqual(disposition(429), .retryLater)
        XCTAssertEqual(
            SyncDisposition(for: EdgeFunctionsClient.HTTPError(status: 429, body: "", retryAfter: 30)),
            .retryLater
        )
    }

    func testServerErrorsAreRetriedLater() {
        for status in [500, 502, 503, 504] {
            XCTAssertEqual(disposition(status), .retryLater, "HTTP \(status) should retry later")
        }
    }

    /// Unlisted 4xx default to keeping the data — dropping is irreversible.
    func testUnlistedClientErrorsDefaultToRetryLater() {
        for status in [402, 405, 413, 418] {
            XCTAssertEqual(disposition(status), .retryLater, "HTTP \(status) should retry later")
        }
    }

    func testConnectivityAndCancellationAreRetriedLater() {
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut,
                     NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
                     NSURLErrorCancelled, NSURLErrorUserAuthenticationRequired] {
            let err = NSError(domain: NSURLErrorDomain, code: code)
            XCTAssertEqual(SyncDisposition(for: err), .retryLater, "URL error \(code) should retry later")
        }
        XCTAssertEqual(SyncDisposition(for: URLError(.notConnectedToInternet)), .retryLater)
    }

    /// Captive portal: the queued row / unfinished transaction must survive
    /// until the user signs in to the Wi-Fi (iOS loop 6).
    func testUnevaluableTrustIsRetriedLater() {
        XCTAssertEqual(SyncDisposition(for: PinningError.trustUnevaluable), .retryLater)
        XCTAssertEqual(SyncDisposition(for: DailyOKError.network(PinningError.trustUnevaluable)), .retryLater)
        XCTAssertEqual(SyncDisposition(for: NetworkError.deadlineExceeded), .retryLater)
    }

    /// Retrying a captive portal inside the loop only burns background time;
    /// it must fail fast so the check-in is queued while time remains.
    func testUnevaluableTrustIsNonRetryableInTheLoop() {
        XCTAssertTrue(NetworkRetry.isNonRetryable(PinningError.trustUnevaluable))
    }

    func testUnrecognizedErrorsAreRetriedLater() {
        XCTAssertEqual(SyncDisposition(for: NetworkError.offline), .retryLater)
        XCTAssertEqual(SyncDisposition(for: CheckInError.notAuthenticated), .retryLater)
        XCTAssertEqual(SyncDisposition(for: DailyOKError.unknown(NSError(domain: "EdgeFunctions", code: -1))), .retryLater)
    }

    // MARK: - US-IOS097: free-tier grandfather expiry

    private func makeFamily(tier: String, freeTierExpiresAt: String?) throws -> Family {
        var dict: [String: Any] = [
            "id": UUID().uuidString,
            "name": "Fam",
            "owner_id": UUID().uuidString,
            "subscription_tier": tier,
            "subscription_status": "active",
            "max_receivers": 1,
            "max_viewers": 3,
            "created_at": "2026-01-01T00:00:00Z",
        ]
        if let freeTierExpiresAt { dict["free_tier_expires_at"] = freeTierExpiresAt }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try isoDecoder().decode(Family.self, from: data)
    }

    func testFreeTierExpiredWhenDeadlinePast() throws {
        let f = try makeFamily(tier: "free", freeTierExpiresAt: "2020-01-01T00:00:00Z")
        XCTAssertTrue(f.isFreeTierExpired)
    }

    func testFreeTierNotExpiredWhenDeadlineFutureOrPaidTier() throws {
        let future = try makeFamily(tier: "free", freeTierExpiresAt: "2099-01-01T00:00:00Z")
        XCTAssertFalse(future.isFreeTierExpired)
        let paid = try makeFamily(tier: "caregiver", freeTierExpiresAt: "2020-01-01T00:00:00Z")
        XCTAssertFalse(paid.isFreeTierExpired)
        let noDeadline = try makeFamily(tier: "free", freeTierExpiresAt: nil)
        XCTAssertFalse(noDeadline.isFreeTierExpired)
    }

    // MARK: - Privacy manifests ship in every bundle

    /// The manifest is a build artefact, not just a file on disk. This one was
    /// written, documented as having to match the App Store Connect answers —
    /// and never added to the app target's Resources phase, so it was not in
    /// the bundle Apple receives. A file that exists in the repo and not in the
    /// product is the failure mode this asserts against.
    func testAppBundleContainsItsPrivacyManifest() {
        // The unit-test bundle is hosted in the app, so Bundle.main is the app.
        XCTAssertNotNil(
            Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "PrivacyInfo.xcprivacy is missing from the app bundle. It is probably not in the target's Resources build phase."
        )
    }

    /// Apple's required-reason API check (ITMS-91053) runs per bundle: the app's
    /// manifest does not cover an embedded extension. Every .appex that ships
    /// inside the app therefore needs its own.
    func testEveryEmbeddedExtensionContainsAPrivacyManifest() throws {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL,
              let contents = try? FileManager.default.contentsOfDirectory(
                  at: pluginsURL, includingPropertiesForKeys: nil
              ) else {
            throw XCTSkip("No embedded extensions in this build configuration")
        }

        let extensions = contents.filter { $0.pathExtension == "appex" }
        try XCTSkipIf(extensions.isEmpty, "No embedded extensions in this build configuration")

        for url in extensions {
            let manifest = url.appendingPathComponent("PrivacyInfo.xcprivacy")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: manifest.path),
                "\(url.lastPathComponent) ships without a PrivacyInfo.xcprivacy. Apple's required-reason API check runs per bundle."
            )
        }
    }
}
