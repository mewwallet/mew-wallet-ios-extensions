import Foundation
import os
import Testing

@testable import mew_wallet_ios_extensions

@Suite("BroadcastAsyncStream tests")
struct BroadcastAsyncStreamTests {
  @Test("Should act as AsyncStream")
  func singleConsumer() async {
    await withTaskGroup(of: Void.self) { group in
      let stream = BroadcastAsyncStream<Int>()

      group.addTask {
        for i in 0..<10 {
          try? await Task.sleep(nanoseconds: 100_000_000)
          stream.yield(i)
        }
        stream.finish()
      }

      group.addTask {
        var sequience: [Int] = []
        for await value in stream {
          sequience.append(value)
        }

        let expected = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
        #expect(expected == sequience)
      }
    }
  }

  @Test("Should broadcast to all cosumers the same")
  func multipleConsumersWithBuild() async {
    await withTaskGroup(of: Void.self) { group in
      let stream = BroadcastAsyncStream<Int> { continuaton in
        group.addTask {
          for i in 0..<10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            continuaton.yield(i)
          }
          continuaton.finish()
        }
      }

      group.addTask {
        var sequience: [Int] = []
        for await value in stream {
          sequience.append(value)
        }

        let expected = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
        #expect(expected == sequience)
      }

      group.addTask {
        var sequience: [Int] = []
        for await value in stream {
          sequience.append(value)
        }

        let expected = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
        #expect(expected == sequience)
      }
    }
  }

  @Test("Should respect buffering policy")
  func respectBufferingPolicy() async {
    await withTaskGroup(of: Void.self) { group in
      let stream = BroadcastAsyncStream<Int>(bufferingPolicy: .bufferingNewest(1)) { continuaton in
        group.addTask {
          for i in 0..<10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            continuaton.yield(i)
          }
          continuaton.finish()
        }
      }

      group.addTask {
        try? await Task.sleep(nanoseconds: 650_000_000)
        var sequience: [Int] = []
        for await value in stream {
          sequience.append(value)
        }

        let expected = [5, 6, 7, 8, 9]
        #expect(expected == sequience)
      }
    }
  }

  // MARK: - Consumers coming and going

  @Test("Delivers values yielded before the first consumer to that consumer")
  func buffersUntilTheFirstConsumer() async throws {
    let stream = BroadcastAsyncStream<Int>()
    stream.yield(1)
    stream.yield(2)

    #expect(try await first(2, of: stream) == [1, 2])
  }

  @Test("Keeps working after the last consumer leaves")
  func resubscribeAfterTheLastConsumerLeft() async throws {
    let stream = BroadcastAsyncStream<Int>()
    stream.yield(1)
    #expect(try await first(1, of: stream) == [1])

    // The first consumer is gone. A new one must still receive new values.
    let next = Task { try await first(1, of: stream) }
    try await Task.sleep(for: .milliseconds(100))
    stream.yield(2)
    #expect(try await next.value == [2])
  }

  @Test("Ends a consumer that arrives after finish instead of hanging")
  func subscribeAfterFinish() async throws {
    let stream = BroadcastAsyncStream<Int>()
    stream.yield(1)
    #expect(try await first(1, of: stream) == [1])
    stream.finish()
    try await Task.sleep(for: .milliseconds(100))

    let values = try await withTimeout(.seconds(1)) {
      var values: [Int] = []
      for await value in stream {
        values.append(value)
      }
      return values
    }
    #expect(values.isEmpty)
  }

  @Test("Sends every value to every consumer in the same order")
  func multipleConsumers() async throws {
    let stream = BroadcastAsyncStream<Int>()
    let a = Task { try await first(3, of: stream) }
    let b = Task { try await first(3, of: stream) }
    try await Task.sleep(for: .milliseconds(100))
    for value in 1 ... 3 {
      stream.yield(value)
    }

    #expect(try await a.value == [1, 2, 3])
    #expect(try await b.value == [1, 2, 3])
  }

  @Test("Maps values and passes errors on as failures")
  func mapValues() async throws {
    struct Odd: Error {}
    let stream = BroadcastAsyncStream<Int>()
    let mapped = stream.mapValues { value in
      guard value.isMultiple(of: 2) else { throw Odd() }
      return value * 10
    }
    stream.yield(2)
    stream.yield(3)

    let results = try await first(2, of: mapped)
    #expect(try results[0].get() == 20)
    #expect(throws: Odd.self) { try results[1].get() }
  }

  @Test("Hashes the same while consumers come and go")
  func hashIsStable() async throws {
    let stream = BroadcastAsyncStream<Int>()
    let before = stream.hashValue
    let consumer = Task { try await first(1, of: stream) }
    try await Task.sleep(for: .milliseconds(100))

    #expect(stream.hashValue == before)
    stream.yield(1)
    _ = try await consumer.value
  }

  // MARK: - Helpers

  /// Collects the first `count` values of `stream`, failing after a second instead of hanging.
  private func first<E: Sendable>(_ count: Int, of stream: BroadcastAsyncStream<E>) async throws -> [E] {
    try await withTimeout(.seconds(1)) {
      var values: [E] = []
      for await value in stream {
        values.append(value)
        if values.count == count {
          break
        }
      }
      return values
    }
  }
}

/// Thrown by `withTimeout(_:_:)` when the operation runs longer than its limit.
private struct TimeoutError: Error {
  let duration: Duration
}

/// Runs `operation` and throws `TimeoutError` when it runs longer than `duration`.
///
/// The operation runs in its own task: on timeout that task is cancelled but not awaited, so the test ends even if
/// the operation ignores cancellation.
private func withTimeout<T: Sendable>(
  _ duration: Duration,
  _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  let resumed = OSAllocatedUnfairLock(initialState: false)
  // Only the first of the operation and the timer resumes the continuation.
  let claim: @Sendable () -> Bool = {
    resumed.withLock { resumed in
      defer { resumed = true }
      return !resumed
    }
  }

  return try await withCheckedThrowingContinuation { continuation in
    let work = Task {
      do {
        let value = try await operation()
        guard claim() else { return }
        continuation.resume(returning: value)
      } catch {
        guard claim() else { return }
        continuation.resume(throwing: error)
      }
    }
    Task {
      try? await Task.sleep(for: duration)
      guard claim() else { return }
      work.cancel()
      continuation.resume(throwing: TimeoutError(duration: duration))
    }
  }
}
