import Foundation
import SQLite3
import XCTest
@testable import CodexQuotaKit

final class CodexLocalUsageProviderTests: XCTestCase {
  func testEstimateResumesAtCompleteLineAndKeepsTotalDeduplication() async throws {
    let fixture = try UsageFixture()
    defer { fixture.remove() }
    let provider = CodexLocalUsageProvider(
      codexDirectory: fixture.codexDirectory, stateLedgerFileURL: fixture.ledgerURL
    )
    let reset = fixture.eventDate.addingTimeInterval(604_800)
    var quota = QuotaSnapshot(
      fiveHour: .unavailable(kind: .fiveHour),
      weekly: RateLimitWindow(kind: .weekly, usedPercent: 10, windowMinutes: 10_080, resetsAt: reset),
      capturedAt: fixture.now, source: "test"
    )
    let sessions = fixture.codexDirectory.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let logURL = sessions.appendingPathComponent("test.jsonl")
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let timestamp = formatter.string(from: fixture.eventDate)
    func line(_ total: Int) -> String {
      """
      {"timestamp":"\(timestamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\(total)}},"rate_limits":{"limit_id":"codex","primary":{"window_minutes":300},"secondary":{"window_minutes":10080,"resets_at":\(Int(reset.timeIntervalSince1970)),"used_percent":10}}}}

      """
    }
    let next = line(150)
    try Data((line(100) + next.prefix(100)).utf8).write(to: logURL)
    let first = await provider.loadUsage(snapshot: quota, accountID: "A", history: .init(), now: fixture.now)
    XCTAssertEqual(first.history.tokens, 100)
    let restarted = CodexLocalUsageProvider(
      codexDirectory: fixture.codexDirectory, stateLedgerFileURL: fixture.ledgerURL
    )
    var otherLocale = Calendar.current
    otherLocale.locale = Locale(identifier: "fr_FR")
    let restored = await restarted.loadSummary(now: fixture.now, calendar: otherLocale)
    XCTAssertEqual(restored.cacheHitFileCount, 1)
    XCTAssertEqual(restored.summary(for: .allTime).metrics.totalTokens, 100)
    let handle = try FileHandle(forWritingTo: logURL)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((next.dropFirst(100) + next).utf8))
    try handle.close()
    quota.capturedAt.addTimeInterval(60)
    let second = await restarted.loadUsage(snapshot: quota, accountID: "A", history: first.history, now: fixture.now)
    XCTAssertEqual(second.summary.summary(for: .allTime).metrics.totalTokens, 150)
    XCTAssertEqual(second.summary.summary(for: .allTime).requestCount, 2)
    XCTAssertEqual(second.history.tokens, 150)
    XCTAssertEqual(second.history.samples.map(\.totalTokens), [1000, 1500])
    quota.capturedAt.addTimeInterval(60)
    let unchanged = await restarted.loadUsage(snapshot: quota, accountID: "A", history: second.history, now: fixture.now)
    XCTAssertEqual(unchanged.summary.cacheHitFileCount, 1)
    XCTAssertEqual(unchanged.history, second.history)
  }

  func testStateFallbackSurvivesRefreshDatabaseGrowthAndRowRemoval() async throws {
    let fixture = try UsageFixture()
    defer { fixture.remove() }

    try fixture.upsertSubagent(tokens: 200)
    var allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 200)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 200)

    try fixture.upsertSubagent(tokens: 350)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)

    try fixture.removeStateRow()
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)

    try fixture.writeDetailedSession(tokens: 100)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)

    try fixture.writeDetailedSession(tokens: 350)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)

    try fixture.removeDetailedSession()
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)
  }

  func testLegacyLedgerSeedsPersistentSubagentFallback() async throws {
    let fixture = try UsageFixture()
    defer { fixture.remove() }

    try fixture.upsertSubagent(tokens: 240)
    try fixture.writeLegacyLedger(tokens: 240)

    var allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 240)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 240)

    let data = try Data(contentsOf: fixture.ledgerURL)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["schemaVersion"] as? Int, 3)
  }

  func testSchema2LedgerRestoresDetailedUsageAfterLogRemoval() async throws {
    let fixture = try UsageFixture()
    defer { fixture.remove() }

    try fixture.writeSchema2Ledger(
      stateTokens: 350,
      detailedTokens: 100,
      supplementalTokens: 250
    )

    var allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)
    allTimeTokens = await fixture.allTimeTokens()
    XCTAssertEqual(allTimeTokens, 350)

    let data = try Data(contentsOf: fixture.ledgerURL)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["schemaVersion"] as? Int, 3)
  }
}

private final class UsageFixture: @unchecked Sendable {
  let rootURL: URL
  let codexDirectory: URL
  let ledgerURL: URL
  let databaseURL: URL
  let sessionID = "subagent-session"
  let eventDate = Date(timeIntervalSince1970: 1_780_000_000)
  let now = Date(timeIntervalSince1970: 1_780_003_600)

  private var detailedSessionURL: URL {
    codexDirectory
      .appendingPathComponent("sessions", isDirectory: true)
      .appendingPathComponent("\(sessionID).jsonl", isDirectory: false)
  }

  init() throws {
    rootURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("CodexLocalUsageProviderTests-" + UUID().uuidString, isDirectory: true)
    codexDirectory = rootURL.appendingPathComponent(".codex", isDirectory: true)
    ledgerURL = rootURL.appendingPathComponent("state-usage-ledger.json", isDirectory: false)
    databaseURL = codexDirectory.appendingPathComponent("state_5.sqlite", isDirectory: false)

    try FileManager.default.createDirectory(at: codexDirectory, withIntermediateDirectories: true)
    try execute(
      """
      CREATE TABLE threads (
        id TEXT PRIMARY KEY,
        updated_at INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL,
        tokens_used INTEGER NOT NULL,
        source TEXT NOT NULL,
        thread_source TEXT
      );
      """
    )
  }

  func remove() {
    try? FileManager.default.removeItem(at: rootURL)
  }

  func upsertSubagent(tokens: Int) throws {
    let seconds = Int(eventDate.timeIntervalSince1970)
    let milliseconds = Int(eventDate.timeIntervalSince1970 * 1_000)
    try execute(
      """
      INSERT INTO threads (id, updated_at, updated_at_ms, tokens_used, source, thread_source)
      VALUES ('\(sessionID)', \(seconds), \(milliseconds), \(tokens), '{"subagent":true}', 'subagent')
      ON CONFLICT(id) DO UPDATE SET
        updated_at = excluded.updated_at,
        updated_at_ms = excluded.updated_at_ms,
        tokens_used = excluded.tokens_used,
        source = excluded.source,
        thread_source = excluded.thread_source;
      """
    )
  }

  func removeStateRow() throws {
    try execute("DELETE FROM threads WHERE id = '\(sessionID)';")
  }

  func writeDetailedSession(tokens: Int) throws {
    let sessionsURL = codexDirectory.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsURL, withIntermediateDirectories: true)

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let records: [[String: Any]] = [
      ["type": "session_meta", "payload": ["id": sessionID]],
      [
        "type": "event_msg",
        "timestamp": formatter.string(from: eventDate),
        "payload": [
          "type": "token_count",
          "info": ["total_token_usage": ["total_tokens": tokens]],
        ],
      ],
    ]
    let lines = try records.map { record -> String in
      let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
      return try XCTUnwrap(String(data: data, encoding: .utf8))
    }
    try (lines.joined(separator: "\n") + "\n").write(
      to: detailedSessionURL,
      atomically: true,
      encoding: .utf8
    )
  }

  func removeDetailedSession() throws {
    try FileManager.default.removeItem(at: detailedSessionURL)
  }

  func writeLegacyLedger(tokens: Int) throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let object: [String: Any] = [
      "threads": [
        sessionID: [
          "tokensUsed": tokens,
          "detailedTokens": 0,
          "observedAt": formatter.string(from: now),
        ],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: ledgerURL, options: [.atomic])
  }

  func writeSchema2Ledger(
    stateTokens: Int,
    detailedTokens: Int,
    supplementalTokens: Int
  ) throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let object: [String: Any] = [
      "schemaVersion": 2,
      "threads": [
        sessionID: [
          "tokensUsed": stateTokens,
          "detailedTokens": detailedTokens,
          "observedAt": formatter.string(from: now),
          "isSubagent": true,
          "supplementalEvents": [
            [
              "timestamp": formatter.string(from: eventDate),
              "tokens": supplementalTokens,
            ],
          ],
        ],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: ledgerURL, options: [.atomic])
  }

  func allTimeTokens() async -> Int {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let provider = CodexLocalUsageProvider(
      codexDirectory: codexDirectory,
      stateLedgerFileURL: ledgerURL
    )
    let summary = await provider.loadSummary(now: now, calendar: calendar)
    return summary.summary(for: .allTime).metrics.totalTokens
  }

  private func execute(_ sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK, let database else {
      sqlite3_close(database)
      throw FixtureError.sqliteOpen
    }
    defer { sqlite3_close(database) }

    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
      throw FixtureError.sqliteStatement
    }
  }
}

private enum FixtureError: Error {
  case sqliteOpen
  case sqliteStatement
}
