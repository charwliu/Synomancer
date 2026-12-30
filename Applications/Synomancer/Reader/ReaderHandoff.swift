import Foundation
import OSLog

/// Portable edition identity and a viewport anchor. Window IDs and file URLs are device-local.
struct ReaderHandoff: Codable, Equatable, Sendable {
    static let log = Logger(subsystem: "com.synomancer.notebook", category: "ReadingHandoff")
    static let activityType = "com.synomancer.reading"
    private static let key = "readingPosition"
    private static let limit = 32 * 1024

    private var version = 1
    let generation: ReaderBookGeneration
    let format: ReaderFormat
    let revision: String?
    let location: ReaderLocation

    init?(book: ReaderBook, location: ReaderLocation) {
        generation = book.generation
        format = book.format
        revision = book.format == .pdf ? book.pdfRevisionID : book.epubRevisionID
        self.location = location
        guard book.removedAt == nil, valid else { return nil }
    }

    func matches(_ book: ReaderBook) -> Bool {
        book.removedAt == nil && generation == book.generation && format == book.format &&
            revision == (format == .pdf ? book.pdfRevisionID : book.epubRevisionID)
    }

    // A catalog update can select a different edition while the old one is still open.
    func matchesOpenedBook(_ book: ReaderBook, edition: ReaderDerivedEPUB?) -> Bool {
        guard matches(book) else { return false }
        guard format == .azw3 || format == .mobi else { return true }
        return revision == edition?.id && location.publicationRevision == (edition?.file.fingerprint ?? book.id)
    }

    private var valid: Bool {
        guard version == 1, generation.isValid, location.schemaVersion == 1,
              location.progression.map({ (0...1).contains($0) }) ?? true,
              location.sectionProgression.map({ (0...1).contains($0) }) ?? true else { return false }
        switch format {
        case .pdf:
            guard let id = ReaderPDFAnchor.pageID(for: location), ReaderPDFAnchor.valid(id),
                  location.pageIndex.map({ (0..<ReaderPDFRevision.maximumPages).contains($0) }) ?? true else { return false }
            if let point = location.pdfPagePoint {
                return point.x.isFinite && point.y.isFinite && (0...4).contains(point.displayBox)
            }
            return true
        case .epub:
            return location.resource?.isEmpty == false && location.pageIndex == nil
        case .azw3, .mobi:
            // Native KF8 and MOBI anchors identify a spine resource, including
            // fixed pages. A derived reading edition has its own fingerprint.
            guard location.resource?.isEmpty == false, location.pageIndex == nil,
                  let fingerprint = location.publicationRevision else { return false }
            return revision == nil ? fingerprint == generation.bookID : ReaderCloudMerge.isFingerprint(fingerprint)
        }
    }

    func publish(to activity: NSUserActivity) {
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.limit else {
            activity.isEligibleForHandoff = false
            return
        }
        activity.addUserInfoEntries(from: [Self.key: data])
        activity.requiredUserInfoKeys = [Self.key]
        activity.isEligibleForHandoff = true
    }

    init?(activity: NSUserActivity) {
        guard activity.activityType == Self.activityType,
              let data = activity.userInfo?[Self.key] as? Data, data.count <= Self.limit,
              let value = try? JSONDecoder().decode(Self.self, from: data), value.valid else { return nil }
        self = value
    }
}

#if os(macOS)
// Updating the advertised location is frequent. Only an actual continuation
// should flush the reading window's pending library notifications.
@MainActor
final class ReaderOutgoingActivity: NSObject, NSUserActivityDelegate {
    private var activity: NSUserActivity?
    private weak var writer: ReaderReadingPositionWriter?

    func update(_ payload: ReaderHandoff?, writer: ReaderReadingPositionWriter) {
        guard let payload else { stop(); return }
        self.writer = writer
        if let activity {
            payload.publish(to: activity)
            activity.needsSave = true
        } else {
            let activity = NSUserActivity(activityType: ReaderHandoff.activityType)
            self.activity = activity
            activity.delegate = self
            payload.publish(to: activity)
            activity.becomeCurrent()
        }
    }

    func stop() {
        activity?.invalidate()
        activity = nil
        writer = nil
    }

    nonisolated func userActivityWasContinued(_ userActivity: NSUserActivity) {
        let id = ObjectIdentifier(userActivity)
        Task { @MainActor [weak self] in
            guard let activity = self?.activity, ObjectIdentifier(activity) == id,
                  let writer = self?.writer else { return }
            writer.captureVisibleReadingPositions()
            await writer.flush()
        }
    }
}

/// The Dock can deliver an activity before SwiftUI creates a window. Consume it
/// once from the app scene, even if the library window has been closed.
@MainActor
final class ReaderHandoffQueue {
    private var requests: [(ReaderHandoff, UUID)] = []

    func receive(_ activity: NSUserActivity, account: UUID) -> Bool {
        guard let payload = ReaderHandoff(activity: activity) else { return false }
        requests.append((payload, account))
        return true
    }

    func take(for account: UUID) -> [ReaderHandoff] {
        defer { requests.removeAll() }
        return requests.compactMap { $0.1 == account ? $0.0 : nil }
    }
}
#endif
