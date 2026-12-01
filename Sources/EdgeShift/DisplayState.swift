import Foundation
import CoreGraphics

enum DisplayMode: String, CaseIterable {
    case extended = "扩展"
    case mirrored = "复制"
}

enum DisplayUsage: Hashable {
    case main
    case extended
    case mirror(sourceID: CGDirectDisplayID)
    case stopMirroring
}

struct DisplayItem: Equatable, Identifiable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let name: String
}

struct ConnectedDisplay: Equatable, Identifiable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let name: String
    let isActive: Bool
    let mirrorSourceID: CGDirectDisplayID?
    let isBuiltin: Bool

    init(id: CGDirectDisplayID, bounds: CGRect, name: String,
         isActive: Bool, mirrorSourceID: CGDirectDisplayID?, isBuiltin: Bool = false) {
        self.id = id
        self.bounds = bounds
        self.name = name
        self.isActive = isActive
        self.mirrorSourceID = mirrorSourceID
        self.isBuiltin = isBuiltin
    }

    var mode: DisplayMode { mirrorSourceID == nil ? .extended : .mirrored }
    var isMirrored: Bool { mirrorSourceID != nil }
    var item: DisplayItem { DisplayItem(id: id, bounds: bounds, name: name) }
}

struct DisplayColorProfile: Equatable, Identifiable {
    static let factoryDefaultID = "factory"

    let id: String
    let name: String
    let url: URL?
    let isFactoryDefault: Bool
}

struct DisplayRefreshRateOption: Equatable, Identifiable {
    let id: Int32
    let hertz: Double
    let label: String
}

struct DisplaySettingsSnapshot: Equatable {
    static let blackoutBrightnessThreshold: Double = 0.005

    let displayID: CGDirectDisplayID
    let supportsBrightness: Bool
    let brightness: Double?
    let supportsAutoBrightness: Bool
    let autoBrightnessEnabled: Bool?
    let activeProfileID: String?
    let availableProfiles: [DisplayColorProfile]
    let activeRefreshRateModeID: Int32?
    let availableRefreshRates: [DisplayRefreshRateOption]

    init(displayID: CGDirectDisplayID,
         supportsBrightness: Bool,
         brightness: Double?,
         supportsAutoBrightness: Bool = false,
         autoBrightnessEnabled: Bool? = nil,
         activeProfileID: String?,
         availableProfiles: [DisplayColorProfile],
         activeRefreshRateModeID: Int32? = nil,
         availableRefreshRates: [DisplayRefreshRateOption] = []) {
        self.displayID = displayID
        self.supportsBrightness = supportsBrightness
        self.brightness = brightness
        self.supportsAutoBrightness = supportsAutoBrightness
        self.autoBrightnessEnabled = autoBrightnessEnabled
        self.activeProfileID = activeProfileID
        self.availableProfiles = availableProfiles
        self.activeRefreshRateModeID = activeRefreshRateModeID
        self.availableRefreshRates = availableRefreshRates
    }

    var isBlackedOut: Bool {
        guard supportsBrightness, let brightness else { return false }
        return brightness <= Self.blackoutBrightnessThreshold
    }

    func replacing(brightness: Double?) -> DisplaySettingsSnapshot {
        DisplaySettingsSnapshot(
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

    func replacing(brightness: Double?, autoBrightnessEnabled: Bool?) -> DisplaySettingsSnapshot {
        DisplaySettingsSnapshot(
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

    func replacing(autoBrightnessEnabled: Bool?) -> DisplaySettingsSnapshot {
        DisplaySettingsSnapshot(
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
}

struct DisplaySnapshot: Equatable {
    let mainID: CGDirectDisplayID
    let displays: [DisplayItem]
    // Keep numbering consistent with the full connected list in mixed mode.
    let displayNumbers: [CGDirectDisplayID: Int]
    var main: CGRect { displays.first(where: { $0.id == mainID })!.bounds }
    var secondaries: [DisplayItem] { displays.filter { $0.id != mainID } }
    func number(for id: CGDirectDisplayID) -> Int { displayNumbers[id] ?? 0 }
}

struct DisplayTopology: Equatable {
    let mainID: CGDirectDisplayID
    // Preserve the order returned by CGGetOnlineDisplayList, including mirrors.
    let displays: [ConnectedDisplay]
    var secondaries: [ConnectedDisplay] { displays.filter { $0.id != mainID } }
    var independentDisplays: [ConnectedDisplay] { displays.filter { $0.isActive && $0.mirrorSourceID == nil } }
    func display(for id: CGDirectDisplayID) -> ConnectedDisplay? { displays.first { $0.id == id } }
    func mirrors(of sourceID: CGDirectDisplayID) -> [ConnectedDisplay] { displays.filter { $0.mirrorSourceID == sourceID } }
    func number(for id: CGDirectDisplayID) -> Int { (displays.firstIndex { $0.id == id } ?? -1) + 1 }

    var arrangement: DisplaySnapshot? {
        let independent = independentDisplays
        guard independent.count >= 2, independent.contains(where: { $0.id == mainID }) else { return nil }
        return DisplaySnapshot(mainID: mainID, displays: independent.map(\.item),
                               displayNumbers: Dictionary(uniqueKeysWithValues: displays.enumerated().map { ($0.element.id, $0.offset + 1) }))
    }

    func selection(preserving id: CGDirectDisplayID) -> CGDirectDisplayID {
        if displays.contains(where: { $0.id == id }) { return id }
        return secondaries.first?.id ?? displays.first?.id ?? 0
    }

    func modeChangeError(displayID: CGDirectDisplayID, mode: DisplayMode) -> String? {
        guard let target = secondaries.first(where: { $0.id == displayID }) else { return "找不到目标副屏，请重新选择。" }
        guard independentDisplays.contains(where: { $0.id == mainID }) else { return "主屏状态暂不可用，请稍后重试。" }
        if mode == .mirrored && displays.contains(where: { $0.mirrorSourceID == target.id }) {
            return "此显示器正在作为其他屏幕的复制源，请先解除这些屏幕的复制关系。"
        }
        return nil
    }

    func usage(for displayID: CGDirectDisplayID) -> DisplayUsage? {
        guard let display = display(for: displayID) else { return nil }
        if display.id == mainID { return .main }
        if let sourceID = display.mirrorSourceID { return .mirror(sourceID: sourceID) }
        return .extended
    }

    func availableUsages(for displayID: CGDirectDisplayID) -> [DisplayUsage] {
        guard displays.count >= 2, let display = display(for: displayID) else { return [] }
        let otherIndependents = independentDisplays.filter { $0.id != displayID }
        let hasMirrorsOfSelf = !mirrors(of: displayID).isEmpty

        if display.id == mainID {
            var result: [DisplayUsage] = [.main]
            if !otherIndependents.isEmpty {
                result.append(.extended)
                if !hasMirrorsOfSelf {
                    result.append(contentsOf: otherIndependents.map { .mirror(sourceID: $0.id) })
                }
            } else if hasMirrorsOfSelf {
                result.append(.stopMirroring)
            }
            return result
        }

        if display.isMirrored {
            var result: [DisplayUsage] = [.extended]
            for other in otherIndependents {
                result.append(.mirror(sourceID: other.id))
            }
            if let sourceID = display.mirrorSourceID, !result.contains(.mirror(sourceID: sourceID)) {
                result.append(.mirror(sourceID: sourceID))
            }
            return result
        }

        var result: [DisplayUsage] = [.main, .extended]
        if !hasMirrorsOfSelf {
            result.append(contentsOf: otherIndependents.map { .mirror(sourceID: $0.id) })
        }
        return result
    }

    func mirrorSourceChangeError(displayID: CGDirectDisplayID, sourceID: CGDirectDisplayID?) -> String? {
        guard let target = display(for: displayID) else { return "找不到目标显示器，请重新选择。" }
        if let sourceID {
            guard sourceID != displayID else { return "显示器不能镜像自身。" }
            guard independentDisplays.contains(where: { $0.id == sourceID }) else {
                return "目标镜像来源当前不可用，请重新选择。"
            }
            if displays.contains(where: { $0.mirrorSourceID == target.id }) {
                return "此显示器正在作为其他屏幕的镜像源，请先解除这些屏幕的镜像关系。"
            }
            return nil
        }
        guard displayID != mainID else { return "主显示器无需解除镜像。" }
        return nil
    }

    func originsForMirroringMain(to newMainID: CGDirectDisplayID) -> [DisplayOrigin]? {
        guard newMainID != mainID,
              mainDisplayChangeError(displayID: newMainID) == nil,
              let target = displays.first(where: { $0.id == newMainID }) else { return nil }
        // Exclude the current main display because it will become a mirror of newMainID
        // in the same transaction; configuring a mirror's origin would detach it from mirroring.
        let remaining = independentDisplays.filter { $0.id != mainID && $0.id != newMainID } + [target]
        var origins: [DisplayOrigin] = []
        for display in remaining {
            guard let x = Int32(exactly: (display.bounds.minX - target.bounds.minX).rounded()),
                  let y = Int32(exactly: (display.bounds.minY - target.bounds.minY).rounded()) else { return nil }
            origins.append(DisplayOrigin(displayID: display.id, x: x, y: y))
        }
        return origins
    }

    func mainDisplayChangeError(displayID: CGDirectDisplayID) -> String? {
        guard let target = displays.first(where: { $0.id == displayID }) else { return "找不到目标显示器，请重新选择。" }
        guard target.mirrorSourceID == nil else { return "请先将该屏幕切回扩展，再设为主显示器。" }
        guard target.isActive, independentDisplays.contains(where: { $0.id == mainID }) else {
            return "显示器暂未就绪，请稍后重试。"
        }
        return nil
    }

    func originsForMainDisplay(_ displayID: CGDirectDisplayID) -> [DisplayOrigin]? {
        guard mainDisplayChangeError(displayID: displayID) == nil,
              let target = displays.first(where: { $0.id == displayID }) else { return nil }
        // Translate the entire independent desktop; never configure a mirror's
        // origin, because doing so would remove it from its mirroring set.
        let ordered = independentDisplays.filter { $0.id != displayID } + [target]
        var origins: [DisplayOrigin] = []
        for display in ordered {
            guard let x = Int32(exactly: (display.bounds.minX - target.bounds.minX).rounded()),
                  let y = Int32(exactly: (display.bounds.minY - target.bounds.minY).rounded()) else { return nil }
            origins.append(DisplayOrigin(displayID: display.id, x: x, y: y))
        }
        return origins
    }
}

struct DisplayOrigin: Equatable {
    let displayID: CGDirectDisplayID
    let x: Int32
    let y: Int32
}

struct PendingMainDisplayChange {
    let displayID: CGDirectDisplayID
    let origins: [DisplayOrigin]
    let deadline: TimeInterval

    func preservesLayout(in topology: DisplayTopology) -> Bool {
        origins.allSatisfy { origin in
            topology.independentDisplays.first(where: { $0.id == origin.displayID })?.bounds.origin ==
                CGPoint(x: Int(origin.x), y: Int(origin.y))
        }
    }
}

struct PendingDisplayModeChange {
    let displayID: CGDirectDisplayID
    let mirrorSourceID: CGDirectDisplayID?
    let deadline: TimeInterval
    let expectsMainChange: Bool

    init(displayID: CGDirectDisplayID, mirrorSourceID: CGDirectDisplayID?,
         deadline: TimeInterval, expectsMainChange: Bool = false) {
        self.displayID = displayID
        self.mirrorSourceID = mirrorSourceID
        self.deadline = deadline
        self.expectsMainChange = expectsMainChange
    }

    func isApplied(to topology: DisplayTopology) -> Bool {
        guard let display = topology.secondaries.first(where: { $0.id == displayID }) else { return false }
        return display.mirrorSourceID == mirrorSourceID && (mirrorSourceID != nil || display.isActive)
    }
}
