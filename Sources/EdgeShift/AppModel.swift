import AppKit
import Combine
import CoreGraphics
import ServiceManagement

struct SwitchRippleEvent: Equatable {
    let mainDisplayID: CGDirectDisplayID
    let mainEdge: Side
    let mainPoint: CGPoint
    let secondaryDisplayID: CGDirectDisplayID
    let secondaryEdge: Side
    let secondaryPoint: CGPoint
}

final class AppModel: ObservableObject {
    typealias ArrangeOperation = (DisplaySnapshot, CGDirectDisplayID, CGPoint, @escaping (String?) -> Void) -> Bool
    @Published private(set) var topology: DisplayTopology?
    @Published var snapshot: DisplaySnapshot?
    @Published private(set) var pendingDisplayModeChange: PendingDisplayModeChange?
    @Published private(set) var pendingMainDisplayChange: PendingMainDisplayChange?
    @Published var status = "正在检查显示器…"
    @Published var notice: String?
    @Published var progress = 0.0
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "enabled"); invalidateAutomation(); updateTap(); refresh() } }
    @Published var rippleEnabled: Bool {
        didSet {
            defaults.set(rippleEnabled, forKey: "rippleEnabled")
            if !rippleEnabled { stopAllRipples() }
        }
    }
    @Published var duration: Double { didSet { defaults.set(duration, forKey: "duration"); invalidateAutomation() } }
    @Published var pauseSettings: PauseSettings {
        didSet {
            pauseSettings.save(to: defaults)
            invalidateAutomation()
            refreshAutomationContext()
        }
    }
    @Published private(set) var pauseReason: PauseReason?
    @Published var pauseSettingsMessage: String?
    @Published var loginEnabled = false
    @Published var permission = false
    @Published private(set) var screenCapturePermission = false
    @Published private(set) var selectedDisplaySettings: DisplaySettingsSnapshot?
    @Published var manualDisplayID: CGDirectDisplayID = 0 {
        didSet {
            if manualDisplayID != oldValue {
                refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
            }
        }
    }
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var pushSession = AutomaticPushSession()
    private let defaults: UserDefaults
    private let startsServices: Bool
    private let readTopology: () -> DisplayTopology?
    private let applyDisplayMode: (DisplayTopology, CGDirectDisplayID, DisplayMode) -> String?
    private let applyMirrorSource: (DisplayTopology, CGDirectDisplayID, CGDirectDisplayID?) -> String?
    private let applyStopMirroring: (DisplayTopology, CGDirectDisplayID) -> String?
    private let applyMainDisplay: (DisplayTopology, CGDirectDisplayID) -> String?
    private let applyArrangement: ArrangeOperation
    private let readDisplaySettings: (CGDirectDisplayID, Bool) -> DisplaySettingsSnapshot
    private let applyBrightness: (CGDirectDisplayID, Double) -> String?
    private let applyAutoBrightness: (CGDirectDisplayID, Bool) -> String?
    private let applyColorProfile: (CGDirectDisplayID, DisplayColorProfile) -> String?
    private let applyRefreshRate: (CGDirectDisplayID, Int32) -> String?
    private let onSwitchRipple: ((SwitchRippleEvent) -> Void)?
    private let uptime: () -> TimeInterval
    private let ownBundleID = Bundle.main.bundleIdentifier ?? "com.edgeshift.app"
    private let foregroundMonitor = ForegroundMonitor()
    private var foregroundApplication: ForegroundApplication?
    private lazy var pauseSettingsWindow = PauseSettingsWindowController(model: self)
    private var cooldownUntil: TimeInterval = 0
    private var lastScreenCaptureCheck: TimeInterval = -10
    private var lastDisplaySettingsCheck: TimeInterval = -10
    private var isAdjustingBrightness = false
    private var isPushRippleActive = false
    private var rippleOverlay: WaterRippleOverlay?
    private var timer: Timer?
    private var isArranging = false
    private var screenLocked = false
    private var permissionFallbackScheduled = false
    private var displayCycle = DisplayCycle<CGDirectDisplayID>()

    init(defaults: UserDefaults = .standard, startsServices: Bool = true,
         readTopology: @escaping () -> DisplayTopology? = DisplayManager.topology,
         applyDisplayMode: @escaping (DisplayTopology, CGDirectDisplayID, DisplayMode) -> String? = {
             DisplayManager.setMode($0, displayID: $1, mode: $2)
         }, applyMirrorSource: @escaping (DisplayTopology, CGDirectDisplayID, CGDirectDisplayID?) -> String? = {
             DisplayManager.setMirrorSource($0, displayID: $1, sourceID: $2)
         }, applyStopMirroring: @escaping (DisplayTopology, CGDirectDisplayID) -> String? = {
             DisplayManager.stopMirroring(of: $1, in: $0)
         }, applyMainDisplay: @escaping (DisplayTopology, CGDirectDisplayID) -> String? = {
             DisplayManager.setMainDisplay($0, displayID: $1)
         }, applyArrangement: @escaping ArrangeOperation = {
             DisplayManager.arrangeAsync($0, displayID: $1, origin: $2, completion: $3)
         }, readDisplaySettings: @escaping (CGDirectDisplayID, Bool) -> DisplaySettingsSnapshot = {
             DisplaySettingsService.snapshot(for: $0, forceRefreshCatalog: $1)
         }, applyBrightness: @escaping (CGDirectDisplayID, Double) -> String? = {
             DisplaySettingsService.setBrightness(displayID: $0, value: $1)
         }, applyAutoBrightness: @escaping (CGDirectDisplayID, Bool) -> String? = {
             DisplaySettingsService.setAutoBrightness(displayID: $0, enabled: $1)
         }, applyColorProfile: @escaping (CGDirectDisplayID, DisplayColorProfile) -> String? = {
             DisplaySettingsService.setColorProfile(displayID: $0, profile: $1)
         }, applyRefreshRate: @escaping (CGDirectDisplayID, Int32) -> String? = {
             DisplaySettingsService.setRefreshRate(displayID: $0, modeID: $1)
         }, onSwitchRipple: ((SwitchRippleEvent) -> Void)? = nil,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.defaults = defaults
        self.startsServices = startsServices
        self.readTopology = readTopology
        self.applyDisplayMode = applyDisplayMode
        self.applyMirrorSource = applyMirrorSource
        self.applyStopMirroring = applyStopMirroring
        self.applyMainDisplay = applyMainDisplay
        self.applyArrangement = applyArrangement
        self.readDisplaySettings = readDisplaySettings
        self.applyBrightness = applyBrightness
        self.applyAutoBrightness = applyAutoBrightness
        self.applyColorProfile = applyColorProfile
        self.applyRefreshRate = applyRefreshRate
        self.onSwitchRipple = onSwitchRipple
        self.uptime = uptime
        enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        rippleEnabled = defaults.object(forKey: "rippleEnabled") as? Bool ?? true
        duration = defaults.object(forKey: "duration") as? Double ?? 2
        pauseSettings = PauseSettings.load(from: defaults, ownBundleID: ownBundleID)
        refresh()
        guard startsServices else { return }
        if defaults.object(forKey: "loginAttempted") == nil {
            defaults.set(true, forKey: "loginAttempted")
            setLogin(true)
        } else { refreshLogin() }
        updateTap()
        // Ask once per launch after AppKit has initialized. macOS may suppress
        // the prompt after a previous decision, so the settings link remains available.
        if enabled && !permission {
            DispatchQueue.main.async { [weak self] in self?.requestPermission() }
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        // Run in `.default` mode so background polling pauses during native
        // Picker menu tracking (`.eventTracking`) and cannot interrupt open menus.
        RunLoop.main.add(timer, forMode: .default)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontmostChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(lockScreen), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(unlockScreen), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }
    @objc private func lockScreen() { screenLocked = true; invalidateAutomation(); stopAllRipples() }
    @objc private func unlockScreen() { screenLocked = false; invalidateAutomation(); refresh() }
    @objc private func wake() { invalidateAutomation(); refresh(); updateTap() }
    @objc private func frontmostChanged() { refreshAutomationContext() }
    @objc private func spaceChanged() { invalidateAutomation(); refreshAutomationContext() }

    var automaticReady: Bool {
        enabled && permission && snapshot != nil && !screenLocked && pauseReason == nil && !isChangingDisplays
    }

    var isSwitchingMode: Bool { pendingDisplayModeChange != nil }
    var isChangingDisplays: Bool { isSwitchingMode || pendingMainDisplayChange != nil }
    var selectedDisplay: ConnectedDisplay? { topology?.display(for: manualDisplayID) }
    var isSelectedMainDisplay: Bool {
        guard let topology, let selected = selectedDisplay else { return false }
        return selected.id == topology.mainID
    }
    var canSetSelectedAsMainDisplay: Bool {
        guard let topology, let selected = selectedDisplay else { return false }
        return !isChangingDisplays && selected.id != topology.mainID && topology.mainDisplayChangeError(displayID: selected.id) == nil
    }
    var canArrangeSelectedDisplay: Bool {
        !isChangingDisplays && snapshot?.secondaries.contains(where: { $0.id == manualDisplayID }) == true
    }

    func selectDisplay(_ displayID: CGDirectDisplayID) {
        guard topology?.display(for: displayID) != nil else { return }
        if manualDisplayID != displayID {
            manualDisplayID = displayID
        } else {
            refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
        }
    }

    func refreshForPopoverOpen() {
        refresh(forceSettingsCatalog: true)
    }

    func setBrightnessEditing(_ editing: Bool) {
        isAdjustingBrightness = editing
        if !editing {
            refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
        }
    }

    private static let savedBuiltinBrightnessKey = "savedBuiltinBrightness"
    private static let savedBuiltinAutoBrightnessKey = "savedBuiltinAutoBrightness"
    private static let defaultRestoredBrightness: Double = 0.5

    func setSelectedBrightness(_ value: Double) {
        guard let target = selectedDisplay else { return }
        let clamped = min(max(value, 0), 1)
        if let current = selectedDisplaySettings, current.displayID == target.id, current.supportsBrightness {
            selectedDisplaySettings = current.replacing(brightness: clamped)
        }
        if target.isBuiltin && clamped > DisplaySettingsSnapshot.blackoutBrightnessThreshold {
            defaults.set(clamped, forKey: Self.savedBuiltinBrightnessKey)
            defaults.removeObject(forKey: Self.savedBuiltinAutoBrightnessKey)
        }
        if let error = applyBrightness(target.id, clamped) {
            notice = error
            if !isAdjustingBrightness {
                refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
            }
        } else {
            lastDisplaySettingsCheck = uptime()
        }
    }

    func toggleSelectedDisplayBlackout() {
        guard !isChangingDisplays, let target = selectedDisplay, target.isBuiltin else { return }
        guard let current = selectedDisplaySettings, current.displayID == target.id,
              current.supportsBrightness, let currentBrightness = current.brightness else { return }

        if current.isBlackedOut {
            let restoreBrightness = restoredBuiltinBrightness()
            if let error = applyBrightness(target.id, restoreBrightness) {
                notice = error
                refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
                return
            }
            let shouldRestoreAuto = defaults.bool(forKey: Self.savedBuiltinAutoBrightnessKey)
            defaults.removeObject(forKey: Self.savedBuiltinAutoBrightnessKey)
            var updatedAuto = current.autoBrightnessEnabled
            if shouldRestoreAuto && current.supportsAutoBrightness {
                if let autoError = applyAutoBrightness(target.id, true) {
                    notice = "已点亮「\(target.name)」，但恢复自动控制亮度失败：\(autoError)"
                } else {
                    updatedAuto = true
                    notice = "已点亮「\(target.name)」"
                }
            } else {
                notice = "已点亮「\(target.name)」"
            }
            selectedDisplaySettings = current.replacing(brightness: restoreBrightness, autoBrightnessEnabled: updatedAuto)
            lastDisplaySettingsCheck = uptime()
        } else {
            if currentBrightness > DisplaySettingsSnapshot.blackoutBrightnessThreshold {
                defaults.set(currentBrightness, forKey: Self.savedBuiltinBrightnessKey)
            }
            let hadAutoBrightness = current.supportsAutoBrightness && current.autoBrightnessEnabled == true
            if hadAutoBrightness {
                if let autoError = applyAutoBrightness(target.id, false) {
                    notice = autoError
                    refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
                    return
                }
            }
            if let error = applyBrightness(target.id, 0) {
                if hadAutoBrightness {
                    _ = applyAutoBrightness(target.id, true)
                }
                notice = error
                refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
                return
            }
            defaults.set(hadAutoBrightness, forKey: Self.savedBuiltinAutoBrightnessKey)
            selectedDisplaySettings = current.replacing(
                brightness: 0,
                autoBrightnessEnabled: hadAutoBrightness ? false : current.autoBrightnessEnabled
            )
            lastDisplaySettingsCheck = uptime()
            notice = "已熄灭「\(target.name)」"
        }
    }

    func toggleSelectedAutoBrightness() {
        guard !isChangingDisplays, let target = selectedDisplay, target.isBuiltin else { return }
        guard let current = selectedDisplaySettings, current.displayID == target.id,
              current.supportsAutoBrightness, let currentEnabled = current.autoBrightnessEnabled else { return }

        let nextEnabled = !currentEnabled
        if let error = applyAutoBrightness(target.id, nextEnabled) {
            notice = error
            refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
            return
        }

        defaults.removeObject(forKey: Self.savedBuiltinAutoBrightnessKey)

        var updatedBrightness = current.brightness
        if nextEnabled && current.isBlackedOut {
            let restoreBrightness = restoredBuiltinBrightness()
            if applyBrightness(target.id, restoreBrightness) == nil {
                updatedBrightness = restoreBrightness
            }
        }

        selectedDisplaySettings = current.replacing(brightness: updatedBrightness, autoBrightnessEnabled: nextEnabled)
        lastDisplaySettingsCheck = uptime()
        notice = nextEnabled ? "已开启「\(target.name)」自动控制亮度" : "已关闭「\(target.name)」自动控制亮度"
    }

    private func restoredBuiltinBrightness() -> Double {
        let saved = defaults.object(forKey: Self.savedBuiltinBrightnessKey) as? Double ?? Self.defaultRestoredBrightness
        if saved <= DisplaySettingsSnapshot.blackoutBrightnessThreshold {
            return Self.defaultRestoredBrightness
        }
        return min(max(saved, 0.05), 1.0)
    }

    func setSelectedColorProfile(_ profileID: String) {
        guard !isChangingDisplays, let target = selectedDisplay else { return }
        guard let current = selectedDisplaySettings, current.displayID == target.id,
              let profile = current.availableProfiles.first(where: { $0.id == profileID }) else { return }
        guard current.activeProfileID != profileID else { return }
        if let error = applyColorProfile(target.id, profile) {
            notice = error
        } else {
            notice = "已切换「\(target.name)」配置文件为 \(profile.name)"
        }
        refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
    }

    func setSelectedRefreshRate(_ modeID: Int32) {
        guard !isChangingDisplays, !isArranging, let target = selectedDisplay else { return }
        guard let current = selectedDisplaySettings, current.displayID == target.id,
              let option = current.availableRefreshRates.first(where: { $0.id == modeID }) else { return }
        guard current.activeRefreshRateModeID != modeID else { return }
        if let error = applyRefreshRate(target.id, modeID) {
            notice = error
        } else {
            notice = "已切换「\(target.name)」刷新率为 \(option.label)"
        }
        refreshSelectedDisplaySettings(force: true, refreshCatalog: false)
    }

    private func refreshSelectedDisplaySettings(force: Bool, refreshCatalog: Bool) {
        guard topology != nil, manualDisplayID != 0 else {
            if selectedDisplaySettings != nil { selectedDisplaySettings = nil }
            return
        }
        let now = uptime()
        if !force {
            guard !isAdjustingBrightness else { return }
            if selectedDisplaySettings?.displayID == manualDisplayID && now - lastDisplaySettingsCheck < 1.0 {
                return
            }
        }
        lastDisplaySettingsCheck = now
        let updated = readDisplaySettings(manualDisplayID, refreshCatalog)
        if selectedDisplay?.isBuiltin == true,
           updated.supportsBrightness,
           let brightness = updated.brightness,
           brightness > DisplaySettingsSnapshot.blackoutBrightnessThreshold {
            defaults.removeObject(forKey: Self.savedBuiltinAutoBrightnessKey)
        }
        if updated != selectedDisplaySettings {
            selectedDisplaySettings = updated
        }
    }

    var displayedStatus: String {
        if pendingMainDisplayChange != nil { return "正在切换主显示器，自动排列已暂停…" }
        if isSwitchingMode { return "正在切换显示模式，自动排列已暂停…" }
        guard snapshot != nil, enabled, permission else { return status }
        if screenLocked { return "锁屏期间自动排列已暂停" }
        return pauseReason?.message ?? status
    }

    func showPauseSettings() {
        refreshAutomationContext()
        pauseSettingsWindow.show()
    }

    func addPausedApplications(from urls: [URL]) {
        var updated = pauseSettings
        var added = 0
        for url in urls {
            guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
                  let id = bundle.bundleIdentifier else { continue }
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            if updated.add(PausedApplication(bundleID: id, name: name), ownBundleID: ownBundleID) { added += 1 }
        }
        if updated != pauseSettings { pauseSettings = updated }
        pauseSettingsMessage = added > 0 ? "已添加 \(added) 个应用" : "未添加应用：重复项目、EdgeShift 自身或无有效标识的应用会被跳过。"
    }

    func removePausedApplication(bundleID: String) {
        guard pauseSettings.applications.contains(where: { $0.bundleID == bundleID }) else { return }
        pauseSettings.remove(bundleID: bundleID)
        pauseSettingsMessage = nil
    }

    func setReserved(_ side: Side, reserved: Bool) {
        guard pauseSettings.reserves(side) != reserved else { return }
        pauseSettings.setReserved(side, reserved: reserved)
    }

    private func refreshAutomationContext() {
        guard !isArranging else { return }
        let context = foregroundMonitor.snapshot()
        let reason = PausePolicy.reason(settings: pauseSettings, context: context,
                                        displays: topology?.independentDisplays.map(\.bounds) ?? [])
        if context.application != foregroundApplication || reason != pauseReason {
            invalidateAutomation()
            foregroundApplication = context.application
            if reason != pauseReason { pauseReason = reason }
        }
    }
    func refresh(forceSettingsCatalog: Bool = false) {
        // Avoid synchronous WindowServer queries while its configuration lock is
        // held on the worker queue. The completion performs one fresh readback.
        guard !isArranging else { return }
        let newTopology = readTopology()
        if newTopology != topology {
            if newTopology?.mainID != topology?.mainID || newTopology?.displays.map(\.id) != topology?.displays.map(\.id) ||
                newTopology?.displays.map(\.mirrorSourceID) != topology?.displays.map(\.mirrorSourceID) {
                displayCycle.reset()
            }
            topology = newTopology
            invalidateAutomation()
        }
        let new = newTopology?.arrangement
        if new != snapshot {
            if new?.mainID != snapshot?.mainID || Set(new?.displays.map(\.id) ?? []) != Set(snapshot?.displays.map(\.id) ?? []) {
                displayCycle.reset()
            }
            snapshot = new
            invalidateAutomation()
        }
        let selection = newTopology?.selection(preserving: manualDisplayID) ?? 0
        let selectionChanged = selection != manualDisplayID
        if selectionChanged { manualDisplayID = selection }
        if !selectionChanged {
            refreshSelectedDisplaySettings(force: forceSettingsCatalog, refreshCatalog: forceSettingsCatalog)
        } else if forceSettingsCatalog {
            refreshSelectedDisplaySettings(force: true, refreshCatalog: true)
        }
        refreshPendingModeChange()
        refreshPendingMainDisplayChange()
        let granted = CGPreflightListenEventAccess()
        if permission != granted { permission = granted; invalidateAutomation() }
        let now = uptime()
        if now - lastScreenCaptureCheck >= 2 {
            lastScreenCaptureCheck = now
            let screenGranted = CGPreflightScreenCaptureAccess()
            if screenCapturePermission != screenGranted { screenCapturePermission = screenGranted }
        }
        refreshAutomationContext()
        if permission && notice == "请在系统设置的“隐私与安全性 → 输入监控”中开启 EdgeShift。" { notice = nil }
        let updatedStatus: String
        if newTopology == nil { updatedStatus = "暂时无法读取显示器状态，请稍后重试" }
        else if newTopology!.secondaries.isEmpty { updatedStatus = "连接至少两块显示器后可选择扩展或复制" }
        else if new == nil { updatedStatus = "没有可排列的扩展副屏，自动排列已暂停" }
        else if !enabled { updatedStatus = "自动排列已关闭" }
        else if !permission { updatedStatus = "请授予输入监控权限以启用自动排列" }
        else { updatedStatus = "\(new!.secondaries.count) 块扩展副屏可排列，复制屏幕不参与自动排列" }
        if status != updatedStatus { status = updatedStatus }
    }

    func setDisplayMode(_ mode: DisplayMode) {
        guard !isArranging, !isChangingDisplays else { return }
        let targetID = manualDisplayID
        refresh()
        guard let topology, let target = selectedDisplay, target.id == targetID else {
            notice = "显示器状态已改变，请重新选择目标副屏。"
            return
        }
        if let error = topology.modeChangeError(displayID: target.id, mode: mode) { notice = error; return }
        guard target.mode != mode else { return }
        pendingDisplayModeChange = PendingDisplayModeChange(displayID: target.id,
            mirrorSourceID: mode == .mirrored ? topology.mainID : nil, deadline: uptime() + 5)
        invalidateAutomation()
        displayCycle.reset()
        notice = "正在切换显示模式…"
        if let error = applyDisplayMode(topology, target.id, mode) {
            pendingDisplayModeChange = nil
            refresh()
            notice = error
        } else {
            refresh()
        }
    }

    func setDisplayUsage(_ usage: DisplayUsage) {
        guard !isArranging, !isChangingDisplays else { return }
        let targetID = manualDisplayID
        refresh()
        guard let topology, let target = selectedDisplay, target.id == targetID else {
            notice = "显示器状态已改变，请重新选择目标屏幕。"
            return
        }
        guard topology.usage(for: target.id) != usage else { return }

        switch usage {
        case .main:
            setMainDisplay(target.id)
        case .extended:
            if target.id == topology.mainID {
                guard let fallbackMain = topology.independentDisplays.first(where: { $0.id != target.id }) else {
                    notice = "暂无其他独立显示器可接管主屏。"
                    return
                }
                setMainDisplay(fallbackMain.id)
            } else {
                setDisplayMode(.extended)
            }
        case .mirror(let sourceID):
            if target.id != topology.mainID && sourceID == topology.mainID {
                setDisplayMode(.mirrored)
                return
            }
            if let error = topology.mirrorSourceChangeError(displayID: target.id, sourceID: sourceID) {
                notice = error
                return
            }
            let expectsMainChange = target.id == topology.mainID
            pendingDisplayModeChange = PendingDisplayModeChange(
                displayID: target.id,
                mirrorSourceID: sourceID,
                deadline: uptime() + 5,
                expectsMainChange: expectsMainChange
            )
            invalidateAutomation()
            displayCycle.reset()
            notice = "正在切换显示用途…"
            if let error = applyMirrorSource(topology, target.id, sourceID) {
                pendingDisplayModeChange = nil
                refresh()
                notice = error
            } else {
                refresh()
            }
        case .stopMirroring:
            let mirrors = topology.mirrors(of: target.id)
            guard let firstMirror = mirrors.first else { return }
            pendingDisplayModeChange = PendingDisplayModeChange(
                displayID: firstMirror.id,
                mirrorSourceID: nil,
                deadline: uptime() + 5
            )
            invalidateAutomation()
            displayCycle.reset()
            notice = "正在停止镜像…"
            if let error = applyStopMirroring(topology, target.id) {
                pendingDisplayModeChange = nil
                refresh()
                notice = error
            } else {
                refresh()
            }
        }
    }

    private func refreshPendingModeChange() {
        guard let pending = pendingDisplayModeChange else { return }
        let message: String
        if let topology, pending.isApplied(to: topology) {
            message = "显示模式已切换为\(pending.mirrorSourceID == nil ? "扩展" : "镜像")"
        } else if let topology, topology.display(for: pending.displayID) == nil {
            message = "目标副屏已断开或变为主屏，请重新选择。"
        } else if let topology, !pending.expectsMainChange, topology.mainID == pending.displayID {
            message = "目标副屏已断开或变为主屏，请重新选择。"
        } else if uptime() >= pending.deadline {
            message = "未确认显示模式切换成功，请检查系统显示器设置后重试。"
        } else { return }
        pendingDisplayModeChange = nil
        invalidateAutomation()
        cooldownUntil = uptime() + 3
        notice = message
    }

    func setMainDisplay(_ displayID: CGDirectDisplayID) {
        guard !isArranging, !isChangingDisplays else { return }
        refresh()
        guard let topology else { notice = "暂时无法读取显示器状态，请稍后重试。"; return }
        if let error = topology.mainDisplayChangeError(displayID: displayID) { notice = error; return }
        guard displayID != topology.mainID else { return }
        guard let origins = topology.originsForMainDisplay(displayID) else { notice = "显示器坐标超出可配置范围。"; return }
        pendingMainDisplayChange = PendingMainDisplayChange(displayID: displayID, origins: origins, deadline: uptime() + 5)
        invalidateAutomation()
        displayCycle.reset()
        notice = "正在切换主显示器…"
        if let error = applyMainDisplay(topology, displayID) {
            pendingMainDisplayChange = nil
            refresh()
            notice = error
        } else {
            refresh()
        }
    }

    private func refreshPendingMainDisplayChange() {
        guard let pending = pendingMainDisplayChange else { return }
        let message: String
        if let topology, topology.mainID == pending.displayID {
            message = pending.preservesLayout(in: topology) ? "主显示器已切换，原主屏现为副屏" :
                "主显示器已切换；系统同时调整了排列，请检查。"
        } else if let topology, !topology.displays.contains(where: { $0.id == pending.displayID }) {
            message = "目标显示器已断开，请重新选择主显示器。"
        } else if uptime() >= pending.deadline {
            message = "未确认主显示器切换成功，请检查系统显示器设置后重试。"
        } else { return }
        pendingMainDisplayChange = nil
        invalidateAutomation()
        cooldownUntil = uptime() + 3
        notice = message
    }
    private func tick() {
        guard !isArranging else { return }
        if pushSession.hasPush && ProcessInfo.processInfo.systemUptime - pushSession.last > 0.2 { reset() }
        guard !pushSession.hasPush else { return }
        let wasPermission = permission
        refresh()
        if permission != wasPermission { updateTap() }
    }
    func requestPermission() {
        _ = CGRequestListenEventAccess()
        refresh(); updateTap()
        if !permission {
            notice = "请在系统设置的“隐私与安全性 → 输入监控”中开启 EdgeShift。"
            if !permissionFallbackScheduled {
                permissionFallbackScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self else { return }
                    self.permissionFallbackScheduled = false
                    self.refresh()
                    if self.enabled && !self.permission { self.openPrivacy() }
                }
            }
        } else {
            notice = nil
        }
    }
    func openPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") { NSWorkspace.shared.open(url) }
    }
    func openDisplaySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Displays-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.displays"
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
        notice = "无法打开系统显示器设置。"
    }
    func requestScreenCapturePermission() {
        _ = CGRequestScreenCaptureAccess()
        lastScreenCaptureCheck = uptime()
        screenCapturePermission = CGPreflightScreenCaptureAccess()
        if !screenCapturePermission,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { notice = "登录启动设置失败：\(error.localizedDescription)" }
        refreshLogin()
    }
    func refreshLogin() { loginEnabled = SMAppService.mainApp.status == .enabled }
    private func reset() {
        pushSession.reset()
        if progress != 0 { progress = 0 }
        endPushRipple()
    }
    private func invalidateAutomation() {
        pushSession.invalidate()
        if progress != 0 { progress = 0 }
        endPushRipple()
        cancelRipplePreview()
    }
    @discardableResult
    func arrange(displayID: CGDirectDisplayID, origin: CGPoint) -> Bool {
        guard let s = snapshot, !isArranging, !isChangingDisplays else { return false }
        isArranging = true; invalidateAutomation()
        let error = DisplayManager.arrange(s, displayID: displayID, origin: origin)
        isArranging = false
        refresh()
        if let error { notice = error; return false }
        cooldownUntil = ProcessInfo.processInfo.systemUptime + 3
        notice = "显示器排列已更新"
        return true
    }
    func move(_ edge: Side) {
        move(displayID: manualDisplayID, edge: edge)
    }
    @discardableResult
    private func move(displayID: CGDirectDisplayID, edge: Side) -> Bool {
        guard let s = snapshot, let target = s.secondaries.first(where: { $0.id == displayID }) else { return false }
        let obstacles = s.displays.filter { $0.id != displayID && $0.id != s.mainID }.map(\.bounds)
        let origin = LayoutGeometry.nextAvailableOrigin(edge: edge, main: s.main, target: target.bounds, obstacles: obstacles)
        return arrange(displayID: displayID, origin: origin)
    }
    @discardableResult
    func moveAsync(displayID: CGDirectDisplayID, edge: Side, completion: @escaping (Bool) -> Void) -> Bool {
        guard let s = snapshot, !isArranging, !isChangingDisplays,
              let target = s.secondaries.first(where: { $0.id == displayID }) else { return false }
        let obstacles = s.displays.filter { $0.id != displayID && $0.id != s.mainID }.map(\.bounds)
        let origin = LayoutGeometry.nextAvailableOrigin(edge: edge, main: s.main, target: target.bounds, obstacles: obstacles)
        isArranging = true
        pushSession.invalidate()
        if progress != 0 { progress = 0 }
        cancelRipplePreview()
        return applyArrangement(s, displayID, origin) { [weak self] error in
            guard let self else { return }
            self.isArranging = false
            self.refresh()
            if let error {
                self.notice = error
                completion(false)
            } else {
                self.cooldownUntil = ProcessInfo.processInfo.systemUptime + 3
                self.notice = "显示器排列已更新"
                completion(true)
            }
        }
    }
    private func updateTap() {
        guard startsServices else { return }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes); self.source = nil }
        if let tap { CFMachPortInvalidate(tap); self.tap = nil }
        guard enabled, CGPreflightListenEventAccess() else { return }
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let model = Unmanaged<AppModel>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap = model.tap { CGEvent.tapEnable(tap: tap, enable: true) }; model.invalidateAutomation() }
            else if type == .mouseMoved { model.handle(event) }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { status = "无法监听鼠标事件，请检查输入监控权限。"; return }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
    private func withRippleOverlay(_ body: @escaping @MainActor (WaterRippleOverlay) -> Void) {
        guard startsServices else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                let overlay = self.rippleOverlay ?? {
                    let created = WaterRippleOverlay()
                    self.rippleOverlay = created
                    return created
                }()
                body(overlay)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let overlay = self.rippleOverlay ?? {
                    let created = WaterRippleOverlay()
                    self.rippleOverlay = created
                    return created
                }()
                body(overlay)
            }
        }
    }

    func previewRipple() {
        guard rippleEnabled, !screenLocked, !isChangingDisplays else { return }
        invalidateAutomation()
        let displayID = topology?.mainID ?? CGMainDisplayID()
        let previewDuration = duration
        withRippleOverlay { overlay in
            overlay.preview(displayID: displayID, duration: previewDuration)
        }
    }

    private func cancelRipplePreview() {
        guard startsServices else { return }
        DispatchQueue.main.async { [weak self] in
            self?.rippleOverlay?.cancelPreview()
        }
    }

    private func updatePushRipple(at point: CGPoint, displayID: CGDirectDisplayID, edge: Side, progress: Double) {
        isPushRippleActive = true
        withRippleOverlay { overlay in
            overlay.updatePush(at: point, displayID: displayID, edge: edge, progress: progress)
        }
    }

    private func endPushRipple() {
        guard isPushRippleActive else { return }
        isPushRippleActive = false
        withRippleOverlay { overlay in
            overlay.endPush()
        }
    }

    private func triggerHighlightRipple(at point: CGPoint, displayID: CGDirectDisplayID, edge: Side) {
        isPushRippleActive = false
        withRippleOverlay { overlay in
            overlay.triggerHighlightWave(at: point, displayID: displayID, edge: edge)
        }
    }

    private func triggerSwitchRipples(_ event: SwitchRippleEvent) {
        isPushRippleActive = false
        if let onSwitchRipple {
            onSwitchRipple(event)
            return
        }
        withRippleOverlay { overlay in
            overlay.triggerSwitchRipples(
                mainPoint: event.mainPoint, mainDisplayID: event.mainDisplayID, mainEdge: event.mainEdge,
                secondaryPoint: event.secondaryPoint, secondaryDisplayID: event.secondaryDisplayID, secondaryEdge: event.secondaryEdge
            )
        }
    }

    func finishAutomaticSwitch(target: CGDirectDisplayID, previousSnapshot s: DisplaySnapshot,
                               edge: Side, point p: CGPoint, succeeded ok: Bool) {
        if rippleOverlay != nil {
            withRippleOverlay { $0.endDisplayTransition() }
        }
        if ok && snapshot != s {
            displayCycle.didMove(target)
            if rippleEnabled && !screenLocked && topology?.mainID == s.mainID {
                if let targetBounds = snapshot?.displays.first(where: { $0.id == target })?.bounds {
                    let secondary = LayoutGeometry.switchedSecondaryWaveOrigin(
                        pushPoint: p, edge: edge, targetBounds: targetBounds)
                    triggerSwitchRipples(SwitchRippleEvent(
                        mainDisplayID: s.mainID, mainEdge: edge, mainPoint: p,
                        secondaryDisplayID: target, secondaryEdge: secondary.edge, secondaryPoint: secondary.point
                    ))
                } else {
                    triggerHighlightRipple(at: p, displayID: s.mainID, edge: edge)
                }
                return
            }
        }
        endPushRipple()
    }

    private func stopAllRipples() {
        isPushRippleActive = false
        guard startsServices else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { rippleOverlay?.stopAll() }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.rippleOverlay?.stopAll()
            }
        }
    }

    private func handle(_ event: CGEvent) {
        // Preserve the charged surface until the in-flight transaction finishes.
        // Further mouse input cannot cancel a configuration already being applied.
        guard !isArranging else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let p = event.location

        guard automaticReady, now >= cooldownUntil, let s = snapshot,
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              !CGEventSource.buttonState(.combinedSessionState, button: .right),
              !CGEventSource.buttonState(.combinedSessionState, button: .center) else { reset(); return }
        let dx = CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
        let dy = CGFloat(event.getIntegerValueField(.mouseEventDeltaY))
        if dx == 0 && dy == 0 { return }
        guard let edge = LayoutGeometry.outwardEdge(point: p, deltaX: dx, deltaY: dy, main: s.main),
              !s.secondaries.contains(where: { LayoutGeometry.traversable(edge: edge, at: p, main: s.main, secondary: $0.bounds) }),
              !pauseSettings.reservedSides.contains(edge) else { reset(); return }
        progress = pushSession.update(edge: edge, time: now, duration: duration, allowed: automaticReady)
        if progress >= 1 {
            cooldownUntil = now + 3
            pushSession.reset()
            if progress != 0 { progress = 0 }
            let ticket = pushSession.generation
            let ids = s.secondaries.map(\.id)
            guard let target = displayCycle.next(in: ids) else { endPushRipple(); return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // The app can change after the final mouse event but before this
                // block runs. Refresh both protection and display geometry here.
                self.refresh()
                guard self.pushSession.permitsQueuedMove(ticket: ticket, allowed: self.automaticReady),
                      self.snapshot == s else {
                    self.endPushRipple()
                    return
                }
                if self.rippleEnabled {
                    self.withRippleOverlay { $0.beginDisplayTransition() }
                }
                let started = self.moveAsync(displayID: target, edge: edge) { [weak self] ok in
                    self?.finishAutomaticSwitch(target: target, previousSnapshot: s, edge: edge, point: p, succeeded: ok)
                }
                if !started {
                    if self.rippleOverlay != nil { self.withRippleOverlay { $0.endDisplayTransition() } }
                    self.endPushRipple()
                }
            }
        } else if rippleEnabled {
            updatePushRipple(at: p, displayID: s.mainID, edge: edge, progress: progress)
        } else {
            endPushRipple()
        }
    }
}
