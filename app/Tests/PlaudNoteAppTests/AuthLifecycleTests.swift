import XCTest
@testable import PlaudNoteApp

/// Plaud 4.0 credential lifecycle (v0.9): the login window keeps a pair minted
/// for the CLI, the app login's horizon is read from the cookie expiry only,
/// and a refresh family is replaced before its fixed end.
final class AuthLifecycleTests: XCTestCase {
    private func status(
        state: String = "valid",
        refreshExpiresAt: Int? = 2_000_000_000,
        proactiveMintDue: Bool? = true,
        accountSessionState: String? = "valid",
        accountSessionExpiresAt: Int? = nil,
        reauth: Bool? = false
    ) -> AuthStatus {
        var s = AuthStatus.unknown(detail: "")
        s.configured = true
        s.state = state
        s.autoRefresh = "expiring"
        s.refreshExpiresAt = refreshExpiresAt
        s.proactiveMintDue = proactiveMintDue
        s.accountSessionState = accountSessionState
        s.accountSessionExpiresAt = accountSessionExpiresAt
        s.reauthRecommended = reauth
        return s
    }

    // MARK: login window keeps the CLI's own pair

    func testLoginWindowAcceptsMintedPairAndPageSignal() {
        XCTAssertTrue(PlaudWebCapturePolicy.accepts(kind: "recoveryCapture", recoveryMode: false))
        XCTAssertTrue(PlaudWebCapturePolicy.accepts(kind: "capture", recoveryMode: false))
        XCTAssertFalse(PlaudWebCapturePolicy.accepts(kind: "recoveryStatus", recoveryMode: false))
    }

    func testPagePairCompletesLoginOnlyAfterMintFailed() {
        XCTAssertFalse(PlaudWebCapturePolicy.pageCaptureCompletesLogin(recoveryMode: false, mintFailed: false))
        XCTAssertTrue(PlaudWebCapturePolicy.pageCaptureCompletesLogin(recoveryMode: false, mintFailed: true))
        XCTAssertFalse(PlaudWebCapturePolicy.pageCaptureCompletesLogin(recoveryMode: true, mintFailed: true))
    }

    func testAccountSessionExpiryReadsOnlyTrustedRefreshCookie() throws {
        func cookie(_ name: String, _ domain: String, _ expires: TimeInterval) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [
                .name: name, .value: "secret", .domain: domain, .path: "/",
                .expires: Date(timeIntervalSince1970: expires),
            ]))
        }
        let cookies = [
            try cookie("pld_ut", ".plaud.ai", 1_799_000_000),
            try cookie("pld_urt", ".plaud.ai", 1_800_000_000),
            try cookie("pld_urt", ".evil.example", 1_950_000_000),
        ]
        XCTAssertEqual(PlaudWebCapturePolicy.accountSessionExpiry(cookies), 1_800_000_000)
        XCTAssertNil(PlaudWebCapturePolicy.accountSessionExpiry([try cookie("pld_ut", ".plaud.ai", 1)]))
        // The 24-hour account token is a different cookie with its own end.
        XCTAssertEqual(PlaudWebCapturePolicy.accountTokenExpiry(cookies), 1_799_000_000)
        XCTAssertNil(PlaudWebCapturePolicy.accountTokenExpiry([try cookie("pld_ut", ".evil.example", 5)]))
    }

    // MARK: keeping the login's 24-hour account token alive

    func testAccountTokenRenewedOnlyInsideTheLeadWindowWhileAlive() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowS = 1_800_000_000
        func due(_ tokenIn: Int?, session: Int? = 1_900_000_000, last: Date? = nil) -> Bool {
            AuthRecoveryPolicy.shouldRenewAccountToken(
                tokenEnd: tokenIn.map { nowS + $0 }, sessionEnd: session, lastAttempt: last, now: now
            )
        }
        XCTAssertFalse(due(nil), "no login cookie, nothing to renew")
        XCTAssertFalse(due(20 * 3600), "plenty of time left")
        XCTAssertFalse(due(13 * 3600))
        XCTAssertTrue(due(11 * 3600), "inside the 12-hour lead")
        XCTAssertTrue(due(5 * 3600))
        XCTAssertTrue(due(10 * 60))
        XCTAssertFalse(due(60), "about to lapse: the page renews it while booting")
        XCTAssertFalse(due(-600), "already lapsed: left to recovery")
        XCTAssertFalse(due(5 * 3600, session: nowS - 1), "the 30-day login itself is over")
        XCTAssertFalse(due(5 * 3600, last: now.addingTimeInterval(-600)), "retry gap")
        XCTAssertTrue(due(5 * 3600, last: now.addingTimeInterval(-3600)))
    }

    func testSignInAskedOnlyAfterRetriesWhileLoginIsOnRecord() {
        XCTAssertTrue(AuthRecoveryPolicy.shouldRetryBeforePrompting(status(), strikes: 0))
        XCTAssertTrue(AuthRecoveryPolicy.shouldRetryBeforePrompting(status(), strikes: 1))
        XCTAssertFalse(AuthRecoveryPolicy.shouldRetryBeforePrompting(status(), strikes: 2))
        XCTAssertFalse(AuthRecoveryPolicy.shouldRetryBeforePrompting(
            status(accountSessionState: "expired"), strikes: 0))
        XCTAssertFalse(AuthRecoveryPolicy.shouldRetryBeforePrompting(
            status(accountSessionState: "missing"), strikes: 0))
        XCTAssertFalse(AuthRecoveryPolicy.shouldRetryBeforePrompting(nil, strikes: 0))
    }

    func testCaptureEncodesLifecycleFieldsForTheCLI() throws {
        var capture = PlaudWebAuthCapture(authorization: "bearer x", xDeviceID: "d")
        capture.credentialSource = "app_mint"
        capture.accountSessionExpiresAt = 1_800_000_000
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(capture)) as? [String: Any]
        )
        XCTAssertEqual(json["credential_source"] as? String, "app_mint")
        XCTAssertEqual(json["account_session_expires_at"] as? Int, 1_800_000_000)
    }

    // MARK: proactive mint

    func testProactiveMintOncePerFamilyEnd() {
        XCTAssertTrue(AuthRecoveryPolicy.shouldMintProactively(status(), attemptedHorizon: nil))
        XCTAssertFalse(AuthRecoveryPolicy.shouldMintProactively(status(), attemptedHorizon: 2_000_000_000))
        XCTAssertTrue(AuthRecoveryPolicy.shouldMintProactively(status(), attemptedHorizon: 1_999_000_000))
    }

    func testNoProactiveMintWhenNotDueOrAccessIsDead() {
        XCTAssertFalse(AuthRecoveryPolicy.shouldMintProactively(status(proactiveMintDue: false), attemptedHorizon: nil))
        XCTAssertFalse(AuthRecoveryPolicy.shouldMintProactively(status(proactiveMintDue: nil), attemptedHorizon: nil))
        XCTAssertFalse(AuthRecoveryPolicy.shouldMintProactively(status(state: "rejected"), attemptedHorizon: nil))
        XCTAssertFalse(AuthRecoveryPolicy.shouldMintProactively(status(refreshExpiresAt: nil), attemptedHorizon: nil))
    }

    // MARK: app login nudge

    func testAccountSessionDaysLeft() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AuthRecoveryPolicy.accountSessionDaysLeft(status(accountSessionExpiresAt: 1_000_000 + 2 * 86_400 + 5), now: now), 2)
        XCTAssertEqual(AuthRecoveryPolicy.accountSessionDaysLeft(status(accountSessionExpiresAt: 1_000_000 + 60), now: now), 0)
        XCTAssertEqual(AuthRecoveryPolicy.accountSessionDaysLeft(status(accountSessionExpiresAt: 999_000), now: now), 0)
        XCTAssertNil(AuthRecoveryPolicy.accountSessionDaysLeft(status(accountSessionExpiresAt: nil), now: now))
    }

    func testIndicatorShowsLoginCountdownOnlyWhenRecommended() {
        let expiring = AuthIndicatorStatus(accessState: "valid", autoRefresh: "ready", liveState: nil, liveOK: nil,
                                           accountSessionState: "expiring", accountDaysLeft: 2, reauthRecommended: true)
        XCTAssertEqual(expiring.compactSuffix, "로그인 D-2")
        XCTAssertTrue(expiring.hasWarning)

        let healthy = AuthIndicatorStatus(accessState: "valid", autoRefresh: "ready", liveState: nil, liveOK: nil,
                                          accountSessionState: "valid", accountDaysLeft: 20, reauthRecommended: false)
        XCTAssertNil(healthy.compactSuffix)
        XCTAssertFalse(healthy.hasWarning)
        XCTAssertEqual(healthy.accountSessionLabel, "로그인됨 (20일 남음)")

        let missing = AuthIndicatorStatus(accessState: "valid", autoRefresh: "ready", liveState: nil, liveOK: nil,
                                          accountSessionState: "missing", reauthRecommended: true)
        XCTAssertEqual(missing.compactSuffix, "앱 로그인 없음")
    }

    func testRejectedRenewalHasItsOwnWarning() {
        let rejected = AuthIndicatorStatus(accessState: "valid", autoRefresh: "rejected", liveState: nil, liveOK: nil)
        XCTAssertEqual(rejected.renewalWarning, "자동 갱신 거절됨")
    }

    func testOlderCLIPayloadWithoutLifecycleFieldsStillDecodes() throws {
        let json = #"{"configured": true, "state": "valid", "detail": "", "auto_refresh": "ready"}"#
        let decoded = try JSONDecoder().decode(AuthStatus.self, from: Data(json.utf8))
        XCTAssertNil(decoded.accountSessionState)
        XCTAssertNil(decoded.proactiveMintDue)

        let newer = #"{"configured": true, "state": "valid", "detail": "", "account_session_state": "expiring", "reauth_recommended": true, "proactive_mint_due": false, "credential_source": "app_mint", "account_session_expires_at": 5}"#
        let full = try JSONDecoder().decode(AuthStatus.self, from: Data(newer.utf8))
        XCTAssertEqual(full.accountSessionState, "expiring")
        XCTAssertEqual(full.reauthRecommended, true)
        XCTAssertEqual(full.credentialSource, "app_mint")
        XCTAssertEqual(full.accountSessionExpiresAt, 5)
    }
}
