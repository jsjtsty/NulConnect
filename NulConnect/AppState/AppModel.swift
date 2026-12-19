import AppKit
import Combine
import Foundation
import SwiftUI

/// SSO callback URLs can carry a one-time login ticket/token in their query
/// string, so logs must strip it and keep only scheme/host/path.
private func loggableURL(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return "<unparseable>"
    }
    components.query = nil
    components.fragment = nil
    return components.string ?? "<unparseable>"
}

@MainActor
final class AppModel: ObservableObject {
    @Published var profile: NulConnectProfile {
        didSet {
            scheduleProfilePersistence()
            if oldValue.verboseLoggingEnabled != profile.verboseLoggingEnabled {
                applyLoggingPreference()
            }
            if oldValue.deferBackgroundLogin && !profile.deferBackgroundLogin {
                if case .presenting = loginState, webLoginController?.mode == .silent {
                    presentWebLogin()
                } else {
                    presentDeferredWebLoginIfNeeded()
                }
            }
        }
    }

    @Published private(set) var connectionState: NulConnectConnectionState
    @Published private(set) var proxyState: NulConnectProxyRuntimeState = .stopped
    @Published private(set) var systemProxyState: NulConnectSystemProxyRuntimeState = .disabled
    @Published private(set) var tunnelState: NulConnectTunnelRuntimeState = .stopped
    @Published private(set) var loginState: NulConnectLoginState = .idle
    @Published private(set) var availableLoginMethods: [ATRAuthMethod] = []
    @Published var webLoginSession: NulConnectWebLoginSession?
    /// The web sign-in in progress, silent or shown in the login window.
    @Published private(set) var webLoginController: NulConnectWebLoginController?
    /// Changes whenever the login window should be shown.
    @Published private(set) var webLoginWindowRequest: UUID?
    @Published private(set) var sessionSummary: NulConnectSessionSummary?
    @Published private(set) var resourceSnapshot: ATRResourceSnapshot?
    @Published private(set) var bannerMessage: String?
    @Published private(set) var lastPersistenceErrorMessage: String?
    @Published private(set) var helperActivityState: NulConnectHelperActivityState = .idle
    @Published private(set) var helperVersionText: String = NulConnectLocalization.text("Not installed")
    @Published private(set) var bundledHelperVersionText: String = NulConnectLocalization.text("Loading")
    @Published private(set) var isLoggingOut = false
    @Published private(set) var isLaunchAtLoginEnabled = NulConnectLoginItem.isEnabled

    let trafficStore = NulConnectTrafficStore()

    private let authEngine = NulConnectAuthEngine()
    private let profileStore: ProfileStore
    private let sessionVault: SessionVault
    private let resourceStore: ResourceSnapshotStore
    private let systemProxyManager: NulConnectSystemProxyManager?
    private let tunnelManager: NulConnectTunnelManager?
    private let helperClient = NulConnectHelperClient()
    private var profilePersistenceTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var proxyService: NulConnectProxyService?
    private var tunnelProxyService: NulConnectProxyService?
    private var proxyTask: Task<Void, Never>?
    private var tunnelTask: Task<Void, Never>?
    private var tunnelHealthTask: Task<Void, Never>?
    private var trafficSamplingTask: Task<Void, Never>?
    private var pendingConnectionMode: NulConnectRouteMode?
    private var isRecoveringTunnelSession = false
    private let networkMonitor = NulConnectNetworkMonitor()
    private let notifier = NulConnectNotifier()
    private var launchTask: Task<Void, Never>?
    /// A sign-in that needs the user came up while they were working in
    /// another app; show it when NulConnect is activated (e.g. by clicking
    /// the notification).
    private var webLoginPresentationDeferred = false
    private var lastUserActionAt: Date?
    private var activationObserver: NSObjectProtocol?
    private static let hasCompletedWebLoginKey = "NulConnectHasCompletedWebLogin"
    private var networkChangeTask: Task<Void, Never>?
    /// The user asked for VPN mode and has not stopped it. Cleared by an
    /// explicit stop, sign-out, termination or an expired sign-in.
    private var tunnelShouldStayConnected = false
    /// VPN mode connected at least once since the user started it, so a
    /// later failure is a dropped connection (reconnect automatically) rather
    /// than a configuration problem (report it).
    private var tunnelHasConnected = false
    private var tunnelNetworkFingerprint: String?
    private var tunnelNetworkLostAt: Date?
    private var tunnelReconnectTask: Task<Void, Never>?
    private var tunnelReconnectAttempt = 0
    private var helperVersionsLoaded = false
    private var storedSessionMaterial: ATRSessionMaterial?
    private var suppressProfilePersistence = false
    private var isStatisticsVisible = false
    private var isMenuBarVisible = false
    private var isMainWindowVisible = false
    private var trafficCounterOffset: NulConnectTrafficCounters = .zero
    private var previousTrafficSample: (counters: NulConnectTrafficCounters, instant: ContinuousClock.Instant)?

    private var trafficStatistics: NulConnectTrafficStatistics {
        get { trafficStore.statistics }
        set { trafficStore.update(newValue) }
    }

    init(
        profileStore: ProfileStore,
        sessionVault: SessionVault,
        resourceStore: ResourceSnapshotStore,
        profile: NulConnectProfile,
        connectionState: NulConnectConnectionState = NulConnectConnectionState(
            phase: .disconnected,
            message: nil,
            updatedAt: .now
        ),
        sessionSummary: NulConnectSessionSummary? = nil,
        resourceSnapshot: ATRResourceSnapshot? = nil,
        bannerMessage: String? = nil,
        storedSessionMaterial: ATRSessionMaterial? = nil
    ) {
        self.profileStore = profileStore
        self.sessionVault = sessionVault
        self.resourceStore = resourceStore
        self.profile = profile
        NulConnectLog.setEnabled(profile.verboseLoggingEnabled)
        self.connectionState = connectionState
        self.proxyState = .stopped
        self.systemProxyState = .disabled
        self.sessionSummary = sessionSummary
        self.resourceSnapshot = resourceSnapshot
        self.bannerMessage = bannerMessage
        self.storedSessionMaterial = storedSessionMaterial
        self.systemProxyManager = try? NulConnectSystemProxyManager()
        self.tunnelManager = try? NulConnectTunnelManager()
        networkMonitor.start { [weak self] event in
            self?.handleNetworkEvent(event)
        }
        launchTask = Task { [weak self] in
            await self?.performLaunchTasks()
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.presentDeferredWebLoginIfNeeded()
            }
        }
    }

    // MARK: - Launch

    private func performLaunchTasks() async {
        await syncHelperLogging()
        await recoverPrivilegedStateAfterUnexpectedExit()
        guard runtimeProfile.autoConnectOnLaunch,
              storedSessionMaterial != nil,
              connectionState.phase == .disconnected || connectionState.phase == .failed,
              !isProxyRunning, !isProxyBusy, !isTunnelRunning, !isTunnelBusy else { return }
        NulConnectDiagnostics.log("[NulConnect][Launch] auto-connect mode=\(effectiveRouteMode.rawValue)")
        switch effectiveRouteMode {
        case .proxy:
            startProxyMode()
        case .tun:
            startTunnelMode()
        }
    }

    /// Nothing of this app instance is running yet, so any system proxy or
    /// TUN session the helper still holds was left by a previous app process
    /// that crashed or was killed. A system proxy pointing at a dead local
    /// port would break all browsing, so restore both.
    private func recoverPrivilegedStateAfterUnexpectedExit() async {
        guard helperClient.isInstalled(), helperClient.isRunning() else { return }
        // Another running copy (e.g. a debug build next to the installed
        // app) owns whatever the helper holds; it is not a leftover.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let otherInstances = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ownPID }
        guard otherInstances.isEmpty else {
            NulConnectDiagnostics.log("[NulConnect][Launch] another instance is running; skipping recovery")
            return
        }
        guard let status = try? await helperClient.status() else { return }
        let tunStatus = (status["tun"] as? [String: Any])?["status"] as? String
        let proxySnapshotExists = status["system_proxy_snapshot_exists"] as? Bool ?? false
        let tunActive = ["starting", "running", "stopping"].contains(tunStatus ?? "")
        guard proxySnapshotExists || tunActive else { return }
        NulConnectDiagnostics.log("[NulConnect][Launch] recovering stale state tun=\(tunStatus ?? "nil") systemProxy=\(proxySnapshotExists)")
        do {
            try await helperClient.cleanup()
            bannerMessage = NulConnectLocalization.text("Restored network settings left by the previous session")
        } catch {
            NulConnectDiagnostics.log("[NulConnect][Launch] recovery failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Preferences

    private func applyLoggingPreference() {
        NulConnectLog.setEnabled(profile.verboseLoggingEnabled)
        Task { await syncHelperLogging() }
    }

    /// Passes the logging preference to the privileged helper. Older helpers
    /// do not know the command, which is fine: they simply keep logging off.
    private func syncHelperLogging() async {
        guard helperClient.isInstalled(), helperClient.isRunning() else { return }
        try? await helperClient.setLogging(enabled: NulConnectLog.isEnabled)
    }

    func openLogFolder() {
        let directory = NulConnectLog.directoryURL
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    func configurePortal(_ address: NulConnectPortalAddress) {
        replaceProfile { profile in
            profile.serverHost = address.host
            if let port = address.port {
                profile.serverPort = port
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try NulConnectLoginItem.setEnabled(enabled)
            if enabled && NulConnectLoginItem.requiresApproval {
                bannerMessage = NulConnectLocalization.text("Allow NulConnect in System Settings › General › Login Items")
                NulConnectLoginItem.openSystemSettings()
            }
        } catch {
            bannerMessage = NulConnectLocalization.format("Could not change the login item: %1$@", [String(describing: error.localizedDescription)])
        }
        isLaunchAtLoginEnabled = NulConnectLoginItem.isEnabled
    }

    func setSystemProxyMode(_ mode: NulConnectSystemProxyMode) {
        guard mode != profile.systemProxyMode else { return }
        replaceProfile { $0.systemProxyMode = mode }
        // Re-apply right away when the system proxy is active.
        if case .enabled(let endpoint) = systemProxyState {
            Task {
                await enableSystemProxy(endpoint: endpoint)
            }
        }
    }

    /// `export` line for shells; `socks5h` makes curl & co. resolve names
    /// through the proxy, which intranet names need.
    var terminalProxyCommand: String? {
        guard let endpoint = commandProxyEndpoint else { return nil }
        let http = "http://\(endpoint)"
        return "export http_proxy=\(http) https_proxy=\(http) all_proxy=socks5h://\(endpoint)"
    }

    /// SSH option that tunnels through the local SOCKS5 proxy; the host name
    /// is resolved by the proxy.
    var sshProxyCommand: String? {
        guard let endpoint = commandProxyEndpoint else { return nil }
        return "-o ProxyCommand='nc -X 5 -x \(endpoint) %h %p'"
    }

    private var commandProxyEndpoint: String? {
        if case .running(let endpoint) = proxyState {
            return endpoint.displayString
        }
        guard isLocalProxyPortValid else { return nil }
        return "127.0.0.1:\(runtimeProfile.localProxyPort)"
    }

    private func notify(_ title: String, _ body: String, identifier: String) {
        guard runtimeProfile.notificationsEnabled else { return }
        notifier.post(title: title, body: body, identifier: identifier)
    }

    static func bootstrap() -> AppModel {
        do {
            let profileStore = try ProfileStore()
            let sessionVault = try SessionVault()
            let resourceStore = try ResourceSnapshotStore()
            let profile = try profileStore.load()
            let sessionMaterial = try sessionVault.load()
            let sessionSummary = try sessionVault.loadSummary() ?? sessionMaterial.map { NulConnectSessionSummary(material: $0) }
            if sessionSummary == nil, let sessionMaterial {
                try sessionVault.save(sessionMaterial)
            }
            let resourceSnapshot = try resourceStore.load()
            return AppModel(
                profileStore: profileStore,
                sessionVault: sessionVault,
                resourceStore: resourceStore,
                profile: profile,
                sessionSummary: sessionSummary,
                resourceSnapshot: resourceSnapshot,
                storedSessionMaterial: sessionMaterial
            )
        } catch {
            do {
                let fallbackRoot = FileManager.default.temporaryDirectory.appendingPathComponent("NulConnect", isDirectory: true)
                let profileStore = try ProfileStore(baseDirectory: fallbackRoot)
                let sessionVault = try SessionVault(baseDirectory: fallbackRoot)
                let resourceStore = try ResourceSnapshotStore(baseDirectory: fallbackRoot)
                let profile = (try? profileStore.load()) ?? .default
                let sessionMaterial = try? sessionVault.load()
                let sessionSummary = (try? sessionVault.loadSummary()) ?? sessionMaterial.map { NulConnectSessionSummary(material: $0) }
                let resourceSnapshot = try? resourceStore.load()
                return AppModel(
                    profileStore: profileStore,
                    sessionVault: sessionVault,
                    resourceStore: resourceStore,
                    profile: profile,
                    sessionSummary: sessionSummary,
                    resourceSnapshot: resourceSnapshot,
                    bannerMessage: NulConnectLocalization.format("Fell back to temporary storage: %1$@", [String(describing: error.localizedDescription)]),
                    storedSessionMaterial: sessionMaterial
                )
            } catch {
                fatalError("Unable to bootstrap app model: \(error)")
            }
        }
    }

    var effectiveSystemProxyEnabled: Bool {
        guard isHelperInstalled else {
            return false
        }
        if case .enabled = systemProxyState {
            return true
        }
        return runtimeProfile.useSystemProxy
    }

    var effectiveRouteMode: NulConnectRouteMode {
        isHelperInstalled ? runtimeProfile.routeMode : .proxy
    }

    var routePresentationModeTitle: String {
        switch effectiveRouteMode {
        case .tun:
            return NulConnectRouteMode.tun.title
        case .proxy:
            return effectiveSystemProxyEnabled ? NulConnectLocalization.text("System Proxy") : NulConnectRouteMode.proxy.title
        }
    }

    var isTunnelFeatureAvailable: Bool {
        tunnelManager != nil
    }

    var isHelperInstalled: Bool {
        helperClient.isInstalled()
    }

    var isHelperActivityBusy: Bool {
        helperActivityState.isBusy
    }

    func refreshHelperVersion(force: Bool = false) {
        guard force || !helperVersionsLoaded else { return }
        helperVersionsLoaded = true
        helperVersionText = isHelperInstalled ? NulConnectLocalization.text("Loading") : NulConnectLocalization.text("Not installed")
        bundledHelperVersionText = NulConnectLocalization.text("Loading")
        Task {
            async let installed = helperClient.installedVersionString()
            async let bundled = helperClient.bundledVersionString()
            helperVersionText = await installed ?? (isHelperInstalled ? NulConnectLocalization.text("Unknown") : NulConnectLocalization.text("Not installed"))
            bundledHelperVersionText = await bundled ?? NulConnectLocalization.text("Unknown")
        }
    }

    var tunnelUnavailableMessage: String {
        NulConnectLocalization.text("VPN mode requires an available privileged component.")
    }

    var isProxyRunning: Bool {
        if case .running = proxyState {
            return true
        }
        return false
    }

    var isProxyBusy: Bool {
        switch proxyState {
        case .starting, .stopping:
            return true
        default:
            return false
        }
    }

    var isLocalProxyPortValid: Bool {
        profile.localProxyPort > 0
    }

    var isVPNConnectedOrConnecting: Bool {
        switch connectionState.phase {
        case .connecting, .connected, .disconnecting:
            return true
        case .disconnected, .failed:
            return false
        }
    }

    var isSystemProxyEnabled: Bool {
        if case .enabled = systemProxyState {
            return true
        }
        return false
    }

    var isSystemProxyBusy: Bool {
        switch systemProxyState {
        case .enabling, .disabling:
            return true
        default:
            return false
        }
    }

    var canChangeSystemProxyPreference: Bool {
        effectiveRouteMode == .proxy && isHelperInstalled && !isProxyBusy && !isTunnelRunning && !isTunnelBusy
    }

    var effectiveSystemProxyPreference: Bool {
        isHelperInstalled ? runtimeProfile.useSystemProxy : false
    }

    var effectiveRouteModePreference: NulConnectRouteMode {
        isHelperInstalled ? runtimeProfile.routeMode : .proxy
    }

    var canUseTunnelMode: Bool {
        isHelperInstalled && tunnelManager != nil
    }

    var isTunnelRunning: Bool {
        switch tunnelState {
        case .running, .reconnecting:
            // While reconnecting, the connection is still "on" from the
            // user's point of view and Disconnect must cancel it.
            return true
        default:
            return false
        }
    }

    var isTunnelBusy: Bool {
        switch tunnelState {
        case .starting, .stopping:
            return true
        default:
            return false
        }
    }

    var requiresNetworkCleanupForTermination: Bool {
        isProxyRunning ||
            isProxyBusy ||
            isSystemProxyEnabled ||
            isSystemProxyBusy ||
            isTunnelRunning ||
            isTunnelBusy ||
            tunnelProxyService != nil
    }

    var menuBarSystemImage: String {
        switch connectionState.phase {
        case .connected:
            return "checkmark.shield.fill"
        case .connecting, .disconnecting:
            return "arrow.triangle.2.circlepath"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .disconnected:
            return "shield"
        }
    }

    var isLoginConfigurationReady: Bool {
        let host = profile.serverHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !host.isEmpty && host != "localhost" && host != "127.0.0.1"
    }

    var isReadyForProxyMode: Bool {
        storedSessionMaterial != nil
    }

    var isReadyForTunnelMode: Bool {
        storedSessionMaterial != nil
    }

    var needsLoginForProxy: Bool {
        !isReadyForProxyMode
    }

    var needsLoginForTunnel: Bool {
        !isReadyForTunnelMode
    }

    var clientConfiguration: ATRClientConfiguration {
        let runtimeProfile = self.runtimeProfile
        return ATRClientConfiguration(
            serverHost: runtimeProfile.serverHost,
            serverPort: runtimeProfile.serverPort,
            userAgent: runtimeProfile.userAgent,
            connectTimeout: runtimeProfile.connectTimeoutMillis,
            ioTimeout: runtimeProfile.ioTimeoutMillis,
            nodeProbeTimeout: runtimeProfile.nodeProbeTimeoutMillis,
            allowInsecureTLS: runtimeProfile.allowInsecureTLS
        )
    }

    var authConfiguration: ATRAuthConfiguration {
        let runtimeProfile = self.runtimeProfile
        return ATRAuthConfiguration(
            serverHost: runtimeProfile.serverHost,
            serverPort: runtimeProfile.serverPort,
            userAgent: runtimeProfile.userAgent,
            clientType: runtimeProfile.clientType,
            platform: runtimeProfile.platform,
            loginDomain: runtimeProfile.loginDomain,
            preferredAuthType: runtimeProfile.preferredAuthType,
            ioTimeout: runtimeProfile.ioTimeoutMillis,
            allowInsecureTLS: runtimeProfile.allowInsecureTLS
        )
    }

    func reloadPersistedState() {
        do {
            suppressProfilePersistence = true
            profile = try profileStore.load()
            suppressProfilePersistence = false
            let sessionMaterial = try sessionVault.load()
            sessionSummary = try sessionVault.loadSummary() ?? sessionMaterial.map { NulConnectSessionSummary(material: $0) }
            resourceSnapshot = try resourceStore.load()
            storedSessionMaterial = sessionMaterial
            bannerMessage = NulConnectLocalization.text("Local configuration reloaded")
            lastPersistenceErrorMessage = nil
        } catch {
            suppressProfilePersistence = false
            bannerMessage = NulConnectLocalization.format("Could not reload configuration: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func saveProfileNow() {
        profilePersistenceTask?.cancel()
        do {
            try profileStore.save(profile)
            lastPersistenceErrorMessage = nil
            bannerMessage = NulConnectLocalization.text("Settings saved")
        } catch {
            lastPersistenceErrorMessage = error.localizedDescription
            bannerMessage = NulConnectLocalization.format("Could not save: %1$@", [String(describing: error.localizedDescription)])
        }
    }

    func resetProfileToDefaults() {
        suppressProfilePersistence = true
        profile = .default
        suppressProfilePersistence = false
        saveProfileNow()
    }

    func saveSessionMaterial(_ material: ATRSessionMaterial) {
        do {
            try sessionVault.save(material)
            sessionSummary = NulConnectSessionSummary(material: material)
            storedSessionMaterial = material
            bannerMessage = NulConnectLocalization.text("Session saved")
        } catch {
            bannerMessage = NulConnectLocalization.format("Could not save session: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func clearSessionMaterial() {
        do {
            try sessionVault.clear()
            sessionSummary = nil
            storedSessionMaterial = nil
            bannerMessage = NulConnectLocalization.text("Session cleared")
        } catch {
            bannerMessage = NulConnectLocalization.format("Could not clear session: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func logout() {
        guard !isLoggingOut else { return }
        isLoggingOut = true
        bannerMessage = NulConnectLocalization.text("Signing out")
        pendingConnectionMode = nil
        Task { [weak self] in
            guard let self else { return }
            await self.prepareForApplicationTermination()
            await self.authEngine.reset()
            await NulConnectWebDataStore.clearLoginData()
            // The SSO cookies are gone; a silent attempt could only time out.
            self.hasCompletedWebLogin = false
            do {
                try self.sessionVault.clear()
                try self.resourceStore.delete()
                self.storedSessionMaterial = nil
                self.sessionSummary = nil
                self.resourceSnapshot = nil
                self.availableLoginMethods = []
                self.discardWebLoginController()
                self.webLoginSession = nil
                self.loginState = .idle
                self.lastPersistenceErrorMessage = nil
                self.bannerMessage = NulConnectLocalization.text("Signed out")
            } catch {
                self.bannerMessage = NulConnectLocalization.format("Could not sign out: %1$@", [String(describing: error.localizedDescription)])
                self.lastPersistenceErrorMessage = error.localizedDescription
            }
            self.isLoggingOut = false
        }
    }

    func setStatisticsVisible(_ visible: Bool) {
        isStatisticsVisible = visible
        updateTrafficSamplingState()
    }

    func setMenuBarVisible(_ visible: Bool) {
        isMenuBarVisible = visible
        updateTrafficSamplingState()
    }

    /// The main window shows live duration and speed while connected.
    func setMainWindowVisible(_ visible: Bool) {
        isMainWindowVisible = visible
        updateTrafficSamplingState()
    }

    /// Error shown under the status title: why the connection failed, or
    /// why the system proxy could not be changed. Nothing otherwise.
    var statusError: String? {
        if connectionState.phase == .failed,
           let message = connectionState.message, !message.isEmpty {
            return message
        }
        if case .failed(let message) = systemProxyState, !message.isEmpty {
            return message
        }
        return nil
    }

    /// Switches between proxy and VPN mode while disconnected.
    func setRouteMode(_ mode: NulConnectRouteMode) {
        guard isHelperInstalled else {
            replaceProfile { profile in
                profile.routeMode = .proxy
                profile.useSystemProxy = false
            }
            return
        }
        guard !isVPNConnectedOrConnecting, mode != profile.routeMode else { return }
        replaceProfile { profile in
            profile.routeMode = (mode == .tun && !canUseTunnelMode) ? .proxy : mode
            profile.useSystemProxy = false
        }
    }

    /// Whether the main window may offer the proxy/VPN switch right now.
    var canSwitchRouteMode: Bool {
        isHelperInstalled && isTunnelFeatureAvailable
            && !isProxyRunning && !isProxyBusy && !isTunnelRunning && !isTunnelBusy
    }

    private func updateTrafficSamplingState() {
        if isTrafficMonitoringRequested {
            startTrafficSampling()
        } else {
            stopTrafficSampling()
            previousTrafficSample = nil
            trafficStatistics.uploadBytesPerSecond = 0
            trafficStatistics.downloadBytesPerSecond = 0
        }
    }

    func saveResourceSnapshot(_ snapshot: ATRResourceSnapshot) {
        do {
            try resourceStore.save(snapshot)
            resourceSnapshot = snapshot
            bannerMessage = NulConnectLocalization.text("Resource snapshot saved")
        } catch {
            bannerMessage = NulConnectLocalization.format("Could not save resource snapshot: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func clearResourceSnapshot() {
        do {
            try resourceStore.delete()
            resourceSnapshot = nil
            bannerMessage = NulConnectLocalization.text("Resource snapshot cleared")
        } catch {
            bannerMessage = NulConnectLocalization.format("Could not clear resource snapshot: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func uninstallHelper() {
        guard !isVPNConnectedOrConnecting else {
            bannerMessage = NulConnectLocalization.text("Cannot uninstall the privileged component while VPN is connecting or connected")
            return
        }
        bannerMessage = NulConnectLocalization.text("Uninstalling privileged component")
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.stopAllNetworkModes()
            do {
                try self.helperClient.uninstall()
                await MainActor.run {
                    self.bannerMessage = NulConnectLocalization.text("Privileged component uninstalled")
                    self.lastPersistenceErrorMessage = nil
                    self.refreshHelperVersion(force: true)
                }
            } catch {
                await MainActor.run {
                    self.bannerMessage = NulConnectLocalization.format("Could not uninstall privileged component: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func reportHelperActivity(_ state: NulConnectHelperActivityState) {
        helperActivityState = state
        if let message = state.message {
            bannerMessage = message
        }
    }

    func ensureHelperInstalledOrUpToDate(reason: String) async throws {
        guard !isVPNConnectedOrConnecting else {
            bannerMessage = NulConnectLocalization.text("Cannot install or update the privileged component while VPN is connecting or connected")
            throw NulConnectHelperClientError.commandFailed(NulConnectLocalization.text("Cannot install or update the privileged component while VPN is connecting or connected"))
        }
        await MainActor.run {
            self.reportHelperActivity(.checking)
            self.bannerMessage = NulConnectLocalization.text("Checking privileged component")
            self.lastPersistenceErrorMessage = nil
        }

        let needsInstallOrUpgrade = try await helperClient.requiresInstallOrUpgrade()
        guard needsInstallOrUpgrade else {
            await MainActor.run {
                self.reportHelperActivity(.succeeded(message: NulConnectLocalization.text("Privileged component is up to date")))
                self.refreshHelperVersion(force: true)
            }
            return
        }

        do {
            await MainActor.run {
                self.reportHelperActivity(.installing(message: reason))
            }
            try await helperClient.ensureInstalledOrUpToDate(reporter: { [weak self] state in
                self?.helperActivityState = state
                if let message = state.message {
                    self?.bannerMessage = message
                }
            })
            await MainActor.run {
                self.reportHelperActivity(.waitingForStart(message: NulConnectLocalization.text("Privileged component installed; waiting for the service to start")))
            }
            await MainActor.run {
                self.reportHelperActivity(.succeeded(message: NulConnectLocalization.text("Privileged component is ready")))
                self.refreshHelperVersion(force: true)
            }
        } catch {
            await MainActor.run {
                self.reportHelperActivity(.failed(message: error.localizedDescription))
                self.bannerMessage = NulConnectLocalization.format("Could not install privileged component: %1$@", [String(describing: error.localizedDescription)])
                self.lastPersistenceErrorMessage = error.localizedDescription
            }
            throw error
        }
    }

    func replaceProfile(_ update: (inout NulConnectProfile) -> Void) {
        var copy = profile
        update(&copy)
        profile = copy
    }

    func setSystemProxyEnabled(_ enabled: Bool) {
        guard isHelperInstalled else {
            replaceProfile { profile in
                profile.useSystemProxy = false
            }
            systemProxyState = .disabled
            bannerMessage = NulConnectLocalization.text("Install the helper on the Privileged Component tab first")
            return
        }
        replaceProfile { profile in
            profile.useSystemProxy = enabled
        }

        guard case .running(let endpoint) = proxyState else {
            bannerMessage = enabled ? NulConnectLocalization.text("System proxy will turn on automatically when the proxy starts") : NulConnectLocalization.text("System proxy preference is off")
            return
        }

        if enabled {
            Task {
                await enableSystemProxy(endpoint: endpoint)
            }
        } else {
            Task {
                await disableSystemProxy()
            }
        }
    }

    func currentSessionMaterial() -> ATRSessionMaterial? {
        storedSessionMaterial
    }

    private func preferredWebLoginMethod(in methods: [ATRAuthMethod]) -> ATRAuthMethod? {
        guard !methods.isEmpty else {
            return nil
        }

        if let preferredAuthType = profile.preferredAuthType {
            if !profile.loginDomain.isEmpty, let method = methods.first(where: { $0.loginDomain == profile.loginDomain && $0.authType == preferredAuthType }) {
                return method
            }
            if let method = methods.first(where: { $0.authType == preferredAuthType }) {
                return method
            }
        }

        if !profile.loginDomain.isEmpty, let method = methods.first(where: { $0.loginDomain == profile.loginDomain }) {
            return method
        }

        return methods.first
    }

    private func normalizeLoginSelectionDefaults(using methods: [ATRAuthMethod]) {
        guard !methods.isEmpty else {
            return
        }

        let suggestedMethod = preferredWebLoginMethod(in: methods) ?? methods[0]
        let validLoginDomains = Set(methods.map(\.loginDomain))
        let validAuthTypes = Set(methods.map(\.authType))
        let needsLoginDomainUpdate = profile.loginDomain.isEmpty || !validLoginDomains.contains(profile.loginDomain)
        let needsPreferredAuthUpdate = profile.preferredAuthType == nil || !validAuthTypes.contains(profile.preferredAuthType ?? "")

        guard needsLoginDomainUpdate || needsPreferredAuthUpdate else {
            return
        }

        replaceProfile { profile in
            if needsLoginDomainUpdate {
                profile.loginDomain = suggestedMethod.loginDomain
            }
            if needsPreferredAuthUpdate {
                profile.preferredAuthType = suggestedMethod.authType
            }
        }
    }

    private func capturePolicy(for method: ATRAuthMethod) -> NulConnectWebLoginCapturePolicy? {
        NulConnectWebLoginCapturePolicy.make(
            authType: method.authType,
            baseHost: profile.serverHost,
            loginURL: method.loginURL
        )
    }

    private func refreshResourceSnapshotAfterLogin(session material: ATRSessionMaterial) async -> ATRResourceSnapshot? {
        do {
            let resourceBytes = try await authEngine.fetchClientResource()
            print("[NulConnect][Login] fetched client resource bytes=\(resourceBytes.count)")
            let client = try ATRClient(configuration: clientConfiguration)
            try client.setSession(material)
            try client.setResource(resourceBytes, serviceHost: profile.serverHost)
            let snapshot = try client.resourceSnapshot()
            print("[NulConnect][Login] resource snapshot refreshed: bytes=\(snapshot.resourceBytes.count) ip=\(snapshot.ipResources.count) domain=\(snapshot.domainResources.count) dns=\(snapshot.dnsResources.count) nodes=\(snapshot.nodeGroups.count)")
            return snapshot
        } catch {
            await MainActor.run {
                self.lastPersistenceErrorMessage = error.localizedDescription
            }
            print("[NulConnect][Login] resource snapshot refresh failed: \(error)")
            return nil
        }
    }

    private func refreshStoredSessionAndResourceForProxy() async throws -> (ATRSessionMaterial, ATRResourceSnapshot) {
        guard let storedSessionMaterial else {
            throw NulConnectProxyServiceError.missingSession
        }

        print("[NulConnect][Login] resume stored session start user='\(storedSessionMaterial.username)' deviceIDBytes=\(storedSessionMaterial.deviceID.utf8.count)")
        do {
            let refreshedMaterial = try await authEngine.resumeSession(storedSessionMaterial, configuration: authConfiguration)
            try sessionVault.save(refreshedMaterial)
            self.storedSessionMaterial = refreshedMaterial
            self.sessionSummary = NulConnectSessionSummary(material: refreshedMaterial)
            print("[NulConnect][Login] resume stored session success user='\(refreshedMaterial.username)' sidBytes=\(refreshedMaterial.sid.utf8.count) cookies=\(refreshedMaterial.cookies.count)")

            let resourceBytes = try await authEngine.fetchClientResource()
            print("[NulConnect][Login] refreshed client resource before proxy bytes=\(resourceBytes.count)")
            let client = try ATRClient(configuration: clientConfiguration)
            try client.setSession(refreshedMaterial)
            try client.setResource(resourceBytes, serviceHost: profile.serverHost)
            let snapshot = try client.resourceSnapshot()
            try resourceStore.save(snapshot)
            self.resourceSnapshot = snapshot
            print("[NulConnect][Login] refreshed resource before proxy: bytes=\(snapshot.resourceBytes.count) ip=\(snapshot.ipResources.count) domain=\(snapshot.domainResources.count) dns=\(snapshot.dnsResources.count) nodes=\(snapshot.nodeGroups.count)")
            return (refreshedMaterial, snapshot)
        } catch {
            if Self.isStoredSessionInvalidError(error) {
                await invalidateStoredSession(message: NulConnectLocalization.text("Sign-in session expired. Please sign in again."), error: error)
                throw NulConnectProxyServiceError.sessionExpired(NulConnectLocalization.text("Sign-in session expired. Please sign in again."))
            }
            throw error
        }
    }

    var proxyEndpointText: String {
        switch proxyState {
        case .running(let endpoint):
            return endpoint.displayString
        default:
            guard isLocalProxyPortValid else {
                return NulConnectLocalization.text("Local proxy port is invalid")
            }
            return "127.0.0.1:\(runtimeProfile.localProxyPort)"
        }
    }

    var loginStateText: String {
        loginState.title
    }

    var loginStateDetailText: String? {
        loginState.detail
    }

    var webLoginMethods: [ATRAuthMethod] {
        availableLoginMethods.filter { capturePolicy(for: $0) != nil }
    }

    func refreshLoginMethods() {
        guard isLoginConfigurationReady else {
            loginState = .idle
            availableLoginMethods = []
            bannerMessage = NulConnectLocalization.text("Enter and save the server address first")
            print("[NulConnect][Login] skip refresh: invalid server host='\(profile.serverHost)' port=\(profile.serverPort) loginDomain='\(profile.loginDomain)'")
            return
        }

        loginTask?.cancel()
        loginState = .loadingMethods
        bannerMessage = NulConnectLocalization.text("Loading sign-in methods")
        let runtimeProfile = self.runtimeProfile
        print("[NulConnect][Login] refresh methods start: serverHost='\(runtimeProfile.serverHost)' port=\(runtimeProfile.serverPort) loginDomain='\(runtimeProfile.loginDomain)' preferredAuthType='\(runtimeProfile.preferredAuthType ?? "")' clientType='\(runtimeProfile.clientType)' platform='\(runtimeProfile.platform)' allowInsecureTLS=\(runtimeProfile.allowInsecureTLS)")

        let configuration = authConfiguration
        loginTask = Task { [authEngine] in
            do {
                let methods = try await authEngine.loadMethods(configuration: configuration)
                await MainActor.run {
                    self.normalizeLoginSelectionDefaults(using: methods)
                    let supportedCount = methods.filter { self.capturePolicy(for: $0) != nil }.count
                    self.availableLoginMethods = methods
                    self.loginState = supportedCount > 0 ? .ready(methodCount: supportedCount) : .failed(message: NulConnectLoginError.noWebLoginMethods.localizedDescription)
                    self.bannerMessage = methods.isEmpty ? NulConnectLocalization.text("No sign-in methods found") : NulConnectLocalization.text("Sign-in methods refreshed")
                    self.lastPersistenceErrorMessage = nil
                    print("[NulConnect][Login] refresh methods success: total=\(methods.count) supported=\(supportedCount)")
                    for method in methods {
                        print("[NulConnect][Login] method: loginDomain='\(method.loginDomain)' authType='\(method.authType)' authName='\(method.authName)' loginURL='\(method.loginURL)'")
                    }
                }
            } catch {
                await MainActor.run {
                    self.loginState = .failed(message: error.localizedDescription)
                    self.bannerMessage = NulConnectLocalization.format("Could not load sign-in methods: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                    print("[NulConnect][Login] refresh methods failed: \(error)")
                }
            }
        }
    }

    /// Records that the user just asked for a connection, so a sign-in that
    /// follows is shown right away instead of waiting in the background.
    func noteUserInitiatedAction() {
        lastUserActionAt = Date()
    }

    /// SSO cookies from an earlier successful sign-in on this Mac usually let
    /// the portal skip the login form.
    private var hasCompletedWebLogin: Bool {
        get { UserDefaults.standard.bool(forKey: Self.hasCompletedWebLoginKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.hasCompletedWebLoginKey) }
    }

    /// - Parameter allowSilent: allow an SSO attempt without a window when
    ///   background sign-in deferral is enabled and the user has signed in before.
    func startWebLogin(using method: ATRAuthMethod? = nil, allowSilent: Bool = false) {
        guard isLoginConfigurationReady else {
            loginState = .failed(message: NulConnectLocalization.text("Enter the server address in Settings first"))
            bannerMessage = NulConnectLocalization.text("Enter and save the server address first")
            return
        }

        loginTask?.cancel()
        loginState = .loadingMethods
        bannerMessage = NulConnectLocalization.text("Preparing web sign-in")

        let configuration = authConfiguration
        loginTask = Task { [authEngine] in
            do {
                let methods = try await authEngine.loadMethods(configuration: configuration)
                let supportedMethods = methods.filter { self.capturePolicy(for: $0) != nil }
                let targetMethod = method ?? self.preferredWebLoginMethod(in: supportedMethods)
                guard let targetMethod else {
                    await MainActor.run {
                        self.availableLoginMethods = methods
                        self.loginState = .failed(message: NulConnectLoginError.noWebLoginMethods.localizedDescription)
                        self.bannerMessage = NulConnectLoginError.noWebLoginMethods.localizedDescription
                        self.lastPersistenceErrorMessage = NulConnectLoginError.noWebLoginMethods.localizedDescription
                    }
                    return
                }

                let deviceID = try self.sessionVault.loadOrCreateDeviceID()
                let session = try await authEngine.resolveWebLoginSession(for: targetMethod, deviceID: deviceID)
                await MainActor.run {
                    self.availableLoginMethods = methods
                    self.lastPersistenceErrorMessage = nil
                    self.beginWebLogin(session: session, allowSilent: allowSilent && self.hasCompletedWebLogin)
                }
            } catch {
                await MainActor.run {
                    self.loginState = .failed(message: error.localizedDescription)
                    self.bannerMessage = NulConnectLocalization.format("Could not open sign-in: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                }
            }
        }
    }

    func beginWebLogin(session: NulConnectWebLoginSession, allowSilent: Bool) {
        let silent = allowSilent && profile.deferBackgroundLogin
        print("[NulConnect][Login] open web session title='\(session.title)' silent=\(silent) startURL='\(loggableURL(session.startURL))'")
        discardWebLoginController()
        loginState = .presenting(methodName: session.title)
        let controller = NulConnectWebLoginController(session: session, mode: silent ? .silent : .interactive)
        controller.onCaptured = { [weak self] url in
            self?.completeWebLogin(with: url)
        }
        controller.onNeedsInteraction = { [weak self] _ in
            self?.presentWebLogin()
        }
        webLoginSession = session
        webLoginController = controller
        controller.start()
        if silent {
            bannerMessage = NulConnectLocalization.text("Restoring sign-in session")
        } else {
            presentWebLogin()
        }
    }

    /// Shows the login window, unless the sign-in was triggered in the
    /// background (e.g. an automatic reconnect) while the user works in
    /// another app: then notify instead of stealing focus.
    private func presentWebLogin() {
        guard let controller = webLoginController else { return }
        controller.becomeInteractive()
        let userIsWaiting = NSApp.isActive
            || lastUserActionAt.map { Date().timeIntervalSince($0) < 60 } == true
        if userIsWaiting || !profile.notificationsEnabled || !profile.deferBackgroundLogin {
            webLoginPresentationDeferred = false
            bannerMessage = NulConnectLocalization.format("Opened %1$@", [String(describing: controller.session.title)])
            webLoginWindowRequest = UUID()
        } else {
            webLoginPresentationDeferred = true
            bannerMessage = NulConnectLocalization.text("Sign in again to reconnect")
            notify("NulConnect", NulConnectLocalization.text("Sign in again to reconnect"), identifier: "session")
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func presentDeferredWebLoginIfNeeded() {
        guard webLoginPresentationDeferred, webLoginController != nil else { return }
        webLoginPresentationDeferred = false
        notifier.clear(identifier: "session")
        webLoginWindowRequest = UUID()
    }

    private func discardWebLoginController() {
        webLoginController?.stop()
        webLoginController = nil
        webLoginPresentationDeferred = false
    }

    func cancelWebLogin() {
        loginTask?.cancel()
        loginTask = nil
        discardWebLoginController()
        webLoginSession = nil
        pendingConnectionMode = nil
        if case .succeeded = loginState {
            return
        }
        loginState = .idle
        bannerMessage = NulConnectLocalization.text("Sign-in cancelled")
    }

    private func requestWebLogin(toContinue mode: NulConnectRouteMode) {
        pendingConnectionMode = mode
        startWebLogin(allowSilent: true)
    }

    private func continuePendingConnectionAfterLogin() {
        guard let mode = pendingConnectionMode else { return }
        pendingConnectionMode = nil
        switch mode {
        case .proxy:
            startProxyMode()
        case .tun:
            startTunnelMode()
        }
    }

    func completeWebLogin(with callbackURL: URL) {
        guard let session = webLoginSession else {
            bannerMessage = NulConnectLocalization.text("Sign-in session does not exist")
            return
        }

        loginState = .finalizing
        bannerMessage = NulConnectLocalization.text("Completing sign-in")
        print("[NulConnect][Login] complete web login callbackURL='\(loggableURL(callbackURL))' methodAuthType='\(session.method.authType)' loginDomain='\(session.method.loginDomain)'")

        loginTask?.cancel()
        loginTask = Task { [authEngine] in
            do {
                let challenge = try await authEngine.completeWebLogin(callbackURL: callbackURL, method: session.method)
                switch challenge {
                case .done(let material):
                    await MainActor.run {
                        self.saveSessionMaterial(material)
                        self.hasCompletedWebLogin = true
                        self.loginState = .succeeded(message: NulConnectLocalization.text("Session saved"))
                        self.discardWebLoginController()
                        self.webLoginSession = nil
                        if !self.isProxyRunning {
                            self.connectionState = NulConnectConnectionState(
                                phase: .disconnected,
                                message: NulConnectLocalization.text("Signed in. You can start the proxy."),
                                updatedAt: .now
                            )
                        }
                        self.bannerMessage = NulConnectLocalization.text("Signed in")
                    }

                    if let snapshot = await refreshResourceSnapshotAfterLogin(session: material) {
                        await MainActor.run {
                            self.saveResourceSnapshot(snapshot)
                        }
                    }
                    await MainActor.run {
                        self.continuePendingConnectionAfterLogin()
                    }
                case .callbackURL(let url, let kind):
                    await MainActor.run {
                        self.discardSilentWebLogin()
                        self.loginState = .failed(message: NulConnectLocalization.format("Callback requires further handling: %1$@", [String(describing: kind)]))
                        self.bannerMessage = NulConnectLocalization.format("Sign-in requires another redirect: %1$@", [String(describing: url)])
                        self.lastPersistenceErrorMessage = nil
                        let loggedURL = URL(string: url).map(loggableURL) ?? "<unparseable>"
                        print("[NulConnect][Login] complete web login returned callback kind=\(kind) url='\(loggedURL)'")
                    }
                case .captcha:
                    await MainActor.run {
                        self.discardSilentWebLogin()
                        self.loginState = .failed(message: NulConnectLocalization.text("Sign-in requires a CAPTCHA, which is not supported yet"))
                        self.bannerMessage = NulConnectLocalization.text("Sign-in returned a CAPTCHA challenge")
                        print("[NulConnect][Login] complete web login returned captcha challenge")
                    }
                case .smsCode:
                    await MainActor.run {
                        self.discardSilentWebLogin()
                        self.loginState = .failed(message: NulConnectLocalization.text("Sign-in requires SMS verification, which is not supported yet"))
                        self.bannerMessage = NulConnectLocalization.text("Sign-in returned an SMS verification challenge")
                        print("[NulConnect][Login] complete web login returned sms challenge")
                    }
                }
            } catch {
                await MainActor.run {
                    self.discardSilentWebLogin()
                    self.loginState = .failed(message: error.localizedDescription)
                    self.bannerMessage = NulConnectLocalization.format("Could not complete sign-in: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                    print("[NulConnect][Login] complete web login failed: \(error)")
                }
            }
        }
    }

    /// A silent attempt whose callback could not be completed has nothing
    /// to show (the page stopped at the callback); drop it so the next
    /// connect starts over.
    private func discardSilentWebLogin() {
        guard webLoginController?.mode == .silent else { return }
        discardWebLoginController()
        webLoginSession = nil
        pendingConnectionMode = nil
    }

    private func enableSystemProxy(endpoint: NulConnectProxyEndpoint) async {
        guard let systemProxyManager else {
            systemProxyState = .failed(message: NulConnectLocalization.text("System proxy manager is unavailable"))
            bannerMessage = NulConnectLocalization.text("System proxy manager is unavailable")
            return
        }

        guard isHelperInstalled else {
            systemProxyState = .disabled
            replaceProfile { profile in
                profile.useSystemProxy = false
            }
            bannerMessage = NulConnectLocalization.text("Install the helper on the Privileged Component tab first")
            return
        }

        systemProxyState = .enabling
        do {
            let pacURL: String? = runtimeProfile.systemProxyMode == .pac
                ? "http://\(endpoint.displayString)/proxy.pac?token=\(runtimeProfile.pacToken)"
                : nil
            let serviceCount = try await systemProxyManager.enable(
                endpoint: endpoint,
                serverHost: runtimeProfile.serverHost,
                pacURL: pacURL,
                helperActivityReporter: { [weak self] state in
                    self?.helperActivityState = state
                    if let message = state.message {
                        self?.bannerMessage = message
                    }
                }
            )
            systemProxyState = .enabled(endpoint: endpoint)
            bannerMessage = NulConnectLocalization.format("System proxy enabled for %1$@ network services", [String(describing: serviceCount)])
            lastPersistenceErrorMessage = nil
        } catch {
            systemProxyState = .failed(message: error.localizedDescription)
            bannerMessage = NulConnectLocalization.format("Could not enable system proxy: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    private func disableSystemProxy() async {
        guard let systemProxyManager else {
            systemProxyState = .disabled
            return
        }

        switch systemProxyState {
        case .enabled, .enabling, .failed:
            systemProxyState = .disabling
        case .disabled, .disabling:
            return
        }

        do {
            try await systemProxyManager.restore()
            systemProxyState = .disabled
            bannerMessage = NulConnectLocalization.text("System proxy disabled")
            lastPersistenceErrorMessage = nil
        } catch {
            systemProxyState = .failed(message: error.localizedDescription)
            bannerMessage = NulConnectLocalization.format("Could not disable system proxy: %1$@", [String(describing: error.localizedDescription)])
            lastPersistenceErrorMessage = error.localizedDescription
        }
    }

    func startProxyMode() {
        guard effectiveRouteMode == .proxy else {
            bannerMessage = NulConnectLocalization.text("Proxy mode is not selected")
            return
        }
        guard isLocalProxyPortValid else {
            bannerMessage = NulConnectLocalization.text("Set a valid local proxy port (1–65535) first")
            return
        }
        guard !isTunnelRunning && !isTunnelBusy else {
            bannerMessage = NulConnectLocalization.text("Stop VPN mode first")
            return
        }
        guard storedSessionMaterial != nil else {
            requestWebLogin(toContinue: .proxy)
            return
        }
        guard proxyService == nil else {
            bannerMessage = NulConnectLocalization.text("Proxy is already running")
            return
        }

        proxyState = .starting
        connectionState = NulConnectConnectionState(
            phase: .connecting,
            message: NulConnectLocalization.text("Starting local proxy"),
            updatedAt: .now
        )

        let profile = runtimeProfile
        proxyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (session, resource) = try await self.refreshStoredSessionAndResourceForProxy()
                let service = try await NulConnectProxyService(
                    profile: profile,
                    session: session,
                    resource: resource,
                    listenPort: profile.localProxyPort,
                    pacToken: profile.pacToken
                )
                service.onSessionInvalidated = { [weak self] error in
                    Task { @MainActor [weak self] in
                        await self?.handleProxySessionInvalidated(error)
                    }
                }
                let endpoint = try await service.start()
                await MainActor.run {
                    self.proxyService = service
                    self.proxyState = .running(endpoint: endpoint)
                    self.beginTrafficSession(continuing: false)
                    self.connectionState = NulConnectConnectionState(
                        phase: .connected,
                        message: NulConnectLocalization.format("Local proxy started at %1$@", [String(describing: endpoint.displayString)]),
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.text("Proxy mode started")
                    self.lastPersistenceErrorMessage = nil
                }

                if profile.useSystemProxy {
                    await self.enableSystemProxy(endpoint: endpoint)
                }

                await service.probeSOCKS5()
            } catch {
                await MainActor.run {
                    self.proxyService = nil
                    self.proxyState = .failed(message: error.localizedDescription)
                    self.connectionState = NulConnectConnectionState(
                        phase: .failed,
                        message: error.localizedDescription,
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.format("Could not start proxy: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                    if Self.requiresWebLogin(error) {
                        self.requestWebLogin(toContinue: .proxy)
                    }
                }
            }
        }
    }

    func stopProxyMode() {
        guard proxyService != nil else {
            proxyState = .stopped
            connectionState = NulConnectConnectionState(
                phase: .disconnected,
                message: NulConnectLocalization.text("Proxy is not running"),
                updatedAt: .now
            )
            return
        }

        proxyState = .stopping
        connectionState = NulConnectConnectionState(
            phase: .disconnecting,
            message: NulConnectLocalization.text("Stopping local proxy"),
            updatedAt: .now
        )

        proxyTask?.cancel()
        proxyTask = Task { [weak self] in
            guard let self else { return }
            await self.disableSystemProxy()
            await self.finishStoppingProxyMode()
        }
    }

    private func finishStoppingProxyMode() async {
        captureProxyTrafficBeforeStop()
        let service = proxyService
        proxyService = nil
        await stopProxyServiceOffMainActor(service)
        proxyTask = nil
        proxyState = .stopped
        connectionState = NulConnectConnectionState(
            phase: .disconnected,
            message: NulConnectLocalization.text("Proxy stopped"),
            updatedAt: .now
        )
        bannerMessage = NulConnectLocalization.text("Proxy mode stopped")
        finishTrafficSession()
    }

    private func stopProxyServiceOffMainActor(_ service: NulConnectProxyService?) async {
        guard let service else { return }
        await Task.detached(priority: .utility) {
            service.stop()
        }.value
    }

    func startTunnelMode() {
        guard effectiveRouteMode == .tun else {
            bannerMessage = NulConnectLocalization.text("VPN mode is not selected")
            return
        }
        guard isHelperInstalled else {
            bannerMessage = NulConnectLocalization.text("Install the helper on the Privileged Component tab first")
            return
        }
        guard let tunnelManager else {
            tunnelState = .failed(message: tunnelUnavailableMessage)
            connectionState = NulConnectConnectionState(
                phase: .failed,
                message: tunnelUnavailableMessage,
                updatedAt: .now
            )
            bannerMessage = tunnelUnavailableMessage
            return
        }
        guard !isProxyRunning && !isProxyBusy else {
            bannerMessage = NulConnectLocalization.text("Stop proxy mode first")
            return
        }
        guard storedSessionMaterial != nil else {
            requestWebLogin(toContinue: .tun)
            return
        }
        guard !isTunnelRunning && !isTunnelBusy else {
            bannerMessage = NulConnectLocalization.text("VPN is already running")
            return
        }

        cancelTunnelReconnect()
        tunnelShouldStayConnected = true
        if !isRecoveringTunnelSession {
            tunnelHasConnected = false
            tunnelReconnectAttempt = 0
        }
        launchTunnel(using: tunnelManager)
    }

    private func launchTunnel(using tunnelManager: NulConnectTunnelManager) {
        tunnelState = .starting
        connectionState = NulConnectConnectionState(
            phase: .connecting,
            message: NulConnectLocalization.text("Starting VPN mode"),
            updatedAt: .now
        )

        let profile = runtimeProfile
        let clientConfiguration = self.clientConfiguration
        tunnelTask = Task { [weak self] in
            guard let self else { return }
            do {
                NulConnectDiagnostics.log("[NulConnect][Tunnel] startTunnelMode: refreshing session and resource")
                let (session, resource) = try await self.refreshStoredSessionAndResourceForProxy()
                NulConnectDiagnostics.log("[NulConnect][Tunnel] startTunnelMode: resource ip=\(resource.ipResources.count) domain=\(resource.domainResources.count) dns=\(resource.dnsResources.count) excluded=\(resource.excludedIPs.count) dnsServer=\(resource.dnsServer ?? "nil") nodes=\(resource.nodeGroups.count)")
                let configuration = await NulConnectTunnelManager.makeLaunchConfiguration(
                    profile: clientConfiguration,
                    session: session,
                    resource: resource,
                    serverHost: profile.serverHost
                )
                NulConnectDiagnostics.log("[NulConnect][Tunnel] startTunnelMode: launch config dns=\(configuration.dnsAddress) mtu=\(configuration.mtu) setupRoutes=\(configuration.setupRoutes) managedRoutes=\(configuration.managedRouteCIDRs.count) [\(configuration.managedRouteCIDRs.prefix(16).joined(separator: ", "))]")
                try await tunnelManager.start(
                    configuration: configuration,
                    helperActivityReporter: { [weak self] state in
                        self?.helperActivityState = state
                        if let message = state.message {
                            self?.bannerMessage = message
                        }
                    }
                )
                await MainActor.run {
                    let wasReconnect = self.isRecoveringTunnelSession && self.tunnelHasConnected
                    self.tunnelState = .running
                    self.tunnelHasConnected = true
                    self.tunnelReconnectAttempt = 0
                    self.tunnelNetworkFingerprint = self.networkMonitor.snapshot.fingerprint
                    self.tunnelNetworkLostAt = nil
                    self.beginTrafficSession(continuing: self.isRecoveringTunnelSession)
                    self.connectionState = NulConnectConnectionState(
                        phase: .connected,
                        message: NulConnectLocalization.text("VPN mode started"),
                        updatedAt: .now
                    )
                    self.bannerMessage = wasReconnect
                        ? NulConnectLocalization.text("VPN reconnected")
                        : NulConnectLocalization.text("VPN mode started")
                    if wasReconnect {
                        self.notify("NulConnect", NulConnectLocalization.text("VPN reconnected"), identifier: "vpn-connection")
                    }
                    self.lastPersistenceErrorMessage = nil
                    self.startTunnelHealthMonitor()
                    self.isRecoveringTunnelSession = false
                }
                await NulConnectDiagnostics.logNetworkSnapshot(reason: "tun-running")
            } catch {
                NulConnectDiagnostics.log("[NulConnect][Tunnel] startTunnelMode: failed error=\(error.localizedDescription)")
                try? await tunnelManager.stop()
                let tunnelProxyService = await MainActor.run {
                    let service = self.tunnelProxyService
                    self.tunnelProxyService = nil
                    return service
                }
                await self.stopProxyServiceOffMainActor(tunnelProxyService)
                await MainActor.run {
                    self.stopTunnelHealthMonitor()
                    if self.tunnelShouldStayConnected,
                       self.tunnelHasConnected,
                       !(error is CancellationError),
                       !Self.requiresWebLogin(error) {
                        // The VPN was working before (network drop, sleep,
                        // network switch): keep retrying instead of failing.
                        self.tunnelState = .stopped
                        self.scheduleTunnelReconnect(reason: error.localizedDescription)
                        return
                    }
                    self.tunnelShouldStayConnected = false
                    self.isRecoveringTunnelSession = false
                    self.tunnelState = .failed(message: error.localizedDescription)
                    self.connectionState = NulConnectConnectionState(
                        phase: .failed,
                        message: error.localizedDescription,
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.format("Could not start VPN: %1$@", [String(describing: error.localizedDescription)])
                    self.lastPersistenceErrorMessage = error.localizedDescription
                    if Self.requiresWebLogin(error) {
                        self.requestWebLogin(toContinue: .tun)
                    }
                }
            }
        }
    }

    func prepareForApplicationTermination() async {
        tunnelShouldStayConnected = false
        cancelTunnelReconnect()
        stopTunnelHealthMonitor()
        tunnelTask?.cancel()
        proxyTask?.cancel()

        if tunnelProxyService != nil || isTunnelRunning || isTunnelBusy {
            await captureTunnelTrafficBeforeStop()
            try? await tunnelManager?.stop()
            let service = tunnelProxyService
            tunnelProxyService = nil
            await stopProxyServiceOffMainActor(service)
            tunnelTask = nil
            tunnelState = .stopped
        }

        if isSystemProxyEnabled || isSystemProxyBusy {
            await disableSystemProxy()
        }

        if proxyService != nil {
            captureProxyTrafficBeforeStop()
            let service = proxyService
            proxyService = nil
            await stopProxyServiceOffMainActor(service)
            proxyTask = nil
            proxyState = .stopped
        }

        connectionState = NulConnectConnectionState(
            phase: .disconnected,
            message: NulConnectLocalization.text("Network component stopped"),
            updatedAt: .now
        )
        finishTrafficSession()
    }

    func stopTunnelMode() {
        tunnelShouldStayConnected = false
        cancelTunnelReconnect()
        guard isTunnelRunning || isTunnelBusy else {
            tunnelState = .stopped
            connectionState = NulConnectConnectionState(
                phase: .disconnected,
                message: NulConnectLocalization.text("VPN is not running"),
                updatedAt: .now
            )
            return
        }

        tunnelState = .stopping
        stopTunnelHealthMonitor()
        isRecoveringTunnelSession = false
        connectionState = NulConnectConnectionState(
            phase: .disconnecting,
            message: NulConnectLocalization.text("Stopping VPN mode"),
            updatedAt: .now
        )

        tunnelTask?.cancel()
        tunnelTask = Task { [weak self] in
            guard let self else { return }
            do {
                await self.captureTunnelTrafficBeforeStop()
                try await self.tunnelManager?.stop()
                let tunnelProxyService = await MainActor.run {
                    let service = self.tunnelProxyService
                    self.tunnelProxyService = nil
                    return service
                }
                await self.stopProxyServiceOffMainActor(tunnelProxyService)
                await MainActor.run {
                    self.tunnelTask = nil
                    self.tunnelState = .stopped
                    self.connectionState = NulConnectConnectionState(
                        phase: .disconnected,
                        message: NulConnectLocalization.text("VPN stopped"),
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.text("VPN mode stopped")
                    self.finishTrafficSession()
                }
            } catch {
                await MainActor.run {
                    self.tunnelTask = nil
                    self.tunnelState = .failed(message: error.localizedDescription)
                    self.connectionState = NulConnectConnectionState(
                        phase: .failed,
                        message: error.localizedDescription,
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.format("Could not stop VPN: %1$@", [String(describing: error.localizedDescription)])
                }
            }
        }
    }

    private func handleProxySessionInvalidated(_ error: Error) async {
        print("[NulConnect][Proxy] session invalidated: \(error)")
        let wasTunnelMode = tunnelProxyService != nil || isTunnelRunning || isTunnelBusy
        if wasTunnelMode {
            tunnelShouldStayConnected = false
            cancelTunnelReconnect()
            stopTunnelHealthMonitor()
            let service = tunnelProxyService
            tunnelProxyService = nil
            await stopProxyServiceOffMainActor(service)
            tunnelTask?.cancel()
            tunnelTask = nil
            Task { [tunnelManager] in
                try? await tunnelManager?.stop()
            }
            tunnelState = .failed(message: NulConnectLocalization.text("Sign-in session expired"))
            failProxySessionInvalidated(error)
            requestWebLogin(toContinue: .tun)
            return
        }

        captureProxyTrafficBeforeStop()
        let service = proxyService
        proxyService = nil
        await stopProxyServiceOffMainActor(service)
        proxyTask?.cancel()
        proxyTask = nil

        guard storedSessionMaterial != nil else {
            failProxySessionInvalidated(error)
            requestWebLogin(toContinue: .proxy)
            return
        }

        proxyState = .starting
        connectionState = NulConnectConnectionState(
            phase: .connecting,
            message: NulConnectLocalization.text("Sign-in session expired. Attempting recovery."),
            updatedAt: .now
        )
        bannerMessage = NulConnectLocalization.text("Restoring sign-in session")
        lastPersistenceErrorMessage = error.localizedDescription

        let profile = runtimeProfile
        proxyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (session, resource) = try await self.refreshStoredSessionAndResourceForProxy()
                let service = try await NulConnectProxyService(
                    profile: profile,
                    session: session,
                    resource: resource,
                    listenPort: profile.localProxyPort,
                    pacToken: profile.pacToken
                )
                service.onSessionInvalidated = { [weak self] error in
                    Task { @MainActor [weak self] in
                        await self?.handleProxySessionInvalidated(error)
                    }
                }
                let endpoint = try await service.start()
                await MainActor.run {
                    self.proxyService = service
                    self.proxyState = .running(endpoint: endpoint)
                    self.beginTrafficSession(continuing: true)
                    self.connectionState = NulConnectConnectionState(
                        phase: .connected,
                        message: NulConnectLocalization.format("Local proxy restored at %1$@", [String(describing: endpoint.displayString)]),
                        updatedAt: .now
                    )
                    self.bannerMessage = NulConnectLocalization.text("Sign-in session restored")
                    self.lastPersistenceErrorMessage = nil
                }
            } catch {
                await MainActor.run {
                    self.failProxySessionInvalidated(error)
                    self.requestWebLogin(toContinue: .proxy)
                }
            }
        }
    }

    private func invalidateStoredSession(message: String, error: Error) async {
        await authEngine.reset()
        try? sessionVault.clear()
        try? resourceStore.delete()
        storedSessionMaterial = nil
        sessionSummary = nil
        resourceSnapshot = nil
        loginState = .failed(message: message)
        connectionState = NulConnectConnectionState(
            phase: .failed,
            message: message,
            updatedAt: .now
        )
        bannerMessage = message
        lastPersistenceErrorMessage = error.localizedDescription
    }

    private nonisolated static func isStoredSessionInvalidError(_ error: Error) -> Bool {
        let normalized = error.localizedDescription.lowercased()
        if normalized.contains("stored session is not logged in")
            || normalized.contains("not logged in")
            || normalized.contains("invalid sid") {
            return true
        }

        switch error {
        case LibreATrustError.unauthorized(let message),
             LibreATrustError.invalidState(let message),
             LibreATrustError.networkFailed(let message):
            let text = message.lowercased()
            return text.contains("stored session is not logged in") || text.contains("not logged in") || text.contains("invalid sid")
        default:
            return false
        }
    }

    private nonisolated static func requiresWebLogin(_ error: Error) -> Bool {
        switch error {
        case NulConnectProxyServiceError.missingSession,
             NulConnectProxyServiceError.sessionExpired:
            return true
        default:
            return isStoredSessionInvalidError(error)
        }
    }

    private func failProxySessionInvalidated(_ error: Error) {
        stopTunnelHealthMonitor()
        try? sessionVault.clear()
        try? resourceStore.delete()
        storedSessionMaterial = nil
        sessionSummary = nil
        resourceSnapshot = nil

        proxyState = .failed(message: NulConnectLocalization.text("Sign-in session expired"))
        connectionState = NulConnectConnectionState(
            phase: .failed,
            message: NulConnectLocalization.text("Sign-in session expired. Please sign in again."),
            updatedAt: .now
        )
        loginState = .failed(message: NulConnectLocalization.text("Sign-in session expired. Please sign in again."))
        bannerMessage = NulConnectLocalization.text("Sign-in session expired. Please sign in again.")
        notify("NulConnect", NulConnectLocalization.text("Sign-in session expired. Please sign in again."), identifier: "session")
        lastPersistenceErrorMessage = error.localizedDescription
    }

    private func startTunnelHealthMonitor() {
        stopTunnelHealthMonitor()
        guard let tunnelManager else { return }
        tunnelHealthTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(5))
                    try Task.checkCancellation()
                    guard let status = try await tunnelManager.runtimeStatus() else {
                        continue
                    }
                    guard status.status == "failed" || status.status == "stopped" else {
                        continue
                    }
                    await self?.handleTunnelRuntimeStopped(status)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    NulConnectDiagnostics.log(
                        "[NulConnect][Tunnel] health monitor failed: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private func stopTunnelHealthMonitor() {
        tunnelHealthTask?.cancel()
        tunnelHealthTask = nil
    }

    private func handleTunnelRuntimeStopped(_ status: NulConnectTunnelRuntimeStatus) async {
        stopTunnelHealthMonitor()
        let message = status.message ?? NulConnectLocalization.text("VPN privileged component stopped")
        let error = NulConnectTunnelManagerError.helperFailed(message)

        if Self.isStoredSessionInvalidError(error), !isRecoveringTunnelSession {
            isRecoveringTunnelSession = true
            tunnelState = .stopped
            connectionState = NulConnectConnectionState(
                phase: .connecting,
                message: NulConnectLocalization.text("Sign-in session expired. Restoring VPN."),
                updatedAt: .now
            )
            bannerMessage = NulConnectLocalization.text("Restoring sign-in session")
            startTunnelMode()
            return
        }

        if tunnelShouldStayConnected && tunnelHasConnected {
            scheduleTunnelReconnect(reason: message)
            return
        }

        tunnelShouldStayConnected = false
        isRecoveringTunnelSession = false
        tunnelState = .failed(message: message)
        connectionState = NulConnectConnectionState(
            phase: .failed,
            message: message,
            updatedAt: .now
        )
        bannerMessage = NulConnectLocalization.format("VPN failed: %1$@", [String(describing: message)])
        notify("NulConnect", NulConnectLocalization.format("VPN failed: %1$@", [String(describing: message)]), identifier: "vpn-connection")
        lastPersistenceErrorMessage = message
    }

    // MARK: - Network changes, sleep/wake and VPN auto-reconnect

    /// Sleeping at least this long drops NAT mappings and server-side L3
    /// state, so the tunnel is re-established on wake.
    private static let tunnelWakeReconnectThreshold: TimeInterval = 30
    /// A network outage at least this long is treated like a wake: the old
    /// tunnel connection is assumed dead once the network returns.
    private static let tunnelOutageReconnectThreshold: TimeInterval = 30

    private static func tunnelReconnectDelay(attempt: Int) -> Duration {
        let seconds = [1, 2, 5, 10, 20, 30]
        return .seconds(attempt <= seconds.count ? seconds[attempt - 1] : 60)
    }

    private func handleNetworkEvent(_ event: NulConnectNetworkMonitor.Event) {
        switch event {
        case .pathChanged:
            // Let the path settle (Wi-Fi roaming, DHCP) before acting.
            networkChangeTask?.cancel()
            networkChangeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.evaluateTunnelAfterNetworkChange()
            }
        case .willSleep:
            break
        case .didWake(let sleptFor):
            guard tunnelShouldStayConnected,
                  tunnelState == .running,
                  sleptFor >= Self.tunnelWakeReconnectThreshold else { return }
            scheduleTunnelReconnect(reason: "system woke after \(Int(sleptFor))s of sleep")
        }
    }

    private func evaluateTunnelAfterNetworkChange() {
        if case .reconnecting(let attempt) = tunnelState {
            updateReconnectingState(attempt: attempt)
            return
        }
        guard tunnelShouldStayConnected, tunnelState == .running else { return }

        let snapshot = networkMonitor.snapshot
        guard snapshot.isAvailable else {
            // Keep the tunnel for now: short drops (roaming) often recover on
            // their own. If the link really died, the helper reports a failure
            // and the reconnect loop waits for the network to come back.
            if tunnelNetworkLostAt == nil {
                tunnelNetworkLostAt = Date()
            }
            connectionState = NulConnectConnectionState(
                phase: .connecting,
                message: NulConnectLocalization.text("Network unavailable. VPN will reconnect when the network returns."),
                updatedAt: .now
            )
            return
        }

        let outage = tunnelNetworkLostAt.map { Date().timeIntervalSince($0) } ?? 0
        tunnelNetworkLostAt = nil
        guard let fingerprint = snapshot.fingerprint else { return }
        guard let previous = tunnelNetworkFingerprint else {
            tunnelNetworkFingerprint = fingerprint
            return
        }
        if fingerprint != previous {
            // Routes to the gateway nodes were pinned to the old network's
            // gateway; the tunnel must be rebuilt on the new network.
            scheduleTunnelReconnect(reason: "network changed")
        } else if outage >= Self.tunnelOutageReconnectThreshold {
            scheduleTunnelReconnect(reason: "network returned after \(Int(outage))s")
        } else if connectionState.phase == .connecting {
            connectionState = NulConnectConnectionState(
                phase: .connected,
                message: NulConnectLocalization.text("VPN mode started"),
                updatedAt: .now
            )
        }
    }

    /// Tears down whatever is left of the tunnel and starts it again once the
    /// network is available, backing off between attempts. Routes, DNS and the
    /// sign-in session are all recomputed for the current network.
    private func scheduleTunnelReconnect(reason: String) {
        guard tunnelShouldStayConnected,
              tunnelReconnectTask == nil,
              let tunnelManager else { return }

        stopTunnelHealthMonitor()
        let attempt = tunnelReconnectAttempt + 1
        tunnelReconnectAttempt = attempt
        tunnelState = .reconnecting(attempt: attempt)
        updateReconnectingState(attempt: attempt)
        if attempt == 1 {
            bannerMessage = NulConnectLocalization.text("VPN connection lost. Reconnecting…")
            notify("NulConnect", NulConnectLocalization.text("VPN connection lost. Reconnecting…"), identifier: "vpn-connection")
        }
        NulConnectDiagnostics.log("[NulConnect][Tunnel] reconnect scheduled attempt=\(attempt) reason=\(reason)")

        tunnelReconnectTask = Task { [weak self] in
            guard let self else { return }
            await self.captureTunnelTrafficBeforeStop()
            try? await tunnelManager.stop()
            let service = self.tunnelProxyService
            self.tunnelProxyService = nil
            await self.stopProxyServiceOffMainActor(service)

            do {
                try await Task.sleep(for: Self.tunnelReconnectDelay(attempt: attempt))
                while !self.networkMonitor.snapshot.isAvailable {
                    self.updateReconnectingState(attempt: attempt)
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                return
            }
            guard self.tunnelShouldStayConnected,
                  case .reconnecting = self.tunnelState else { return }
            self.tunnelReconnectTask = nil
            self.isRecoveringTunnelSession = true
            NulConnectDiagnostics.log("[NulConnect][Tunnel] reconnect attempt=\(attempt) starting")
            self.launchTunnel(using: tunnelManager)
        }
    }

    private func cancelTunnelReconnect() {
        tunnelReconnectTask?.cancel()
        tunnelReconnectTask = nil
    }

    private func updateReconnectingState(attempt: Int) {
        let message = networkMonitor.snapshot.isAvailable
            ? NulConnectLocalization.format("Connection lost. Reconnecting VPN (attempt %1$@)", [String(attempt)])
            : NulConnectLocalization.text("Network unavailable. VPN will reconnect when the network returns.")
        guard connectionState.phase != .connecting || connectionState.message != message else { return }
        connectionState = NulConnectConnectionState(
            phase: .connecting,
            message: message,
            updatedAt: .now
        )
    }

    private func stopAllNetworkModes() async {
        if isProxyRunning || isProxyBusy {
            stopProxyMode()
            try? await Task.sleep(for: .milliseconds(300))
        }
        if isTunnelRunning || isTunnelBusy {
            stopTunnelMode()
            try? await Task.sleep(for: .milliseconds(300))
        }
        if isSystemProxyEnabled || isSystemProxyBusy {
            await disableSystemProxy()
        }
    }

    private func beginTrafficSession(continuing: Bool) {
        if continuing {
            trafficCounterOffset = trafficStatistics.counters
        } else {
            trafficCounterOffset = .zero
            trafficStatistics = NulConnectTrafficStatistics(
                counters: .zero,
                uploadBytesPerSecond: 0,
                downloadBytesPerSecond: 0,
                connectionStartedAt: .now,
                connectionDuration: 0,
                isLive: true
            )
        }
        previousTrafficSample = nil
        if isTrafficMonitoringRequested {
            startTrafficSampling()
        }
    }

    private func finishTrafficSession() {
        stopTrafficSampling()
        previousTrafficSample = nil
        trafficStatistics.uploadBytesPerSecond = 0
        trafficStatistics.downloadBytesPerSecond = 0
        if let startedAt = trafficStatistics.connectionStartedAt {
            trafficStatistics.connectionDuration = max(0, Date().timeIntervalSince(startedAt))
        }
        trafficStatistics.isLive = false
    }

    private func startTrafficSampling() {
        guard isTrafficMonitoringRequested, isProxyRunning || isTunnelRunning else { return }
        guard trafficSamplingTask == nil else { return }
        trafficSamplingTask = Task { [weak self] in
            guard let self else { return }
            await self.sampleTraffic()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                    try Task.checkCancellation()
                    await self.sampleTraffic()
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
        }
    }

    private func stopTrafficSampling() {
        trafficSamplingTask?.cancel()
        trafficSamplingTask = nil
    }

    private var isTrafficMonitoringRequested: Bool {
        isStatisticsVisible || isMenuBarVisible || isMainWindowVisible
    }

    private func sampleTraffic() async {
        guard isProxyRunning || isTunnelRunning else {
            finishTrafficSession()
            return
        }
        do {
            let rawCounters = try await currentTrafficCounters()
            applyTrafficCounters(rawCounters, at: .now)
        } catch {
            // Statistics are auxiliary and must never affect the connection state.
        }
    }

    private func currentTrafficCounters() async throws -> NulConnectTrafficCounters {
        if isTunnelRunning, let tunnelManager,
           let status = try await tunnelManager.runtimeStatus() {
            return status.traffic
        }
        if let proxyService {
            return try proxyService.trafficCounters()
        }
        return .zero
    }

    private func applyTrafficCounters(_ rawCounters: NulConnectTrafficCounters, at date: Date) {
        let counters = Self.addTrafficCounters(trafficCounterOffset, rawCounters)
        let instant = ContinuousClock.now
        var uploadRate = 0.0
        var downloadRate = 0.0
        if let previousTrafficSample {
            let elapsed = previousTrafficSample.instant.duration(to: instant)
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000
            if seconds > 0 {
                uploadRate = Double(Self.positiveDifference(
                    counters.uploadedBytes,
                    previousTrafficSample.counters.uploadedBytes
                )) / seconds
                downloadRate = Double(Self.positiveDifference(
                    counters.downloadedBytes,
                    previousTrafficSample.counters.downloadedBytes
                )) / seconds
            }
        }

        previousTrafficSample = (counters, instant)
        trafficStatistics.counters = counters
        trafficStatistics.uploadBytesPerSecond = uploadRate
        trafficStatistics.downloadBytesPerSecond = downloadRate
        if let startedAt = trafficStatistics.connectionStartedAt {
            trafficStatistics.connectionDuration = max(0, date.timeIntervalSince(startedAt))
        }
        trafficStatistics.isLive = true
    }

    private func captureProxyTrafficBeforeStop() {
        guard let counters = try? proxyService?.trafficCounters() else { return }
        applyTrafficCounters(counters, at: .now)
    }

    private func captureTunnelTrafficBeforeStop() async {
        guard let tunnelManager,
              let status = try? await tunnelManager.runtimeStatus() else { return }
        applyTrafficCounters(status.traffic, at: .now)
    }

    private nonisolated static func addTrafficCounters(
        _ lhs: NulConnectTrafficCounters,
        _ rhs: NulConnectTrafficCounters
    ) -> NulConnectTrafficCounters {
        NulConnectTrafficCounters(
            uploadedBytes: lhs.uploadedBytes &+ rhs.uploadedBytes,
            downloadedBytes: lhs.downloadedBytes &+ rhs.downloadedBytes,
            uploadedPackets: lhs.uploadedPackets &+ rhs.uploadedPackets,
            downloadedPackets: lhs.downloadedPackets &+ rhs.downloadedPackets
        )
    }

    private nonisolated static func positiveDifference(_ value: UInt64, _ previous: UInt64) -> UInt64 {
        value >= previous ? value - previous : 0
    }

    private func scheduleProfilePersistence() {
        guard !suppressProfilePersistence else {
            return
        }
        profilePersistenceTask?.cancel()
        let snapshot = profile
        profilePersistenceTask = Task { [profileStore] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                try profileStore.save(snapshot)
                await MainActor.run {
                    self.lastPersistenceErrorMessage = nil
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self.lastPersistenceErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private var runtimeProfile: NulConnectProfile {
        var profile = self.profile
        if !isHelperInstalled {
            profile.routeMode = .proxy
            profile.useSystemProxy = false
        }
        return profile
    }
}
