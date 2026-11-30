import Foundation
import CoreGraphics

enum DiagramDisplayRole: Equatable {
    case main
    case extended
    case mirrored(sourceID: CGDirectDisplayID)

    var isMirrored: Bool {
        if case .mirrored = self { return true }
        return false
    }
}

struct DiagramDisplayNode: Equatable, Identifiable {
    let id: CGDirectDisplayID
    let number: Int
    let name: String
    let role: DiagramDisplayRole
    let isBuiltin: Bool
    let frame: CGRect
    let isSelected: Bool
    let zIndex: Double
    /// Stagger direction for mirrored cards (-1/+1 in X and Y), used to place badges in the exposed corner.
    let mirrorOffsetSign: CGPoint

    var isDraggable: Bool { role == .extended }
}

struct DiagramDragPreview: Equatable {
    let displayID: CGDirectDisplayID
    let draggedFrame: CGRect
    let snappedOrigin: CGPoint
    let snappedFrame: CGRect
}

struct DiagramLayout: Equatable {
    let canvasSize: CGSize
    let scale: CGFloat
    let offset: CGPoint
    let nodes: [DiagramDisplayNode]

    static func compute(topology: DisplayTopology,
                        canvasSize: CGSize,
                        selectedID: CGDirectDisplayID) -> DiagramLayout {
        guard canvasSize.width > 0, canvasSize.height > 0, !topology.displays.isEmpty else {
            return DiagramLayout(canvasSize: canvasSize, scale: 0.05, offset: .zero, nodes: [])
        }

        let independent = topology.independentDisplays.isEmpty ? [topology.displays[0]] : topology.independentDisplays
        let union = independent.dropFirst().reduce(independent[0].bounds) { $0.union($1.bounds) }
        let safeUnionWidth = max(union.width, 1)
        let safeUnionHeight = max(union.height, 1)

        // Pre-compute mirror stagger directions per source display so mirrored cards
        // peek out toward open canvas space rather than colliding with adjacent screens.
        var mirrorGroups: [CGDirectDisplayID: [ConnectedDisplay]] = [:]
        for display in topology.displays where display.isMirrored {
            let sourceID = display.mirrorSourceID ?? topology.mainID
            mirrorGroups[sourceID, default: []].append(display)
        }

        let staggerX: CGFloat = 24
        let staggerY: CGFloat = 18
        var mirrorDirections: [CGDirectDisplayID: CGPoint] = [:]
        var extraLeft: CGFloat = 0
        var extraRight: CGFloat = 0
        var extraTop: CGFloat = 0
        var extraBottom: CGFloat = 0

        for (sourceID, mirrors) in mirrorGroups {
            guard let source = independent.first(where: { $0.id == sourceID }) else { continue }
            let others = independent.filter { $0.id != sourceID }.map(\.bounds)
            let dir = openStaggerDirection(for: source.bounds, others: others)
            mirrorDirections[sourceID] = dir
            let count = CGFloat(mirrors.count)
            if dir.x < 0 { extraLeft = max(extraLeft, staggerX * count) }
            if dir.x > 0 { extraRight = max(extraRight, staggerX * count) }
            if dir.y < 0 { extraTop = max(extraTop, staggerY * count) }
            if dir.y > 0 { extraBottom = max(extraBottom, staggerY * count) }
        }

        let basePad: CGFloat = 10
        let availWidth = max(canvasSize.width - basePad * 2 - extraLeft - extraRight, 40)
        let availHeight = max(canvasSize.height - basePad * 2 - extraTop - extraBottom, 40)
        var scale = min(availWidth / safeUnionWidth, availHeight / safeUnionHeight, 0.13)

        func buildFrames(scale s: CGFloat, originOffset: CGPoint) -> [(ConnectedDisplay, DiagramDisplayRole, CGRect, CGPoint, Double)] {
            var independentFrames: [CGDirectDisplayID: CGRect] = [:]
            var entries: [(ConnectedDisplay, DiagramDisplayRole, CGRect, CGPoint, Double)] = []

            for (idx, display) in independent.enumerated() {
                let rect = CGRect(
                    x: originOffset.x + display.bounds.minX * s,
                    y: originOffset.y + display.bounds.minY * s,
                    width: max(display.bounds.width * s, 32),
                    height: max(display.bounds.height * s, 24)
                )
                independentFrames[display.id] = rect
                let role: DiagramDisplayRole = display.id == topology.mainID ? .main : .extended
                let baseZ: Double = (role == .main ? 20.0 : 30.0) + Double(idx) * 0.1
                let z = display.id == selectedID ? baseZ + 50.0 : baseZ
                entries.append((display, role, rect, .zero, z))
            }

            let fallbackRect = independentFrames[topology.mainID] ?? independentFrames.values.first ?? CGRect(x: 0, y: 0, width: 80, height: 50)
            for (sourceID, mirrors) in mirrorGroups {
                let sourceRect = independentFrames[sourceID] ?? fallbackRect
                let dir = mirrorDirections[sourceID] ?? CGPoint(x: -1, y: 1)
                let cardWidth = max(56, min(sourceRect.width * 0.88, sourceRect.width))
                let cardHeight = max(36, min(sourceRect.height * 0.88, sourceRect.height))
                for (mIdx, mirror) in mirrors.enumerated() {
                    let step = CGFloat(mIdx + 1)
                    let cx = sourceRect.midX + dir.x * staggerX * step
                    let cy = sourceRect.midY + dir.y * staggerY * step
                    let rect = CGRect(x: cx - cardWidth / 2, y: cy - cardHeight / 2, width: cardWidth, height: cardHeight)
                    let baseZ = 10.0 + Double(mIdx) * 0.1
                    let z = mirror.id == selectedID ? baseZ + 60.0 : baseZ
                    entries.append((mirror, .mirrored(sourceID: sourceID), rect, dir, z))
                }
            }
            return entries
        }

        // First pass: position independent displays centered inside remaining area.
        var offset = CGPoint(
            x: (canvasSize.width - union.width * scale) / 2 - union.minX * scale,
            y: (canvasSize.height - union.height * scale) / 2 - union.minY * scale
        )
        var entries = buildFrames(scale: scale, originOffset: offset)

        // Second pass: fit the combined bounding box (including staggered mirrored cards)
        // cleanly inside the canvas with balanced padding.
        if let combined = entries.map(\.2).reduce(nil as CGRect?, { acc, r in acc?.union(r) ?? r }) {
            let maxW = max(canvasSize.width - 16, 40)
            let maxH = max(canvasSize.height - 16, 40)
            if combined.width > maxW || combined.height > maxH {
                let shrink = min(maxW / max(combined.width, 1), maxH / max(combined.height, 1))
                scale *= shrink
                offset = CGPoint(
                    x: (canvasSize.width - union.width * scale) / 2 - union.minX * scale,
                    y: (canvasSize.height - union.height * scale) / 2 - union.minY * scale
                )
                entries = buildFrames(scale: scale, originOffset: offset)
            }
            if let finalBox = entries.map(\.2).reduce(nil as CGRect?, { acc, r in acc?.union(r) ?? r }) {
                let shiftX = (canvasSize.width - finalBox.width) / 2 - finalBox.minX
                let shiftY = (canvasSize.height - finalBox.height) / 2 - finalBox.minY
                offset.x += shiftX
                offset.y += shiftY
                entries = entries.map { ($0.0, $0.1, $0.2.offsetBy(dx: shiftX, dy: shiftY), $0.3, $0.4) }
            }
        }

        let nodes = entries.map { display, role, rect, dir, z in
            DiagramDisplayNode(
                id: display.id,
                number: topology.number(for: display.id),
                name: display.name,
                role: role,
                isBuiltin: display.isBuiltin,
                frame: rect,
                isSelected: display.id == selectedID,
                zIndex: z,
                mirrorOffsetSign: dir
            )
        }.sorted { lhs, rhs in
            if lhs.zIndex != rhs.zIndex { return lhs.zIndex < rhs.zIndex }
            return lhs.number < rhs.number
        }

        return DiagramLayout(canvasSize: canvasSize, scale: scale, offset: offset, nodes: nodes)
    }

    func hitTest(at point: CGPoint) -> CGDirectDisplayID? {
        for node in nodes.reversed() where node.frame.contains(point) {
            return node.id
        }
        return nil
    }

    func node(for id: CGDirectDisplayID) -> DiagramDisplayNode? {
        nodes.first { $0.id == id }
    }

    func canvasRect(for displayBounds: CGRect) -> CGRect {
        CGRect(
            x: offset.x + displayBounds.minX * scale,
            y: offset.y + displayBounds.minY * scale,
            width: max(displayBounds.width * scale, 32),
            height: max(displayBounds.height * scale, 24)
        )
    }

    func dragPreview(for displayID: CGDirectDisplayID,
                     translation: CGSize,
                     topology: DisplayTopology) -> DiagramDragPreview? {
        guard let snapshot = topology.arrangement,
              let target = snapshot.secondaries.first(where: { $0.id == displayID }),
              scale > 0 else { return nil }
        let proposedOrigin = CGPoint(
            x: target.bounds.minX + translation.width / scale,
            y: target.bounds.minY + translation.height / scale
        )
        let otherScreens = snapshot.displays.filter { $0.id != displayID }.map(\.bounds)
        let snappedOrigin = LayoutGeometry.snappedToDisplays(
            secondary: target.bounds.size,
            proposed: proposedOrigin,
            otherScreens: otherScreens
        ) ?? proposedOrigin

        let draggedFrame = canvasRect(for: CGRect(origin: proposedOrigin, size: target.bounds.size))
        let snappedFrame = canvasRect(for: CGRect(origin: snappedOrigin, size: target.bounds.size))
        return DiagramDragPreview(
            displayID: displayID,
            draggedFrame: draggedFrame,
            snappedOrigin: snappedOrigin,
            snappedFrame: snappedFrame
        )
    }

    private static func openStaggerDirection(for source: CGRect, others: [CGRect]) -> CGPoint {
        let touchesLeft = others.contains { other in
            abs(other.maxX - source.minX) < 2 && min(other.maxY, source.maxY) - max(other.minY, source.minY) > 0
        }
        let touchesRight = others.contains { other in
            abs(other.minX - source.maxX) < 2 && min(other.maxY, source.maxY) - max(other.minY, source.minY) > 0
        }
        let touchesBottom = others.contains { other in
            abs(other.minY - source.maxY) < 2 && min(other.maxX, source.maxX) - max(other.minX, source.minX) > 0
        }
        let touchesTop = others.contains { other in
            abs(other.maxY - source.minY) < 2 && min(other.maxX, source.maxX) - max(other.minX, source.minX) > 0
        }

        let dirX: CGFloat = !touchesLeft ? -1 : (!touchesRight ? 1 : -1)
        let dirY: CGFloat = !touchesBottom ? 1 : (!touchesTop ? -1 : 1)
        return CGPoint(x: dirX, y: dirY)
    }
}
