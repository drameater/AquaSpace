import Common
import Foundation

// AquaSpace deviation from upstream (v0.22.2): upstream keeps StrictContinuation values
// in a swift-collections BasicContainers UniqueDictionary. BasicContainers needs the
// standard library of a macOS 27 SDK. The macOS 27 SDK of the Command Line Tools cannot
// expand SwiftUI macros, so AquaSpace builds with the macOS 26.5 SDK. This version keeps
// upstream's logic and stores CheckedContinuation values in a standard Dictionary.
// See dev-docs/upstream-sync.md.
actor AwaitableOneTimeBroadcastLatch {
    private var done = false
    private var awaiters: [UniqueToken: Awaiter] = [:]

    func await(_ cm: CancellationMode) async throws {
        try checkCancellation(cm)
        if done { return }

        let id = UniqueToken()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(), any Error>) in
                switch awaiters.removeValue(forKey: id) {
                    case .cancelled: cont.resume(throwing: CancellationError())
                    case .waiting: die()
                    case nil where done: cont.resume()
                    case nil: awaiters[id] = .waiting(cont)
                }
            }
        } onCancel: {
            if cm == .cancellable {
                Task.startUnstructured { await self.cancel(id: id) }
            }
        }
    }

    private func cancel(id: UniqueToken) {
        switch awaiters.removeValue(forKey: id) {
            case .waiting(let cont): cont.resume(throwing: CancellationError())
            case .cancelled: die()
            case nil where !done:
                // Indicate to 'await' that the client should be cancelled right away when it suspends
                awaiters[id] = .cancelled
            case nil: break
        }
    }

    func signalToAll() {
        done = true
        let pending = awaiters
        awaiters = [:]
        for (_, awaiter) in pending {
            switch awaiter {
                case .waiting(let cont): cont.resume()
                case .cancelled: break
            }
        }
    }
}

private enum Awaiter {
    case waiting(CheckedContinuation<(), any Error>)
    case cancelled
}
