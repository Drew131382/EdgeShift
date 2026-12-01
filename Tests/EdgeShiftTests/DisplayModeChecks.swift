import Foundation
import CoreGraphics
#if !EDGESHIFT_STANDALONE
@testable import EdgeShift
#endif

// Shared by XCTest and the Command Line Tools runner; all display writes are mocked.
enum DisplayModeChecks {
    static func arrangementTransaction(expect: @escaping (Bool, String) -> Void) {
        let suite = "org.edgeshift.arrangementchecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "enabled")
        var observed: DisplayTopology? = topology([display(1), display(2)])
        var reads = 0
        var pending: ((String?) -> Void)?
        var queued = true
        var results: [Bool] = []
        let model = AppModel(defaults: defaults, startsServices: false, readTopology: {
            reads += 1
            return observed
        }, applyArrangement: { _, id, origin, completion in
            expect(id == 2 && origin == CGPoint(x: -1920, y: 0), "异步排列使用选中的目标与合法位置")
            if queued { pending = completion; return true }
            completion("模拟立即拒绝")
            return false
        })
        expect(model.moveAsync(displayID: 2, edge: .left) { results.append($0) }, "有效排列进入异步配置")
        let before = reads
        model.refresh()
        model.refresh()
        expect(reads == before, "配置过程中不在主线程轮询 WindowServer")
        expect(!model.moveAsync(displayID: 2, edge: .left) { results.append($0) }, "配置期间拒绝重复排列")
        observed = topology([display(1), display(2, origin: CGPoint(x: -1920, y: 0))])
        pending?(nil)
        pending = nil
        expect(results == [true] && reads > before && model.snapshot?.secondaries.first?.bounds.minX == -1920,
               "完成后恢复查询并回读真实排列")
        expect(model.moveAsync(displayID: 2, edge: .left) { results.append($0) }, "完成后可以接收下一次请求")
        pending?("模拟提交失败")
        pending = nil
        expect(results == [true, false] && model.notice == "模拟提交失败", "提交失败不会伪报成功")
        queued = false
        expect(!model.moveAsync(displayID: 2, edge: .left) { results.append($0) }, "立即拒绝返回未启动")
        let after = reads
        model.refresh()
        expect(reads > after && results == [true, false, false], "立即失败后仍恢复查询")
    }

    static func display(_ id: CGDirectDisplayID, source: CGDirectDisplayID? = nil, active: Bool = true,
                        origin: CGPoint? = nil) -> ConnectedDisplay {
        ConnectedDisplay(id: id, bounds: CGRect(origin: origin ?? CGPoint(x: Int((source ?? id) - 1) * 1920, y: 0),
                                               size: CGSize(width: 1920, height: 1080)),
                         name: "屏幕 \(id)", isActive: active, mirrorSourceID: source)
    }

    static func topology(_ displays: [ConnectedDisplay], mainID: CGDirectDisplayID = 1) -> DisplayTopology {
        DisplayTopology(mainID: mainID, displays: displays)
    }

    static func classification(expect: (Bool, String) -> Void) {
        let extended = topology([display(1), display(2)])
        expect(extended.arrangement?.secondaries.map(\.id) == [2], "双屏扩展可排列")
        for active in [false, true] {
            let mirrored = topology([display(1), display(2, source: 1, active: active)])
            expect(mirrored.secondaries.map(\.id) == [2], "硬件和软件复制屏幕都保留在选择器中")
            expect(mirrored.arrangement == nil, "全部复制时无独立扩展副屏")
            expect(mirrored.selection(preserving: 2) == 2, "复制后保留选中屏幕")
        }
        let mixed = topology([display(1), display(2, source: 1), display(3)])
        expect(mixed.arrangement?.displays.map(\.id) == [1, 3], "混合模式排除复制屏幕")
        expect(mixed.arrangement?.number(for: 3) == 3, "混合模式编号与选择器一致")
        expect(mixed.selection(preserving: 3) == 3, "保留仍连接的选择")
        expect(mixed.selection(preserving: 1) == 1, "支持保留主屏选择")
        expect(mixed.selection(preserving: 99) == 2, "断开的选择回退到首块副屏")
        expect(topology([display(1)]).selection(preserving: 2) == 1, "单屏时选中唯一显示器以便调整设置")
        expect(topology([]).selection(preserving: 2) == 0, "无显示器时清空选择")
        expect(topology([display(1), display(2, active: false)]).arrangement == nil, "非活动屏幕不参与排列")
        expect(topology([display(2)]).arrangement == nil, "主屏缺失时不生成排列快照")
        let source = topology([display(1), display(2), display(3, source: 2)])
        expect(source.arrangement?.secondaries.map(\.id) == [2], "其他复制组的源仍代表一个独立桌面")
        expect(source.modeChangeError(displayID: 2, mode: .mirrored) != nil, "不能将复制源改为复制屏幕")
        expect(source.modeChangeError(displayID: 3, mode: .extended) == nil, "可单独解除复制关系")
    }

    static func configuration(expect: (Bool, String) -> Void) {
        let extended = topology([display(1), display(2), display(3)])
        let mixed = topology([display(1), display(2, source: 1), display(3)])
        var writes: [(CGDirectDisplayID, CGDirectDisplayID)] = []
        let apply: (CGDirectDisplayID, CGDirectDisplayID) -> String? = { writes.append(($0, $1)); return nil }
        let error = DisplayManager.setMode(extended, displayID: 2, mode: .mirrored,
                                          readTopology: { extended }, applyMirror: apply)
        expect(error == nil && writes.count == 1 && writes[0].0 == 2 && writes[0].1 == 1,
               "仅设置选中副屏复制主屏")
        writes.removeAll()
        expect(DisplayManager.setMode(mixed, displayID: 2, mode: .extended,
                                      readTopology: { mixed }, applyMirror: apply) == nil, "支持解除复制")
        expect(writes.count == 1 && writes[0].0 == 2 && writes[0].1 == kCGNullDirectDisplay,
               "仅解除选中副屏的复制关系")
        writes.removeAll()
        expect(DisplayManager.setMode(extended, displayID: 2, mode: .mirrored,
                                      readTopology: { mixed }, applyMirror: apply) != nil, "拒绝过期状态")
        expect(DisplayManager.setMode(extended, displayID: 99, mode: .mirrored,
                                      readTopology: { extended }, applyMirror: apply) != nil, "拒绝断开的目标")
        expect(DisplayManager.setMode(extended, displayID: 1, mode: .mirrored,
                                      readTopology: { extended }, applyMirror: apply) != nil, "不修改主屏")
        let source = topology([display(1), display(2), display(3, source: 2)])
        expect(DisplayManager.setMode(source, displayID: 2, mode: .mirrored,
                                      readTopology: { source }, applyMirror: apply) != nil, "复制源依赖检查先于系统写入")
        expect(DisplayManager.setMode(extended, displayID: 2, mode: .extended,
                                      readTopology: { extended }, applyMirror: apply) == nil, "相同模式无需写入")
        expect(writes.isEmpty, "无效操作均不写入系统")
        expect(DisplayManager.setMode(extended, displayID: 2, mode: .mirrored,
                                      readTopology: { extended }, applyMirror: { _, _ in "模拟配置失败" }) == "模拟配置失败",
               "向调用方返回配置错误")
    }

    static func model(expect: @escaping (Bool, String) -> Void) {
        let suite = "org.edgeshift.displaychecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "enabled")
        var observed: DisplayTopology? = topology([display(1), display(2), display(3)])
        var now = 100.0
        var failure: String?
        var calls = 0
        let model = AppModel(defaults: defaults, startsServices: false, readTopology: { observed },
                             applyDisplayMode: { _, id, _ in
                                 calls += 1
                                 expect(id == 2, "切换仅作用于选中目标")
                                 return failure
                             }, uptime: { now })
        expect(model.manualDisplayID == 2 && model.canArrangeSelectedDisplay, "默认选中第一块副屏")
        model.progress = 0.75
        model.setDisplayMode(.mirrored)
        expect(model.progress == 0 && model.isSwitchingMode && !model.automaticReady, "切换清空推动并暂停自动排列")
        expect(model.selectedDisplay?.mode == .extended, "等待回读时不提前显示成功")
        expect(!model.canArrangeSelectedDisplay, "切换期间禁用快捷排列")
        expect(!model.arrange(displayID: 2, origin: .zero), "切换期间拒绝拖动排列")
        model.setDisplayMode(.extended)
        expect(calls == 1, "切换期间拒绝重复请求")
        observed = topology([display(1), display(2, source: 1, active: false), display(3)])
        model.refresh()
        expect(!model.isSwitchingMode && model.selectedDisplay?.mode == .mirrored, "系统回读确认复制成功")
        expect(model.manualDisplayID == 2 && !model.canArrangeSelectedDisplay, "复制后保留选中目标并禁用快捷排列")
        expect(model.snapshot?.secondaries.map(\.id) == [3], "其他扩展副屏继续参与排列")
        model.manualDisplayID = 3
        expect(model.canArrangeSelectedDisplay, "仍可手动调整其他扩展副屏")
        model.manualDisplayID = 2
        failure = "模拟应用配置失败"
        model.setDisplayMode(.extended)
        expect(!model.isSwitchingMode && model.selectedDisplay?.mode == .mirrored, "失败后保留系统实际模式")
        expect(model.notice == failure, "显示具体配置失败原因")
        failure = nil
        model.setDisplayMode(.extended)
        observed = topology([display(1), display(2), display(3)])
        model.refresh()
        expect(!model.isSwitchingMode && model.canArrangeSelectedDisplay, "切回扩展后恢复排列")
        model.setDisplayMode(.mirrored)
        now += 5
        model.refresh()
        expect(!model.isSwitchingMode && model.selectedDisplay?.mode == .extended, "超时不改变实际显示模式")
        expect(model.notice?.contains("未确认") == true, "超时给出未确认提示")
        model.setDisplayMode(.mirrored)
        observed = topology([display(1), display(3)])
        model.refresh()
        expect(!model.isSwitchingMode && model.manualDisplayID == 3, "切换中拔出目标则结束等待并回退选择")
        expect(model.notice?.contains("断开") == true, "拔出目标给出明确提示")
        observed = topology([display(1), display(2), display(3)])
        model.refresh()
        model.manualDisplayID = 2
        observed = topology([display(1), display(3)])
        let oldCalls = calls
        model.setDisplayMode(.mirrored)
        expect(calls == oldCalls && model.manualDisplayID == 3, "点击时目标断开不能误操作回退屏幕")
        observed = topology([display(1), display(3, source: 1)])
        model.refresh()
        expect(model.selectedDisplay?.mode == .mirrored && model.snapshot == nil, "同步外部切换为全复制模式")
        expect(model.status.contains("没有可排列"), "全复制模式显示自动暂停原因")
        observed = nil
        model.refresh()
        expect(model.selectedDisplay == nil && model.manualDisplayID == 0, "查询失败不保留可操作的过期目标")
        expect(defaults.object(forKey: "loginAttempted") == nil, "测试初始化不注册登录项或启动监听")
    }

    static func mainDisplayConfiguration(expect: (Bool, String) -> Void) {
        let current = topology([
            display(1), display(2, origin: CGPoint(x: -1920, y: 150)),
            display(3, origin: CGPoint(x: 0, y: -1080)),
            display(4, source: 2, active: false, origin: CGPoint(x: -1920, y: 150))
        ])
        let expected = [DisplayOrigin(displayID: 1, x: 1920, y: -150),
                        DisplayOrigin(displayID: 3, x: 1920, y: -1230),
                        DisplayOrigin(displayID: 2, x: 0, y: 0)]
        expect(current.originsForMainDisplay(2) == expected, "主屏切换平移全部独立桌面并最后设置新主屏")
        var writes: [[DisplayOrigin]] = []
        let apply: ([DisplayOrigin]) -> String? = { writes.append($0); return nil }
        expect(DisplayManager.setMainDisplay(current, displayID: 2, readTopology: { current }, applyOrigins: apply) == nil,
               "可将带复制屏的独立副屏设为主屏")
        expect(writes == [expected], "单次配置包含所有独立屏，且不配置复制屏的位置")
        writes.removeAll()
        expect(DisplayManager.setMainDisplay(current, displayID: 1, readTopology: { current }, applyOrigins: apply) == nil,
               "选择当前主屏无需系统写入")
        expect(DisplayManager.setMainDisplay(current, displayID: 4, readTopology: { current }, applyOrigins: apply) != nil,
               "复制屏必须先切回扩展")
        expect(DisplayManager.setMainDisplay(current, displayID: 99, readTopology: { current }, applyOrigins: apply) != nil,
               "拒绝将断开的目标设为主屏")
        expect(DisplayManager.setMainDisplay(current, displayID: 2, readTopology: { nil }, applyOrigins: apply) != nil,
               "主屏切换拒绝过期连接状态")
        let sleeping = topology([display(1), display(2, active: false)])
        expect(DisplayManager.setMainDisplay(sleeping, displayID: 2, readTopology: { sleeping }, applyOrigins: apply) != nil,
               "非活动屏幕不能设为主屏")
        let overflow = topology([display(1), display(2, origin: CGPoint(x: CGFloat(Int32.max) + 2, y: 0))])
        expect(DisplayManager.setMainDisplay(overflow, displayID: 2, readTopology: { overflow }, applyOrigins: apply) != nil,
               "坐标溢出不崩溃且不写入系统")
        expect(writes.isEmpty, "所有无效主屏请求都不修改系统")
        expect(DisplayManager.setMainDisplay(current, displayID: 2, readTopology: { current },
                                             applyOrigins: { _ in "模拟主屏配置失败" }) == "模拟主屏配置失败",
               "主屏配置失败返回具体原因")
    }

    static func mainDisplayModel(expect: (Bool, String) -> Void) {
        let suite = "org.edgeshift.mainchecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "enabled")
        var observed: DisplayTopology? = topology([display(1), display(2), display(3)])
        var now = 100.0
        var failure: String?
        var mainRequests: [CGDirectDisplayID] = []
        var copyRequests: [(CGDirectDisplayID, CGDirectDisplayID)] = []
        let model = AppModel(defaults: defaults, startsServices: false, readTopology: { observed },
                             applyDisplayMode: { state, id, _ in copyRequests.append((id, state.mainID)); return nil },
                             applyMainDisplay: { _, id in mainRequests.append(id); return failure }, uptime: { now })
        model.progress = 0.7
        model.setMainDisplay(2)
        expect(model.isChangingDisplays && model.pendingMainDisplayChange?.displayID == 2 && model.progress == 0,
               "切换主屏时清空推动并进入忙碌状态")
        expect(model.topology?.mainID == 1 && !model.canArrangeSelectedDisplay && !model.automaticReady,
               "等待系统回读时保留原主屏并禁止排列")
        model.setMainDisplay(3)
        model.setDisplayMode(.mirrored)
        expect(mainRequests == [2] && copyRequests.isEmpty, "主屏切换期间拒绝其他配置请求")
        expect(!model.arrange(displayID: 3, origin: .zero), "主屏切换期间拒绝手动排列")
        observed = topology([display(1, origin: CGPoint(x: -1920, y: 0)), display(2, origin: .zero),
                             display(3, origin: CGPoint(x: 1920, y: 0))], mainID: 2)
        model.refresh()
        expect(!model.isChangingDisplays && model.topology?.mainID == 2, "系统回读确认新主屏")
        expect(model.snapshot?.mainID == 2 && model.manualDisplayID == 2 && model.isSelectedMainDisplay && !model.canArrangeSelectedDisplay,
               "切换主屏后保持选中当前正在配置的屏幕")
        model.selectDisplay(1)
        expect(model.manualDisplayID == 1 && !model.isSelectedMainDisplay && model.canArrangeSelectedDisplay,
               "原主屏成为可选择和排列的副屏")
        expect(model.notice?.contains("原主屏现为副屏") == true, "保留相对布局的切换显示成功")
        model.setDisplayMode(.mirrored)
        expect(copyRequests.count == 1 && copyRequests[0].0 == 1 && copyRequests[0].1 == 2,
               "后续复制请求使用新主屏作为来源")
        model.setMainDisplay(3)
        expect(mainRequests == [2], "模式切换期间拒绝主屏切换")
        observed = topology([display(1, source: 2, active: false, origin: .zero), display(2, origin: .zero),
                             display(3, origin: CGPoint(x: 1920, y: 0))], mainID: 2)
        model.refresh()
        model.setMainDisplay(1)
        expect(mainRequests == [2] && model.notice?.contains("先将该屏幕切回扩展") == true,
               "应用层拒绝将复制屏直接设为主屏")
        failure = "模拟主屏应用失败"
        model.setMainDisplay(3)
        expect(!model.isChangingDisplays && model.topology?.mainID == 2 && model.notice == failure,
               "失败后保留系统真实主屏并显示原因")
        failure = nil
        model.setMainDisplay(3)
        now += 5
        model.refresh()
        expect(!model.isChangingDisplays && model.topology?.mainID == 2 && model.notice?.contains("未确认") == true,
               "主屏切换超时不伪报成功")
        model.setMainDisplay(3)
        observed = topology([display(1, source: 2, active: false, origin: .zero), display(2, origin: .zero)], mainID: 2)
        model.refresh()
        expect(!model.isChangingDisplays && model.notice?.contains("断开") == true, "切换中拔出目标主屏会结束等待")
        let oldRequests = mainRequests
        model.setMainDisplay(3)
        expect(mainRequests == oldRequests, "已断开的主屏请求不误操作其他显示器")
        observed = topology([display(1), display(2), display(3)])
        model.refresh()
        expect(model.snapshot?.mainID == 1 && model.manualDisplayID == 1 && model.isSelectedMainDisplay,
               "同步系统设置里的外部主屏变更并保持原屏幕选中")
        model.selectDisplay(2)
        expect(model.manualDisplayID == 2 && model.canArrangeSelectedDisplay, "可再次选中扩展副屏")
        model.setMainDisplay(3)
        observed = topology([display(1, origin: CGPoint(x: -3840, y: 0)),
                             display(2, origin: CGPoint(x: -1920, y: 200)), display(3, origin: .zero)], mainID: 3)
        model.refresh()
        expect(!model.isChangingDisplays && model.topology?.mainID == 3 && model.notice?.contains("系统同时调整") == true,
               "系统调整相对布局时显示提醒")
    }

    static func switchRipples(expect: @escaping (Bool, String) -> Void) {
        let suite = "org.edgeshift.switchripplechecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "enabled")
        defaults.set(true, forKey: "rippleEnabled")

        var observed: DisplayTopology? = topology([display(1), display(2, origin: CGPoint(x: 1920, y: 0))])
        var events: [SwitchRippleEvent] = []
        var pendingArrange: ((String?) -> Void)?
        let model = AppModel(
            defaults: defaults,
            startsServices: false,
            readTopology: { observed },
            applyArrangement: { _, _, _, completion in
                pendingArrange = completion
                return true
            },
            onSwitchRipple: { events.append($0) }
        )

        let before = model.snapshot!
        let pushPoint = CGPoint(x: 0, y: 540)
        expect(model.moveAsync(displayID: 2, edge: .left) { ok in
            model.finishAutomaticSwitch(target: 2, previousSnapshot: before, edge: .left, point: pushPoint, succeeded: ok)
        }, "发起向左侧切换副屏")
        observed = topology([display(1), display(2, origin: CGPoint(x: -1920, y: 0))])
        pendingArrange?(nil)
        pendingArrange = nil

        expect(events == [SwitchRippleEvent(
            mainDisplayID: 1, mainEdge: .left, mainPoint: pushPoint,
            secondaryDisplayID: 2, secondaryEdge: .right, secondaryPoint: CGPoint(x: 0, y: 540)
        )], "屏幕切换成功瞬间在主屏和刚切换过来的副屏接缝两侧同步触发波纹")

        // Failed arrangement or unchanged snapshot does not trigger switch ripples.
        let secondBefore = model.snapshot!
        expect(model.moveAsync(displayID: 2, edge: .right) { ok in
            model.finishAutomaticSwitch(target: 2, previousSnapshot: secondBefore, edge: .right, point: CGPoint(x: 1919, y: 400), succeeded: ok)
        }, "发起向右侧切换副屏（模拟失败）")
        pendingArrange?("模拟失败")
        pendingArrange = nil
        expect(events.count == 1, "切换失败时不触发副屏波纹")

        // Disabling rippleEnabled suppresses switch ripples even on a successful switch.
        model.rippleEnabled = false
        let thirdBefore = model.snapshot!
        expect(model.moveAsync(displayID: 2, edge: .right) { ok in
            model.finishAutomaticSwitch(target: 2, previousSnapshot: thirdBefore, edge: .right, point: CGPoint(x: 1919, y: 400), succeeded: ok)
        }, "关闭水波后再次切换副屏")
        observed = topology([display(1), display(2, origin: CGPoint(x: 1920, y: 0))])
        pendingArrange?(nil)
        pendingArrange = nil
        expect(events.count == 1, "关闭水波折射后不触发任何切换动画")
    }

    static func selectedDisplaySettings(expect: @escaping (Bool, String) -> Void) {
        let suite = "org.edgeshift.selectedsettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "enabled")

        let builtinMirrored = ConnectedDisplay(
            id: 2,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            name: "内建显示屏",
            isActive: false,
            mirrorSourceID: 1,
            isBuiltin: true
        )
        let observed: DisplayTopology? = topology([display(1), builtinMirrored, display(3)])
        var now = 10.0

        let factoryProfile = DisplayColorProfile(id: DisplayColorProfile.factoryDefaultID, name: "Color LCD（默认）", url: nil, isFactoryDefault: true)
        let p3Profile = DisplayColorProfile(id: "/System/Library/ColorSync/Profiles/Display P3.icc", name: "Display P3", url: URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/Display P3.icc"), isFactoryDefault: false)
        let srgbProfile = DisplayColorProfile(id: "/System/Library/ColorSync/Profiles/sRGB Profile.icc", name: "sRGB", url: URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/sRGB Profile.icc"), isFactoryDefault: false)
        let rates1: [DisplayRefreshRateOption] = [
            DisplayRefreshRateOption(id: 88, hertz: 300, label: "300 Hz"),
            DisplayRefreshRateOption(id: 92, hertz: 120, label: "120 Hz"),
            DisplayRefreshRateOption(id: 93, hertz: 60, label: "60 Hz")
        ]
        let rates2: [DisplayRefreshRateOption] = [
            DisplayRefreshRateOption(id: 14, hertz: 60, label: "60 Hz")
        ]
        let rates3: [DisplayRefreshRateOption] = [
            DisplayRefreshRateOption(id: 72, hertz: 144, label: "144 Hz"),
            DisplayRefreshRateOption(id: 75, hertz: 60, label: "60 Hz")
        ]

        var brightnessByDisplay: [CGDirectDisplayID: Double] = [2: 0.45]
        var autoBrightnessByDisplay: [CGDirectDisplayID: Bool] = [2: true]
        var activeProfileByDisplay: [CGDirectDisplayID: String] = [1: p3Profile.id, 2: factoryProfile.id, 3: srgbProfile.id]
        var activeRateByDisplay: [CGDirectDisplayID: Int32] = [1: 88, 2: 14, 3: 72]
        var brightnessWrites: [(CGDirectDisplayID, Double)] = []
        var autoBrightnessWrites: [(CGDirectDisplayID, Bool)] = []
        var profileWrites: [(CGDirectDisplayID, String)] = []
        var rateWrites: [(CGDirectDisplayID, Int32)] = []
        var brightnessFailure: String?
        var autoBrightnessFailure: String?
        var profileFailure: String?
        var rateFailure: String?

        let model = AppModel(
            defaults: defaults,
            startsServices: false,
            readTopology: { observed },
            readDisplaySettings: { id, _ in
                DisplaySettingsSnapshot(
                    displayID: id,
                    supportsBrightness: id == 2,
                    brightness: brightnessByDisplay[id],
                    supportsAutoBrightness: id == 2,
                    autoBrightnessEnabled: autoBrightnessByDisplay[id],
                    activeProfileID: activeProfileByDisplay[id],
                    availableProfiles: [factoryProfile, p3Profile, srgbProfile],
                    activeRefreshRateModeID: activeRateByDisplay[id],
                    availableRefreshRates: id == 1 ? rates1 : (id == 2 ? rates2 : rates3)
                )
            },
            applyBrightness: { id, value in
                brightnessWrites.append((id, value))
                if let brightnessFailure { return brightnessFailure }
                brightnessByDisplay[id] = value
                return nil
            },
            applyAutoBrightness: { id, enabled in
                autoBrightnessWrites.append((id, enabled))
                if let autoBrightnessFailure { return autoBrightnessFailure }
                autoBrightnessByDisplay[id] = enabled
                return nil
            },
            applyColorProfile: { id, profile in
                profileWrites.append((id, profile.id))
                if let profileFailure { return profileFailure }
                activeProfileByDisplay[id] = profile.id
                return nil
            },
            applyRefreshRate: { id, modeID in
                rateWrites.append((id, modeID))
                if let rateFailure { return rateFailure }
                activeRateByDisplay[id] = modeID
                return nil
            },
            uptime: { now }
        )

        expect(model.manualDisplayID == 2 && model.selectedDisplay?.isBuiltin == true && model.selectedDisplay?.isMirrored == true,
               "初始可选中处于镜像状态的内建显示屏")
        expect(model.selectedDisplaySettings?.supportsBrightness == true && model.selectedDisplaySettings?.brightness == 0.45,
               "选中内建镜像屏时加载原生亮度")
        expect(model.selectedDisplaySettings?.supportsAutoBrightness == true && model.selectedDisplaySettings?.autoBrightnessEnabled == true,
               "选中内建镜像屏时加载自动控制亮度状态")
        expect(model.selectedDisplaySettings?.activeProfileID == factoryProfile.id,
               "选中内建镜像屏时加载对应颜色描述文件")

        // Slider editing blocks external poll overwrite until editing ends and preserves other settings.
        model.setBrightnessEditing(true)
        model.setSelectedBrightness(0.8)
        expect(brightnessWrites.last?.0 == 2 && brightnessWrites.last?.1 == 0.8, "拖动亮度滑块写入当前选中内建屏")
        expect(model.selectedDisplaySettings?.availableRefreshRates.count == 1 && model.selectedDisplaySettings?.autoBrightnessEnabled == true,
               "拖动亮度滑块时不丢失刷新率与自动亮度状态")
        brightnessByDisplay[2] = 0.2
        now += 2.0
        model.refresh()
        expect(model.selectedDisplaySettings?.brightness == 0.8, "拖动滑块期间不被外部轮询回写覆盖")
        model.setBrightnessEditing(false)
        expect(model.selectedDisplaySettings?.brightness == 0.2, "松开滑块后恢复同步系统真实亮度")

        // Blackout turns off auto-brightness and sets brightness to 0, then restores both on second click.
        brightnessByDisplay[2] = 0.62
        autoBrightnessByDisplay[2] = true
        now += 2.0
        model.refresh()
        model.toggleSelectedDisplayBlackout()
        expect(model.selectedDisplaySettings?.isBlackedOut == true && brightnessByDisplay[2] == 0 && autoBrightnessByDisplay[2] == false,
               "点击熄灭时关闭自动亮度并将内建屏背光降至 0")
        model.toggleSelectedDisplayBlackout()
        expect(model.selectedDisplaySettings?.isBlackedOut == false && brightnessByDisplay[2] == 0.62 && autoBrightnessByDisplay[2] == true,
               "再次点击已熄灭按钮恢复熄灭前的亮度与自动控制亮度状态")

        // Rollback auto-brightness if blackout brightness write fails.
        brightnessFailure = "模拟亮度写入失败"
        model.toggleSelectedDisplayBlackout()
        expect(autoBrightnessByDisplay[2] == true && brightnessByDisplay[2] == 0.62 && model.notice == "模拟亮度写入失败",
               "熄灭写入亮度失败时自动回滚自动亮度开关")
        brightnessFailure = nil

        // Toggle auto-brightness directly off and back on, including waking from blackout.
        model.toggleSelectedAutoBrightness()
        expect(autoBrightnessByDisplay[2] == false && model.selectedDisplaySettings?.autoBrightnessEnabled == false,
               "点击自动控制亮度可单独关闭自动亮度")
        model.toggleSelectedDisplayBlackout()
        expect(model.selectedDisplaySettings?.isBlackedOut == true && brightnessByDisplay[2] == 0,
               "关闭自动亮度后仍可正常熄灭内建屏")
        model.toggleSelectedAutoBrightness()
        expect(autoBrightnessByDisplay[2] == true && model.selectedDisplaySettings?.isBlackedOut == false && brightnessByDisplay[2] == 0.62,
               "熄灭状态下开启自动控制亮度时同步点亮屏幕并启用自动亮度")

        // External wake (e.g. keyboard F2) while blacked out clears saved auto-brightness restore flag.
        model.toggleSelectedDisplayBlackout()
        expect(model.selectedDisplaySettings?.isBlackedOut == true && autoBrightnessByDisplay[2] == false, "再次熄灭内建屏")
        brightnessByDisplay[2] = 0.35
        now += 2.0
        model.refresh()
        expect(model.selectedDisplaySettings?.isBlackedOut == false && autoBrightnessByDisplay[2] == false,
               "外部快捷键唤醒屏幕后自动退出熄灭状态且不强行改回自动亮度")

        // Auto-brightness write failure reports notice and keeps real state.
        autoBrightnessFailure = "模拟自动亮度写入失败"
        model.toggleSelectedAutoBrightness()
        expect(model.notice == "模拟自动亮度写入失败" && model.selectedDisplaySettings?.autoBrightnessEnabled == false,
               "自动亮度写入失败时显示错误并保留真实状态")
        autoBrightnessFailure = nil

        // Switch profile on built-in display.
        model.setSelectedColorProfile(p3Profile.id)
        expect(profileWrites.last?.0 == 2 && profileWrites.last?.1 == p3Profile.id, "切换配置文件作用于当前选中屏幕")
        expect(model.selectedDisplaySettings?.activeProfileID == p3Profile.id, "切换配置文件后更新选中屏状态")

        // Click main display: settings follow main display (no brightness, own profile & refresh rates).
        model.selectDisplay(1)
        let writesBeforeExternal = brightnessWrites.count + autoBrightnessWrites.count
        model.toggleSelectedDisplayBlackout()
        model.toggleSelectedAutoBrightness()
        expect(brightnessWrites.count + autoBrightnessWrites.count == writesBeforeExternal,
               "外接显示器不响应内建屏熄灭与自动亮度按钮")
        expect(model.isSelectedMainDisplay && model.selectedDisplaySettings?.displayID == 1, "点击主屏切换整个设置区到主屏")
        expect(model.selectedDisplaySettings?.supportsBrightness == false && model.selectedDisplaySettings?.activeProfileID == p3Profile.id,
               "主屏不支持原生亮度时不展示亮度并显示主屏配置文件")
        expect(model.selectedDisplaySettings?.activeRefreshRateModeID == 88 && model.selectedDisplaySettings?.availableRefreshRates.count == 3,
               "主屏加载对应刷新率列表")
        model.setSelectedRefreshRate(92)
        expect(rateWrites.last?.0 == 1 && rateWrites.last?.1 == 92 && model.selectedDisplaySettings?.activeRefreshRateModeID == 92,
               "切换主屏刷新率成功并回读更新")

        // Click extended secondary display and verify profile & refresh rate failure reporting.
        model.selectDisplay(3)
        expect(model.selectedDisplaySettings?.displayID == 3 && model.selectedDisplaySettings?.activeProfileID == srgbProfile.id,
               "点击扩展副屏切换到副屏配置")
        profileFailure = "模拟配置文件写入失败"
        model.setSelectedColorProfile(factoryProfile.id)
        expect(model.notice == "模拟配置文件写入失败" && model.selectedDisplaySettings?.activeProfileID == srgbProfile.id,
               "配置文件切换失败时提示错误并回读原值")
        rateFailure = "模拟刷新率写入失败"
        model.setSelectedRefreshRate(75)
        expect(model.notice == "模拟刷新率写入失败" && model.selectedDisplaySettings?.activeRefreshRateModeID == 72,
               "刷新率切换失败时提示错误并回读原值")

        // Verify DisplayUsage options and main-display usage switching (including built-in as main).
        let builtinMain = ConnectedDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                           name: "内建显示屏", isActive: true, mirrorSourceID: nil, isBuiltin: true)
        let extDisplay = display(2, origin: CGPoint(x: 1512, y: 0))
        var usageTopo: DisplayTopology? = topology([builtinMain, extDisplay], mainID: 1)
        expect(usageTopo!.availableUsages(for: 1) == [.main, .extended, .mirror(sourceID: 2)],
               "内建显示屏为主屏时仍可选主显示器、扩展显示器或镜像外接屏")
        var mainMirrorCalls: [(CGDirectDisplayID, CGDirectDisplayID?)] = []
        var promotedMainCalls: [CGDirectDisplayID] = []
        let usageModel = AppModel(
            defaults: defaults,
            startsServices: false,
            readTopology: { usageTopo },
            applyMirrorSource: { _, id, src in mainMirrorCalls.append((id, src)); return nil },
            applyMainDisplay: { _, id in promotedMainCalls.append(id); return nil },
            uptime: { now }
        )
        usageModel.selectDisplay(1)
        usageModel.setDisplayUsage(.extended)
        expect(promotedMainCalls == [2], "将主屏（内建屏）用途改为扩展显示器时，自动将另一独立屏设为主屏")
        usageTopo = topology([
            ConnectedDisplay(id: 1, bounds: CGRect(x: -1512, y: 0, width: 1512, height: 982),
                             name: "内建显示屏", isActive: true, mirrorSourceID: nil, isBuiltin: true),
            display(2, origin: .zero)
        ], mainID: 2)
        usageModel.refresh()
        expect(!usageModel.isChangingDisplays && usageModel.topology?.usage(for: 1) == .extended,
               "回读确认内建显示屏已切换为扩展显示器")

        // Reset back to built-in as main and switch it directly to mirror external display 2.
        usageTopo = topology([builtinMain, extDisplay], mainID: 1)
        usageModel.refresh()
        usageModel.selectDisplay(1)
        usageModel.setDisplayUsage(.mirror(sourceID: 2))
        expect(mainMirrorCalls.count == 1 && mainMirrorCalls[0].0 == 1 && mainMirrorCalls[0].1 == 2 && usageModel.isSwitchingMode,
               "主屏（内建屏）可直接切换用途为镜像外接屏")
        usageTopo = topology([
            ConnectedDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                             name: "内建显示屏", isActive: false, mirrorSourceID: 2, isBuiltin: true),
            display(2, origin: .zero)
        ], mainID: 2)
        usageModel.refresh()
        expect(!usageModel.isSwitchingMode && usageModel.topology?.usage(for: 1) == .mirror(sourceID: 2),
               "回读确认内建显示屏已镜像外接屏且外接屏成为主屏")
        expect(usageTopo!.availableUsages(for: 2) == [.main, .stopMirroring],
               "全镜像时主屏的用途支持一键停止镜像")
    }

    static func diagramLayout(expect: (Bool, String) -> Void) {
        let canvas = CGSize(width: 314, height: 156)
        let main = ConnectedDisplay(id: 3, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                    name: "AMZ G25F5", isActive: true, mirrorSourceID: nil, isBuiltin: false)
        let mirror = ConnectedDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                      name: "内建显示屏", isActive: false, mirrorSourceID: 3, isBuiltin: true)
        let ext = ConnectedDisplay(id: 2, bounds: CGRect(x: 1920, y: -303, width: 1080, height: 1920),
                                   name: "24G2W1G3-", isActive: true, mirrorSourceID: nil, isBuiltin: false)
        let mixed = topology([main, mirror, ext], mainID: 3)

        let layoutMainSelected = DiagramLayout.compute(topology: mixed, canvasSize: canvas, selectedID: 3)
        expect(layoutMainSelected.nodes.count == 3, "混合模式示意图包含主屏、镜像屏与扩展副屏全部三块屏幕")
        let mainNode = layoutMainSelected.node(for: 3)!
        let mirrorNode = layoutMainSelected.node(for: 1)!
        let extNode = layoutMainSelected.node(for: 2)!

        let canvasRect = CGRect(origin: .zero, size: canvas)
        expect(layoutMainSelected.nodes.allSatisfy { canvasRect.contains($0.frame) }, "所有屏幕（含错位镜像屏）均完整落在画布内")
        expect(mirrorNode.role == .mirrored(sourceID: 3) && !mirrorNode.isDraggable && !mainNode.isDraggable && extNode.isDraggable,
               "仅扩展副屏可拖动，主屏与镜像屏仅点击选中")
        expect(mirrorNode.mirrorOffsetSign.x < 0, "右侧有扩展副屏时，镜像屏自动向左方空旷侧错位")
        expect(!mirrorNode.frame.intersects(extNode.frame), "错位镜像屏不与右侧扩展副屏重叠")

        // Exposed area of mirrored screen is clickable even when main screen is selected on top.
        let exposedMirrorPt = CGPoint(x: mirrorNode.frame.minX + 6, y: mirrorNode.frame.maxY - 6)
        expect(layoutMainSelected.hitTest(at: exposedMirrorPt) == 1, "选中主屏时仍可直接点击露出的镜像屏")
        let mainCenterPt = CGPoint(x: mainNode.frame.maxX - 8, y: mainNode.frame.minY + 8)
        expect(layoutMainSelected.hitTest(at: mainCenterPt) == 3, "主屏主体区域可准确点击命中")
        let extCenterPt = CGPoint(x: extNode.frame.midX, y: extNode.frame.midY)
        expect(layoutMainSelected.hitTest(at: extCenterPt) == 2, "扩展副屏可准确点击命中")

        // Selecting mirrored display raises it visually while keeping main display clickable.
        let layoutMirrorSelected = DiagramLayout.compute(topology: mixed, canvasSize: canvas, selectedID: 1)
        let mainNode2 = layoutMirrorSelected.node(for: 3)!
        let mirrorNode2 = layoutMirrorSelected.node(for: 1)!
        expect(mirrorNode2.zIndex > mainNode2.zIndex, "选中镜像屏时将其视觉提层")
        expect(layoutMirrorSelected.hitTest(at: CGPoint(x: mainNode2.frame.maxX - 6, y: mainNode2.frame.minY + 6)) == 3,
               "镜像屏置顶时主屏另一侧仍可直接点回")

        // Drag preview only applies to extended secondary displays and snaps properly.
        expect(layoutMainSelected.dragPreview(for: 3, translation: CGSize(width: -40, height: 0), topology: mixed) == nil,
               "主屏不生成拖动预览")
        expect(layoutMainSelected.dragPreview(for: 1, translation: CGSize(width: -40, height: 0), topology: mixed) == nil,
               "镜像屏不生成拖动预览")
        let extPreview = layoutMainSelected.dragPreview(for: 2, translation: CGSize(width: -200, height: 0), topology: mixed)
        expect(extPreview != nil && extPreview!.snappedOrigin.x == -1080,
               "向左拖动扩展副屏时实时吸附到主屏左侧")

        // Single-display and all-mirrored topologies still render clickable diagrams.
        let allMirrored = topology([main, mirror], mainID: 3)
        let mirroredLayout = DiagramLayout.compute(topology: allMirrored, canvasSize: canvas, selectedID: 1)
        expect(mirroredLayout.nodes.count == 2 && mirroredLayout.nodes.allSatisfy { canvasRect.contains($0.frame) },
               "全镜像模式仍完整渲染主屏与镜像屏")
        let singleLayout = DiagramLayout.compute(topology: topology([main], mainID: 3), canvasSize: canvas, selectedID: 3)
        expect(singleLayout.nodes.count == 1 && singleLayout.hitTest(at: CGPoint(x: singleLayout.nodes[0].frame.midX, y: singleLayout.nodes[0].frame.midY)) == 3,
               "单屏模式正常渲染并可点击")
    }
}
