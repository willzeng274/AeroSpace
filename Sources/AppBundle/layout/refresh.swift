import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil

private struct RefreshRequest {
    let event: RefreshSessionEvent
    let optimisticallyPreLayoutWorkspaces: Bool
    let sourceAppPid: pid_t?
}

@MainActor private var lastRefreshSessionId = 0
/// The scheduled refresh session that hasn't laid out the on-screen windows yet.
@MainActor private var sessionBeforeFirstLayout: Int? = nil
/// The latest request that arrived while `sessionBeforeFirstLayout` was still at work.
@MainActor private var deferredRefreshRequest: RefreshRequest? = nil

/// - Parameter sourceAppPid: The app whose accessibility notification asks for the refresh.
@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
    sourceAppPid: pid_t? = nil,
) {
    let request = RefreshRequest(
        event: event,
        optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        sourceAppPid: sourceAppPid,
    )
    // One window change sends several notifications in a row. Restarting on each of them throws
    // away the answers a slow app has already given, so the first layout keeps slipping. Let the
    // session lay out first and refresh again right after.
    if sessionBeforeFirstLayout != nil {
        deferredRefreshRequest = request
        return
    }
    startRefreshSession(request)
}

@MainActor
private func startRefreshSession(_ request: RefreshRequest) {
    activeRefreshTask?.cancel()
    lastRefreshSessionId += 1
    let sessionId = lastRefreshSessionId
    sessionBeforeFirstLayout = sessionId
    let prev = activeRefreshTask
    activeRefreshTask = Task.startUnstructured { @MainActor in
        // Also covers a session that is cancelled before it lays out.
        defer { finishFirstLayout(ofSession: sessionId) }
        _ = await prev?.result
        try checkCancellation(.cancellable)
        await runHeavyCompleteRefreshSession(
            request.event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: request.optimisticallyPreLayoutWorkspaces,
            sourceAppPid: request.sourceAppPid,
            onFirstLayout: { finishFirstLayout(ofSession: sessionId) },
        )
    }
}

@MainActor
private func finishFirstLayout(ofSession sessionId: Int) {
    guard sessionBeforeFirstLayout == sessionId else { return }
    sessionBeforeFirstLayout = nil
    if let request = deferredRefreshRequest {
        deferredRefreshRequest = nil
        startRefreshSession(request)
    }
}

/// Marks one stage of a refresh for Instruments and `log stream --signpost`.
@MainActor
private func refreshStage<T>(_ name: StaticString, _ body: @MainActor () async throws -> T) async rethrows -> T {
    let state = signposter.beginInterval(name)
    defer { signposter.endInterval(name, state) }
    return try await body()
}

/// - Parameters:
///   - sourceAppPid: The app whose accessibility notification started this session.
///   - onFirstLayout: Called once the on-screen windows have been laid out.
@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
    sourceAppPid: pid_t? = nil,
    onFirstLayout: @MainActor () -> Void = {},
) async {
    let state = signposter.beginInterval(#function, "event: \(String(describing: event), privacy: .public)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    let res = await Res {
        try await $refreshSessionEvent.withValue(event) {
            let knownWindowIds = MacWindow.allWindowsMap.keys
            let nativeFocused = try await refreshStage("refresh.nativeFocus") { try await getNativeFocusedWindow(.cancellable) }
            let isFocusedWindowNew = nativeFocused.map { !knownWindowIds.contains($0.windowId) } ?? false
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)

            if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

            await refreshModel_nonCancellable()
            if shouldLayoutWorkspaces {
                // A window that just appeared still has the frame its app picked, and its app is
                // often still busy creating it. Place it before asking that app anything else.
                if isFocusedWindowNew {
                    try await refreshStage("refresh.newWindowLayout") { try await layoutWorkspaces() }
                }
                // macOS throttles apps that have nothing on screen, and they can take 100 ms or more
                // to answer. Lay out what the user can see before asking every other app.
                try await refreshStage("refresh.visibleApps") {
                    let apps = appsNeededForFirstLayout(sourceAppPid: sourceAppPid)
                    try await refresh(onlyApps: apps)
                    try await normalizeLayoutReason(onlyAppsWithPids: apps.map(\.pid).toSet())
                    try await layoutWorkspaces()
                    await checkOnWindowClosedCallback()
                }
                onFirstLayout()
                try checkCancellation(.cancellable)
            }
            try await refreshStage("refresh.allApps") { try await refresh() }
            gcMonitors()

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await refreshStage("refresh.nativeWindowStates") { try await normalizeLayoutReason() }
            if shouldLayoutWorkspaces { try await refreshStage("refresh.layout") { try await layoutWorkspaces() } }
            await checkOnWindowClosedCallback()
            await checkOnMonitorChangedCallback()
            if OverlayManager.shared.hasPinnedWindows { OverlayManager.shared.updateOverlayState() }
            // At startup the saved layout hasn't been restored yet
            if !event.isStartup { savePersistedWorld(isDie: false) }
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

/// - Parameter isReadOnlyQuery: The body only reports state. Such a session leaves a running
///   refresh alone and needs neither a relayout nor a follow-up refresh.
@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    isReadOnlyQuery: Bool = false,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(String(describing: event), privacy: .public)")
    defer { signposter.endInterval(#function, state) }
    if !isReadOnlyQuery {
        activeRefreshTask?.cancel() // Give priority to runSession
    }
    return try await $refreshSessionEvent.withValue(event) {
        let nativeFocused = try await getNativeFocusedWindow(.cancellable)
        if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
        updateFocusCache(nativeFocused)
        let focusBefore = globalFocus.windowOrNil

        await refreshModel_nonCancellable()
        let result = try await body()
        await refreshModel_nonCancellable()

        let focusAfter = globalFocus.windowOrNil

        updateTrayText()
        SecureInputPanel.shared.refresh()
        let changesLayout = !event.isFocusFollowsMouse && !isReadOnlyQuery
        if changesLayout { try await layoutWorkspaces() }
        if OverlayManager.shared.hasPinnedWindows { OverlayManager.shared.updateOverlayState() }
        if focusBefore != focusAfter {
            focusAfter?.nativeFocus() // syncFocusToMacOs
        }
        await checkOnWindowClosedCallback()
        if changesLayout { scheduleCancellableCompleteRefreshSession(event) }
        return result
    }
}

enum RunSessionGuard: Sendable {
    case forceRun

    @MainActor
    static var isServerEnabled: Self? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsAllowedWhenDisabled command: (any Command)?) -> Self? {
        command is EnableCommand || command is QuitServerCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(fileId: MyFileId = #myFileId) -> Self {
        .isServerEnabled ?? dieT("server is disabled", fileId: fileId)
    }
}

@MainActor
func refreshModel_nonCancellable() async {
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        Workspace.forceAssignWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
}

/// Apps whose windows are on screen, the frontmost app, and the app that reported the event.
@MainActor
private func appsNeededForFirstLayout(sourceAppPid: pid_t?) -> [MacApp] {
    var pids: Set<pid_t> = []
    for monitor in globalUnsortedMonitorInfos {
        for window in monitor.visibleWorkspace.allLeafWindowsRecursive {
            pids.insert(window.app.pid)
        }
    }
    if let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier { pids.insert(frontmostPid) }
    if let sourceAppPid { pids.insert(sourceAppPid) }
    return pids.compactMap { MacApp.allAppsMap[$0] }
}

/// - Parameter apps: Refresh only these apps and leave the windows of every other app untouched.
///   `nil` refreshes all apps.
@MainActor
private func refresh(onlyApps apps: [MacApp]? = nil) async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let frontmostAppBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    let mapping: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] = if let apps {
        try await MacApp.refreshAndGetAliveWindowIds(of: apps, frontmostAppBundleId: frontmostAppBundleId)
    } else {
        try await MacApp.refreshAllAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId)
    }
    let aliveWindowIds = mapping.values.compactMap(\.valueOrNilIfTimeout).flatMap(\.keys).toSet()
    let timedOutApps = mapping.filter { $0.value == .timeout }.keys.toSet()
    let refreshedPids = apps?.map(\.pid).toSet()

    for window in MacWindow.allWindows {
        let wasRefreshed = refreshedPids?.contains(window.app.pid) ?? true
        if wasRefreshed && !aliveWindowIds.contains(window.windowId) && !timedOutApps.contains(window.macApp) {
            window.lifeStatus = .dead
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windows) in mapping {
        for (windowId, lifeStatus) in windows.valueOrNilIfTimeout ?? [:] {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)?.lifeStatus = lifeStatus
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

func refreshObs(_: AXObserver, _: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    let sourceAppPid = axTaskLocalAppThreadToken?.pid
    signposter.emitEvent("axNotification", "\(notif, privacy: .public)")
    Task.startUnstructured { @MainActor in
        if !TrayMenuModel.shared.isEnabled { return }
        scheduleCancellableCompleteRefreshSession(.ax(notif), sourceAppPid: sourceAppPid)
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

@MainActor
private func layoutWorkspaces() async throws {
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = globalUnsortedMonitorInfos
    var monitorToOptimalHideCorner: [Point: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + Point(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + Point(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + Point(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + Point(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + Point(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + Point(x: -2, y: 2)

        func contains(_ monitor: MonitorInfo, _ point: Point) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.visibleWorkspace
        workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
        try await workspace.layoutWorkspace()
    }
    for workspace in Workspace.all where !workspace.isVisible {

        // hotfix: A concurrent refresh session may garbage collect the workspace while this loop is suspended
        // todo: drop this hotfix after we linearize all sessions
        guard let monitorInfo = workspace.nodeMonitorInfo else { continue }

        let corner = monitorToOptimalHideCorner[monitorInfo.rect.topLeftCorner] ?? .bottomRightCorner
        for window in workspace.allLeafWindowsRecursive {
            try await (window as! MacWindow).hideInCorner(corner) // todo as!
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
