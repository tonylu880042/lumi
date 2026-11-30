import Foundation

/// The decoded gallery is retained only for one three-frame recognition call.
/// A revision is optional for fake stores, which must reload each time.
struct RecognitionGalleryRevision: Equatable, Sendable {
    let storeID: UUID
    let localChanges: Int64
    let externalDataVersion: Int64
}

struct RecognitionGallerySnapshot: Sendable {
    let samples: [StoredFaceEmbeddingSample]
    let revision: RecognitionGalleryRevision?
}

struct RecognitionGalleryRead: Sendable {
    let snapshot: RecognitionGallerySnapshot
    let wasLoaded: Bool
}

final class RecognitionGallerySequenceContext: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: RecognitionGallerySnapshot?

    func snapshot() -> RecognitionGallerySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func update(_ snapshot: RecognitionGallerySnapshot) {
        lock.lock()
        latest = snapshot
        lock.unlock()
    }
}

enum RecognitionGallerySequenceTrace {
    @TaskLocal static var context: RecognitionGallerySequenceContext?
}
