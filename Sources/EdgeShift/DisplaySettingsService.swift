import Foundation
import CoreGraphics
import ColorSync
import Darwin

enum DisplaySettingsService {
    private typealias CanChangeBrightnessFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias HasAutoBrightnessFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetAutoBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32
    private typealias SetAutoBrightnessFn = @convention(c) (CGDirectDisplayID, Bool) -> Int32

    private struct BrightnessBridge {
        let canChange: CanChangeBrightnessFn?
        let get: GetBrightnessFn?
        let set: SetBrightnessFn?
        let hasAutoBrightness: HasAutoBrightnessFn?
        let getAutoBrightness: GetAutoBrightnessFn?
        let setAutoBrightness: SetAutoBrightnessFn?

        static let shared: BrightnessBridge = {
            guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) else {
                return BrightnessBridge(
                    canChange: nil,
                    get: nil,
                    set: nil,
                    hasAutoBrightness: nil,
                    getAutoBrightness: nil,
                    setAutoBrightness: nil
                )
            }
            let canChange = dlsym(handle, "DisplayServicesCanChangeBrightness").map {
                unsafeBitCast($0, to: CanChangeBrightnessFn.self)
            }
            let get = dlsym(handle, "DisplayServicesGetBrightness").map {
                unsafeBitCast($0, to: GetBrightnessFn.self)
            }
            let set = dlsym(handle, "DisplayServicesSetBrightness").map {
                unsafeBitCast($0, to: SetBrightnessFn.self)
            }
            let hasAutoBrightness = dlsym(handle, "DisplayServicesHasAmbientLightCompensation").map {
                unsafeBitCast($0, to: HasAutoBrightnessFn.self)
            }
            let getAutoBrightness = dlsym(handle, "DisplayServicesAmbientLightCompensationEnabled").map {
                unsafeBitCast($0, to: GetAutoBrightnessFn.self)
            }
            let setAutoBrightness = dlsym(handle, "DisplayServicesEnableAmbientLightCompensation").map {
                unsafeBitCast($0, to: SetAutoBrightnessFn.self)
            }
            return BrightnessBridge(
                canChange: canChange,
                get: get,
                set: set,
                hasAutoBrightness: hasAutoBrightness,
                getAutoBrightness: getAutoBrightness,
                setAutoBrightness: setAutoBrightness
            )
        }()
    }

    private final class InstalledProfileCollector {
        var profiles: [DisplayColorProfile] = []
        var seenPaths: Set<String> = []
    }

    private static let cacheLock = NSLock()
    private static var cachedInstalledProfiles: [DisplayColorProfile] = []
    private static var lastInstalledScan: TimeInterval = -100

    static func snapshot(for displayID: CGDirectDisplayID, forceRefreshCatalog: Bool = false) -> DisplaySettingsSnapshot {
        let (supportsBrightness, brightness) = readBrightness(for: displayID)
        let (supportsAutoBrightness, autoBrightnessEnabled) = readAutoBrightness(for: displayID)
        let (activeProfileID, availableProfiles) = readColorProfiles(for: displayID, forceRefreshCatalog: forceRefreshCatalog)
        let (activeRefreshRateModeID, availableRefreshRates) = readRefreshRates(for: displayID)
        return DisplaySettingsSnapshot(
            displayID: displayID,
            supportsBrightness: supportsBrightness,
            brightness: brightness,
            supportsAutoBrightness: supportsAutoBrightness,
            autoBrightnessEnabled: autoBrightnessEnabled,
            activeProfileID: activeProfileID,
            availableProfiles: availableProfiles,
            activeRefreshRateModeID: activeRefreshRateModeID,
            availableRefreshRates: availableRefreshRates
        )
    }

    static func readRefreshRates(for displayID: CGDirectDisplayID) -> (activeModeID: Int32?, options: [DisplayRefreshRateOption]) {
        guard let current = CGDisplayCopyDisplayMode(displayID) else {
            return (nil, [])
        }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let allModes = (CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []
        let sameResolution = allModes.filter {
            $0.isUsableForDesktopGUI() &&
            $0.width == current.width &&
            $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth &&
            $0.pixelHeight == current.pixelHeight &&
            $0.refreshRate > 0
        }

        // Deduplicate modes that share the same refresh rate (rounded to 0.01 Hz),
        // keeping the exact active mode or closest flag match.
        var byRateBucket: [Int: CGDisplayMode] = [:]
        let currentMask = current.ioFlags & ~UInt32(0x4)
        for mode in sameResolution {
            let bucket = Int((mode.refreshRate * 100).rounded())
            if let existing = byRateBucket[bucket] {
                if mode.ioDisplayModeID == current.ioDisplayModeID {
                    byRateBucket[bucket] = mode
                } else if existing.ioDisplayModeID != current.ioDisplayModeID {
                    let modeMatches = (mode.ioFlags & ~UInt32(0x4)) == currentMask
                    let existingMatches = (existing.ioFlags & ~UInt32(0x4)) == currentMask
                    if modeMatches && !existingMatches {
                        byRateBucket[bucket] = mode
                    }
                }
            } else {
                byRateBucket[bucket] = mode
            }
        }

        if current.refreshRate > 0 {
            let currentBucket = Int((current.refreshRate * 100).rounded())
            if byRateBucket[currentBucket]?.ioDisplayModeID != current.ioDisplayModeID {
                byRateBucket[currentBucket] = current
            }
        }

        let options = byRateBucket.values
            .sorted { $0.refreshRate > $1.refreshRate }
            .map { mode in
                DisplayRefreshRateOption(
                    id: mode.ioDisplayModeID,
                    hertz: mode.refreshRate,
                    label: formatRefreshRate(mode.refreshRate)
                )
            }

        let activeID = options.contains(where: { $0.id == current.ioDisplayModeID })
            ? current.ioDisplayModeID
            : options.first?.id
        return (activeID, options)
    }

    static func setRefreshRate(displayID: CGDirectDisplayID, modeID: Int32) -> String? {
        guard let current = CGDisplayCopyDisplayMode(displayID) else {
            return "无法读取目标显示器当前模式。"
        }
        if current.ioDisplayModeID == modeID { return nil }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let allModes = (CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []
        guard let target = allModes.first(where: {
            $0.ioDisplayModeID == modeID &&
            $0.width == current.width &&
            $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth &&
            $0.pixelHeight == current.pixelHeight
        }) else {
            return "该刷新率模式已不可用，请重新选择。"
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return "无法开始显示器配置。"
        }
        let result = CGConfigureDisplayWithDisplayMode(config, displayID, target, nil)
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return "无法设置刷新率（\(result.rawValue)）。"
        }
        let complete = CGCompleteDisplayConfiguration(config, .permanently)
        guard complete == .success else {
            return "无法应用刷新率（\(complete.rawValue)）。"
        }
        return nil
    }

    private static func formatRefreshRate(_ hertz: Double) -> String {
        let rounded = hertz.rounded()
        if abs(hertz - rounded) < 0.05 {
            return "\(Int(rounded)) Hz"
        }
        return String(format: "%.2f Hz", hertz)
    }

    static func readBrightness(for displayID: CGDirectDisplayID) -> (supported: Bool, value: Double?) {
        let bridge = BrightnessBridge.shared
        guard let canChange = bridge.canChange, let get = bridge.get, canChange(displayID) else {
            return (false, nil)
        }
        var value: Float = 0
        guard get(displayID, &value) == 0 else {
            return (false, nil)
        }
        return (true, Double(min(max(value, 0), 1)))
    }

    static func setBrightness(displayID: CGDirectDisplayID, value: Double) -> String? {
        let bridge = BrightnessBridge.shared
        guard let canChange = bridge.canChange, let set = bridge.set, canChange(displayID) else {
            return "该显示器不支持原生亮度调节。"
        }
        let clamped = Float(min(max(value, 0), 1))
        let result = set(displayID, clamped)
        guard result == 0 else {
            return "无法调整显示器亮度（\(result)）。"
        }
        return nil
    }

    static func readAutoBrightness(for displayID: CGDirectDisplayID) -> (supported: Bool, enabled: Bool?) {
        let bridge = BrightnessBridge.shared
        guard let hasAuto = bridge.hasAutoBrightness,
              let getAuto = bridge.getAutoBrightness,
              hasAuto(displayID) else {
            return (false, nil)
        }
        var enabled = false
        guard getAuto(displayID, &enabled) == 0 else {
            return (false, nil)
        }
        return (true, enabled)
    }

    static func setAutoBrightness(displayID: CGDirectDisplayID, enabled: Bool) -> String? {
        let bridge = BrightnessBridge.shared
        guard let hasAuto = bridge.hasAutoBrightness,
              let setAuto = bridge.setAutoBrightness,
              hasAuto(displayID) else {
            return "该显示器不支持自动控制亮度。"
        }
        let result = setAuto(displayID, enabled)
        guard result == 0 else {
            return "无法切换自动控制亮度（\(result)）。"
        }
        return nil
    }

    static func fallbackDisplayName(for displayID: CGDirectDisplayID) -> String? {
        guard let info = deviceInfo(for: displayID) else { return nil }
        if let factoryEntry = defaultFactoryEntry(in: info),
           let factoryURL = factoryEntry[kColorSyncDeviceProfileURL.takeUnretainedValue() as String] as? URL,
           let description = profileDescription(for: factoryURL),
           !description.isEmpty {
            return description
        }
        if let desc = info[kColorSyncDeviceDescription.takeUnretainedValue() as String] as? String, !desc.isEmpty {
            return desc
        }
        return nil
    }

    static func readColorProfiles(for displayID: CGDirectDisplayID,
                                  forceRefreshCatalog: Bool = false) -> (activeID: String?, profiles: [DisplayColorProfile]) {
        guard let info = deviceInfo(for: displayID) else {
            return (nil, [])
        }

        let factoryDict = info[kColorSyncFactoryProfiles.takeUnretainedValue() as String] as? [AnyHashable: Any]
        let defaultKeyObj = factoryDict?[kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String]
        let defaultKeyStr = defaultKeyObj.map { "\($0)" }

        let factoryEntry = lookupValue(in: factoryDict, keyObj: defaultKeyObj, keyStr: defaultKeyStr) as? [String: Any]
        let factoryURL = factoryEntry?[kColorSyncDeviceProfileURL.takeUnretainedValue() as String] as? URL
        let factoryBaseName: String = {
            if let url = factoryURL, let desc = profileDescription(for: url), !desc.isEmpty {
                return desc
            }
            if let modeDesc = factoryEntry?[kColorSyncDeviceModeDescription.takeUnretainedValue() as String] as? String,
               !modeDesc.isEmpty {
                return modeDesc
            }
            return "显示器默认"
        }()

        var profiles: [DisplayColorProfile] = []
        var seenPaths: Set<String> = []

        if factoryEntry != nil || factoryURL != nil {
            profiles.append(DisplayColorProfile(
                id: DisplayColorProfile.factoryDefaultID,
                name: "\(factoryBaseName)（默认）",
                url: factoryURL,
                isFactoryDefault: true
            ))
            if let path = factoryURL?.standardizedFileURL.path {
                seenPaths.insert(path)
            }
        }

        let installed = installedDisplayProfiles(forceRefresh: forceRefreshCatalog)
        for profile in installed {
            guard !seenPaths.contains(profile.id) else { continue }
            seenPaths.insert(profile.id)
            profiles.append(profile)
        }

        let customDict = info[kColorSyncCustomProfiles.takeUnretainedValue() as String] as? [AnyHashable: Any]
        let customURL = (lookupValue(in: customDict, keyObj: defaultKeyObj, keyStr: defaultKeyStr) as? URL)
            ?? (customDict?[kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String] as? URL)

        let activeID: String?
        if let customURL {
            let customPath = customURL.standardizedFileURL.path
            if let factoryPath = factoryURL?.standardizedFileURL.path, factoryPath == customPath {
                activeID = DisplayColorProfile.factoryDefaultID
            } else {
                if !seenPaths.contains(customPath) {
                    let customName = profileDescription(for: customURL) ?? customURL.deletingPathExtension().lastPathComponent
                    profiles.insert(
                        DisplayColorProfile(id: customPath, name: customName, url: customURL, isFactoryDefault: false),
                        at: profiles.first?.isFactoryDefault == true ? 1 : 0
                    )
                }
                activeID = customPath
            }
        } else {
            activeID = profiles.first?.id
        }

        return (activeID, profiles)
    }

    static func setColorProfile(displayID: CGDirectDisplayID, profile: DisplayColorProfile) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return "找不到目标显示器的色彩配置标识。"
        }
        let defaultIDKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue()
        let payload: [CFString: Any]
        if profile.isFactoryDefault {
            payload = [defaultIDKey: kCFNull!]
        } else if let url = profile.url {
            payload = [defaultIDKey: url as CFURL]
        } else {
            return "无效的颜色描述文件路径。"
        }
        let ok = ColorSyncDeviceSetCustomProfiles(
            kColorSyncDisplayDeviceClass.takeUnretainedValue(),
            uuid,
            payload as CFDictionary
        )
        guard ok else {
            return "无法切换颜色描述文件，请重试。"
        }
        return nil
    }

    private static func deviceInfo(for displayID: CGDirectDisplayID) -> [String: Any]? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?
            .takeRetainedValue() as? [String: Any]
    }

    private static func defaultFactoryEntry(in info: [String: Any]) -> [String: Any]? {
        let factoryDict = info[kColorSyncFactoryProfiles.takeUnretainedValue() as String] as? [AnyHashable: Any]
        let defaultKeyObj = factoryDict?[kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String]
        let defaultKeyStr = defaultKeyObj.map { "\($0)" }
        return lookupValue(in: factoryDict, keyObj: defaultKeyObj, keyStr: defaultKeyStr) as? [String: Any]
    }

    private static func lookupValue(in dict: [AnyHashable: Any]?, keyObj: Any?, keyStr: String?) -> Any? {
        guard let dict else { return nil }
        if let hashable = keyObj as? AnyHashable, let val = dict[hashable] {
            return val
        }
        if let keyStr, let val = dict[keyStr] {
            return val
        }
        return nil
    }

    private static func profileDescription(for url: URL) -> String? {
        guard let profile = ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue() else { return nil }
        return ColorSyncProfileCopyDescriptionString(profile)?.takeRetainedValue() as String?
    }

    private static func installedDisplayProfiles(forceRefresh: Bool) -> [DisplayColorProfile] {
        let now = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        if !forceRefresh, !cachedInstalledProfiles.isEmpty, now - lastInstalledScan < 10 {
            let result = cachedInstalledProfiles
            cacheLock.unlock()
            return result
        }
        cacheLock.unlock()

        let collector = InstalledProfileCollector()
        let callback: ColorSyncProfileIterateCallback = { dict, userInfo in
            guard let userInfo,
                  let dict = dict as? [String: Any],
                  let profileClass = dict[kColorSyncProfileClass.takeUnretainedValue() as String] as? String,
                  profileClass == "mntr",
                  let url = dict[kColorSyncProfileURL.takeUnretainedValue() as String] as? URL else {
                return true
            }
            let path = url.standardizedFileURL.path
            let box = Unmanaged<InstalledProfileCollector>.fromOpaque(userInfo).takeUnretainedValue()
            guard !box.seenPaths.contains(path) else { return true }
            box.seenPaths.insert(path)
            let name = (dict[kColorSyncProfileDescription.takeUnretainedValue() as String] as? String)
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? url.deletingPathExtension().lastPathComponent
            box.profiles.append(DisplayColorProfile(id: path, name: name, url: url, isFactoryDefault: false))
            return true
        }
        ColorSyncIterateInstalledProfiles(callback, nil, Unmanaged.passUnretained(collector).toOpaque(), nil)

        let sorted = collector.profiles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        cacheLock.lock()
        cachedInstalledProfiles = sorted
        lastInstalledScan = now
        cacheLock.unlock()
        return sorted
    }
}
