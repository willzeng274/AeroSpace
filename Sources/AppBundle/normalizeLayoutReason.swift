import Common
import Foundation

/// - Parameter pids: Normalize only the windows of these apps. `nil` normalizes all windows.
@MainActor func normalizeLayoutReason(onlyAppsWithPids pids: Set<pid_t>? = nil) async throws {
    func isIncluded(_ window: Window) -> Bool { pids?.contains(window.app.pid) ?? true }
    let minimizedWindows = macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self).filter(isIncluded)
    let workspaceWindows = Workspace.all.map { workspace in (workspace, workspace.allLeafWindowsRecursive.filter(isIncluded)) }

    // Each app answers on its own thread. Ask about all windows at once, so one slow app
    // doesn't hold up the answers of the others.
    let cm = CancellationMode.cancellable
    let allWindows = workspaceWindows.flatMap(\.1) + minimizedWindows
    let states = try await allWindows.mapConcurrentlyOnMain(cm) { try await $0.getMacosWindowNativeState(cm) }
    let stateByWindowId = Dictionary(zip(allWindows.map(\.windowId), states), uniquingKeysWith: { first, _ in first })

    for (workspace, windows) in workspaceWindows {
        try await _normalizeLayoutReason(workspace: workspace, windows: windows, stateByWindowId)
    }
    try await _normalizeLayoutReason(workspace: globalFocus.workspace, windows: minimizedWindows, stateByWindowId)
    if pids == nil { try await validateStillPopups() }
}

@MainActor private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        let windowLevel = try await popup.getWindowLevel(.cancellable)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) == .succ(true) {
            if case .succ = try await popup.relayoutWindow(on: globalFocus.workspace, .cancellable) {
                await runOnWindowDetected(ifConventional: popup)
            }
        }
    }
}

@MainActor private func _normalizeLayoutReason(
    workspace: Workspace,
    windows: [Window],
    _ stateByWindowId: [OpaqueWindowId: MacosWindowNativeState],
) async throws {
    for window in windows {
        let state = stateByWindowId[window.windowId] ?? .normal
        let isMacosFullscreen = state == .nativeFullscreen
        let isMacosMinimized = state == .nativeMinimized
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && window.macAppUnsafe.nsApp.isHidden
        switch window.layoutReason {
            case .standard:
                guard let parent = window.windowParentCases else { continue }
                switch true {
                    case isMacosFullscreen:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isMacosMinimized:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                }
        }
    }
}

@MainActor func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: WindowParentCases.Kind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    var relayoutResult: ResOrTimeout<Void> = .succ(())
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            relayoutResult = try await window.relayoutWindow(on: workspace, cm, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            relayoutResult = try await window.relayoutWindow(on: workspace, cm)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            relayoutResult = try await window.relayoutWindow(on: workspace, cm)
    }
    if case .timeout = relayoutResult {
        window.layoutReason = .macos(prevParentKind: prevParentKind)
    }
}
