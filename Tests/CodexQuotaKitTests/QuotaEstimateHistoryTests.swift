import Foundation
import XCTest
@testable import CodexQuotaKit

final class QuotaEstimateHistoryTests: XCTestCase {
  private let origin = Date(timeIntervalSince1970: 1_800_000_000)
  private let week: TimeInterval = 604_800

  private func snapshot(_ time: TimeInterval, used: Double, start: TimeInterval = 0) -> QuotaSnapshot {
    QuotaSnapshot(
      fiveHour: .unavailable(kind: .fiveHour),
      weekly: RateLimitWindow(
        kind: .weekly, usedPercent: used, windowMinutes: 10_080,
        resetsAt: origin.addingTimeInterval(start + week)
      ),
      capturedAt: origin.addingTimeInterval(time),
      source: "test"
    )
  }

  private func event(_ time: TimeInterval, _ tokens: Int, start: TimeInterval = 0, used: Double = 0) -> CodexUsageEvent {
    CodexUsageEvent(
      timestamp: origin.addingTimeInterval(time), sessionID: "test",
      metrics: CodexTokenMetrics(totalTokens: tokens),
      quota: .weekly(reset: origin.addingTimeInterval(start + week), minutes: 10_080, usedPercent: used)
    )
  }

  func testEarlyResetSeparatesSameDayUsageAndArchivesOnePoint() {
    var history = QuotaEstimateHistory()
    var log = CodexSessionUsage(id: "test", accountID: "A", events: [event(1, 900)])
    history.record(snapshot(5, used: 90), accountID: "A", sessions: ["test": log])
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1000])

    log.events.append(event(3600, 100, start: 3600))
    log.events.append(event(3601, 500, start: 0))
    log.events.append(event(3700, 50, start: 3600))
    let reset = snapshot(3650, used: 20, start: 3600)
    history.record(reset, accountID: "A", sessions: ["test": log])
    XCTAssertEqual(history.tokens, 100)
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1000, 500])
    XCTAssertEqual(history.remainingTokens(for: reset.weekly), 400)

    let drift = snapshot(3800, used: 25, start: 3630)
    history.record(drift, accountID: "A", sessions: ["test": log])
    history.record(drift, accountID: "A", sessions: ["test": log])
    XCTAssertEqual(history.tokens, 150)
    XCTAssertEqual(history.samples.map(\.totalTokens), [500, 600])
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1000, 600])
    XCTAssertEqual(history.remainingTokens(for: drift.weekly), 450)
  }

  func testHistoryUsesObservedDeltaAndIgnoresOtherAccountsAndSpark() {
    var history = QuotaEstimateHistory()
    var spark = event(3, 5000)
    spark.quota = LogQuota(["rate_limits": ["limit_id": "codex_spark"]])
    let log = CodexSessionUsage(id: "test", accountID: "A", events: [
      event(-1000, 9900, start: -week, used: 30),
      event(-500, 150, start: -week + 20, used: 40),
      event(1, 50), spark
    ])
    let other = CodexSessionUsage(id: "other", accountID: "B", events: [event(5, 400)])
    history.record(snapshot(10, used: 10), accountID: "A", sessions: ["test": log, "other": other])
    XCTAssertEqual(history.tokens, 50)
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1500, 500])
  }

  func testBackfillSkipsGapsAndNeverRechecksArchivedPeriods() {
    var history = QuotaEstimateHistory()
    var log = CodexSessionUsage(id: "test", accountID: "A", events: [
      event(-week - 200, 50, start: -2 * week, used: 0),
      event(-week - 100, 100, start: -2 * week, used: 10),
      event(-200, 10, start: -week, used: 0),
      event(-100, 25, start: -week, used: 30),
      event(5, 100)
    ])
    let first = snapshot(10, used: 10)
    XCTAssertTrue(history.needsBaseline(for: first))
    history.record(first, accountID: "A", sessions: ["test": log],
                   missingDetailDates: [origin.addingTimeInterval(-150)])
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1500, 1000])
    XCTAssertFalse(history.needsBaseline(for: snapshot(20, used: 10, start: 1)))

    let second = snapshot(week + 100, used: 10, start: week)
    XCTAssertTrue(history.needsBaseline(for: second))
    log.events = [event(week + 50, 80, start: week)]
    history.record(second, accountID: "A", sessions: ["test": log],
                   missingDetailDates: [origin.addingTimeInterval(-week - 150), origin.addingTimeInterval(5)])
    XCTAssertEqual(history.cycles.map(\.totalTokens), [1500, 1000, 800])
    XCTAssertEqual(history.tokens, 80)
  }

  func testNoEstimateForZeroPlaceholderOrExpiredWindow() {
    var history = QuotaEstimateHistory()
    let log = CodexSessionUsage(id: "test", accountID: "A", events: [event(1, 123)])
    let zero = snapshot(2, used: 0)
    history.record(zero, accountID: "A", sessions: ["test": log])
    XCTAssertTrue(history.samples.isEmpty)
    XCTAssertNil(history.remainingTokens(for: zero.weekly))
    history.record(.placeholder(), accountID: "A", sessions: [:])
    history.record(snapshot(week, used: 90), accountID: "A", sessions: [:])
    XCTAssertEqual(history.sampledAt, zero.capturedAt)
    let full = snapshot(10, used: 100)
    history.record(full, accountID: "A", sessions: ["test": log])
    XCTAssertEqual(history.samples.last?.totalTokens, 123)
    XCTAssertEqual(history.remainingTokens(for: full.weekly), 0)
    XCTAssertNil(history.remainingTokens(for: snapshot(week + 1, used: 2, start: week).weekly))
  }

  func testCursorSurvivesRestartAndLogRemoval() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = QuotaEstimateStore(directory: root, accountID: "A")
    var history = store.load()
    var log = CodexSessionUsage(id: "test", accountID: "A", events: [event(1, 200)])
    history.record(snapshot(2, used: 10), accountID: "A", sessions: ["test": log])
    try store.save(history)
    XCTAssertTrue(QuotaEstimateStore(directory: root, accountID: "B").load().cycles.isEmpty)
    var resumed = store.load()
    resumed.record(snapshot(3, used: 10), accountID: "A", sessions: [:])
    XCTAssertEqual(resumed, history)
    log.events.append(event(4, 50))
    resumed.record(snapshot(5, used: 25), accountID: "A", sessions: ["test": log])
    XCTAssertEqual(resumed.tokens, 250)
    XCTAssertEqual(resumed.cycles.map(\.totalTokens), [1000])
  }
}
