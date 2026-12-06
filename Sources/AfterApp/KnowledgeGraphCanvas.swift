import AfterCore
import AfterLocalization
import SwiftUI

/// Links are drawn together. Each material remains a native button, with a
/// visible keyboard focus and the same open action for mouse and accessibility.
struct KnowledgeGraphCanvas: View {
    let nodes: [KnowledgeGraphNode]
    let edges: [KnowledgeGraphEdge]
    let layout: KnowledgeGraphLayout.Result
    let open: (KnowledgeGraphNode) -> Void
    private let titles: [String: String]
    private let adjacency: [String: Set<String>]
    private let hints: [String: [String]]

    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focusedNode: String?
    @State private var hoveredNode: String?
    @State private var viewport = Viewport()
    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: MagnifyGesture.Value?

    init(nodes: [KnowledgeGraphNode], edges: [KnowledgeGraphEdge], layout: KnowledgeGraphLayout.Result,
         open: @escaping (KnowledgeGraphNode) -> Void) {
        self.nodes = nodes
        self.edges = edges
        self.layout = layout
        self.open = open
        let titles = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, Self.title(for: $0)) })
        self.titles = titles

        var adjacency: [String: Set<String>] = [:]
        var hints: [String: [String]] = [:]
        for edge in edges {
            for (id, other) in [(edge.sourceID, edge.targetID), (edge.targetID, edge.sourceID)] {
                adjacency[id, default: []].insert(other)
                guard edge.isAI, let relation = edge.relation, let reason = edge.reason,
                      let title = titles[other], hints[id, default: []].count < 3 else { continue }
                hints[id, default: []].append(title + " · " + graphRelationLabel(relation) + "\n" + reason)
            }
        }
        self.adjacency = adjacency
        self.hints = hints
    }

    private struct Viewport {
        static let minZoom: CGFloat = 0.55
        static let maxZoom: CGFloat = 5
        var zoom: CGFloat = 1
        var pan: CGSize = .zero

        func magnified(by factor: CGFloat, around anchor: CGPoint, in size: CGSize) -> Self {
            let nextZoom = min(Self.maxZoom, max(Self.minZoom, zoom * factor))
            let ratio = nextZoom / zoom
            let x = anchor.x - size.width / 2
            let y = anchor.y - size.height / 2
            return Self(zoom: nextZoom, pan: CGSize(
                width: x + (pan.width - x) * ratio,
                height: y + (pan.height - y) * ratio
            ))
        }
    }

    private struct NodePlacement {
        let point: CGPoint
        let labelWidth: CGFloat
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let display = displayViewport(in: size)
            let scale = fittedScale(in: size) * display.zoom
            let points = nodeCenters(in: size, viewport: display, scale: scale)
            let active = hoveredNode ?? focusedNode
            let adjacent = active.flatMap { adjacency[$0] } ?? []
            let diameter = min(36, max(7, 29 * scale))
            let hitSize = min(43, max(diameter + 3, 37 * scale))
            let placement = placeNodes(points, size: size, hitSize: hitSize, active: active)

            ZStack(alignment: .topLeading) {
                drawing(points: points, active: active, pan: display.pan)
                    .accessibilityHidden(true)
                    .contentShape(Rectangle())
                    .gesture(panGesture(in: size))
                ForEach(nodes) { node in
                    if let target = placement[node.id] {
                        nodeButton(node, placement: target, diameter: diameter, hitSize: hitSize,
                                   highlighted: node.id == active, dimmed: active != nil && node.id != active && !adjacent.contains(node.id),
                                   hints: hints[node.id] ?? [])
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .simultaneousGesture(pinchGesture(in: size))
        }
        .background { Ink.soft.background(Ink.field) }
        .overlay(alignment: .bottomTrailing) {
            zoomControls
                .padding(5)
                .appFloatingControls()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("knowledge.graph.zoom.toolbar")
                .padding(12)
        }
        .clipShape(RoundedRectangle(cornerRadius: AppLayout.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: AppLayout.cardRadius)
                .strokeBorder(contrast == .increased ? Ink.secondaryText : Ink.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("knowledge.graph.canvas")
        .onChange(of: nodes.map(\.id)) { _, ids in
            if let hoveredNode, !ids.contains(hoveredNode) { self.hoveredNode = nil }
            if let focusedNode, !ids.contains(focusedNode) { self.focusedNode = nil }
        }
    }

    private func fittedScale(in size: CGSize) -> CGFloat {
        let width = max(size.width - 44, 1)
        // Fit centers the material bounds clear of the floating controls and node labels.
        let height = max(size.height - 128, 1)
        return min(1.7, min(width / max(1, layout.bounds.width), height / max(1, layout.bounds.height)))
    }

    private func constrain(_ view: Viewport, in size: CGSize) -> Viewport {
        let scale = fittedScale(in: size) * view.zoom
        let maxX = max(0, (size.width + layout.bounds.width * scale) / 2 - 46)
        let maxY = max(0, (size.height + layout.bounds.height * scale) / 2 - 46)
        return Viewport(zoom: view.zoom, pan: CGSize(
            width: min(maxX, max(-maxX, view.pan.width)),
            height: min(maxY, max(-maxY, view.pan.height))
        ))
    }

    private func displayViewport(in size: CGSize) -> Viewport {
        var current = viewport
        if let pinch {
            current = viewport.magnified(by: pinch.magnification, around: CGPoint(
                x: pinch.startAnchor.x * size.width,
                y: pinch.startAnchor.y * size.height
            ), in: size)
        }
        current.pan.width += drag.width
        current.pan.height += drag.height
        return constrain(current, in: size)
    }

    private func panGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                var next = viewport
                next.pan.width += value.translation.width
                next.pan.height += value.translation.height
                viewport = constrain(next, in: size)
            }
    }

    private func pinchGesture(in size: CGSize) -> some Gesture {
        MagnifyGesture().updating($pinch) { value, state, _ in state = value }
            .onEnded { value in
                let anchor = CGPoint(x: value.startAnchor.x * size.width, y: value.startAnchor.y * size.height)
                viewport = constrain(viewport.magnified(by: value.magnification, around: anchor, in: size), in: size)
            }
    }

    private func resetView() {
        viewport = Viewport()
        hoveredNode = nil
        focusedNode = nil
    }

    private func nodeCenters(in size: CGSize, viewport: Viewport, scale: CGFloat) -> [String: CGPoint] {
        layout.positions.mapValues { point in
            CGPoint(x: (point.x - layout.bounds.midX) * scale + size.width / 2 + viewport.pan.width,
                    y: (point.y - layout.bounds.midY) * scale + size.height / 2 + viewport.pan.height)
        }
    }

    /// Keep a focused label legible in a dense view. Other labels yield to
    /// markers and existing labels; every node still has its full title.
    private func placeNodes(_ points: [String: CGPoint], size: CGSize, hitSize: CGFloat,
                            active: String?) -> [String: NodePlacement] {
        let screen = CGRect(origin: .zero, size: size)
        let onScreen = points.filter { screen.insetBy(dx: -hitSize, dy: -hitSize).contains($0.value) }
        let markers = onScreen.mapValues {
            CGRect(x: $0.x - hitSize / 2, y: $0.y - hitSize / 2, width: hitSize, height: hitSize)
        }
        var labels: [CGRect] = []
        var result: [String: NodePlacement] = [:]
        let order = nodes.filter { $0.id == active } + nodes.filter { $0.id != active }
        for node in order {
            guard let point = onScreen[node.id] else { continue }
            let highlighted = node.id == active
            let title = titles[node.id] ?? node.title
            let width = min(highlighted ? 190 : 148, max(32, CGFloat(title.prefix(28).count) * 7 + 12))
            let label = CGRect(x: point.x - width / 2, y: point.y + hitSize / 2 + 3, width: width, height: 21)
            let fits = screen.insetBy(dx: 4, dy: 4).contains(label)
            let intersects = labels.contains { $0.intersects(label) } || markers.contains {
                $0.key != node.id && $0.value.intersects(label)
            }
            let show = fits && (highlighted || !intersects)
            result[node.id] = NodePlacement(point: point, labelWidth: show ? width : 0)
            if show { labels.append(label) }
        }
        return result
    }

    private static func title(for node: KnowledgeGraphNode) -> String {
        let value = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (node.kind == .meeting ? L("Встреча") : L("Новая заметка")) : value
    }

    private func drawing(points: [String: CGPoint], active: String?, pan: CGSize) -> some View {
        Canvas { context, size in
            let step: CGFloat = 22
            let left = pan.width.truncatingRemainder(dividingBy: step)
            let top = pan.height.truncatingRemainder(dividingBy: step)
            var dots = Path()
            for x in stride(from: left, to: size.width, by: step) {
                for y in stride(from: top, to: size.height, by: step) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.4, height: 1.4))
                }
            }
            context.fill(dots, with: .color(Ink.secondaryText.opacity(0.20)))

            var regularLines = Path()
            var focusedLines = Path()
            var aiLines = Path()
            var focusedAILines = Path()
            for edge in edges {
                guard let source = points[edge.sourceID], let target = points[edge.targetID] else { continue }
                let focused = edge.sourceID == active || edge.targetID == active
                switch (edge.isAI, focused) {
                case (true, true):
                    focusedAILines.move(to: source)
                    focusedAILines.addLine(to: target)
                case (false, true):
                    focusedLines.move(to: source)
                    focusedLines.addLine(to: target)
                case (true, false):
                    aiLines.move(to: source)
                    aiLines.addLine(to: target)
                case (false, false):
                    regularLines.move(to: source)
                    regularLines.addLine(to: target)
                }
            }
            let linkOpacity = active == nil ? (contrast == .increased ? 0.68 : 0.43) : 0.19
            context.stroke(regularLines, with: .color(Ink.secondaryText.opacity(linkOpacity)), lineWidth: 1)
            context.stroke(aiLines, with: .color(Ink.accent.opacity(active == nil ? 0.75 : 0.25)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
            context.stroke(focusedLines, with: .color(Ink.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            context.stroke(focusedAILines, with: .color(Ink.accent),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4]))
        }
    }

    private func nodeButton(_ node: KnowledgeGraphNode, placement: NodePlacement,
                            diameter: CGFloat, hitSize: CGFloat, highlighted: Bool, dimmed: Bool,
                            hints: [String]) -> some View {
        let hasLabel = placement.labelWidth > 0
        let labelSpace: CGFloat = hasLabel ? 24 : 0
        let meeting = node.kind == .meeting
        let title = titles[node.id] ?? node.title
        return Button { open(node) } label: {
            VStack(spacing: 3) {
                marker(meeting: meeting, diameter: diameter, highlighted: highlighted)
                    .frame(width: hitSize, height: hitSize)
                if hasLabel {
                    Text(title)
                        .font(highlighted ? AppTypography.captionStrong : AppTypography.caption)
                        .foregroundStyle(dimmed ? Ink.secondaryText : Color.primary)
                        .lineLimit(1).padding(.horizontal, 4)
                        .frame(width: placement.labelWidth, height: 21)
                        .background(highlighted ? Ink.controlSurface : Ink.field,
                                    in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .contentShape(NodeHitArea(markerSize: hitSize, labelWidth: placement.labelWidth))
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focusedNode, equals: node.id)
        .onHover { inside in
            if inside { hoveredNode = node.id }
            else if hoveredNode == node.id { hoveredNode = nil }
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(meeting ? L("Встреча") : L("Заметка")))
        .help(([title] + hints).joined(separator: "\n\n"))
        .accessibilityIdentifier("knowledge.graph.node." + node.id)
        .position(x: placement.point.x, y: placement.point.y + labelSpace / 2)
        .zIndex(highlighted ? 1 : 0)
    }

    private struct NodeHitArea: Shape {
        let markerSize: CGFloat
        let labelWidth: CGFloat

        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.addRect(CGRect(x: rect.midX - markerSize / 2, y: rect.minY, width: markerSize, height: markerSize))
            if labelWidth > 0 {
                path.addRect(CGRect(x: rect.midX - labelWidth / 2, y: rect.minY + markerSize,
                                    width: labelWidth, height: rect.height - markerSize))
            }
            return path
        }
    }

    private func marker(meeting: Bool, diameter: CGFloat, highlighted: Bool) -> some View {
        let shape = meeting
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: diameter * 0.22))
        return Image(systemName: meeting ? "waveform" : "note.text")
            .font(.system(size: max(5, diameter * 0.43), weight: .medium))
            .foregroundStyle(highlighted || !meeting ? Ink.accent : Color.primary)
            .frame(width: diameter, height: diameter)
            .background(Ink.field, in: shape)
            .overlay {
                shape.stroke(highlighted ? Ink.accent : Ink.secondaryText.opacity(0.64),
                             lineWidth: highlighted ? 2 : 1)
            }
            .accessibilityHidden(true)
    }

    private var zoomControls: some View {
        HStack(spacing: 5) {
            Button { setZoom(viewport.zoom / 1.25) } label: {
                Image(systemName: "minus").frame(width: 25, height: 26)
            }.accessibilityLabel(L("Уменьшить граф")).help(L("Уменьшить граф"))
                .accessibilityIdentifier("knowledge.graph.zoom.out")
                .disabled(viewport.zoom <= Viewport.minZoom)
            Text(Double(viewport.zoom).formatted(.percent.precision(.fractionLength(0))))
                .font(AppTypography.caption).monospacedDigit().frame(minWidth: 43)
                .accessibilityIdentifier("knowledge.graph.zoom.value")
            Button { setZoom(viewport.zoom * 1.25) } label: {
                Image(systemName: "plus").frame(width: 25, height: 26)
            }.accessibilityLabel(L("Увеличить граф")).help(L("Увеличить граф"))
                .accessibilityIdentifier("knowledge.graph.zoom.in")
                .disabled(viewport.zoom >= Viewport.maxZoom)
            Divider().frame(height: 17)
            Button { resetView() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 25, height: 26)
            }.accessibilityLabel(L("Вписать граф")).help(L("Вписать граф"))
                .accessibilityIdentifier("knowledge.graph.fit")
        }.buttonStyle(.borderless)
    }

    private func setZoom(_ zoom: CGFloat) {
        viewport = viewport.magnified(by: zoom / viewport.zoom, around: .zero, in: .zero)
    }
}
