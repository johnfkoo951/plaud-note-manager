import Foundation

/// Access expiry and renewal availability are separate: an access-only cURL
/// can still work while the app quietly tries to attach its saved session.
enum AuthRecoveryPolicy {
    static func shouldAttempt(_ status: AuthStatus) -> Bool {
        guard status.configured else { return false }
        if ["expired", "expiring", "rejected"].contains(status.state) { return true }
        return status.state == "valid"
            && ["not_bootstrapped", "expired", "rejected"].contains(status.autoRefresh ?? "")
    }

    static func needsInteractiveLogin(_ status: AuthStatus?) -> Bool {
        guard let status else { return false }
        return ["expired", "rejected", "unconfigured"].contains(status.state)
    }

    static let retryDelay: TimeInterval = 300

    /// Plaud 4.0 refresh families end on a fixed date. Mint a fresh one from
    /// the account session before that — once per family end, so a server
    /// that hands back the same end does not cause a mint loop.
    static func shouldMintProactively(_ status: AuthStatus, attemptedHorizon: Int?) -> Bool {
        guard status.configured, status.proactiveMintDue == true,
              ["valid", "expiring"].contains(status.state),
              let horizon = status.refreshExpiresAt else { return false }
        return attemptedHorizon != horizon
    }

    /// How long before the login's 24-hour account token (`pld_ut`) lapses
    /// the app renews it. A Plaud 4.0 workspace family dies with that token.
    /// `defaults write com.cmdspace.PlaudNoteManager PlaudAccountTokenRenewLeadHours 23`
    /// widens it to check a renewal without waiting a day; capped below 24 h
    /// so a fresh token is never due again at once.
    static var accountTokenRenewLead: TimeInterval {
        let hours = UserDefaults.standard.double(forKey: "PlaudAccountTokenRenewLeadHours")
        return hours > 0 ? min(hours, 23.5) * 3600 : defaultAccountTokenRenewLead
    }
    /// 12 h: the token is renewed about twice a day while the app runs, so a
    /// closed lid of up to ~12 h (a night) still finds it alive; each renewal
    /// mints one CLI family, so ~2 a day rather than one every few hours.
    static let defaultAccountTokenRenewLead: TimeInterval = 12 * 3600
    /// Minimum gap between renewal attempts, so a failing one cannot loop.
    static let accountTokenRetryGap: TimeInterval = 30 * 60

    /// Renew the account token — and mint the CLI a family under it — while
    /// the token is still alive.
    ///
    /// - tokenEnd: `pld_ut` expiry (nil: no login cookie, nothing to renew).
    /// - sessionEnd: `pld_urt` expiry, the 30-day login's end.
    ///
    /// Trade-offs: a longer lead survives a longer sleep or offline stretch
    /// but mints more often (one family per renewal); a token that has already
    /// lapsed is left to recovery, because the page renews it while booting
    /// and a second renewal at that moment races it.
    static func shouldRenewAccountToken(
        tokenEnd: Int?, sessionEnd: Int?, lastAttempt: Date?, now: Date = Date()
    ) -> Bool {
        guard let tokenEnd else { return false }
        let nowSeconds = now.timeIntervalSince1970
        if let sessionEnd, TimeInterval(sessionEnd) <= nowSeconds { return false }
        let remaining = TimeInterval(tokenEnd) - nowSeconds
        guard remaining > 120, remaining <= accountTokenRenewLead else { return false }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < accountTokenRetryGap { return false }
        return true
    }

    /// A silent recovery that ends in "sign in" while the 30-day login is
    /// still on record is retried before the person is asked. A race with the
    /// page's own renewal can look exactly like a lapsed login.
    static func shouldRetryBeforePrompting(_ status: AuthStatus?, strikes: Int) -> Bool {
        guard let state = status?.accountSessionState else { return false }
        return ["valid", "expiring"].contains(state) && strikes < 2
    }

    /// Whole days until the app login ends (0 on the last day); nil if unknown.
    static func accountSessionDaysLeft(_ status: AuthStatus?, now: Date = Date()) -> Int? {
        guard let end = status?.accountSessionExpiresAt else { return nil }
        let seconds = TimeInterval(end) - now.timeIntervalSince1970
        return seconds <= 0 ? 0 : Int(seconds / 86_400)
    }

    static func shouldPromptForMissingSession(
        _ status: AuthStatus, missingGeneration: Int?, promptedGeneration: Int?
    ) -> Bool {
        let generation = status.issuedAt ?? status.expiresAt ?? 0
        return needsInteractiveLogin(status) && missingGeneration == generation
            && promptedGeneration != generation
    }
}
