import Foundation

/// Bounded retries for transient Steam login transport failures.
public enum SteamLoginRetryPolicy {
    public static let maximumAttempts = 3

    /// Returns the delay before another attempt, or nil when retrying could
    /// repeat an invalid credential, stale Guard code, or rate limited request.
    public static func delayBeforeRetry(
        failure: SteamCMDFailure,
        completedAttempt: Int,
        steamGuardCodeWasSubmitted: Bool
    ) -> Int? {
        guard completedAttempt < maximumAttempts, !steamGuardCodeWasSubmitted else {
            return nil
        }
        guard failure == .timeout || isNetworkFailure(failure) else {
            return nil
        }
        switch completedAttempt {
        case 1: return 2
        case 2: return 5
        default: return nil
        }
    }

    private static func isNetworkFailure(_ failure: SteamCMDFailure) -> Bool {
        if case .network = failure { return true }
        return false
    }
}
