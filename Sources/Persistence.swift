import Foundation

/// Stores that own their file can coalesce snapshots. The newest snapshot is
/// retained on failure and retried without discarding the UI's state.
@MainActor final class SnapshotWriter<Value> {
    private let queue: DispatchQueue
    private let background: Bool
    private let write: (Value) throws -> Void
    private var next: (Value, (Bool) -> Void)?
    private var writing = false

    var hasWork: Bool { writing || next != nil }

    init(label: String, background: Bool, write: @escaping (Value) throws -> Void) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.background = background
        self.write = write
    }

    @discardableResult func submit(_ value: Value, completion: @escaping (Bool) -> Void) -> Bool {
        if !background {
            let saved = (try? write(value)) != nil
            completion(saved)
            return saved
        }
        next = (value, completion)
        retry()
        return true
    }

    func retry() {
        guard !writing, let request = next else { return }
        next = nil
        writing = true
        let write = write
        queue.async { [weak self] in
            let saved = (try? write(request.0)) != nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.writing = false
                request.1(saved)
                if !saved && self.next == nil {
                    self.next = request
                } else {
                    self.retry()
                }
            }
        }
    }
}
