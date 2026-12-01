import SwiftUI
import AppKit
import Combine

// AppKit lifecycle only. A SwiftUI `Settings { EmptyView() }` scene was the
// app's sole scene, so macOS opened its window ("EdgeShift Settings") on every
// launch. This app lives entirely in the menu bar and owns its windows itself,
// so it runs NSApplication directly instead of hosting a SwiftUI scene.
@main
enum EdgeShiftMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let controller = MenuBarController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private var progressObserver: AnyCancellable?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var popover: NSPopover?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.toolTip = "EdgeShift · 显示器设置"
        item.button?.setAccessibilityLabel("EdgeShift，主屏与副屏")
        progressObserver = model.$progress.map { $0 > 0 }.removeDuplicates().sink { [weak self] pushing in
            let image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "EdgeShift")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: pushing ? .semibold : .regular))
            image?.isTemplate = true
            self?.statusItem?.button?.image = image
        }
    }

    static func makePopover(model: AppModel, anchorScreen: NSScreen? = NSScreen.main) -> NSPopover {
        // Measure once for the anchor screen and lock popover size for the open
        // session so clicking controls never triggers AppKit popover resize jitter.
        let maxHeight = max(360, floor((anchorScreen?.visibleFrame.height ?? 800) - 80))
        let measuringView = NSHostingView(rootView: MenuContentView(model: model))
        let measuredHeight = ceil(measuringView.fittingSize.height)
        let popoverHeight = min(max(measuredHeight, 360), maxHeight)

        // NSPopover owns the entire frame, material, corners and shadow. Do not
        // replace its shape with a mask on the SwiftUI scroll container.
        let popover = NSPopover()
        let content = MenuContentController(rootView: ContentView(model: model, popoverHeight: popoverHeight))
        content.sizingOptions = []
        content.onCancel = { [weak popover] in popover?.performClose(nil) }
        popover.contentViewController = content
        popover.contentSize = NSSize(width: 350, height: popoverHeight)
        popover.behavior = .transient
        return popover
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
        } else {
            model.refreshForPopoverOpen()
            // Cooperative `NSApp.activate()` on macOS 14+ does not activate an
            // `.accessory` menu bar app while another app is frontmost, leaving
            // the popover non-key so the first click on any Picker flashes its
            // menu shut as WindowServer activates the app mid-click.
            NSApp.activate(ignoringOtherApps: true)
            // Create a fresh NSPopover on each open so macOS does not reuse a stale
            // cached window bottom-Y origin when the previous session had a different height.
            let anchorScreen = button.window?.screen ?? NSScreen.main
            let popover = Self.makePopover(model: model, anchorScreen: anchorScreen)
            popover.delegate = self
            self.popover = popover
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            DispatchQueue.main.async { [weak popover] in
                popover?.contentViewController?.view.window?.makeKey()
            }
        }
    }

    func popoverDidShow(_ notification: Notification) {
        stopClickMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            DispatchQueue.main.async { self?.popover?.performClose(nil) }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let popover = self.popover, popover.isShown else { return }
                // Native Picker menus and the status button handle their own clicks.
                // Returning the event lets the clicked control receive it normally.
                if let window = event.window {
                    let popoverWindow = popover.contentViewController?.view.window
                    if window === popoverWindow || window.parent === popoverWindow ||
                        window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                        return
                    }
                    if let button = self.statusItem?.button, window === button.window,
                       button.bounds.contains(button.convert(event.locationInWindow, from: nil)) {
                        return
                    }
                }
                popover.performClose(nil)
            }
            return event
        }
    }

    func popoverDidClose(_ notification: Notification) {
        stopClickMonitors()
        if (notification.object as? NSPopover) === popover {
            popover = nil
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let popover, popover.isShown {
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        if let popover, popover.isShown { popover.performClose(nil) }
    }

    func applicationWillTerminate(_ notification: Notification) { stopClickMonitors() }

    private func stopClickMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        outsideClickMonitor = nil
        localClickMonitor = nil
    }
}

private final class MenuContentController: NSHostingController<ContentView> {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

struct ContentView: View {
    let model: AppModel
    let popoverHeight: CGFloat

    var body: some View {
        ScrollView {
            MenuContentView(model: model)
        }
        .frame(width: 350, height: popoverHeight)
    }
}

private struct MenuContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("EdgeShift").font(.title3.weight(.semibold))
                    Text("显示器设置").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.openDisplaySettings()
                } label: {
                    Label("系统显示器设置", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("打开 macOS 系统设置中的“显示器”界面")
                Circle().fill(model.automaticReady ? Color.green : Color.orange).frame(width: 8, height: 8)
                    .accessibilityLabel(model.automaticReady ? "自动排列已就绪" : "自动排列未就绪或已暂停")
            }
            if let topology = model.topology, !topology.displays.isEmpty {
                ArrangementView(
                    topology: topology,
                    selectedID: model.manualDisplayID,
                    isInteractionEnabled: !model.isChangingDisplays,
                    onSelect: { id in
                        model.selectDisplay(id)
                    },
                    onMove: { id, origin in
                        guard model.topology == topology else { return }
                        model.manualDisplayID = id
                        model.arrange(displayID: id, origin: origin)
                    }
                )
                    .frame(height: 156)
                Text(diagramHint)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                selectedDisplayControls
            } else {
                ContentUnavailableViewCompat(
                    title: "正在读取显示器状态",
                    message: "暂时无法获取已连接的显示器，请稍候。")
                    .frame(maxWidth: .infinity).frame(height: 135)
            }
            Divider()
            Toggle("边缘推动自动排列", isOn: $model.enabled)
            HStack {
                Text("持续推动")
                Spacer()
                Picker("持续推动", selection: $model.duration) {
                    Text("0.3 秒").tag(0.3)
                    Text("0.5 秒").tag(0.5)
                    Text("0.7 秒").tag(0.7)
                    Text("1 秒").tag(1.0)
                    Text("2 秒").tag(2.0)
                    Text("3 秒").tag(3.0)
                }.labelsHidden().frame(width: 100)
            }.disabled(!model.enabled)
            ProgressView(value: model.progress)
                .controlSize(.small)
                .opacity(model.progress > 0 ? 1 : 0)
                .accessibilityHidden(model.progress <= 0)
            Toggle("登录时自动启动", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
            HStack {
                Toggle("边缘切换水波折射", isOn: $model.rippleEnabled)
                Button("预览") { model.previewRipple() }
                    .controlSize(.small)
                    .disabled(!model.rippleEnabled || model.isChangingDisplays)
                    .help("在主屏左侧预览水波效果")
            }
            if model.rippleEnabled && !model.screenCapturePermission {
                HStack(spacing: 8) {
                    Text("实时桌面折射需“屏幕录制”权限")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("去授权") { model.requestScreenCapturePermission() }
                        .controlSize(.small)
                }
            }
            Button("自动暂停设置…") { model.showPauseSettings() }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayedStatus).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 34, alignment: .topLeading)
                    .help(model.displayedStatus)
                Text(model.notice ?? "").lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 16, alignment: .topLeading)
                    .help(model.notice ?? "")
            }.font(.caption).foregroundStyle(.secondary)
            if !model.permission && model.enabled {
                HStack {
                    Button("请求输入监控权限") { model.requestPermission() }
                    Button("打开系统设置") { model.openPrivacy() }
                }.controlSize(.small)
            }
            HStack {
                Spacer()
                Button("退出 EdgeShift") { NSApplication.shared.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }.font(.caption)
        }
        .padding(18)
        .frame(width: 350, alignment: .topLeading)
    }

    private var diagramHint: String {
        guard let topology = model.topology, let selected = model.selectedDisplay else {
            return "点击示意图中的屏幕切换设置；拖动扩展副屏贴合其他屏幕。"
        }
        if selected.id == topology.mainID {
            return "点击屏幕切换对应设置；当前选中主显示器，拖动扩展副屏可调整排列。"
        }
        if selected.isMirrored {
            return "点击屏幕切换对应设置；虚线卡片为镜像屏幕，切回扩展后可拖动排列。"
        }
        return "点击屏幕切换对应设置；拖动扩展副屏贴合其他屏幕。"
    }

    private func roleBadge(for display: ConnectedDisplay, in topology: DisplayTopology) -> String {
        if display.id == topology.mainID { return "主屏" }
        if display.isMirrored { return "镜像" }
        return "扩展"
    }

    private func usageLabel(_ usage: DisplayUsage, in topology: DisplayTopology) -> String {
        switch usage {
        case .main:
            return "主显示器"
        case .extended:
            return "扩展显示器"
        case .mirror(let sourceID):
            let name = topology.display(for: sourceID)?.name ?? "显示器"
            return "镜像 \(topology.number(for: sourceID)) · \(name)"
        case .stopMirroring:
            return "停止镜像（扩展）"
        }
    }

    private func selectedDisplayDescription(for selected: ConnectedDisplay, in topology: DisplayTopology) -> String {
        if model.isSwitchingMode {
            return "正在切换显示用途…"
        }
        if model.pendingMainDisplayChange != nil {
            return "正在切换主显示器…"
        }
        if selected.id == topology.mainID {
            let mirrors = topology.mirrors(of: selected.id)
            if !mirrors.isEmpty {
                let names = mirrors.map { "\(topology.number(for: $0.id)) · \($0.name)" }.joined(separator: "、")
                return "当前为主显示器；\(names) 正在镜像此屏幕。"
            }
            if topology.displays.count < 2 {
                return "当前为主显示器（连接更多显示器后可切换用途）。"
            }
            return "当前为主显示器（菜单栏与 Dock 所在屏幕）。"
        }
        if let sourceID = selected.mirrorSourceID {
            let sourceName = topology.displays.first(where: { $0.id == sourceID })?.name ?? "显示器"
            return "正在镜像\(sourceID == topology.mainID ? "主屏" : "屏幕") \(topology.number(for: sourceID)) · \(sourceName)；切回扩展后可独立排列或设为主显示器。"
        }
        return "扩展使用独立桌面；也可切换为主显示器或镜像其他屏幕。"
    }

    @ViewBuilder private var selectedDisplayControls: some View {
        if let topology = model.topology, let selected = model.selectedDisplay {
            VStack(alignment: .leading, spacing: 10) {
                if topology.displays.count > 1 {
                    Picker("当前屏幕", selection: Binding(
                        get: { model.manualDisplayID },
                        set: { model.selectDisplay($0) }
                    )) {
                        ForEach(topology.displays) { display in
                            Text("\(topology.number(for: display.id)) · \(display.name)（\(roleBadge(for: display, in: topology))）")
                                .tag(display.id)
                        }
                    }
                    .disabled(model.isChangingDisplays)
                } else {
                    HStack(spacing: 6) {
                        Text("\(topology.number(for: selected.id)) · \(selected.name)")
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .help(selected.name)
                        Spacer()
                        Text(roleBadge(for: selected, in: topology))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                let usages = topology.availableUsages(for: selected.id)
                if !usages.isEmpty, let currentUsage = topology.usage(for: selected.id) {
                    Picker("用途", selection: Binding(
                        get: { model.topology?.usage(for: selected.id) ?? currentUsage },
                        set: { model.setDisplayUsage($0) }
                    )) {
                        ForEach(usages, id: \.self) { usage in
                            Text(usageLabel(usage, in: topology)).tag(usage)
                        }
                    }
                    .disabled(model.isChangingDisplays)
                }

                Text(selectedDisplayDescription(for: selected, in: topology))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)

                if selected.id != topology.mainID && selected.mode == .extended {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            moveButton("移到上方", icon: "arrow.up", side: .top)
                            moveButton("移到下方", icon: "arrow.down", side: .bottom)
                        }
                        HStack(spacing: 8) {
                            moveButton("移到左侧", icon: "arrow.left", side: .left)
                            moveButton("移到右侧", icon: "arrow.right", side: .right)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.canArrangeSelectedDisplay)
                }

                selectedDisplayHardwareControls(for: selected)
            }
        }
    }

    @ViewBuilder private func selectedDisplayHardwareControls(for selected: ConnectedDisplay) -> some View {
        if let settings = model.selectedDisplaySettings, settings.displayID == selected.id {
            if settings.supportsBrightness, let brightness = settings.brightness {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("亮度")
                        Spacer()
                        Text(settings.isBlackedOut ? "已熄灭" : "\(Int((brightness * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "sun.min")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { model.selectedDisplaySettings?.brightness ?? brightness },
                                set: { model.setSelectedBrightness($0) }
                            ),
                            in: 0...1,
                            onEditingChanged: { editing in
                                model.setBrightnessEditing(editing)
                            }
                        )
                        Image(systemName: "sun.max")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if selected.isBuiltin {
                        builtinBrightnessButtons(settings: settings)
                    }
                }
            } else if selected.isBuiltin && settings.supportsAutoBrightness {
                builtinBrightnessButtons(settings: settings)
            }

            if !settings.availableRefreshRates.isEmpty {
                Picker("刷新率", selection: Binding(
                    get: { settings.activeRefreshRateModeID ?? settings.availableRefreshRates.first?.id ?? 0 },
                    set: { model.setSelectedRefreshRate($0) }
                )) {
                    ForEach(settings.availableRefreshRates) { option in
                        Text(option.label).tag(option.id)
                    }
                }
                .disabled(model.isChangingDisplays || settings.availableRefreshRates.count < 2)
            }

            if !settings.availableProfiles.isEmpty {
                Picker("配置文件", selection: Binding(
                    get: { settings.activeProfileID ?? settings.availableProfiles.first?.id ?? "" },
                    set: { model.setSelectedColorProfile($0) }
                )) {
                    ForEach(settings.availableProfiles) { profile in
                        Text(profile.name).tag(profile.id)
                    }
                }
                .disabled(model.isChangingDisplays)
            }
        }
    }

    @ViewBuilder private func builtinBrightnessButtons(settings: DisplaySettingsSnapshot) -> some View {
        HStack(spacing: 8) {
            if settings.supportsBrightness {
                let blackedOut = settings.isBlackedOut
                hardwareToggleButton(
                    title: blackedOut ? "已熄灭" : "熄灭",
                    icon: blackedOut ? "moon.fill" : "moon",
                    isActive: blackedOut,
                    help: blackedOut ? "点击恢复内建显示屏亮度" : "关闭内建显示屏背光以熄灭屏幕"
                ) {
                    model.toggleSelectedDisplayBlackout()
                }
            }
            if settings.supportsAutoBrightness {
                let autoEnabled = settings.autoBrightnessEnabled ?? false
                hardwareToggleButton(
                    title: "自动控制亮度",
                    icon: autoEnabled ? "sun.max.fill" : "sun.max",
                    isActive: autoEnabled,
                    help: autoEnabled ? "当前已开启自动调节亮度，点击关闭" : "根据环境光自动调节内建显示屏亮度"
                ) {
                    model.toggleSelectedAutoBrightness()
                }
            }
        }
        .disabled(model.isChangingDisplays)
    }

    private func hardwareToggleButton(
        title: String,
        icon: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Toggle(isOn: Binding(get: { isActive }, set: { _ in action() })) {
            Label(title, systemImage: icon)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .toggleStyle(.button)
        .help(help)
    }

    private func moveButton(_ title: String, icon: String, side: Side) -> some View {
        Button { model.move(side) } label: {
            Label(title, systemImage: icon).frame(maxWidth: .infinity)
        }
        .accessibilityLabel(title)
    }
}

struct ContentUnavailableViewCompat: View {
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "display.2").font(.system(size: 28)).foregroundStyle(.secondary)
            Text(title).font(.callout.weight(.medium))
            Text(message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }
}

final class DragModel: ObservableObject {
    @Published var translation = CGSize.zero
    @Published var displayID: CGDirectDisplayID?
}

struct ArrangementView: View {
    let topology: DisplayTopology
    let selectedID: CGDirectDisplayID
    let isInteractionEnabled: Bool
    let onSelect: (CGDirectDisplayID) -> Void
    let onMove: (CGDirectDisplayID, CGPoint) -> Void
    @StateObject private var dragModel = DragModel()

    var body: some View {
        GeometryReader { proxy in
            let layout = DiagramLayout.compute(topology: topology, canvasSize: proxy.size, selectedID: selectedID)
            let activeDrag: DiagramDragPreview? = dragModel.displayID.flatMap { id in
                layout.dragPreview(for: id, translation: dragModel.translation, topology: topology)
            }
            let panelShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

            ZStack(alignment: .topLeading) {
                panelShape.fill(Color.primary.opacity(0.04))

                if let activeDrag {
                    let previewShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                    previewShape
                        .fill(Color.accentColor.opacity(0.10))
                        .overlay(previewShape.stroke(Color.accentColor.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
                        .frame(width: activeDrag.snappedFrame.width, height: activeDrag.snappedFrame.height)
                        .position(x: activeDrag.snappedFrame.midX, y: activeDrag.snappedFrame.midY)
                        .zIndex(90)
                }

                ForEach(layout.nodes.sorted { $0.number < $1.number }) { node in
                    let isDraggingThis = activeDrag?.displayID == node.id
                    let drawFrame = isDraggingThis ? activeDrag!.draggedFrame : node.frame
                    displayCard(node, size: drawFrame.size, isDragging: isDraggingThis)
                        .position(x: drawFrame.midX, y: drawFrame.midY)
                        .zIndex(isDraggingThis ? 100 : node.zIndex)
                }

                DiagramInteractionOverlay(
                    layout: layout,
                    isEnabled: isInteractionEnabled,
                    onSelect: onSelect,
                    onDragChanged: { id, translation in
                        dragModel.displayID = id
                        dragModel.translation = translation
                    },
                    onDragEnded: { id, translation, startLayout in
                        dragModel.translation = .zero
                        dragModel.displayID = nil
                        if let preview = startLayout.dragPreview(for: id, translation: translation, topology: topology) {
                            onMove(id, preview.snappedOrigin)
                        }
                    }
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .zIndex(200)
            }
            .clipShape(panelShape)
        }
    }

    @ViewBuilder
    private func displayCard(_ node: DiagramDisplayNode, size: CGSize, isDragging: Bool) -> some View {
        let outline = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let color: Color = node.isSelected ? .accentColor : .secondary
        switch node.role {
        case .main:
            outline
                .fill(color.opacity(node.isSelected ? 0.22 : 0.14))
                .background(outline.fill(.regularMaterial))
                .overlay(outline.stroke(color.opacity(node.isSelected ? 0.95 : 0.65), lineWidth: node.isSelected ? 2 : 1.5))
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(color.opacity(node.isSelected ? 0.75 : 0.45))
                        .frame(height: 3)
                        .padding(6)
                }
                .overlay {
                    Text("主屏 \(node.number)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 4)
                }
                .frame(width: size.width, height: size.height)
                .shadow(color: node.isSelected ? Color.black.opacity(0.14) : Color.black.opacity(0.05), radius: node.isSelected ? 4 : 2, y: 1)
                .accessibilityLabel("主显示器 \(node.number)，\(node.name)，点击查看设置")

        case .extended:
            outline
                .fill(color.opacity(isDragging ? 0.28 : (node.isSelected ? 0.22 : 0.14)))
                .background(outline.fill(.regularMaterial))
                .overlay(outline.stroke(color.opacity(node.isSelected || isDragging ? 0.95 : 0.65), lineWidth: node.isSelected || isDragging ? 2 : 1.5))
                .overlay {
                    Text("副屏 \(node.number)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 4)
                }
                .frame(width: size.width, height: size.height)
                .shadow(color: isDragging ? Color.black.opacity(0.18) : .clear, radius: 5, y: 2)
                .accessibilityLabel("副屏 \(node.number)，\(node.name)，点击选中或拖动调整位置")

        case .mirrored:
            let exposedAlignment = Alignment(
                horizontal: node.isSelected ? .center : (node.mirrorOffsetSign.x < 0 ? .leading : .trailing),
                vertical: node.isSelected ? .center : (node.mirrorOffsetSign.y > 0 ? .bottom : .top)
            )
            outline
                .fill(color.opacity(node.isSelected ? 0.20 : 0.11))
                .background(outline.fill(node.isSelected ? .regularMaterial : .ultraThinMaterial))
                .overlay(
                    outline.stroke(
                        color.opacity(node.isSelected ? 0.95 : 0.65),
                        style: StrokeStyle(lineWidth: node.isSelected ? 1.8 : 1.3, dash: [4, 3])
                    )
                )
                .overlay(alignment: exposedAlignment) {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.on.rectangle")
                            .font(.system(size: 9, weight: .semibold))
                        Text("镜像 \(node.number)")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                }
                .frame(width: size.width, height: size.height)
                .shadow(color: node.isSelected ? Color.black.opacity(0.16) : Color.black.opacity(0.06), radius: node.isSelected ? 4 : 2, y: 1)
                .accessibilityLabel("镜像屏 \(node.number)，\(node.name)，点击查看设置")
        }
    }
}

private struct DiagramInteractionOverlay: NSViewRepresentable {
    let layout: DiagramLayout
    let isEnabled: Bool
    let onSelect: (CGDirectDisplayID) -> Void
    let onDragChanged: (CGDirectDisplayID, CGSize) -> Void
    let onDragEnded: (CGDirectDisplayID, CGSize, DiagramLayout) -> Void

    func makeNSView(context: Context) -> DiagramInteractionNSView {
        let view = DiagramInteractionNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: DiagramInteractionNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DiagramInteractionNSView) {
        view.layout = layout
        view.isEnabled = isEnabled
        view.onSelect = onSelect
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
    }
}

private final class DiagramInteractionNSView: NSView {
    var layout = DiagramLayout(canvasSize: .zero, scale: 0.05, offset: .zero, nodes: [])
    var isEnabled = true
    var onSelect: ((CGDirectDisplayID) -> Void)?
    var onDragChanged: ((CGDirectDisplayID, CGSize) -> Void)?
    var onDragEnded: ((CGDirectDisplayID, CGSize, DiagramLayout) -> Void)?

    private var pressedID: CGDirectDisplayID?
    private var canDragPressed = false
    private var isDragging = false
    private var downPoint: CGPoint = .zero
    private var dragStartLayout: DiagramLayout?
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if !isDragging { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let hitID = layout.hitTest(at: point),
              let node = layout.node(for: hitID) else { return }
        pressedID = hitID
        canDragPressed = node.isDraggable
        isDragging = false
        downPoint = point
        dragStartLayout = layout
        onSelect?(hitID)
        if node.isDraggable {
            NSCursor.openHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let id = pressedID, canDragPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - downPoint.x
        let dy = point.y - downPoint.y
        if !isDragging, hypot(dx, dy) >= 3 {
            isDragging = true
            NSCursor.closedHand.set()
        }
        if isDragging {
            onDragChanged?(id, CGSize(width: dx, height: dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let id = pressedID else { return }
        let point = convert(event.locationInWindow, from: nil)
        let wasDragging = isDragging
        let startLayout = dragStartLayout ?? layout
        let translation = CGSize(width: point.x - downPoint.x, height: point.y - downPoint.y)

        pressedID = nil
        canDragPressed = false
        isDragging = false
        dragStartLayout = nil

        if wasDragging {
            onDragEnded?(id, translation, startLayout)
        }
        updateCursor(at: point)
    }

    private func updateCursor(at point: CGPoint) {
        guard isEnabled, !isDragging else { return }
        guard let hitID = layout.hitTest(at: point),
              let node = layout.node(for: hitID) else {
            NSCursor.arrow.set()
            return
        }
        if node.isDraggable {
            NSCursor.openHand.set()
        } else {
            NSCursor.pointingHand.set()
        }
    }
}
