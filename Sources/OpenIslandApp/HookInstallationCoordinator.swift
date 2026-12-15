import Foundation
import Observation
import OpenIslandCore

@MainActor
@Observable
final class HookInstallationCoordinator {
    @ObservationIgnored
    let intentStore: AgentIntentStore

    init(
        intentStore: AgentIntentStore = AgentIntentStore(),
        piExtensionInstallationManager: PiExtensionInstallationManager = PiExtensionInstallationManager(agent: .pi),
        ohMyPiExtensionInstallationManager: PiExtensionInstallationManager = PiExtensionInstallationManager(agent: .ohMyPi)
    ) {
        self.intentStore = intentStore
        self.piExtensionInstallationManager = piExtensionInstallationManager
        self.ohMyPiExtensionInstallationManager = ohMyPiExtensionInstallationManager
    }

    var codexHookStatus: CodexHookInstallationStatus?
    var claudeHookStatus: ClaudeHookInstallationStatus?
    var qoderHookStatus: ClaudeHookInstallationStatus?
    var qwenCodeHookStatus: ClaudeHookInstallationStatus?
    var factoryHookStatus: ClaudeHookInstallationStatus?
    var codebuddyHookStatus: ClaudeHookInstallationStatus?
    var openCodePluginStatus: OpenCodePluginInstallationStatus?
    var cursorHookStatus: CursorHookInstallationStatus?
    var geminiHookStatus: GeminiHookInstallationStatus?
    var antigravityHookStatus: AntigravityHookInstallationStatus?
    var kimiHookStatus: KimiHookInstallationStatus?
    var grokHookStatus: GrokHookInstallationStatus?
    var zcodeHookStatus: ZCodeHookInstallationStatus?
    var hermesHookStatus: HermesHookInstallationStatus?
    var piExtensionStatus: PiExtensionInstallationStatus?
    var ohMyPiExtensionStatus: PiExtensionInstallationStatus?
    var claudeStatusLineStatus: ClaudeStatusLineInstallationStatus?
    var claudeUsageSnapshot: ClaudeUsageSnapshot?
    var codexUsageSnapshot: CodexUsageSnapshot?
    var hooksBinaryURL: URL?
    var isCodexSetupBusy = false
    var isClaudeHookSetupBusy = false
    var isQoderHookSetupBusy = false
    var isQwenCodeHookSetupBusy = false
    var isFactoryHookSetupBusy = false
    var isCodebuddyHookSetupBusy = false
    var isOpenCodeSetupBusy = false
    var isCursorHookSetupBusy = false
    var isGeminiHookSetupBusy = false
    var isAntigravityHookSetupBusy = false
    var isKimiHookSetupBusy = false
    var isGrokHookSetupBusy = false
    var isZcodeHookSetupBusy = false
    var isHermesHookSetupBusy = false
    var isPiSetupBusy = false
    var isOhMyPiSetupBusy = false
    var isClaudeUsageSetupBusy = false

    @ObservationIgnored
    var onStatusMessage: ((String) -> Void)?

    @ObservationIgnored
    private let codexHookInstallationManager = CodexHookInstallationManager()

    /// Computed so it always reflects the latest `ClaudeConfigDirectory` setting.
    private var claudeHookInstallationManager: ClaudeHookInstallationManager {
        ClaudeHookInstallationManager()
    }

    @ObservationIgnored
    private let qoderHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qoder", isDirectory: true),
        hookSource: "qoder"
    )

    @ObservationIgnored
    private let qwenCodeHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwen", isDirectory: true),
        hookSource: "qwen"
    )

    @ObservationIgnored
    private let factoryHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".factory", isDirectory: true),
        hookSource: "factory"
    )

    @ObservationIgnored
    private let codebuddyHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codebuddy", isDirectory: true),
        hookSource: "codebuddy"
    )

    @ObservationIgnored
    private let openCodePluginInstallationManager = OpenCodePluginInstallationManager()

    @ObservationIgnored
    private let cursorHookInstallationManager = CursorHookInstallationManager()

    @ObservationIgnored
    private let geminiHookInstallationManager = GeminiHookInstallationManager()

    @ObservationIgnored
    private let antigravityHookInstallationManager = AntigravityHookInstallationManager()

    @ObservationIgnored
    private var antigravityMutationTask: Task<Void, Never>?

    var antigravityHookConfigURL: URL { antigravityHookInstallationManager.hooksURL }

    @ObservationIgnored
    private let kimiHookInstallationManager = KimiHookInstallationManager()

    @ObservationIgnored
    private let grokHookInstallationManager = GrokHookInstallationManager()

    @ObservationIgnored
    private let zcodeHookInstallationManager = ZCodeHookInstallationManager()
    private let hermesHookInstallationManager = HermesHookInstallationManager()
    private let piExtensionInstallationManager: PiExtensionInstallationManager

    @ObservationIgnored
    private let ohMyPiExtensionInstallationManager: PiExtensionInstallationManager

    /// Computed so it always reflects the latest `ClaudeConfigDirectory` setting.
    private var claudeStatusLineInstallationManager: ClaudeStatusLineInstallationManager {
        ClaudeStatusLineInstallationManager()
    }

    @ObservationIgnored
    private var claudeUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var codexUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var relativeTimestampFormatter: RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }

    // MARK: - Computed display properties

    var codexHooksInstalled: Bool {
        codexHookStatus?.managedHooksPresent == true
    }

    var claudeHooksInstalled: Bool {
        claudeHookStatus?.managedHooksPresent == true
    }

    var qoderHooksInstalled: Bool {
        qoderHookStatus?.managedHooksPresent == true
    }

    var qwenCodeHooksInstalled: Bool {
        qwenCodeHookStatus?.managedHooksPresent == true
    }

    var factoryHooksInstalled: Bool {
        factoryHookStatus?.managedHooksPresent == true
    }

    var codebuddyHooksInstalled: Bool {
        codebuddyHookStatus?.managedHooksPresent == true
    }

    var openCodePluginInstalled: Bool {
        openCodePluginStatus?.isInstalled == true
    }

    var cursorHooksInstalled: Bool {
        cursorHookStatus?.managedHooksPresent == true
    }

    var geminiHooksInstalled: Bool {
        geminiHookStatus?.managedHooksPresent == true
    }

    var antigravityHooksInstalled: Bool {
        antigravityHookStatus?.managedHooksPresent == true
    }

    var antigravityHasManagedDefinition: Bool {
        antigravityHookStatus?.hasManagedDefinition == true
    }

    var antigravityHookUpdateAvailable: Bool {
        antigravityHookStatus?.updateAvailable == true
    }

    var kimiHooksInstalled: Bool {
        kimiHookStatus?.managedHooksPresent == true
    }

    var grokHooksInstalled: Bool {
        grokHookStatus?.managedHooksPresent == true
    }

    var zcodeHooksInstalled: Bool {
        zcodeHookStatus?.managedHooksPresent == true
    }

    var hermesHooksInstalled: Bool {
        hermesHookStatus?.managedHooksPresent == true
    }

    var piExtensionInstalled: Bool {
        piExtensionStatus?.isInstalled == true
    }

    var ohMyPiExtensionInstalled: Bool {
        ohMyPiExtensionStatus?.isInstalled == true
    }

    var claudeUsageInstalled: Bool {
        claudeStatusLineStatus?.managedStatusLineInstalled == true
    }

    var claudeHookStatusTitle: String {
        if claudeHooksInstalled {
            return "Claude hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Claude hooks not installed"
    }

    var claudeHookStatusSummary: String {
        guard let status = claudeHookStatus else {
            return "Reading \(ClaudeConfigDirectory.resolved().appendingPathComponent("settings.json").path)."
        }

        if claudeHooksInstalled {
            if status.hasClaudeIslandHooks {
                return "managed hooks present · claude-island hooks also detected"
            }
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        if status.hasClaudeIslandHooks {
            return "claude-island hooks detected · managed hooks absent"
        }

        return "no managed Claude hooks"
    }

    var claudeUsageStatusTitle: String {
        guard let status = claudeStatusLineStatus else {
            return "Claude usage status unavailable"
        }

        if status.managedStatusLineInstalled {
            return "Claude usage bridge installed"
        }

        if status.managedStatusLineNeedsRepair {
            return "Claude usage bridge needs repair"
        }

        if status.hasConflictingStatusLine {
            return "Custom Claude status line detected"
        }

        return "Claude usage bridge not installed"
    }

    var claudeUsageStatusSummary: String {
        guard let status = claudeStatusLineStatus else {
            return "Reading \(ClaudeConfigDirectory.resolved().appendingPathComponent("settings.json").path)."
        }

        if status.managedStatusLineInstalled {
            if let summary = claudeUsageSummaryText {
                return "Caching rate limits from Claude Code · \(summary)"
            }
            return "Caching rate limits from Claude Code into \(status.cacheURL.path)."
        }

        if status.managedStatusLineNeedsRepair {
            return "Open Island detected a missing managed Claude status line script and will repair it automatically."
        }

        if status.hasConflictingStatusLine {
            return "Open Island will not overwrite an existing Claude status line automatically."
        }

        return "Install a managed Claude status line to cache 5h and 7d usage locally."
    }

    var claudeUsageSummaryText: String? {
        guard let snapshot = claudeUsageSnapshot else {
            return nil
        }

        var components: [String] = []
        if let fiveHour = snapshot.fiveHour {
            components.append("5h \(fiveHour.roundedUsedPercentage)%")
        }
        if let sevenDay = snapshot.sevenDay {
            components.append("7d \(sevenDay.roundedUsedPercentage)%")
        }
        if let cachedAt = snapshot.cachedAt {
            components.append("updated \(relativeTimestampFormatter.localizedString(for: cachedAt, relativeTo: .now))")
        }
        return components.isEmpty ? nil : components.joined(separator: " · ")
    }

    var codexUsageStatusTitle: String {
        if codexUsageSnapshot?.isEmpty == false {
            return "Codex rate limits detected"
        }

        return "Waiting for Codex rate limits"
    }

    var codexUsageStatusSummary: String {
        if let summary = codexUsageSummaryText {
            return "Reading the latest local rollout token_count snapshots · \(summary)"
        }

        return "Passively reading ~/.codex/sessions/**/rollout-*.jsonl and extracting token_count.rate_limits."
    }

    var codexUsageSummaryText: String? {
        guard let snapshot = codexUsageSnapshot else {
            return nil
        }

        var components = snapshot.windows.map { window in
            "\(window.label) \(window.roundedUsedPercentage)%"
        }

        if let planType = snapshot.planType {
            components.append("plan \(planType)")
        }

        if let capturedAt = snapshot.capturedAt {
            components.append("updated \(relativeTimestampFormatter.localizedString(for: capturedAt, relativeTo: .now))")
        }

        return components.isEmpty ? nil : components.joined(separator: " · ")
    }

    var openCodePluginStatusTitle: String {
        if openCodePluginInstalled {
            return "OpenCode plugin installed"
        }

        return "OpenCode plugin not installed"
    }

    var openCodePluginStatusSummary: String {
        guard let status = openCodePluginStatus else {
            return "Reading ~/.config/opencode state."
        }

        if status.isInstalled {
            if !status.pluginCurrent {
                return "managed plugin update available"
            }
            return "managed plugin present in \(status.pluginsDirectory.path)"
        }

        if status.pluginFilePresent && !status.pluginRegistered {
            return "plugin file present but not registered in config.json"
        }

        return "no managed OpenCode plugin"
    }

    var cursorHookStatusTitle: String {
        if cursorHooksInstalled {
            return "Cursor hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Cursor hooks not installed"
    }

    var cursorHookStatusSummary: String {
        guard cursorHookStatus != nil else {
            return "Reading ~/.cursor/hooks.json."
        }

        if cursorHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Cursor hooks"
    }

    var geminiHookStatusTitle: String {
        guard let status = geminiHookStatus else { return "Gemini hooks loading" }
        return status.managedHooksPresent ? "Gemini hooks installed" : "Gemini hooks not installed"
    }

    var geminiHookStatusSummary: String {
        guard let status = geminiHookStatus else {
            return "Reading ~/.gemini/settings.json."
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return status.managedHooksPresent ? "managed hooks present" : "no managed Gemini hooks"
    }

    var kimiHookStatusTitle: String {
        if kimiHooksInstalled {
            return "Kimi hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Kimi hooks not installed"
    }

    var kimiHookStatusSummary: String {
        guard kimiHookStatus != nil else {
            return "Reading ~/.kimi/config.toml."
        }

        if kimiHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Kimi hooks"
    }

    var grokHookStatusTitle: String {
        if grokHooksInstalled {
            return "Grok hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Grok hooks not installed"
    }

    var zcodeHookStatusTitle: String {
        if zcodeHooksInstalled {
            return "ZCode hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "ZCode hooks not installed"
    }

    var grokHookStatusSummary: String {
        guard grokHookStatus != nil else {
            return "Reading ~/.grok/hooks/open-island.json."
        }

        if grokHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Grok hooks"
    }

    var zcodeHookStatusSummary: String {
        guard zcodeHookStatus != nil else {
            return "Reading ~/.zcode/cli/config.json."
        }

        if zcodeHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed ZCode hooks"
    }

    var hermesHookStatusTitle: String {
        if hermesHooksInstalled {
            return "Hermes hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Hermes hooks not installed"
    }

    var hermesHookStatusSummary: String {
        guard hermesHookStatus != nil else {
            return "Reading ~/.hermes/config.yaml."
        }

        if hermesHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Hermes hooks"
    }

    var antigravityHookStatusTitle: String {
        if antigravityHooksInstalled {
            return "Antigravity hooks installed"
        }

        if antigravityHasManagedDefinition {
            return "Antigravity hooks need update"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Antigravity hooks not installed"
    }

    var antigravityHookStatusSummary: String {
        guard antigravityHookStatus != nil else {
            return "Reading ~/.gemini/config/hooks.json."
        }

        if antigravityHooksInstalled {
            return "managed hooks present"
        }

        if antigravityHasManagedDefinition {
            return "managed definition present (update or repair required)"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Antigravity hooks"
    }

    var codexHookStatusTitle: String {
        if codexHooksInstalled {
            return "Codex hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Codex hooks not installed"
    }

    var codexHookStatusSummary: String {
        guard let status = codexHookStatus else {
            return "Reading ~/.codex state."
        }

        if codexHooksInstalled {
            let featureText = status.featureFlagEnabled ? "feature on" : "feature off"
            return "\(featureText) · managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return status.featureFlagEnabled ? "feature on · no managed hooks" : "feature off · no managed hooks"
    }

    // MARK: - Claude config directory

    /// Updates the custom Claude config directory, cleans up old hooks if present, and refreshes status.
    func updateClaudeConfigDirectory(to newDirectory: URL?) {
        let oldDirectory = ClaudeConfigDirectory.resolved()
        let oldHadHooks = claudeHookStatus?.managedHooksPresent == true

        ClaudeConfigDirectory.customDirectory = newDirectory

        // Refresh status from the new directory
        refreshClaudeHookStatus()
        refreshClaudeUsageState()

        let newPath = ClaudeConfigDirectory.resolved().path
        if oldHadHooks {
            let oldPath = oldDirectory.path
            if oldPath != newPath {
                onStatusMessage?("Claude config directory changed to \(newPath). Hooks in \(oldPath) were not removed — uninstall them manually if no longer needed.")
            }
        } else {
            onStatusMessage?("Claude config directory set to \(newPath).")
        }
    }

    // MARK: - Auto-update hooks binary

    /// Overwrites the installed hooks binary if the app bundle ships a newer version.
    /// Call once at startup after hooksBinaryURL is set.
    func updateHooksBinaryIfNeeded() {
        guard let sourceURL = hooksBinaryURL else { return }

        enqueueAntigravityMutation(setBusy: false) { [weak self] in
            guard let self else { return }
            let manager = self.antigravityHookInstallationManager
            let (commonResult, antigravityResult) = await Task.detached(priority: .utility) {
                let common = Result { try ManagedHooksBinary.updateIfNeeded(from: sourceURL) }
                let antigravity = Result { try manager.updateIfNeeded(hooksBinaryURL: sourceURL) }
                return (common, antigravity)
            }.value

            switch commonResult {
            case .success(true):
                self.onStatusMessage?("Hooks binary updated to match the current app version.")
                self.refreshCodexHookStatus()
                self.refreshClaudeHookStatus()
                self.refreshCursorHookStatus()
                self.refreshAntigravityHookStatus()
            case .success(false):
                break
            case let .failure(error):
                self.onStatusMessage?("Failed to update hooks binary: \(error.localizedDescription)")
            }

            switch antigravityResult {
            case .success(true):
                self.refreshAntigravityHookStatus()
            case .success(false):
                break
            case let .failure(error):
                self.onStatusMessage?("Failed to update Antigravity hooks: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Health check & auto-repair

    var codexHealthReport: HookHealthReport?
    var claudeHealthReport: HookHealthReport?
    var openCodeHealthReport: HookHealthReport?

    /// Every report produced by the last check, in display order.
    var healthReports: [HookHealthReport] {
        [claudeHealthReport, codexHealthReport, openCodeHealthReport].compactMap(\.self)
    }


    /// Runs health checks for Claude, Codex and OpenCode hooks.
    func runHealthChecks() {
        Task { @MainActor [weak self] in
            guard let self else { return }

            let binaryURL = self.hooksBinaryURL
            let expectsClaude = self.expectsInstalledHooks(.claudeCode)
            let expectsCodex = self.expectsInstalledHooks(.codex)
            let (claudeReport, codexReport, openCodeReport) = await Task.detached(priority: .utility) {
                let claude = HookHealthCheck.checkClaude(
                    hooksBinaryURL: binaryURL,
                    expectsInstalledHooks: expectsClaude
                )
                let codex = HookHealthCheck.checkCodex(
                    hooksBinaryURL: binaryURL,
                    expectsInstalledHooks: expectsCodex
                )
                let openCode = HookHealthCheck.checkOpenCode()
                return (claude, codex, openCode)
            }.value

            self.claudeHealthReport = claudeReport
            self.codexHealthReport = codexReport
            self.openCodeHealthReport = openCodeReport

            if !claudeReport.isHealthy || !codexReport.isHealthy || !openCodeReport.isHealthy {
                let claudeIssueCount = claudeReport.errors.count
                let codexIssueCount = codexReport.errors.count
                let openCodeIssueCount = openCodeReport.errors.count
                self.onStatusMessage?("Hook health check: \(claudeIssueCount) Claude, \(codexIssueCount) Codex, \(openCodeIssueCount) OpenCode issue(s).")
            }
        }
    }

    /// Attempts to auto-repair repairable issues by re-installing hooks.
    /// Returns true if any repairs were attempted.
    @discardableResult
    func repairHooksIfNeeded() async -> Bool {
        var repaired = false

        // Re-run health checks first
        let binaryURL = hooksBinaryURL
        let expectsClaude = expectsInstalledHooks(.claudeCode)
        let expectsCodex = expectsInstalledHooks(.codex)
        let (claudeReport, codexReport, openCodeReport) = await Task.detached(priority: .utility) {
            let claude = HookHealthCheck.checkClaude(
                hooksBinaryURL: binaryURL,
                expectsInstalledHooks: expectsClaude
            )
            let codex = HookHealthCheck.checkCodex(
                hooksBinaryURL: binaryURL,
                expectsInstalledHooks: expectsCodex
            )
            let openCode = HookHealthCheck.checkOpenCode()
            return (claude, codex, openCode)
        }.value

        claudeHealthReport = claudeReport
        codexHealthReport = codexReport
        openCodeHealthReport = openCodeReport

        // Repair Claude hooks if there are repairable issues
        if !claudeReport.repairableIssues.isEmpty, hooksBinaryURL != nil {
            onStatusMessage?("Repairing Claude hooks: \(claudeReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installClaudeHooks()
            repaired = true
        }

        // Repair Codex hooks if there are repairable issues
        if !codexReport.repairableIssues.isEmpty, hooksBinaryURL != nil {
            onStatusMessage?("Repairing Codex hooks: \(codexReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installCodexHooks()
            repaired = true
        }

        // Repair OpenCode plugin if there are repairable issues
        if !openCodeReport.repairableIssues.isEmpty {
            onStatusMessage?("Repairing OpenCode plugin: \(openCodeReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installOpenCodePlugin()
            repaired = true
        }

        // Refresh health reports after repair
        if repaired {
            try? await Task.sleep(for: .milliseconds(500))
            let (updatedClaude, updatedCodex, updatedOpenCode) = await Task.detached(priority: .utility) {
                let claude = HookHealthCheck.checkClaude(
                    hooksBinaryURL: binaryURL,
                    expectsInstalledHooks: expectsClaude
                )
                let codex = HookHealthCheck.checkCodex(
                    hooksBinaryURL: binaryURL,
                    expectsInstalledHooks: expectsCodex
                )
                let openCode = HookHealthCheck.checkOpenCode()
                return (claude, codex, openCode)
            }.value
            claudeHealthReport = updatedClaude
            codexHealthReport = updatedCodex
            openCodeHealthReport = updatedOpenCode

            if updatedClaude.isHealthy && updatedCodex.isHealthy && updatedOpenCode.isHealthy {
                onStatusMessage?("Hook repair completed successfully.")
            } else {
                let remaining = updatedClaude.errors.count + updatedCodex.errors.count + updatedOpenCode.errors.count
                onStatusMessage?("Hook repair finished with \(remaining) remaining issue(s).")
            }
        }

        return repaired
    }

    // MARK: - Refresh

    func refreshCodexHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.codexHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.codexHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Codex hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshClaudeHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.claudeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.claudeHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Claude hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshCCForkHookStatuses() {
        refreshCCForkHookStatus(manager: qoderHookInstallationManager, name: "Qoder") { [weak self] in self?.qoderHookStatus = $0 }
        refreshCCForkHookStatus(manager: qwenCodeHookInstallationManager, name: "Qwen Code") { [weak self] in self?.qwenCodeHookStatus = $0 }
        refreshCCForkHookStatus(manager: factoryHookInstallationManager, name: "Factory") { [weak self] in self?.factoryHookStatus = $0 }
        refreshCCForkHookStatus(manager: codebuddyHookInstallationManager, name: "CodeBuddy") { [weak self] in self?.codebuddyHookStatus = $0 }
    }

    private func refreshCCForkHookStatus(
        manager: ClaudeHookInstallationManager,
        name: String,
        apply: @MainActor @escaping (ClaudeHookInstallationStatus) -> Void
    ) {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try manager.status(hooksBinaryURL: self.hooksBinaryURL)
                apply(status)
            } catch {
                self.onStatusMessage?("Failed to read \(name) hook status: \(error.localizedDescription)")
            }
        }
    }

    /// Awaitable versions of refresh for use in startup flow to avoid race conditions.
    func refreshAllHookStatusAndWait() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.claudeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.claudeHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Claude hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.codexHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.codexHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Codex hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.openCodePluginInstallationManager.status(
                        expectedPluginData: self.loadBundledOpenCodePlugin()
                    )
                    self.openCodePluginStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read OpenCode plugin status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let usageState = try self.readClaudeUsageState(repairManagedBridgeIfNeeded: true)
                    self.claudeStatusLineStatus = usageState.status
                    self.claudeUsageSnapshot = usageState.snapshot
                } catch {
                    self.onStatusMessage?("Failed to read Claude usage state: \(error.localizedDescription)")
                }
            }

            // CC fork agents
            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                for (manager, name, apply) in [
                    (self.qoderHookInstallationManager, "Qoder", { [weak self] (s: ClaudeHookInstallationStatus) in self?.qoderHookStatus = s }),
                    (self.qwenCodeHookInstallationManager, "Qwen Code", { [weak self] (s: ClaudeHookInstallationStatus) in self?.qwenCodeHookStatus = s }),
                    (self.factoryHookInstallationManager, "Factory", { [weak self] (s: ClaudeHookInstallationStatus) in self?.factoryHookStatus = s }),
                    (self.codebuddyHookInstallationManager, "CodeBuddy", { [weak self] (s: ClaudeHookInstallationStatus) in self?.codebuddyHookStatus = s }),
                ] {
                    do {
                        let status = try manager.status(hooksBinaryURL: self.hooksBinaryURL)
                        apply(status)
                    } catch {
                        self.onStatusMessage?("Failed to read \(name) hook status: \(error.localizedDescription)")
                    }
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.geminiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.geminiHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Gemini hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.antigravityHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.antigravityHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Antigravity hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.kimiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.kimiHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Kimi hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.grokHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.grokHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Grok hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.zcodeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.zcodeHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read ZCode hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.hermesHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.hermesHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Hermes hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                self.loadPiExtensionStatuses()
            }
        }
    }

    func refreshOpenCodePluginStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.openCodePluginInstallationManager.status(
                    expectedPluginData: self.loadBundledOpenCodePlugin()
                )
                self.openCodePluginStatus = status
            } catch {
                self.onStatusMessage?("Failed to read OpenCode plugin status: \(error.localizedDescription)")
            }
        }
    }

    func refreshCursorHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.cursorHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.cursorHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Cursor hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshAntigravityHookStatus() {
        Task { [weak self] in
            guard let self else { return }
            let manager = self.antigravityHookInstallationManager
            let binaryURL = self.hooksBinaryURL
            do {
                let status = try await Task.detached(priority: .utility) {
                    try manager.status(hooksBinaryURL: binaryURL)
                }.value
                self.antigravityHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Antigravity hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshGeminiHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.geminiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.geminiHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Gemini hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshKimiHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.kimiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.kimiHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Kimi hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshGrokHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.grokHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.grokHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Grok hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshZcodeHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.zcodeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.zcodeHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read ZCode hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshHermesHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.hermesHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.hermesHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Hermes hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshPiExtensionStatuses() {
        Task { [weak self] in
            guard let self else { return }
            self.loadPiExtensionStatuses()
        }
    }

    /// Reads Pi and Oh My Pi installation status independently so one
    /// corrupted manifest cannot block the other agent's status refresh.
    func loadPiExtensionStatuses() {
        do {
            piExtensionStatus = try piExtensionInstallationManager.status()
        } catch {
            onStatusMessage?(
                "Failed to read Pi extension status: \(error.localizedDescription)"
            )
        }

        do {
            ohMyPiExtensionStatus = try ohMyPiExtensionInstallationManager.status()
        } catch {
            onStatusMessage?(
                "Failed to read Oh My Pi extension status: \(error.localizedDescription)"
            )
        }
    }

    func refreshClaudeUsageState() {
        let manager = claudeStatusLineInstallationManager
        Task { [weak self] in
            guard let self else { return }

            do {
                let usageState = try await Task.detached(priority: .utility) {
                    var status = try manager.status()
                    var repairedManagedBridge = false
                    if status.managedStatusLineNeedsRepair {
                        status = try manager.install()
                        repairedManagedBridge = true
                    }
                    let snapshot = try ClaudeUsageLoader.load()
                    return (status: status, snapshot: snapshot, repairedManagedBridge: repairedManagedBridge)
                }.value
                self.claudeStatusLineStatus = usageState.status
                self.claudeUsageSnapshot = usageState.snapshot
                if usageState.repairedManagedBridge {
                    self.onStatusMessage?("Recovered the Claude usage bridge after repairing a missing managed script.")
                }
            } catch {
                self.onStatusMessage?("Failed to read Claude usage state: \(error.localizedDescription)")
            }
        }
    }

    func refreshCodexUsageState() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await Task.detached(priority: .utility) {
                    try CodexUsageLoader.load()
                }.value
                self.codexUsageSnapshot = snapshot
            } catch {
                self.onStatusMessage?("Failed to read Codex usage state: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Intent-aware helpers

    /// Reports whether the startup flow should auto-install hooks for the
    /// given agent.
    ///
    /// Post-onboarding, the only case that triggers auto-install is
    /// `.installed && !present` — i.e. the user asked for this hook in the
    /// past but it is currently missing (fresh machine, config wiped,
    /// upgraded binary path, etc). This is a repair, not a surprise
    /// install. `.untouched` and `.uninstalled` both return false;
    /// untouched agents are surfaced to the user via the first-run
    /// onboarding window and the empty-state banner instead.
    /// Whether the user has asked for this agent's hooks, so a config with none
    /// of ours in it is a fault worth reporting rather than the desired state.
    func expectsInstalledHooks(_ agent: AgentIdentifier) -> Bool {
        intentStore.intent(for: agent) == .installed
    }

    func shouldAutoInstall(_ agent: AgentIdentifier) -> Bool {
        guard intentStore.intent(for: agent) == .installed else {
            return false
        }

        switch agent {
        case .claudeCode: return !claudeHooksInstalled
        case .codex: return !codexHooksInstalled
        case .cursor: return !cursorHooksInstalled
        case .qoder: return !qoderHooksInstalled
        case .qwenCode: return !qwenCodeHooksInstalled
        case .factory: return !factoryHooksInstalled
        case .codebuddy: return !codebuddyHooksInstalled
        case .openCode: return openCodePluginStatus?.isCurrent != true
        case .gemini: return !geminiHooksInstalled
        case .antigravity: return !antigravityHasManagedDefinition
        case .kimi: return !kimiHooksInstalled
        case .grok: return !grokHooksInstalled
        case .zcode: return !zcodeHooksInstalled
        case .pi: return !(piExtensionStatus?.isCurrent ?? false)
        case .ohMyPi: return !(ohMyPiExtensionStatus?.isCurrent ?? false)
        case .hermes: return !hermesHooksInstalled
        case .claudeUsageBridge: return !claudeUsageInstalled
        }
    }

    // MARK: - Intent store migration

    /// Reconciles the persisted intent store with the hook status currently
    /// observed on disk. Must be called only after
    /// `refreshAllHookStatusAndWait()` has returned, otherwise every agent
    /// will be recorded as `.untouched` and legacy users will have their
    /// installed hooks silently forgotten.
    func migrateIntentStoreIfNeeded() {
        intentStore.migrateFromLegacyStateIfNeeded { [self] agent in
            switch agent {
            case .claudeCode: return claudeHooksInstalled
            case .codex: return codexHooksInstalled
            case .cursor: return cursorHooksInstalled
            case .qoder: return qoderHooksInstalled
            case .qwenCode: return qwenCodeHooksInstalled
            case .factory: return factoryHooksInstalled
            case .codebuddy: return codebuddyHooksInstalled
            case .openCode: return openCodePluginInstalled
            case .gemini: return geminiHooksInstalled
            case .antigravity: return antigravityHooksInstalled
            case .kimi: return kimiHooksInstalled
            case .grok: return grokHooksInstalled
            case .zcode: return zcodeHooksInstalled
            case .pi: return piExtensionInstalled
            case .ohMyPi: return ohMyPiExtensionInstalled
            case .hermes: return hermesHooksInstalled
            case .claudeUsageBridge: return claudeUsageInstalled
            }
        }
    }

    // MARK: - Install / uninstall

    func installCodexHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateCodexHooks(userMessage: "Installing Codex hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallCodexHooks() {
        updateCodexHooks(userMessage: "Removing Codex hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installClaudeHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateClaudeHooks(userMessage: "Installing Claude hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallClaudeHooks() {
        updateClaudeHooks(userMessage: "Removing Claude hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installQoderHooks() {
        updateCCForkHooks(manager: qoderHookInstallationManager, name: "Qoder", agent: .qoder, isBusySetter: { [weak self] in self?.isQoderHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qoderHookStatus = $0 }, install: true)
    }

    func uninstallQoderHooks() {
        updateCCForkHooks(manager: qoderHookInstallationManager, name: "Qoder", agent: .qoder, isBusySetter: { [weak self] in self?.isQoderHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qoderHookStatus = $0 }, install: false)
    }

    func installQwenCodeHooks() {
        updateCCForkHooks(manager: qwenCodeHookInstallationManager, name: "Qwen Code", agent: .qwenCode, isBusySetter: { [weak self] in self?.isQwenCodeHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qwenCodeHookStatus = $0 }, install: true)
    }

    func uninstallQwenCodeHooks() {
        updateCCForkHooks(manager: qwenCodeHookInstallationManager, name: "Qwen Code", agent: .qwenCode, isBusySetter: { [weak self] in self?.isQwenCodeHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qwenCodeHookStatus = $0 }, install: false)
    }

    func installFactoryHooks() {
        updateCCForkHooks(manager: factoryHookInstallationManager, name: "Factory", agent: .factory, isBusySetter: { [weak self] in self?.isFactoryHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.factoryHookStatus = $0 }, install: true)
    }

    func uninstallFactoryHooks() {
        updateCCForkHooks(manager: factoryHookInstallationManager, name: "Factory", agent: .factory, isBusySetter: { [weak self] in self?.isFactoryHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.factoryHookStatus = $0 }, install: false)
    }

    func installCodebuddyHooks() {
        updateCCForkHooks(manager: codebuddyHookInstallationManager, name: "CodeBuddy", agent: .codebuddy, isBusySetter: { [weak self] in self?.isCodebuddyHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.codebuddyHookStatus = $0 }, install: true)
    }

    func uninstallCodebuddyHooks() {
        updateCCForkHooks(manager: codebuddyHookInstallationManager, name: "CodeBuddy", agent: .codebuddy, isBusySetter: { [weak self] in self?.isCodebuddyHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.codebuddyHookStatus = $0 }, install: false)
    }

    private func updateCCForkHooks(
        manager: ClaudeHookInstallationManager,
        name: String,
        agent: AgentIdentifier,
        isBusySetter: @MainActor @escaping (Bool) -> Void,
        statusSetter: @MainActor @escaping (ClaudeHookInstallationStatus) -> Void,
        install: Bool
    ) {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        isBusySetter(true)
        onStatusMessage?(install ? "Installing \(name) hooks." : "Removing \(name) hooks.")

        Task { [weak self] in
            guard let self else { return }

            defer { isBusySetter(false) }

            do {
                let status = install
                    ? try manager.install(hooksBinaryURL: hooksBinaryURL)
                    : try manager.uninstall()
                statusSetter(status)
                self.intentStore.setIntent(install ? .installed : .uninstalled, for: agent)
                if status.managedHooksPresent {
                    self.onStatusMessage?("\(name) hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("\(name) hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("\(name) hook update failed: \(error.localizedDescription)")
            }
        }
    }

    func installOpenCodePlugin() {
        guard let pluginData = loadBundledOpenCodePlugin() else {
            onStatusMessage?("Could not find the bundled OpenCode plugin resource.")
            return
        }

        isOpenCodeSetupBusy = true
        onStatusMessage?("Installing OpenCode plugin.")

        Task { [weak self] in
            guard let self else { return }

            defer { self.isOpenCodeSetupBusy = false }

            do {
                let status = try self.openCodePluginInstallationManager.install(pluginSourceData: pluginData)
                self.openCodePluginStatus = status
                self.intentStore.setIntent(.installed, for: .openCode)
                if status.isInstalled {
                    self.onStatusMessage?("OpenCode plugin is installed. Restart OpenCode to activate.")
                } else {
                    self.onStatusMessage?("OpenCode plugin installation incomplete.")
                }
            } catch {
                self.onStatusMessage?("OpenCode plugin install failed: \(error.localizedDescription)")
            }
        }
    }

    func uninstallOpenCodePlugin() {
        isOpenCodeSetupBusy = true
        onStatusMessage?("Removing OpenCode plugin.")

        Task { [weak self] in
            guard let self else { return }

            defer { self.isOpenCodeSetupBusy = false }

            do {
                let status = try self.openCodePluginInstallationManager.uninstall()
                self.openCodePluginStatus = status
                self.intentStore.setIntent(.uninstalled, for: .openCode)
                self.onStatusMessage?("OpenCode plugin removed.")
            } catch {
                self.onStatusMessage?("OpenCode plugin removal failed: \(error.localizedDescription)")
            }
        }
    }

    func installCursorHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateCursorHooks(userMessage: "Installing Cursor hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallCursorHooks() {
        updateCursorHooks(userMessage: "Removing Cursor hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installGeminiHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateGeminiHooks(userMessage: "Installing Gemini hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallGeminiHooks() {
        updateGeminiHooks(userMessage: "Removing Gemini hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installKimiHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateKimiHooks(userMessage: "Installing Kimi hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallKimiHooks() {
        updateKimiHooks(userMessage: "Removing Kimi hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installGrokHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateGrokHooks(userMessage: "Installing Grok hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallGrokHooks() {
        updateGrokHooks(userMessage: "Removing Grok hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installZcodeHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateZcodeHooks(userMessage: "Installing ZCode hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallZcodeHooks() {
        updateZcodeHooks(userMessage: "Removing ZCode hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installAntigravityHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateAntigravityHooks(userMessage: "Installing Antigravity hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallAntigravityHooks() {
        updateAntigravityHooks(userMessage: "Removing Antigravity hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installHermesHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateHermesHooks(userMessage: "Installing Hermes hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallHermesHooks() {
        updateHermesHooks(userMessage: "Removing Hermes hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installPiExtension() {
        updatePiExtension(
            manager: piExtensionInstallationManager,
            agent: .pi,
            name: "Pi",
            status: \.piExtensionStatus,
            busy: \.isPiSetupBusy,
            install: true
        )
    }

    func uninstallPiExtension() {
        updatePiExtension(
            manager: piExtensionInstallationManager,
            agent: .pi,
            name: "Pi",
            status: \.piExtensionStatus,
            busy: \.isPiSetupBusy,
            install: false
        )
    }

    func installOhMyPiExtension() {
        updatePiExtension(
            manager: ohMyPiExtensionInstallationManager,
            agent: .ohMyPi,
            name: "Oh My Pi",
            status: \.ohMyPiExtensionStatus,
            busy: \.isOhMyPiSetupBusy,
            install: true
        )
    }

    func uninstallOhMyPiExtension() {
        updatePiExtension(
            manager: ohMyPiExtensionInstallationManager,
            agent: .ohMyPi,
            name: "Oh My Pi",
            status: \.ohMyPiExtensionStatus,
            busy: \.isOhMyPiSetupBusy,
            install: false
        )
    }

    private func updatePiExtension(
        manager: PiExtensionInstallationManager,
        agent: AgentIdentifier,
        name: String,
        status: ReferenceWritableKeyPath<HookInstallationCoordinator, PiExtensionInstallationStatus?>,
        busy: ReferenceWritableKeyPath<HookInstallationCoordinator, Bool>,
        install: Bool
    ) {
        let sourceData: Data?
        if install {
            sourceData = loadBundledPiExtension()
            guard sourceData != nil else {
                onStatusMessage?("Could not find the bundled Pi extension resource.")
                return
            }
        } else {
            sourceData = nil
        }

        self[keyPath: busy] = true
        onStatusMessage?(install ? "Installing \(name) extension." : "Removing \(name) extension.")
        Task { [weak self] in
            guard let self else { return }
            defer { self[keyPath: busy] = false }
            do {
                let updated = if let sourceData {
                    try manager.install(extensionSourceData: sourceData)
                } else {
                    try manager.uninstall()
                }
                self[keyPath: status] = updated
                self.intentStore.setIntent(install ? .installed : .uninstalled, for: agent)
                self.onStatusMessage?(
                    updated.isInstalled
                        ? "\(name) extension is installed. Restart \(name) or run /reload to activate."
                        : "\(name) extension removed."
                )
            } catch {
                self.onStatusMessage?("\(name) extension update failed: \(error.localizedDescription)")
            }
        }
    }

    func installClaudeUsageBridge() {
        updateClaudeUsageBridge(userMessage: "Installing Claude usage bridge.", intent: .installed) { manager in
            do {
                return try manager.install()
            } catch ClaudeStatusLineInstallationError.existingStatusLineConflict {
                // User already has a custom statusLine (e.g. claude-hud). Install as a
                // wrapper so their script keeps running and we still get rate_limits.
                return try manager.installAsWrapper()
            }
        }
    }

    func uninstallClaudeUsageBridge() {
        updateClaudeUsageBridge(userMessage: "Removing Claude usage bridge.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    // MARK: - Monitoring

    func startClaudeUsageMonitoringIfNeeded() {
        guard claudeUsageMonitorTask == nil else { return }

        claudeUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                if self.claudeUsageInstalled || ProcessMonitoringCoordinator.isClaudeDesktopAppRunning() {
                    self.refreshClaudeUsageState()
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func startCodexUsageMonitoringIfNeeded() {
        guard codexUsageMonitorTask == nil else { return }

        codexUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                self.refreshCodexUsageState()
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }

    // MARK: - Internal: readClaudeUsageState

    nonisolated func readClaudeUsageState(
        repairManagedBridgeIfNeeded: Bool
    ) throws -> (
        status: ClaudeStatusLineInstallationStatus,
        snapshot: ClaudeUsageSnapshot?,
        repairedManagedBridge: Bool
    ) {
        let manager = ClaudeStatusLineInstallationManager()
        var status = try manager.status()
        var repairedManagedBridge = false

        if repairManagedBridgeIfNeeded && status.managedStatusLineNeedsRepair {
            status = try manager.install()
            repairedManagedBridge = true
        }

        let snapshot = try ClaudeUsageLoader.load()
        return (status, snapshot, repairedManagedBridge)
    }

    // MARK: - Private helpers

    private func updateCodexHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (CodexHookInstallationManager) throws -> CodexHookInstallationStatus
    ) {
        isCodexSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isCodexSetupBusy = false }

            do {
                let status = try operation(self.codexHookInstallationManager)
                self.codexHookStatus = status
                self.intentStore.setIntent(intent, for: .codex)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Codex hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Codex hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Codex hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateClaudeHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (ClaudeHookInstallationManager) throws -> ClaudeHookInstallationStatus
    ) {
        isClaudeHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isClaudeHookSetupBusy = false }

            do {
                let status = try operation(self.claudeHookInstallationManager)
                self.claudeHookStatus = status
                self.intentStore.setIntent(intent, for: .claudeCode)
                if status.managedHooksPresent {
                    self.onStatusMessage?(status.hasClaudeIslandHooks
                        ? "Claude hooks are installed. claude-island hooks are also still present."
                        : "Claude hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Claude hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Claude hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateCursorHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (CursorHookInstallationManager) throws -> CursorHookInstallationStatus
    ) {
        isCursorHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isCursorHookSetupBusy = false }

            do {
                let status = try operation(self.cursorHookInstallationManager)
                self.cursorHookStatus = status
                self.intentStore.setIntent(intent, for: .cursor)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Cursor hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Cursor hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Cursor hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateGeminiHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (GeminiHookInstallationManager) throws -> GeminiHookInstallationStatus
    ) {
        isGeminiHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isGeminiHookSetupBusy = false }

            do {
                let status = try operation(self.geminiHookInstallationManager)
                self.geminiHookStatus = status
                self.intentStore.setIntent(intent, for: .gemini)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Gemini hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Gemini hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Gemini hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateKimiHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (KimiHookInstallationManager) throws -> KimiHookInstallationStatus
    ) {
        isKimiHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isKimiHookSetupBusy = false }

            do {
                let status = try operation(self.kimiHookInstallationManager)
                self.kimiHookStatus = status
                self.intentStore.setIntent(intent, for: .kimi)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Kimi hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Kimi hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Kimi hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateGrokHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (GrokHookInstallationManager) throws -> GrokHookInstallationStatus
    ) {
        isGrokHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isGrokHookSetupBusy = false }

            do {
                let status = try operation(self.grokHookInstallationManager)
                self.grokHookStatus = status
                self.intentStore.setIntent(intent, for: .grok)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Grok hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Grok hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Grok hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateZcodeHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (ZCodeHookInstallationManager) throws -> ZCodeHookInstallationStatus
    ) {
        isZcodeHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isZcodeHookSetupBusy = false }

            do {
                let status = try operation(self.zcodeHookInstallationManager)
                self.zcodeHookStatus = status
                self.intentStore.setIntent(intent, for: .zcode)
                if status.managedHooksPresent {
                    self.onStatusMessage?("ZCode hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("ZCode hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("ZCode hook update failed: \(error.localizedDescription)")
            }
        }
    }

    /// Serializes all writes to `~/.gemini/config/hooks.json` (both startup
    /// auto-refresh and manual Install/Uninstall actions) so concurrent mutations
    /// cannot race and trigger spurious `configurationChanged` failures.
    private func enqueueAntigravityMutation(
        setBusy: Bool,
        operation: @escaping @MainActor () async -> Void
    ) {
        let previous = antigravityMutationTask
        if setBusy {
            isAntigravityHookSetupBusy = true
        }
        antigravityMutationTask = Task { @MainActor [weak self] in
            await previous?.value
            defer {
                if setBusy {
                    self?.isAntigravityHookSetupBusy = false
                }
            }
            await operation()
        }
    }

    private func updateAntigravityHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping @Sendable (AntigravityHookInstallationManager) throws -> AntigravityHookInstallationStatus
    ) {
        guard !isAntigravityHookSetupBusy else { return }
        onStatusMessage?(userMessage)

        enqueueAntigravityMutation(setBusy: true) { [weak self] in
            guard let self else { return }
            let manager = self.antigravityHookInstallationManager
            do {
                let status = try await Task.detached(priority: .utility) {
                    try operation(manager)
                }.value
                self.antigravityHookStatus = status
                self.intentStore.setIntent(intent, for: .antigravity)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Antigravity hooks are installed and ready.")
                } else if status.hasManagedDefinition {
                    self.onStatusMessage?("Antigravity hooks were updated, but the helper binary is missing or outdated.")
                } else {
                    self.onStatusMessage?("Antigravity hooks are not installed.")
                }
            } catch {
                // Keep any write/verification failure visible rather than reporting success.
                self.onStatusMessage?("Antigravity hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateHermesHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (HermesHookInstallationManager) throws -> HermesHookInstallationStatus
    ) {
        isHermesHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isHermesHookSetupBusy = false }

            do {
                let status = try operation(self.hermesHookInstallationManager)
                self.hermesHookStatus = status
                self.intentStore.setIntent(intent, for: .hermes)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Hermes hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Hermes hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Hermes hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateClaudeUsageBridge(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (ClaudeStatusLineInstallationManager) throws -> ClaudeStatusLineInstallationStatus
    ) {
        isClaudeUsageSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isClaudeUsageSetupBusy = false }

            do {
                let status = try operation(self.claudeStatusLineInstallationManager)
                self.claudeStatusLineStatus = status
                self.claudeUsageSnapshot = try ClaudeUsageLoader.load()
                self.intentStore.setIntent(intent, for: .claudeUsageBridge)
                if status.managedStatusLineInstalled {
                    if status.managedStatusLineIsWrapper {
                        self.onStatusMessage?("Claude usage bridge installed in wrapper mode — your existing statusLine is preserved. Start a Claude Code turn to refresh cached rate limits.")
                    } else {
                        self.onStatusMessage?("Claude usage bridge is installed. Start a Claude Code turn to refresh cached rate limits.")
                    }
                } else {
                    self.onStatusMessage?("Claude usage bridge is not installed.")
                }
            } catch {
                self.onStatusMessage?("Claude usage bridge update failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadBundledOpenCodePlugin() -> Data? {
        // Use appResources which searches both Contents/Resources/ and .app root
        if let url = Bundle.appResources.url(forResource: "open-island-opencode", withExtension: "js") {
            return try? Data(contentsOf: url)
        }

        // Fallback: Bundle.main for Xcode builds
        if let url = Bundle.main.url(forResource: "open-island-opencode", withExtension: "js") {
            return try? Data(contentsOf: url)
        }

        return nil
    }

    private func loadBundledPiExtension() -> Data? {
        if let url = Bundle.appResources.url(forResource: "open-island-pi", withExtension: "ts") {
            return try? Data(contentsOf: url)
        }
        if let url = Bundle.main.url(forResource: "open-island-pi", withExtension: "ts") {
            return try? Data(contentsOf: url)
        }
        return nil
    }
}
