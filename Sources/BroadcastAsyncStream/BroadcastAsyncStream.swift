//
//  BroadcastAsyncStream.swift
//
//
//  Created by Mikhail Nikanorov on 3/7/24.
//

import Foundation
import os

/// An async sequence with any number of consumers: every value yielded goes to each consumer iterating at that time.
///
/// Values yielded before the first consumer arrives are buffered with `bufferingPolicy` and go to that first consumer.
/// After that, a value yielded while nobody iterates is dropped. Consumers can come and go at any time; a consumer that
/// arrives after `finish()` gets an already finished sequence.
public struct BroadcastAsyncStream<Element: Sendable>: AsyncSequence, Sendable, Identifiable {
  public typealias AsyncIterator = AsyncStream<Element>.Iterator

  public let id = UUID()
  private let core: Core

  public init(bufferingPolicy limit: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) {
    self.init(bufferingPolicy: limit) { _ in }
  }

  public init(bufferingPolicy limit: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, _ build: (AsyncStream<Element>.Continuation) -> Void) {
    self.core = Core(bufferingPolicy: limit, build)
  }

  public func makeAsyncIterator() -> AsyncStream<Element>.Iterator {
    self.core.subscribe().makeAsyncIterator()
  }

  // MARK: - Publishing

  @discardableResult
  public func yield(_ value: Element) -> AsyncStream<Element>.Continuation.YieldResult {
    self.core.source.continuation.yield(value)
  }

  public func finish() {
    self.core.source.continuation.finish()
  }
}

// MARK: - BroadcastAsyncStream + Core

extension BroadcastAsyncStream {
  /// The shared state of every copy of one stream.
  ///
  /// Values go into `source` and a single pump task forwards them to the consumers, so all consumers see them in the
  /// same order. The pump starts with the first consumer and runs until `source` finishes. It is never cancelled when
  /// consumers leave: cancelling a task that iterates an `AsyncStream` ends that stream for good. When the last copy of
  /// the stream goes away, `deinit` finishes `source`, which ends the pump.
  fileprivate final class Core: Sendable {
    private struct State: Sendable {
      var consumers: [UUID: AsyncStream<Element>.Continuation] = [:]
      var pump: Task<Void, Never>?
      var finished = false
    }

    let source: (stream: AsyncStream<Element>, continuation: AsyncStream<Element>.Continuation)
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(bufferingPolicy limit: AsyncStream<Element>.Continuation.BufferingPolicy, _ build: (AsyncStream<Element>.Continuation) -> Void) {
      let (stream, continuation) = AsyncStream.makeStream(of: Element.self, bufferingPolicy: limit)
      self.source = (stream, continuation)
      build(continuation)
    }

    deinit {
      self.source.continuation.finish()
    }

    /// A new consumer's stream of the values yielded from now on.
    func subscribe() -> AsyncStream<Element> {
      let (stream, continuation) = AsyncStream.makeStream(of: Element.self)
      let id = UUID()
      continuation.onTermination = { [weak self] _ in
        self?.state.withLock { _ = $0.consumers.removeValue(forKey: id) }
      }

      let finished = self.state.withLock { state in
        guard !state.finished else { return true }
        state.consumers[id] = continuation
        if state.pump == nil {
          state.pump = self.makePump()
        }
        return false
      }
      if finished {
        continuation.finish()
      }
      return stream
    }

    private func makePump() -> Task<Void, Never> {
      let source = self.source.stream
      return Task { [weak self] in
        for await value in source {
          self?.publish(value)
        }
        self?.finishConsumers()
      }
    }

    private func publish(_ value: Element) {
      let consumers = self.state.withLock { Array($0.consumers.values) }
      for consumer in consumers {
        consumer.yield(value)
      }
    }

    private func finishConsumers() {
      let consumers = self.state.withLock { state in
        state.finished = true
        defer { state.consumers.removeAll() }
        return Array(state.consumers.values)
      }
      for consumer in consumers {
        consumer.finish()
      }
    }
  }
}

// MARK: - BroadcastAsyncStream + MapValues

extension BroadcastAsyncStream {
  /// A stream of `transform` applied to every value of this one, with errors delivered as `.failure`.
  ///
  /// The mapping task subscribes to this stream at once, so values are not missed before someone iterates the result.
  /// It stops when the result goes away or finishes, so a quiet source does not keep it alive.
  public func mapValues<U: Sendable>(transform: @Sendable @escaping (Element) async throws -> U) -> BroadcastAsyncStream<Result<U, any Error>> {
    let mapped = BroadcastAsyncStream<Result<U, any Error>>()
    let output = mapped.core

    let task = Task { [weak output] in
      for await value in self {
        guard let output else { return }
        let result: Result<U, any Error>
        do {
          result = try await .success(transform(value))
        } catch {
          result = .failure(error)
        }
        if case .terminated = output.source.continuation.yield(result) {
          return
        }
      }
      output?.source.continuation.finish()
    }
    output.source.continuation.onTermination = { _ in task.cancel() }
    return mapped
  }
}

// MARK: - BroadcastAsyncStream + Equatable

extension BroadcastAsyncStream: Equatable {
  public static func == (lhs: BroadcastAsyncStream<Element>, rhs: BroadcastAsyncStream<Element>) -> Bool {
    return lhs.id == rhs.id
  }
}

// MARK: - BroadcastAsyncStream + Hashable

extension BroadcastAsyncStream: Hashable {
  /// Hashes `id` only, matching `==`.
  public func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }
}
