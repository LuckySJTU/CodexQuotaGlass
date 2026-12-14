import Foundation
import SQLite3

public enum CodexUsagePeriod: String, CaseIterable, Codable, Identifiable, Sendable {
  case today
  case yesterday
  case last7Days
  case last30Days
  case allTime

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .today:
      "今日"
    case .yesterday:
      "昨日"
    case .last7Days:
      "过去7天"
    case .last30Days:
      "过去30天"
    case .allTime:
      "有史以来"
    }
  }
}

public struct CodexTokenMetrics: Codable, Hashable, Sendable {
  public var inputTokens: Int
  public var outputTokens: Int
  public var reasoningOutputTokens: Int
  public var cachedInputTokens: Int
  public var totalTokens: Int

  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    reasoningOutputTokens: Int = 0,
    cachedInputTokens: Int = 0,
    totalTokens: Int = 0
  ) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.reasoningOutputTokens = reasoningOutputTokens
    self.cachedInputTokens = cachedInputTokens
    self.totalTokens = totalTokens
  }

  public var hasUsage: Bool {
    inputTokens > 0 || outputTokens > 0 || reasoningOutputTokens > 0 || cachedInputTokens > 0 || totalTokens > 0
  }

  public mutating func add(_ other: CodexTokenMetrics) {
    inputTokens += other.inputTokens
    outputTokens += other.outputTokens
    reasoningOutputTokens += other.reasoningOutputTokens
    cachedInputTokens += other.cachedInputTokens
    totalTokens += other.totalTokens
  }

  public func subtracting(_ other: CodexTokenMetrics) -> CodexTokenMetrics {
    CodexTokenMetrics(
      inputTokens: max(0, inputTokens - other.inputTokens),
      outputTokens: max(0, outputTokens - other.outputTokens),
      reasoningOutputTokens: max(0, reasoningOutputTokens - other.reasoningOutputTokens),
      cachedInputTokens: max(0, cachedInputTokens - other.cachedInputTokens),
      totalTokens: max(0, totalTokens - other.totalTokens)
    )
  }
}

public struct CodexUsagePeriodSummary: Codable, Equatable, Identifiable, Sendable {
  public var id: CodexUsagePeriod { period }

  public var period: CodexUsagePeriod
  public var metrics: CodexTokenMetrics
  public var requestCount: Int
  public var sessionCount: Int

  public init(
    period: CodexUsagePeriod,
    metrics: CodexTokenMetrics = CodexTokenMetrics(),
    requestCount: Int = 0,
    sessionCount: Int = 0
  ) {
    self.period = period
    self.metrics = metrics
    self.requestCount = requestCount
    self.sessionCount = sessionCount
  }
}

public struct CodexLocalUsageSummary: Codable, Equatable, Sendable {
  public var periods: [CodexUsagePeriodSummary]
  public var codexDirectory: String
  public var scannedFileCount: Int
  public var parsedFileCount: Int
  public var cacheHitFileCount: Int
  public var parsedEventCount: Int
  public var latestEventAt: Date?
  public var generatedAt: Date

  public init(
    periods: [CodexUsagePeriodSummary],
    codexDirectory: String,
    scannedFileCount: Int,
    parsedFileCount: Int,
    cacheHitFileCount: Int,
    parsedEventCount: Int,
    latestEventAt: Date?,
    generatedAt: Date
  ) {
    self.periods = periods
    self.codexDirectory = codexDirectory
    self.scannedFileCount = scannedFileCount
    self.parsedFileCount = parsedFileCount
    self.cacheHitFileCount = cacheHitFileCount
    self.parsedEventCount = parsedEventCount
    self.latestEventAt = latestEventAt
    self.generatedAt = generatedAt
  }

  public static func empty(
    codexDirectory: String = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex").path,
    now: Date = Date()
  ) -> CodexLocalUsageSummary {
    CodexLocalUsageSummary(
      periods: CodexUsagePeriod.allCases.map { CodexUsagePeriodSummary(period: $0) },
      codexDirectory: codexDirectory,
      scannedFileCount: 0,
      parsedFileCount: 0,
      cacheHitFileCount: 0,
      parsedEventCount: 0,
      latestEventAt: nil,
      generatedAt: now
    )
  }

  public func summary(for period: CodexUsagePeriod) -> CodexUsagePeriodSummary {
    periods.first { $0.period == period } ?? CodexUsagePeriodSummary(period: period)
  }
}

public final class CodexLocalUsageProvider: @unchecked Sendable {
  private let codexDirectory: URL
  private let fileManager: FileManager
  private let isoFormatter: ISO8601DateFormatter
  private let stateLedgerCache: CodexStateUsageLedgerCache
  private let indexDirectory: URL
  private var sessionCache: [String: CachedSessionUsage] = [:]

  public convenience init(
    codexDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
    fileManager: FileManager = .default
  ) {
    self.init(
      codexDirectory: codexDirectory,
      fileManager: fileManager,
      stateLedgerFileURL: nil
    )
  }

  init(
    codexDirectory: URL,
    fileManager: FileManager = .default,
    stateLedgerFileURL: URL?
  ) {
    self.codexDirectory = codexDirectory
    self.fileManager = fileManager
    stateLedgerCache = CodexStateUsageLedgerCache(fileURL: stateLedgerFileURL)
    let cacheRoot = stateLedgerFileURL?.deletingLastPathComponent()
      ?? URL.cachesDirectory.appendingPathComponent(QuotaSnapshotCache.appSupportDirectoryName)
    indexDirectory = cacheRoot.appendingPathComponent("usage-index-v1", isDirectory: true)
    isoFormatter = ISO8601DateFormatter()
    isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  }

  public func loadSummary(now: Date = Date(), calendar: Calendar = .current) async -> CodexLocalUsageSummary {
    await loadUsage(snapshot: nil, accountID: nil, history: .init(), now: now, calendar: calendar).summary
  }

  public func loadUsage(
    snapshot: QuotaSnapshot?,
    accountID: String?,
    history: QuotaEstimateHistory,
    now: Date = Date(),
    calendar: Calendar = .current
  ) async -> (summary: CodexLocalUsageSummary, history: QuotaEstimateHistory) {
    let windows = UsageWindows(now: now, calendar: calendar)
    var summaries = Dictionary(
      uniqueKeysWithValues: CodexUsagePeriod.allCases.map {
        ($0, MutablePeriodSummary(period: $0))
      }
    )

    let files = sessionFiles()
    let activeCacheKeys = Set(files.map(\.cacheKey))
    sessionCache = sessionCache.filter { activeCacheKeys.contains($0.key) }
    if sessionCache.isEmpty {
      try? fileManager.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
      let activeIndexes = Set(files.map(\.indexName))
      for name in (try? fileManager.contentsOfDirectory(atPath: indexDirectory.path)) ?? [] {
        if name.hasSuffix(".jsonl.index"), !activeIndexes.contains(name) {
          try? fileManager.removeItem(at: indexDirectory.appendingPathComponent(name))
        }
      }
    }

    var sessionsByID: [String: CodexSessionUsage] = [:]
    var parsedFileCount = 0
    var cacheHitFileCount = 0
    var parsedEventCount = 0
    var latestEventAt: Date?

    for file in files {
      do {
        let indexURL = indexDirectory.appendingPathComponent(file.indexName)
        var cached = sessionCache[file.cacheKey]
        if cached == nil, let data = try? Data(contentsOf: indexURL) {
          cached = try? JSONDecoder().decode(CachedSessionUsage.self, from: data)
        }
        let session: CodexSessionUsage
        if let cached, cached.signature == file.signature, cached.hasSameDays(as: calendar) {
          sessionCache[file.cacheKey] = cached
          session = cached.session
          cacheHitFileCount += 1
        } else {
          let updated = try tokenSession(in: file, cached: cached, calendar: calendar)
          sessionCache[file.cacheKey] = updated
          // Keep appends in memory between checkpoints instead of rewriting a long session on each poll.
          let chunk = 32 * 1024 * 1024
          if cached?.canResume(file.signature, calendar: calendar) != true
            || (cached?.signature.byteCount ?? 0) / chunk != file.signature.byteCount / chunk {
            try? JSONEncoder().encode(updated).write(to: indexURL, options: .atomic)
          }
          session = updated.session
          parsedFileCount += 1
        }

        guard !session.events.isEmpty else {
          continue
        }

        if let existing = sessionsByID[session.id], existing.sortScore >= session.sortScore {
          continue
        }

        sessionsByID[session.id] = session
      } catch {
        continue
      }
    }

    let stateUsage = stateUsageEvents(
      now: now,
      detailedSessionsByID: sessionsByID
    )
    let checkCoverage = snapshot.map { history.needsBaseline(for: $0) } ?? false
    var missingDetailDates: [Date] = []
    for event in stateUsage.events {
      guard event.timestamp < windows.tomorrowStart else {
        continue
      }

      if checkCoverage, event.requestCount > 0 {
        let session = sessionsByID[event.sessionID]
        let day = calendar.startOfDay(for: event.timestamp)
        let logged = session?.eventsByDay[day]?.metrics.totalTokens ?? 0
        if logged < event.metrics.totalTokens, session?.accountID == nil || session?.accountID == accountID {
          missingDetailDates.append(event.timestamp)
        }
      }

      parsedEventCount += max(1, event.requestCount)
      if latestEventAt == nil || event.timestamp > latestEventAt! {
        latestEventAt = event.timestamp
      }

      for period in CodexUsagePeriod.allCases where windows.contains(event.timestamp, in: period) {
        summaries[period]?.add(event)
      }
    }

    var updatedHistory = history
    if let snapshot {
      updatedHistory.record(
        snapshot, accountID: accountID, sessions: sessionsByID, missingDetailDates: missingDetailDates
      )
    }
    let summary = CodexLocalUsageSummary(
      periods: CodexUsagePeriod.allCases.map { summaries[$0]?.frozen() ?? CodexUsagePeriodSummary(period: $0) },
      codexDirectory: codexDirectory.path,
      scannedFileCount: files.count + stateUsage.scannedDatabaseCount,
      parsedFileCount: parsedFileCount + stateUsage.parsedDatabaseCount,
      cacheHitFileCount: cacheHitFileCount,
      parsedEventCount: parsedEventCount,
      latestEventAt: latestEventAt,
      generatedAt: now
    )
    return (summary, updatedHistory)
  }

  private func sessionFiles() -> [CodexLogFile] {
    let roots = [
      codexDirectory.appendingPathComponent("sessions", isDirectory: true),
      codexDirectory.appendingPathComponent("archived_sessions", isDirectory: true),
    ]
    var files: [CodexLogFile] = []

    for root in roots where fileManager.fileExists(atPath: root.path) {
      guard let enumerator = fileManager.enumerator(
        at: root,
        includingPropertiesForKeys: [],
        options: [.skipsHiddenFiles]
      ) else {
        continue
      }

      for case let file as URL in enumerator {
        guard file.pathExtension == "jsonl" else {
          continue
        }

        guard let logFile = codexLogFile(for: file) else {
          continue
        }

        files.append(logFile)
      }
    }

    return files.sorted { $0.url.path < $1.url.path }
  }

  private func tokenSession(
    in file: CodexLogFile, cached: CachedSessionUsage?, calendar: Calendar
  ) throws -> CachedSessionUsage {
    let handle = try FileHandle(forReadingFrom: file.url)
    defer { try? handle.close() }
    var result: CachedSessionUsage
    if let cached, cached.canResume(file.signature, calendar: calendar) {
      result = cached
      result.signature = file.signature
      try handle.seek(toOffset: UInt64(cached.offset))
    } else {
      var dayCalendar = Calendar(identifier: calendar.identifier)
      dayCalendar.timeZone = calendar.timeZone
      result = CachedSessionUsage(
        signature: file.signature, calendar: dayCalendar,
        session: CodexSessionUsage(id: file.url.deletingPathExtension().lastPathComponent)
      )
    }

    // Read only the bytes present at enumeration. Replay an unfinished JSON line next time.
    var remaining = file.signature.byteCount - result.offset
    var buffer = Data()
    while remaining > 0, let chunk = try handle.read(upToCount: min(remaining, 256 * 1024)), !chunk.isEmpty {
      remaining -= chunk.count
      buffer.append(chunk)
      var start = buffer.startIndex
      while let end = buffer[start...].firstIndex(of: 0x0A) {
        parseRecord(buffer[start..<end], into: &result)
        start = end + 1
      }
      if start > buffer.startIndex {
        result.offset += start - buffer.startIndex
        buffer = Data(buffer[start...])
      }
    }
    if !buffer.isEmpty, parseRecord(buffer, into: &result) {
      result.offset += buffer.count
    }
    return result
  }

  private static let tokenMarker = Data("\"token_count\"".utf8)
  private static let metaMarker = Data("\"session_meta\"".utf8)

  @discardableResult
  private func parseRecord(_ line: Data, into result: inout CachedSessionUsage) -> Bool {
    guard line.range(of: Self.tokenMarker) != nil || line.range(of: Self.metaMarker) != nil,
          let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
          let type = object["type"] as? String, let payload = object["payload"] as? [String: Any]
    else { return false }

    if type == "session_meta" {
      if let id = payload["id"] as? String, !id.isEmpty {
        result.session.id = id
        result.session.accountID = payload["creator_account_id"] as? String
      }
      return true
    }

    guard type == "event_msg", payload["type"] as? String == "token_count",
          let timestampText = object["timestamp"] as? String,
          let timestamp = isoFormatter.date(from: timestampText),
          let info = payload["info"] as? [String: Any]
    else { return true }

    let total = metrics(from: info["total_token_usage"])
    if let total, !result.seenTotalMetrics.insert(total).inserted { return true }
    let increment = usageIncrement(
      total: total, last: metrics(from: info["last_token_usage"]), previousTotal: &result.previousTotal
    )
    if increment.hasUsage {
      let event = CodexUsageEvent(
        timestamp: timestamp, sessionID: result.session.id, metrics: increment, quota: LogQuota(payload)
      )
      result.session.append(event, calendar: result.calendar)
    }
    return true
  }

  private func usageIncrement(
    total: CodexTokenMetrics?,
    last: CodexTokenMetrics?,
    previousTotal: inout CodexTokenMetrics?
  ) -> CodexTokenMetrics {
    guard let total else {
      return last ?? CodexTokenMetrics()
    }

    defer {
      previousTotal = total
    }

    if let last, last.hasUsage {
      return last
    }

    guard let previousTotal else {
      return total
    }

    if total.totalTokens >= previousTotal.totalTokens {
      return total.subtracting(previousTotal)
    }

    return last ?? total
  }

  private func metrics(from value: Any?) -> CodexTokenMetrics? {
    guard let object = value as? [String: Any] else {
      return nil
    }

    return CodexTokenMetrics(
      inputTokens: intValue(object["input_tokens"]),
      outputTokens: intValue(object["output_tokens"]),
      reasoningOutputTokens: intValue(object["reasoning_output_tokens"]),
      cachedInputTokens: intValue(object["cached_input_tokens"]),
      totalTokens: intValue(object["total_tokens"])
    )
  }

  private func intValue(_ value: Any?) -> Int {
    switch value {
    case let number as NSNumber:
      number.intValue
    case let int as Int:
      int
    case let string as String:
      Int(string) ?? 0
    default:
      0
    }
  }

  private func stateUsageEvents(
    now: Date,
    detailedSessionsByID: [String: CodexSessionUsage]
  ) -> CodexStateUsageScanResult {
    let databaseURLs = stateDatabaseURLs()
    var rowsByID: [String: CodexStateThreadUsage] = [:]
    var parsedDatabaseCount = 0

    for databaseURL in databaseURLs {
      guard let rows = try? stateThreadRows(in: databaseURL) else {
        continue
      }

      parsedDatabaseCount += 1
      for row in rows {
        if let existing = rowsByID[row.id] {
          if existing.updatedAt > row.updatedAt {
            continue
          }
          if existing.updatedAt == row.updatedAt && existing.tokensUsed >= row.tokensUsed {
            continue
          }
        }

        rowsByID[row.id] = row
      }
    }

    var ledger = stateLedgerCache.load()
    let needsLegacySupplementMigration = ledger.schemaVersion < 2

    for row in rowsByID.values {
      let detailedSession = detailedSessionsByID[row.id]
      let detailedTokens = detailedSession?.sortScore ?? ledger.threads[row.id]?.detailedTokens ?? 0
      if var snapshot = ledger.threads[row.id] {
        if needsLegacySupplementMigration, row.isSubagent, snapshot.supplementalEvents.isEmpty {
          snapshot.appendSupplementalTokens(
            max(0, row.tokensUsed - detailedTokens),
            at: row.updatedAt
          )
        } else {
          snapshot.reconcile(
            stateTokens: row.tokensUsed,
            detailedTokens: detailedTokens,
            stateUpdatedAt: row.updatedAt
          )
        }

        snapshot.tokensUsed = max(snapshot.tokensUsed, row.tokensUsed)
        snapshot.detailedTokens = max(snapshot.detailedTokens, detailedTokens)
        snapshot.observedAt = now
        snapshot.isSubagent = snapshot.isSubagent || row.isSubagent
        snapshot.stateUpdatedAt = row.updatedAt
        if let detailedSession {
          snapshot.storeDetailedSession(
            detailedSession,
            fallbackTimestamp: row.updatedAt
          )
        }
        ledger.threads[row.id] = snapshot
      } else {
        let supplementalTokens = row.isSubagent ? max(0, row.tokensUsed - detailedTokens) : 0
        var snapshot = CodexStateThreadSnapshot(
          tokensUsed: row.tokensUsed,
          detailedTokens: detailedTokens,
          observedAt: now,
          isSubagent: row.isSubagent,
          stateUpdatedAt: row.updatedAt,
          detailedEvents: [],
          supplementalEvents: supplementalTokens > 0
            ? [CodexStateSupplementalEvent(timestamp: row.updatedAt, tokens: supplementalTokens)]
            : []
        )
        if let detailedSession {
          snapshot.storeDetailedSession(
            detailedSession,
            fallbackTimestamp: row.updatedAt
          )
        }
        ledger.threads[row.id] = snapshot
      }
    }

    // Keep snapshots after Codex removes rows from SQLite. Detailed logs may still
    // arrive later, in which case they replace the persisted total-only fallback.
    for (id, detailedSession) in detailedSessionsByID where rowsByID[id] == nil {
      if var snapshot = ledger.threads[id] {
        snapshot.reconcileDetailedTokens(detailedSession.sortScore)
        snapshot.storeDetailedSession(
          detailedSession,
          fallbackTimestamp: snapshot.historicalTimestamp
        )
        snapshot.observedAt = now
        ledger.threads[id] = snapshot
      } else {
        var snapshot = CodexStateThreadSnapshot(
          tokensUsed: detailedSession.sortScore,
          detailedTokens: detailedSession.sortScore,
          observedAt: now,
          isSubagent: false,
          stateUpdatedAt: nil,
          detailedEvents: [],
          supplementalEvents: []
        )
        snapshot.storeDetailedSession(
          detailedSession,
          fallbackTimestamp: now
        )
        ledger.threads[id] = snapshot
      }
    }

    // Schema 2 remembered how many detailed tokens had been parsed, but not the
    // events themselves. Restore those totals before Codex removes more JSONL files.
    for id in ledger.threads.keys {
      guard var snapshot = ledger.threads[id] else {
        continue
      }
      snapshot.ensurePersistedDetailedUsage(at: snapshot.historicalTimestamp)
      ledger.threads[id] = snapshot
    }

    ledger.schemaVersion = CodexStateUsageLedger.currentSchemaVersion
    try? stateLedgerCache.save(ledger)

    let events = ledger.threads.flatMap { id, snapshot in
      let detailedEvents = snapshot.detailedEvents.compactMap { event -> CodexUsageEvent? in
        guard event.metrics.hasUsage else {
          return nil
        }

        return CodexUsageEvent(
          timestamp: event.timestamp,
          sessionID: id,
          metrics: event.metrics,
          requestCount: event.requestCount
        )
      }
      let supplementalEvents = snapshot.supplementalEvents.compactMap { event -> CodexUsageEvent? in
        guard event.tokens > 0 else {
          return nil
        }

        return CodexUsageEvent(
          timestamp: event.timestamp,
          sessionID: id,
          metrics: CodexTokenMetrics(totalTokens: event.tokens),
          requestCount: 0
        )
      }
      return detailedEvents + supplementalEvents
    }

    return CodexStateUsageScanResult(
      events: events,
      scannedDatabaseCount: databaseURLs.count,
      parsedDatabaseCount: parsedDatabaseCount
    )
  }

  private func stateDatabaseURLs() -> [URL] {
    [
      codexDirectory.appendingPathComponent("state_5.sqlite", isDirectory: false),
      codexDirectory
        .appendingPathComponent("sqlite", isDirectory: true)
        .appendingPathComponent("state_5.sqlite", isDirectory: false),
    ]
    .filter { fileManager.fileExists(atPath: $0.path) }
    .uniqued()
  }

  private func stateThreadRows(in databaseURL: URL) throws -> [CodexStateThreadUsage] {
    var database: OpaquePointer?
    let openResult = sqlite3_open_v2(
      databaseURL.path,
      &database,
      SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
      nil
    )
    guard openResult == SQLITE_OK, let database else {
      sqlite3_close(database)
      throw CodexStateUsageError.openFailed
    }
    defer {
      sqlite3_close(database)
    }

    let query = """
      SELECT id,
             COALESCE(NULLIF(updated_at_ms, 0), updated_at * 1000),
             tokens_used,
             source,
             COALESCE(thread_source, '')
      FROM threads
      WHERE tokens_used > 0
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else {
      sqlite3_finalize(statement)
      throw CodexStateUsageError.queryFailed
    }
    defer {
      sqlite3_finalize(statement)
    }

    var rows: [CodexStateThreadUsage] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      let id = columnString(statement, 0)
      guard !id.isEmpty else {
        continue
      }

      rows.append(
        CodexStateThreadUsage(
          id: id,
          updatedAt: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(statement, 1)) / 1000),
          tokensUsed: Int(sqlite3_column_int64(statement, 2)),
          source: columnString(statement, 3),
          threadSource: columnString(statement, 4)
        )
      )
    }

    return rows
  }

  private func columnString(_ statement: OpaquePointer, _ index: Int32) -> String {
    guard let text = sqlite3_column_text(statement, index) else {
      return ""
    }

    return String(cString: text)
  }

  private func codexLogFile(for url: URL) -> CodexLogFile? {
    guard
      let attributes = try? fileManager.attributesOfItem(atPath: url.path),
      attributes[.type] as? FileAttributeType == .typeRegular,
      let fileID = attributes[.systemFileNumber] as? UInt64,
      let size = attributes[.size] as? Int
    else {
      return nil
    }

    let signature = CodexLogFileSignature(
      fileID: fileID,
      byteCount: size,
      modifiedAt: attributes[.modificationDate] as? Date ?? .distantPast
    )

    return CodexLogFile(url: url, signature: signature)
  }
}

private struct UsageWindows {
  var todayStart: Date
  var tomorrowStart: Date
  var yesterdayStart: Date
  var last7Start: Date
  var last30Start: Date

  init(now: Date, calendar: Calendar) {
    todayStart = calendar.startOfDay(for: now)
    tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? now
    yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
    last7Start = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
    last30Start = calendar.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
  }

  func contains(_ date: Date, in period: CodexUsagePeriod) -> Bool {
    switch period {
    case .today:
      date >= todayStart && date < tomorrowStart
    case .yesterday:
      date >= yesterdayStart && date < todayStart
    case .last7Days:
      date >= last7Start && date < tomorrowStart
    case .last30Days:
      date >= last30Start && date < tomorrowStart
    case .allTime:
      date < tomorrowStart
    }
  }
}

private struct CodexLogFile {
  var url: URL
  var signature: CodexLogFileSignature

  var cacheKey: String {
    url.path
  }

  var indexName: String { url.lastPathComponent + ".index" }
}

private struct CodexLogFileSignature: Codable, Equatable {
  var fileID: UInt64
  var byteCount: Int
  var modifiedAt: Date
}

struct CodexUsageEvent: Codable {
  var timestamp: Date
  var sessionID: String
  var metrics: CodexTokenMetrics
  var requestCount: Int = 1
  var quota: LogQuota?
}

struct CodexSessionUsage: Codable {
  var id: String
  var accountID: String?
  var events: [CodexUsageEvent] = []
  var sortScore = 0
  fileprivate var eventsByDay: [Date: CodexStateDetailedEvent] = [:]

  mutating func append(_ event: CodexUsageEvent, calendar: Calendar) {
    events.append(event)
    sortScore += event.metrics.totalTokens
    let day = calendar.startOfDay(for: event.timestamp)
    if var existing = eventsByDay[day] {
      existing.timestamp = max(existing.timestamp, event.timestamp)
      existing.metrics.add(event.metrics)
      existing.requestCount += event.requestCount
      eventsByDay[day] = existing
    } else {
      eventsByDay[day] = CodexStateDetailedEvent(
        timestamp: event.timestamp, metrics: event.metrics, requestCount: event.requestCount
      )
    }
  }
}

private struct CachedSessionUsage: Codable {
  var signature: CodexLogFileSignature
  var calendar: Calendar
  var session: CodexSessionUsage
  var offset = 0
  var previousTotal: CodexTokenMetrics?
  var seenTotalMetrics = Set<CodexTokenMetrics>()

  func hasSameDays(as other: Calendar) -> Bool {
    calendar.identifier == other.identifier && calendar.timeZone == other.timeZone
  }

  func canResume(_ file: CodexLogFileSignature, calendar: Calendar) -> Bool {
    hasSameDays(as: calendar) && file.fileID == signature.fileID && file.byteCount > signature.byteCount
  }
}

private struct CodexStateUsageScanResult {
  var events: [CodexUsageEvent] = []
  var scannedDatabaseCount = 0
  var parsedDatabaseCount = 0
}

private struct CodexStateThreadUsage {
  var id: String
  var updatedAt: Date
  var tokensUsed: Int
  var source: String
  var threadSource: String

  var isSubagent: Bool {
    threadSource == "subagent" || source.contains("\"subagent\"")
  }
}

private enum CodexStateUsageError: Error {
  case openFailed
  case queryFailed
}

private struct CodexStateSupplementalEvent: Codable, Equatable {
  var timestamp: Date
  var tokens: Int
}

private struct CodexStateDetailedEvent: Codable, Equatable {
  var timestamp: Date
  var metrics: CodexTokenMetrics
  var requestCount: Int
}

private struct CodexStateThreadSnapshot: Codable, Equatable {
  var tokensUsed: Int
  var detailedTokens: Int
  var observedAt: Date
  var isSubagent: Bool
  var stateUpdatedAt: Date?
  var detailedEvents: [CodexStateDetailedEvent]
  var supplementalEvents: [CodexStateSupplementalEvent]

  private enum CodingKeys: String, CodingKey {
    case tokensUsed
    case detailedTokens
    case observedAt
    case isSubagent
    case stateUpdatedAt
    case detailedEvents
    case supplementalEvents
  }

  init(
    tokensUsed: Int,
    detailedTokens: Int,
    observedAt: Date,
    isSubagent: Bool,
    stateUpdatedAt: Date?,
    detailedEvents: [CodexStateDetailedEvent],
    supplementalEvents: [CodexStateSupplementalEvent]
  ) {
    self.tokensUsed = tokensUsed
    self.detailedTokens = detailedTokens
    self.observedAt = observedAt
    self.isSubagent = isSubagent
    self.stateUpdatedAt = stateUpdatedAt
    self.detailedEvents = detailedEvents
    self.supplementalEvents = supplementalEvents
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    tokensUsed = try container.decode(Int.self, forKey: .tokensUsed)
    detailedTokens = try container.decode(Int.self, forKey: .detailedTokens)
    observedAt = try container.decode(Date.self, forKey: .observedAt)
    isSubagent = try container.decodeIfPresent(Bool.self, forKey: .isSubagent) ?? false
    stateUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .stateUpdatedAt)
    detailedEvents = try container.decodeIfPresent(
      [CodexStateDetailedEvent].self,
      forKey: .detailedEvents
    ) ?? []
    supplementalEvents = try container.decodeIfPresent(
      [CodexStateSupplementalEvent].self,
      forKey: .supplementalEvents
    ) ?? []
  }

  mutating func reconcile(
    stateTokens: Int,
    detailedTokens: Int,
    stateUpdatedAt: Date
  ) {
    let stateDelta = max(0, stateTokens - tokensUsed)
    let detailedDelta = max(0, detailedTokens - self.detailedTokens)

    if stateDelta > detailedDelta {
      appendSupplementalTokens(stateDelta - detailedDelta, at: stateUpdatedAt)
    } else if detailedDelta > stateDelta {
      consumeSupplementalTokens(detailedDelta - stateDelta)
    }
  }

  mutating func reconcileDetailedTokens(_ detailedTokens: Int) {
    let detailedDelta = max(0, detailedTokens - self.detailedTokens)
    consumeSupplementalTokens(detailedDelta)
  }

  mutating func appendSupplementalTokens(_ tokens: Int, at timestamp: Date) {
    guard tokens > 0 else {
      return
    }

    supplementalEvents.append(
      CodexStateSupplementalEvent(timestamp: timestamp, tokens: tokens)
    )
  }

  mutating func storeDetailedSession(
    _ session: CodexSessionUsage,
    fallbackTimestamp: Date
  ) {
    let compactedEvents = session.eventsByDay.values.sorted { $0.timestamp < $1.timestamp }
    guard !compactedEvents.isEmpty else {
      return
    }

    let parsedTokens = session.sortScore
    let rememberedTokens = max(
      detailedTokens,
      detailedEvents.reduce(0) { $0 + $1.metrics.totalTokens }
    )

    if detailedEvents.isEmpty {
      detailedEvents = compactedEvents
      let missingTokens = max(0, rememberedTokens - parsedTokens)
      if missingTokens > 0 {
        detailedEvents.append(
          CodexStateDetailedEvent(
            timestamp: fallbackTimestamp,
            metrics: CodexTokenMetrics(totalTokens: missingTokens),
            requestCount: 0
          )
        )
      }
    } else if parsedTokens >= rememberedTokens {
      // A JSONL file contains the full session history, so prefer its detailed metrics.
      detailedEvents = compactedEvents
    }

    detailedTokens = max(rememberedTokens, parsedTokens)
  }

  mutating func ensurePersistedDetailedUsage(at timestamp: Date) {
    let persistedTokens = detailedEvents.reduce(0) { $0 + $1.metrics.totalTokens }
    let missingTokens = max(0, detailedTokens - persistedTokens)
    guard missingTokens > 0 else {
      return
    }

    detailedEvents.append(
      CodexStateDetailedEvent(
        timestamp: timestamp,
        metrics: CodexTokenMetrics(totalTokens: missingTokens),
        requestCount: 0
      )
    )
  }

  var historicalTimestamp: Date {
    stateUpdatedAt
      ?? detailedEvents.map(\.timestamp).max()
      ?? supplementalEvents.map(\.timestamp).max()
      ?? observedAt
  }

  mutating func consumeSupplementalTokens(_ tokens: Int) {
    var remaining = tokens
    guard remaining > 0 else {
      return
    }

    supplementalEvents.sort { $0.timestamp < $1.timestamp }
    for index in supplementalEvents.indices where remaining > 0 {
      let consumed = min(supplementalEvents[index].tokens, remaining)
      supplementalEvents[index].tokens -= consumed
      remaining -= consumed
    }
    supplementalEvents.removeAll { $0.tokens <= 0 }
  }
}

private struct CodexStateUsageLedger: Codable, Equatable {
  static let currentSchemaVersion = 3

  var schemaVersion: Int = currentSchemaVersion
  var threads: [String: CodexStateThreadSnapshot] = [:]

  private enum CodingKeys: String, CodingKey {
    case schemaVersion
    case threads
  }

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    threads = try container.decodeIfPresent(
      [String: CodexStateThreadSnapshot].self,
      forKey: .threads
    ) ?? [:]
  }
}

private struct CodexStateUsageLedgerCache {
  static let fileName = "state-usage-ledger.json"

  private var fileURLs: [URL]

  init(fileURL: URL? = nil) {
    if let fileURL {
      fileURLs = [fileURL]
    } else {
      fileURLs = QuotaSnapshotCache.defaultFileURLs(fileName: Self.fileName)
    }
  }

  func load() -> CodexStateUsageLedger {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    return fileURLs
      .compactMap { fileURL -> (ledger: CodexStateUsageLedger, modifiedAt: Date)? in
        guard
          let data = try? Data(contentsOf: fileURL),
          let ledger = try? decoder.decode(CodexStateUsageLedger.self, from: data)
        else {
          return nil
        }

        let modifiedAt = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date)
          ?? .distantPast
        return (ledger, modifiedAt)
      }
      .max { left, right in left.modifiedAt < right.modifiedAt }?
      .ledger ?? CodexStateUsageLedger()
  }

  func save(_ ledger: CodexStateUsageLedger) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(ledger)

    var firstError: Error?
    var didWrite = false

    for fileURL in fileURLs {
      do {
        try FileManager.default.createDirectory(
          at: fileURL.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: [.atomic])
        didWrite = true
      } catch {
        firstError = firstError ?? error
      }
    }

    if !didWrite, let firstError {
      throw firstError
    }
  }
}

private struct MutablePeriodSummary {
  var period: CodexUsagePeriod
  var metrics = CodexTokenMetrics()
  var requestCount = 0
  var sessionIDs: Set<String> = []

  mutating func add(_ event: CodexUsageEvent) {
    metrics.add(event.metrics)
    requestCount += event.requestCount
    sessionIDs.insert(event.sessionID)
  }

  func frozen() -> CodexUsagePeriodSummary {
    CodexUsagePeriodSummary(
      period: period,
      metrics: metrics,
      requestCount: requestCount,
      sessionCount: sessionIDs.count
    )
  }
}
