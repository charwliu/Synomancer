import CloudKit
import Foundation

enum ReaderCloudRetry {
    // Nil means the error needs user action, a data change, or another explicit sync.
    static func delay(for error: any Error, minimum: TimeInterval) -> TimeInterval? {
        guard let cloud = error as? CKError else { return nil }
        let advertised = cloud.userInfo[CKErrorRetryAfterKey] as? TimeInterval ?? 0
        let wait = advertised.isFinite && advertised > 0 ? max(minimum, advertised) : minimum
        switch cloud.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
             .accountTemporarilyUnavailable, .changeTokenExpired:
            return wait
        case .partialFailure:
            return cloud.partialErrorsByItemID?.values.compactMap { delay(for: $0, minimum: wait) }.max()
        default:
            return nil
        }
    }
}
