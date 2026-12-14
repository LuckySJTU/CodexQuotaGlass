import Charts
import CodexQuotaKit
import SwiftUI

struct QuotaEstimateCard: View {
  let snapshot: QuotaSnapshot
  let history: QuotaEstimateHistory
  let isRefreshing: Bool
  @State private var showCurrent = false

  private var weekly: RateLimitWindow { snapshot.weekly }
  private var valid: Bool {
    QuotaEstimateHistory.isValid(snapshot) && weekly.resetsAt > Date()
  }
  private var current: Bool { valid && history.matches(weekly) }
  private var estimate: Int? {
    current && weekly.usedPercent > 0 ? history.samples.last?.totalTokens : nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 8) {
        Image(systemName: "chart.xyaxis.line")
          .foregroundStyle(.secondary)
        Text("周额度估算")
          .font(.title3.weight(.semibold))
        Spacer()
        if valid {
          Text("\(date(QuotaEstimateHistory.start(of: weekly))) 至 \(date(weekly.resetsAt))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }

      HStack(spacing: 16) {
        metric("预计总量", value: estimate)
        metric("预计剩余", value: current ? history.remainingTokens(for: weekly) : nil, highlighted: true)
        metric("本期已记录", value: current ? history.tokens : nil)
      }

      Divider()

      HStack {
        Text("预计总量趋势")
          .font(.callout.weight(.medium))
        Spacer()
        Picker("估算范围", selection: $showCurrent) {
          Text("历次重置").tag(false)
          Text("本周期").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: 164)
      }

      let points = showCurrent ? (current ? history.samples : []) : history.cycles
      if !points.isEmpty {
        EstimateChart(points: points, showCurrent: showCurrent)
          .id(showCurrent)
      }

      HStack(spacing: 6) {
        if isRefreshing {
          ProgressView().controlSize(.mini)
        }
        Text(estimateNote)
        Spacer(minLength: 4)
        if current, let sampledAt = history.sampledAt {
          Text("\(QuotaFormatting.capturedTime(sampledAt)) 采样")
            .monospacedDigit()
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(16)
    .quotaGlass(cornerRadius: 20)
  }

  private func metric(_ title: String, value: Int?, highlighted: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(value.map { QuotaFormatting.tokenCount($0, keepsTrailingDecimal: true) } ?? "—")
          .font(.system(size: 27, weight: .semibold, design: .rounded).monospacedDigit())
          .foregroundStyle(highlighted && value != nil ? Color.accentColor : Color.primary)
          .minimumScaleFactor(0.7)
        Text("token")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func date(_ date: Date) -> String {
    date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
  }

  private var estimateNote: String {
    if snapshot.isPlaceholder { return "等待周额度数据" }
    if !weekly.isAvailable { return "当前订阅未提供周额度" }
    if !valid { return "等待更新重置后的周额度" }
    if !current || isRefreshing && estimate == nil { return "正在统计本周期用量" }
    if weekly.usedPercent == 0 { return "周额度已用 0%，待额度消耗后估算" }
    if estimate == nil { return "暂未找到本周期的本机 token 记录" }
    if weekly.usedPercent < 5 {
      return "周额度仅用 \(QuotaFormatting.percent(weekly.usedPercent))，初步估算波动较大"
    }
    return "根据本机 token 与周额度消耗估算，受模型、缓存和其他设备用量影响"
  }
}

private struct EstimateChart: View {
  let points: [QuotaEstimatePoint]
  let showCurrent: Bool
  @State private var selection: Date?

  private var selected: QuotaEstimatePoint? {
    guard let selection else { return nil }
    return points.min {
      abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection))
    }
  }

  var body: some View {
    let focus = selected
    Chart {
      ForEach(points, id: \.date) { point in
        LineMark(x: .value("日期", point.date), y: .value("预计总量", point.totalTokens))
          .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
          .foregroundStyle(Color.accentColor)
        if points.count <= 32 || point == points.last || point == focus {
          PointMark(x: .value("日期", point.date), y: .value("预计总量", point.totalTokens))
            .symbolSize(point == focus || point == points.last ? 52 : 24)
            .foregroundStyle(Color.accentColor)
        }
      }
      if let focus {
        RuleMark(x: .value("日期", focus.date))
          .foregroundStyle(.secondary.opacity(0.5))
          .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
            Text("\(focus.date.formatted(.dateTime.month().day().hour().minute())) · \(QuotaFormatting.tokenCount(focus.totalTokens))")
              .font(.caption.monospacedDigit())
              .padding(6)
              .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
          }
      }
    }
    .chartXAxis {
      AxisMarks(values: xAxisDates) { value in
        if let date = value.as(Date.self) {
          AxisValueLabel(centered: false) {
            Text(showCurrent && oneDay
                 ? QuotaFormatting.capturedTime(date)
                 : date.formatted(.dateTime.month(.twoDigits).day(.twoDigits)))
          }
        }
      }
    }
    .chartYAxis {
      AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
        if let count = value.as(Double.self) {
          AxisValueLabel { Text(QuotaFormatting.tokenCount(Int(count))) }
        }
      }
    }
    .chartXScale(range: .plotDimension(padding: 18))
    .chartYScale(range: .plotDimension(padding: 6))
    .chartXSelection(value: $selection)
    .frame(height: 122)
    .accessibilityLabel(showCurrent ? "本周期预计总量" : "历次重置预计总量")
  }

  private var oneDay: Bool {
    guard let first = points.first, let last = points.last else { return false }
    return Calendar.current.isDate(first.date, inSameDayAs: last.date)
  }

  private var xAxisDates: [Date] {
    let stride = max(1, Int(ceil(Double(points.count) / 6)))
    return points.indices.compactMap { index in
      (points.count - 1 - index).isMultiple(of: stride) ? points[index].date : nil
    }
  }
}
