import Foundation

/// Process-wide async FIFO mutex serializing MLX Metal graph construction &
/// execution across `Qwen3ASRTranscriber` and `MLXDraftPolisher`.
/// Prevents concurrent Metal command encoding on the default MLX stream during
/// pause-chunked Qwen3-ASR + rolling speculative polish or A/B comparison runs.
public actor MLXExecutionGate {
    public static let shared = MLXExecutionGate()

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func withExclusiveAccess<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}
