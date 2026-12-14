import AppKit
import Combine
import CodexQuotaKit
import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

@MainActor
final class QuotaViewModel: ObservableObject {
  @Published private(set) var snapshot: QuotaSnapshot
  @Published private(set) var isRefreshing = false
  @Published private(set) var isAuthenticating = false
  @Published private(set) var isLoggedIn: Bool
  @Published private(set) var statusText: String
  @Published private(set) var localUsageSummary: CodexLocalUsageSummary
  @Published private(set) var quotaEstimates = QuotaEstimateHistory()
  @Published private(set) var isRefreshingLocalUsage = false
  @Published private(set) var updateState: AppUpdateState
  @Published private(set) var accountInfo: CodexAccountInfo?
  @Published private(set) var accountInfoStatusText: String

  private let provider: CodexQuotaProvider
  private let accountClient: CodexAccountAPIClient
  private let localUsageProvider: CodexLocalUsageProvider
  private var estimateStore: QuotaEstimateStore?
  private let appUpdateManager: AppUpdateManager
  private let autoRefreshInterval: TimeInterval = 10 * 60
  private let minimumLocalUsageRefreshInterval: TimeInterval = 30 * 60
  private let minimumAccountInfoRefreshInterval: TimeInterval = 24 * 60 * 60
  private let widgetReloadDebounceNanoseconds: UInt64 = 2 * 1_000_000_000
  private var autoRefreshTask: Task<Void, Never>?
  private var pendingWidgetReloadTask: Task<Void, Never>?
  private var lastLocalUsageRefreshAt: Date?
  private var lastAccountInfoRefreshAt: Date?
  private var lastWidgetSnapshot: QuotaSnapshot?
  private var lastWidgetLocalUsageSummary: CodexLocalUsageSummary?

  init(
    provider: CodexQuotaProvider = CodexQuotaProvider(),
    accountClient: CodexAccountAPIClient? = nil,
    localUsageProvider: CodexLocalUsageProvider = CodexLocalUsageProvider(),
    appUpdateManager: AppUpdateManager = AppUpdateManager()
  ) {
    self.provider = provider
    self.accountClient = accountClient ?? CodexAccountAPIClient(tokenStore: provider.apiClient.tokenStore)
    self.localUsageProvider = localUsageProvider
    self.appUpdateManager = appUpdateManager
    let hasAuth = provider.apiClient.tokenStore.hasPrivateAuth
    isLoggedIn = hasAuth
    let initialSnapshot = hasAuth ? provider.loadCachedOrPlaceholder() : .placeholder()
    snapshot = initialSnapshot
    let initialAccountInfo = initialSnapshot.planType.map {
      CodexAccountInfo.fallback(
        planType: $0,
        capturedAt: initialSnapshot.capturedAt,
        source: initialSnapshot.source
      )
    }
    accountInfo = initialAccountInfo
    let cachedUsage = CodexLocalUsageSummaryCache().load()
    localUsageSummary = cachedUsage ?? .empty()
    lastLocalUsageRefreshAt = cachedUsage?.generatedAt
    updateState = appUpdateManager.initialState()
    if hasAuth {
      statusText = initialSnapshot.isPlaceholder
        ? "正在刷新"
        : "更新于 \(QuotaFormatting.capturedTime(initialSnapshot.capturedAt))"
      accountInfoStatusText = initialAccountInfo == nil ? "正在获取订阅信息" : "来自 quota 缓存"
    } else {
      statusText = "去登录"
      accountInfoStatusText = "去登录"
    }

    if hasAuth {
      restoreEstimates()
    } else {
      saveLoggedOutSnapshot(initialSnapshot)
    }

    // Reload cached widget layouts after launch, even if network refresh fails.
    reloadSystemSurfaces(
      snapshot: snapshot,
      localUsageSummary: localUsageSummary,
      force: true
    )

    Task { [weak self] in
      self?.startAutoRefresh()
    }
  }

  deinit {
    autoRefreshTask?.cancel()
    pendingWidgetReloadTask?.cancel()
  }

  func startAutoRefresh() {
    guard autoRefreshTask == nil else {
      return
    }

    let refreshInterval = autoRefreshInterval
    autoRefreshTask = Task { [weak self] in
      await self?.refresh()
      await self?.checkForUpdatesIfNeeded()

      while !Task.isCancelled {
        var delay = refreshInterval
        if let snapshot = self?.snapshot, QuotaEstimateHistory.isValid(snapshot) {
          let untilReset = snapshot.weekly.resetsAt.timeIntervalSinceNow
          if untilReset > 0 { delay = min(delay, untilReset + 1) }
        }
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        await self?.refresh()
        await self?.checkForUpdatesIfNeeded()
      }
    }
  }

  func refresh(forceLocalUsage: Bool = false, forceAccountInfo: Bool = false) async {
    guard !isRefreshing else {
      return
    }

    isRefreshing = true
    defer {
      isRefreshing = false
    }

    guard provider.apiClient.tokenStore.hasPrivateAuth else {
      showLoggedOutState()
      scheduleLocalUsage(force: forceLocalUsage, quota: nil)
      return
    }

    do {
      let provider = provider
      let refreshed = try await Task.detached(priority: .utility) {
        try await provider.refresh()
      }.value
      isLoggedIn = true
      let refreshedSnapshot = snapshotPreservingAccountFields(refreshed)
      snapshot = refreshedSnapshot
      scheduleLocalUsage(force: forceLocalUsage, quota: refreshedSnapshot)
      persistSnapshotIfAccountFieldsWerePreserved(refreshedSnapshot, original: refreshed)
      statusText = "更新于 \(QuotaFormatting.capturedTime(refreshedSnapshot.capturedAt))"
      await refreshAccountInfo(fallbackSnapshot: refreshedSnapshot, force: forceAccountInfo)
      reloadSystemSurfaces(snapshot: snapshot)
    } catch {
      scheduleLocalUsage(force: forceLocalUsage, quota: nil)
      let cached = provider.loadCachedOrPlaceholder()
      snapshot = cached
      applyFallbackAccountInfo(from: cached, reason: error.localizedDescription)
      statusText = cached.isPlaceholder
        ? "刷新失败：\(error.localizedDescription)"
        : "使用缓存：\(QuotaFormatting.capturedTime(cached.capturedAt))"
    }
  }

  private func restoreEstimates() {
    let tokenStore = provider.apiClient.tokenStore
    let store = QuotaEstimateStore(
      directory: tokenStore.authFileURL.deletingLastPathComponent(),
      accountID: try? tokenStore.loadPrivateAuth().tokens.usageAccountID
    )
    estimateStore = store
    quotaEstimates = store.load()
  }

  private func scheduleLocalUsage(force: Bool, quota: QuotaSnapshot?) {
    let needsBaseline = quota.map { quotaEstimates.needsBaseline(for: $0) } ?? false
    guard !isRefreshingLocalUsage, needsBaseline || shouldRefreshLocalUsage(force: force) else { return }
    isRefreshingLocalUsage = true
    Task { [weak self] in
      await self?.refreshLocalUsage(quota: quota)
    }
  }

  private func refreshLocalUsage(quota: QuotaSnapshot?) async {
    defer {
      isRefreshingLocalUsage = false
    }

    let localUsageProvider = localUsageProvider
    let store = estimateStore
    let history = quotaEstimates
    let (summary, updated) = await Task.detached(priority: .utility) {
      let result = await localUsageProvider.loadUsage(
        snapshot: quota, accountID: store?.accountID, history: history
      )
      if result.history != history { try? store?.save(result.history) }
      try? CodexLocalUsageSummaryCache().save(result.summary)
      return result
    }.value
    if isLoggedIn, store?.accountID == estimateStore?.accountID, history != updated {
      quotaEstimates = updated
    }
    localUsageSummary = summary
    lastLocalUsageRefreshAt = summary.generatedAt
    reloadSystemSurfaces(localUsageSummary: summary)
  }

  func refreshAccountInfo(fallbackSnapshot: QuotaSnapshot? = nil, force: Bool = false) async {
    guard isLoggedIn else {
      accountInfo = nil
      accountInfoStatusText = "去登录"
      return
    }

    let now = Date()
    if
      !force,
      let lastAccountInfoRefreshAt,
      now.timeIntervalSince(lastAccountInfoRefreshAt) < minimumAccountInfoRefreshInterval
    {
      return
    }

    lastAccountInfoRefreshAt = now
    let accountClient = accountClient

    do {
      let info = try await Task.detached(priority: .utility) {
        try await accountClient.fetchAccountInfo()
      }.value
      accountInfo = info
      accountInfoStatusText = "更新于 \(QuotaFormatting.capturedTime(info.capturedAt))"
      applyAccountInfoToSnapshot(info)
    } catch {
      if let fallbackSnapshot {
        applyFallbackAccountInfo(from: fallbackSnapshot, reason: error.localizedDescription)
      } else {
        accountInfoStatusText = "订阅信息获取失败：\(error.localizedDescription)"
      }
    }
  }

  func checkForUpdatesIfNeeded() async {
    guard appUpdateManager.shouldCheck() else {
      return
    }

    await checkForUpdates(force: false, autoInstall: true)
  }

  func checkForUpdates(force: Bool = true, autoInstall: Bool = true) async {
    guard !updateState.isBusy else {
      return
    }

    if !force && !appUpdateManager.shouldCheck() {
      return
    }

    updateState.phase = .checking
    let checkedAt = Date()

    do {
      let result = try await appUpdateManager.checkLatestRelease(now: checkedAt)
      updateState.latestVersion = result.latestVersion
      updateState.releasePageURL = result.releasePageURL
      updateState.downloadURL = result.downloadURL
      updateState.lastCheckedAt = checkedAt
      updateState.phase = result.isUpdateAvailable ? .available : .upToDate

      guard result.isUpdateAvailable, autoInstall else {
        return
      }

      guard let downloadURL = result.downloadURL else {
        updateState.phase = .failed("发现新版本，但 release 里没有 DMG")
        return
      }

      await installUpdate(from: downloadURL)
    } catch {
      updateState.lastCheckedAt = checkedAt
      updateState.phase = .failed("检查更新失败：\(error.localizedDescription)")
    }
  }

  func installUpdate(from downloadURL: URL) async {
    guard updateState.canInstallUpdate else {
      return
    }

    updateState.phase = .downloading

    do {
      try await appUpdateManager.downloadAndInstall(from: downloadURL)
      updateState.phase = .relaunching
      NSApplication.shared.terminate(nil)
    } catch {
      updateState.phase = .failed("自动更新失败：\(error.localizedDescription)")
    }
  }

  func signInWithBrowser() async {
    guard !isAuthenticating else {
      return
    }

    isAuthenticating = true
    statusText = "正在打开网页登录"
    defer {
      isAuthenticating = false
    }

    do {
      let authenticator = CodexWebOAuthAuthenticator(tokenStore: provider.apiClient.tokenStore)
      try await authenticator.authenticate { url in
        NSWorkspace.shared.open(url)
      }

      statusText = "登录成功，正在刷新"
      isLoggedIn = true
      restoreEstimates()
      await refresh(forceLocalUsage: true, forceAccountInfo: true)
    } catch {
      statusText = "登录失败：\(error.localizedDescription)"
    }
  }

  func importCodexAuth() async {
    do {
      let tokenStore = provider.apiClient.tokenStore
      let didImport = try await Task.detached(priority: .utility) {
        try tokenStore.importFromCodexIfNeeded()
      }.value

      statusText = didImport ? "已从 Codex 快捷登录，正在刷新" : "已使用私有登录"
      isLoggedIn = true
      restoreEstimates()
      await refresh(forceLocalUsage: true, forceAccountInfo: true)
    } catch {
      statusText = "导入失败：\(error.localizedDescription)"
    }
  }

  func forgetAuth() async {
    do {
      let tokenStore = provider.apiClient.tokenStore
      try await Task.detached(priority: .utility) {
        try tokenStore.removePrivateAuth()
      }.value
      showLoggedOutState()
    } catch {
      statusText = "移除失败：\(error.localizedDescription)"
    }
  }

  var fiveHourResetText: String {
    guard snapshot.fiveHour.isAvailable else {
      return "未提供"
    }

    return QuotaFormatting.resetClock(snapshot.fiveHour.resetsAt)
  }

  var weeklyResetText: String {
    guard snapshot.weekly.isAvailable else {
      return "未提供"
    }

    return QuotaFormatting.resetDays(snapshot.weekly.resetsAt)
  }

  var authStorageText: String {
    provider.apiClient.tokenStore.authFileURL.path
  }

  var localUsageStatusText: String {
    guard localUsageSummary.parsedEventCount > 0 else {
      return "未找到本地用量"
    }

    return "本地用量更新于 \(QuotaFormatting.capturedTime(localUsageSummary.generatedAt))"
  }

  var localUsageSourceText: String {
    localUsageSummary.codexDirectory
  }

  var subscriptionPlanText: String {
    guard isLoggedIn else {
      return "去登录"
    }

    if let accountInfo {
      return accountInfo.displayPlanName
    }

    return snapshot.subscriptionDisplayName
  }

  var subscriptionDetailText: String {
    guard isLoggedIn else {
      return "去登录"
    }

    guard let accountInfo else {
      return accountInfoStatusText
    }

    return accountInfo.rawSummaryText
  }

  private func reloadSystemSurfaces(
    snapshot newSnapshot: QuotaSnapshot? = nil,
    localUsageSummary newLocalUsageSummary: CodexLocalUsageSummary? = nil,
    force: Bool = false
  ) {
    var shouldReload = force

    if let newSnapshot, widgetRelevantSnapshotChanged(from: lastWidgetSnapshot, to: newSnapshot) {
      lastWidgetSnapshot = newSnapshot
      shouldReload = true
    }

    if let newLocalUsageSummary, lastWidgetLocalUsageSummary != newLocalUsageSummary {
      lastWidgetLocalUsageSummary = newLocalUsageSummary
      shouldReload = true
    }

    guard shouldReload else {
      return
    }

    scheduleWidgetReload()
  }

  private func scheduleWidgetReload() {
    #if canImport(WidgetKit)
    pendingWidgetReloadTask?.cancel()
    pendingWidgetReloadTask = Task { [widgetReloadDebounceNanoseconds] in
      try? await Task.sleep(nanoseconds: widgetReloadDebounceNanoseconds)
      guard !Task.isCancelled else {
        return
      }

      await MainActor.run {
        WidgetCenter.shared.reloadAllTimelines()
      }
    }
    #endif
  }

  private func showLoggedOutState() {
    let placeholder = QuotaSnapshot.placeholder()
    isLoggedIn = false
    estimateStore = nil
    quotaEstimates = QuotaEstimateHistory()
    snapshot = placeholder
    accountInfo = nil
    accountInfoStatusText = "去登录"
    statusText = "去登录"
    saveLoggedOutSnapshot(placeholder)
    reloadSystemSurfaces(snapshot: placeholder, force: true)
  }

  private func applyFallbackAccountInfo(from snapshot: QuotaSnapshot, reason: String) {
    if let planType = snapshot.planType, !snapshot.isPlaceholder {
      accountInfo = CodexAccountInfo.fallback(
        planType: planType,
        capturedAt: snapshot.capturedAt,
        source: snapshot.source
      )
      accountInfoStatusText = "账户接口失败，使用 quota 字段：\(reason)"
    } else {
      accountInfo = nil
      accountInfoStatusText = "订阅信息获取失败：\(reason)"
    }
  }

  private func applyAccountInfoToSnapshot(_ info: CodexAccountInfo) {
    var updated = snapshot
    updated.planType = info.planType ?? updated.planType
    updated.subscriptionPlan = info.subscriptionKind.canonicalPlanToken ?? info.subscriptionPlan
    snapshot = updated
    reloadSystemSurfaces(snapshot: updated)

    let provider = provider
    Task.detached(priority: .utility) {
      try? provider.cache.save(updated)
    }
  }

  private func shouldRefreshLocalUsage(force: Bool) -> Bool {
    if force {
      return true
    }

    guard let lastLocalUsageRefreshAt else {
      return true
    }

    return Date().timeIntervalSince(lastLocalUsageRefreshAt) >= minimumLocalUsageRefreshInterval
  }

  private func snapshotPreservingAccountFields(_ refreshed: QuotaSnapshot) -> QuotaSnapshot {
    var updated = refreshed
    updated.planType = updated.planType ?? accountInfo?.planType ?? snapshot.planType
    updated.subscriptionPlan = updated.subscriptionPlan ?? accountInfo?.subscriptionPlan ?? snapshot.subscriptionPlan
    return updated
  }

  private func persistSnapshotIfAccountFieldsWerePreserved(
    _ updated: QuotaSnapshot,
    original: QuotaSnapshot
  ) {
    guard
      updated.planType != original.planType || updated.subscriptionPlan != original.subscriptionPlan
    else {
      return
    }

    try? provider.cache.save(updated)
  }

  private func widgetRelevantSnapshotChanged(from oldSnapshot: QuotaSnapshot?, to newSnapshot: QuotaSnapshot) -> Bool {
    guard let oldSnapshot else {
      return true
    }

    return oldSnapshot.fiveHour != newSnapshot.fiveHour
      || oldSnapshot.weekly != newSnapshot.weekly
      || oldSnapshot.planType != newSnapshot.planType
      || oldSnapshot.subscriptionPlan != newSnapshot.subscriptionPlan
      || oldSnapshot.isPlaceholder != newSnapshot.isPlaceholder
  }

  private func saveLoggedOutSnapshot(_ placeholder: QuotaSnapshot) {
    let provider = provider
    Task.detached(priority: .utility) {
      try? provider.cache.save(placeholder)
    }
  }

}
