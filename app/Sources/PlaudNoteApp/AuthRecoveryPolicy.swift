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
