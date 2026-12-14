import Foundation

public struct QuotaEstimatePoint: Codable, Equatable, Sendable {
  public internal(set) var date: Date
  public let totalTokens: Int

  init?(date: Date, tokens: Int, usedPercent: Double) {
    guard tokens > 0, usedPercent > 0, usedPercent <= 100,
          let total = Int(exactly: (Double(tokens) * 100 / usedPercent).rounded()) else {
      return nil
    }
    self.date = date
    totalTokens = total
  }
}

// A token_count may carry the weekly limit in either slot, or only a separate model limit.
enum LogQuota: Codable, Sendable {
  case weekly(reset: Date, minutes: Int, usedPercent: Double)
  case excluded

  init?(_ payload: [String: Any]) {
    guard let limits = payload["rate_limits"] as? [String: Any] else { return nil }
    let id = limits["limit_id"] as? String
    let name = limits["limit_name"] as? String
    guard (id == nil || id == "codex"), name?.localizedCaseInsensitiveContains("spark") != true else {
      self = .excluded
      return
    }
    for key in ["primary", "secondary"] {
      guard let window = limits[key] as? [String: Any],
            let minutes = window["window_minutes"] as? Int,
            (5 * 1440 ... 9 * 1440).contains(minutes),
            let reset = window["resets_at"] as? Double,
            let percent = window["used_percent"] as? Double,
            (0 ... 100).contains(percent) else { continue }
      self = .weekly(reset: Date(timeIntervalSince1970: reset), minutes: minutes, usedPercent: percent)
      return
    }
    return nil
  }
}

public struct QuotaEstimateHistory: Codable, Equatable, Sendable {
  // The same server deadline can vary by a few minutes between concurrent requests.
  private static let resetTolerance: TimeInterval = 10 * 60
  private var window: RateLimitWindow?
  private var offsets: [String: Int] = [:]
  public private(set) var tokens = 0
  public private(set) var sampledAt: Date?
  private var completed: [QuotaEstimatePoint] = []
  private var verifiedThrough: Date?
  public private(set) var samples: [QuotaEstimatePoint] = []

  public init() {}

  public static func start(of window: RateLimitWindow) -> Date {
    window.resetsAt.addingTimeInterval(-TimeInterval(window.windowMinutes) * 60)
  }

  public static func isValid(_ snapshot: QuotaSnapshot) -> Bool {
    let weekly = snapshot.weekly
    return !snapshot.isPlaceholder && weekly.kind == .weekly && weekly.isAvailable
      && (0 ... 100).contains(weekly.usedPercent)
      && snapshot.capturedAt >= start(of: weekly) && snapshot.capturedAt < weekly.resetsAt
  }

  public func matches(_ weekly: RateLimitWindow) -> Bool {
    guard let window else { return false }
    return abs(window.resetsAt.timeIntervalSince(weekly.resetsAt)) < Self.resetTolerance
      && window.windowMinutes == weekly.windowMinutes
  }

  public func needsBaseline(for snapshot: QuotaSnapshot) -> Bool {
    Self.isValid(snapshot) && (verifiedThrough == nil || !matches(snapshot.weekly))
  }

  public var cycles: [QuotaEstimatePoint] {
    guard let window, var current = samples.last else { return completed }
    current.date = Self.start(of: window)
    return completed + [current]
  }

  public func remainingTokens(for weekly: RateLimitWindow) -> Int? {
    guard matches(weekly), weekly.usedPercent > 0 else { return nil }
    if weekly.remainingPercent == 0 { return 0 }
    guard let total = samples.last?.totalTokens else { return nil }
    return Int((Double(total) * weekly.remainingFraction).rounded())
  }

  mutating func record(
    _ snapshot: QuotaSnapshot,
    accountID: String?,
    sessions: [String: CodexSessionUsage],
    missingDetailDates: [Date] = []
  ) {
    guard Self.isValid(snapshot), sampledAt.map({ $0 < snapshot.capturedAt }) ?? true else { return }
    let weekly = snapshot.weekly
    let newCycle = !matches(weekly)
    let previousReset = window?.resetsAt
    if newCycle {
      completed = cycles
      window = weekly
      samples = []
      tokens = 0
      offsets = [:]
    }

    guard let window else { return }
    let start = Self.start(of: window)
    let backfillFrom = previousReset.map { $0.addingTimeInterval(-Self.resetTolerance) } ?? .distantPast
    let lastArchivedReset = previousReset.map { $0.addingTimeInterval(Self.resetTolerance) } ?? .distantPast
    let previousTokens = tokens
    var earlier: [CodexUsageEvent] = []
    for session in sessions.values {
      if let owner = session.accountID, let accountID, owner != accountID { continue }
      let events = session.events
      guard let last = events.last, last.timestamp >= (newCycle ? min(start, backfillFrom) : start) else { continue }
      // The cursor belongs to this reset, even across restarts and late log delivery.
      var index = offsets[session.id] ?? 0
      while index < events.count {
        let event = events[index]
        guard event.timestamp <= snapshot.capturedAt else { break }
        index += 1
        switch event.quota {
        case let .weekly(reset, minutes, _):
          if abs(reset.timeIntervalSince(window.resetsAt)) >= Self.resetTolerance {
            if newCycle, session.accountID == accountID, reset > lastArchivedReset,
               reset < window.resetsAt,
               event.timestamp < start, event.timestamp < reset,
               event.timestamp >= reset.addingTimeInterval(-TimeInterval(minutes) * 60) {
              earlier.append(event)
            }
            continue
          }
        case .excluded:
          continue
        case nil:
          guard let accountID, session.accountID == accountID else { continue }
        }
        if event.timestamp >= start {
          tokens += event.metrics.totalTokens
        }
      }
      if last.timestamp >= start { offsets[session.id] = index }
    }
    if !earlier.isEmpty { completed += Self.historicalPoints(earlier) }
    if newCycle || verifiedThrough == nil {
      // Only validate newly reconstructed periods. Later log cleanup must not erase saved samples.
      completed = completed.enumerated().compactMap { index, point in
        if let verifiedThrough, point.date <= verifiedThrough { return point }
        let next = index + 1 < completed.count ? completed[index + 1].date : start
        let end = min(next, point.date.addingTimeInterval(TimeInterval(weekly.windowMinutes) * 60))
        return missingDetailDates.contains { $0 >= point.date && $0 < end } ? nil : point
      }
      verifiedThrough = start
    }
    guard tokens > previousTokens || samples.isEmpty else { return }
    sampledAt = snapshot.capturedAt
    guard let point = QuotaEstimatePoint(date: snapshot.capturedAt, tokens: tokens, usedPercent: weekly.usedPercent)
    else { return }
    samples.append(point)
  }

  // For partial historical logs, use only the token and percentage changes seen together.
  private static func historicalPoints(_ events: [CodexUsageEvent]) -> [QuotaEstimatePoint] {
    var periods: [HistoricalPeriod] = []
    for event in events.sorted(by: { $0.timestamp < $1.timestamp }) {
      guard case let .weekly(reset, minutes, used) = event.quota else { continue }
      if let index = periods.lastIndex(where: { abs($0.reset.timeIntervalSince(reset)) < resetTolerance }) {
        periods[index].tokens += event.metrics.totalTokens
        periods[index].lastPercent = used
      } else {
        periods.append(HistoricalPeriod(
          reset: reset, minutes: minutes, firstPercent: used, lastPercent: used,
          tokens: used == 0 ? event.metrics.totalTokens : 0
        ))
      }
    }
    return periods.compactMap { period in
      QuotaEstimatePoint(
        date: period.reset.addingTimeInterval(-TimeInterval(period.minutes) * 60),
        tokens: period.tokens,
        usedPercent: period.lastPercent - period.firstPercent
      )
    }.sorted { $0.date < $1.date }
  }
}

private struct HistoricalPeriod {
  let reset: Date
  let minutes: Int
  let firstPercent: Double
  var lastPercent: Double
  var tokens: Int
}

public struct QuotaEstimateStore: Sendable {
  private let file: URL
  public let accountID: String?

  public init(directory: URL, accountID: String?) {
    file = directory.appendingPathComponent("quota-estimates.json")
    self.accountID = accountID
  }

  public func load() -> QuotaEstimateHistory {
    guard let accountID, let histories = try? read() else { return .init() }
    return histories[accountID] ?? .init()
  }

  public func save(_ history: QuotaEstimateHistory) throws {
    guard let accountID else { return }
    var histories = try read()
    histories[accountID] = history
    try JSONEncoder().encode(histories).write(to: file, options: .atomic)
  }

  private func read() throws -> [String: QuotaEstimateHistory] {
    guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
    return try JSONDecoder().decode([String: QuotaEstimateHistory].self, from: Data(contentsOf: file))
  }
}
