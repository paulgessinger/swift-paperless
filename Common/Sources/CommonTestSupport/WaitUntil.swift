import Testing

/// Polls `condition` on the caller's isolation until it holds.
///
/// When `timeout` passes first, records a failed expectation at the call site
/// and throws, so the test stops instead of going on from a state it never
/// reached. The default timeout is generous on purpose: a passing test returns
/// as soon as the condition holds, and CI runners can stall for seconds while
/// the other tests of the package run in parallel.
public func waitUntil(
  _ condition: () async throws -> Bool,
  _ comment: Comment? = nil,
  timeout: Duration = .seconds(30),
  isolation: isolated (any Actor)? = #isolation,
  sourceLocation: SourceLocation = #_sourceLocation
) async throws {
  let deadline = ContinuousClock.now + timeout
  while try await !condition() {
    guard ContinuousClock.now < deadline else { break }
    try await Task.sleep(for: .milliseconds(5))
  }
  try #require(try await condition(), comment, sourceLocation: sourceLocation)
}
