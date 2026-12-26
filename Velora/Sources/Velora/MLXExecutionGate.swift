import Foundation

/// Process-wide async priority mutex serializing MLX Metal graph construction &
/// execution across `Qwen3ASRTranscriber` and `MLXDraftPolisher`.
/// Prevents concurrent Metal command encoding on the default MLX stream during
/// pause-chunked Qwen3-ASR + rolling speculative polish or A/B comparison runs,
/// while letting key-released interactive work preempt background/speculative tasks.
public actor MLXExecutionGate {
    public enum Priority: Int, Sendable, Comparable {
        case background = 0
        case speculative = 1
        case interactive = 2

        public static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct Waiter {
        let priority: Priority
        let sequence: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    public static let shared = MLXExecutionGate()
    @TaskLocal public static var currentPriority: Priority = .speculative

    private var isLocked = false
    private var nextSequence: UInt64 = 0
    private var waiters: [Waiter] = []

    public func withExclusiveAccess<T: Sendable>(
        priority: Priority? = nil,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        let (value, _) = try await withExclusiveAccessTimed(priority: priority, operation)
        return value
    }

    public func withExclusiveAccessTimed<T: Sendable>(
        priority: Priority? = nil,
        _ operation: @Sendable () async throws -> T
    ) async throws -> (value: T, waitMS: Int) {
        let effectivePriority = priority ?? Self.currentPriority
        let waitStart = ContinuousClock.now
        await acquire(priority: effectivePriority)
        let waitDuration = waitStart.duration(to: ContinuousClock.now)
        let waitMS = max(
            0,
            Int(waitDuration.components.seconds * 1_000 + waitDuration.components.attoseconds / 1_000_000_000_000_000)
        )
        defer { release() }
        let value = try await operation()
        return (value, waitMS)
    }

    private func acquire(priority: Priority) async {
        if !isLocked {
            isLocked = true
            return
        }
        nextSequence &+= 1
        let seq = nextSequence
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(priority: priority, sequence: seq, continuation: continuation))
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isLocked = false
            return
        }
        var bestIndex = 0
        for idx in 1..<waiters.count {
            let candidate = waiters[idx]
            let best = waiters[bestIndex]
            if candidate.priority > best.priority
                || (candidate.priority == best.priority && candidate.sequence < best.sequence) {
                bestIndex = idx
            }
        }
        let next = waiters.remove(at: bestIndex)
        next.continuation.resume()
    }
}
