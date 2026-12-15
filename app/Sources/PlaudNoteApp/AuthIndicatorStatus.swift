import Foundation

/// Access validity and the ability to renew it are independent. A usable
/// 24-hour token must not look permanently connected when renewal is missing.
struct AuthIndicatorStatus {
    let accessState: String?
    let autoRefresh: String?
    let liveState: String?
    let liveOK: Bool?
    /// The app's Plaud login (fixed 30-day account session).
    var accountSessionState: String? = nil
    var accountDaysLeft: Int? = nil
    var reauthRecommended: Bool = false

    var usable: Bool { accessState == "valid" || accessState == "expiring" }
    var renewalReady: Bool { autoRefresh == "ready" || autoRefresh == "expiring" }
    var networkUnavailable: Bool { liveState == "unreachable" }
    var hasWarning: Bool { usable && (!renewalReady || networkUnavailable || reauthLabel != nil) }

    /// Short nudge to sign in again before the app login ends.
    var reauthLabel: String? {
        guard reauthRecommended else { return nil }
        switch accountSessionState {
        case "expiring":
            guard let days = accountDaysLeft else { return "로그인 곧 만료" }
            return days == 0 ? "로그인 오늘 만료" : "로그인 D-\(days)"
        case "expired": return "재로그인 필요"
        case "missing": return "앱 로그인 없음"
        default: return nil
        }
    }

    /// Popover row for the app login.
    var accountSessionLabel: String {
        switch accountSessionState {
        case "valid": return accountDaysLeft.map { "로그인됨 (\($0)일 남음)" } ?? "로그인됨"
        case "expiring": return reauthLabel ?? "곧 만료"
        case "expired": return "만료 — 앱에서 다시 로그인"
        case "missing": return "없음 — 앱에서 한 번 로그인"
        default: return "확인 전"
        }
    }

    var accessLabel: String {
        switch accessState {
        case "valid": return "사용 가능"
        case "expiring": return "곧 만료"
        case "expired": return "만료"
        case "rejected": return "인증 거부"
        case "unconfigured": return "로그인 필요"
        default: return "확인 필요"
        }
    }

    var renewalWarning: String? {
        guard usable, !renewalReady else { return nil }
        switch autoRefresh {
        case "disabled": return "자동 갱신 꺼짐"
        case "rejected": return "자동 갱신 거절됨"
        case "store_unavailable": return "자동 갱신 확인 필요"
        case nil: return "자동 갱신 미확인"
        default: return "자동 갱신 미연결"
        }
    }

    var compactSuffix: String? {
        guard usable else { return nil }
        if networkUnavailable { return "연결 확인" }
        guard !renewalReady else { return reauthLabel }
        return autoRefresh == "disabled" ? "갱신 꺼짐" : "갱신 미연결"
    }

    var liveLabel: String? {
        switch liveState {
        case "ok": return "연결 확인됨"
        case "rejected": return "인증 거부됨"
        case "unreachable": return "네트워크 연결 불가"
        default:
            if liveOK == true { return "연결 확인됨" }
            // Older payloads conflated network failure with rejection. Only
            // the explicit new state can establish that credentials failed.
            return liveOK == false ? "연결 확인 실패 (원인 미확인)" : nil
        }
    }
}
