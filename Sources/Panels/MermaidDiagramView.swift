import AppKit
import Foundation
import SwiftUI

/// Renders a fenced ` ```mermaid ` code block natively using SwiftUI `Canvas`
/// and Foundation parsing (no web view or JavaScript runtime). Supports
/// flowcharts / directed graphs (`graph` / `flowchart`) and sequence diagrams
/// (`sequenceDiagram`), and degrades gracefully to a monospaced code block for
/// unsupported or malformed diagram types.
struct MermaidBlockView: View {
    let source: String
    let isDark: Bool

    static func isMermaidLanguage(_ language: String?) -> Bool {
        guard let language else { return false }
        return language.caseInsensitiveCompare("mermaid") == .orderedSame
    }

    var body: some View {
        switch MermaidDiagramParser.parse(source) {
        case .flowchart(let chart):
            MermaidFlowchartCanvasView(chart: chart, isDark: isDark)
                .frame(maxWidth: .infinity)
        case .sequence(let sequence):
            MermaidSequenceCanvasView(sequence: sequence, isDark: isDark)
                .frame(maxWidth: .infinity)
        case .none:
            MermaidFallbackCodeView(source: source)
        }
    }
}

// MARK: - Diagram AST & Parser

enum MermaidDiagram: Equatable {
    case flowchart(MermaidFlowchart)
    case sequence(MermaidSequence)
}

enum MermaidFlowDirection: Equatable {
    case topDown
    case bottomUp
    case leftRight
    case rightLeft
}

enum MermaidNodeShape: Equatable {
    case rectangle
    case rounded
    case diamond
    case circle
    case stadium
}

struct MermaidFlowNode: Identifiable, Equatable {
    let id: String
    var label: String
    var shape: MermaidNodeShape
}

enum MermaidEdgeStyle: Equatable {
    case solidArrow
    case solidLine
    case dottedArrow
    case thickArrow
}

struct MermaidFlowEdge: Equatable {
    let from: String
    let to: String
    let label: String?
    let style: MermaidEdgeStyle
}

struct MermaidFlowchart: Equatable {
    let direction: MermaidFlowDirection
    let nodes: [MermaidFlowNode]
    let edges: [MermaidFlowEdge]
}

struct MermaidSequenceParticipant: Identifiable, Equatable {
    let id: String
    var label: String
}

struct MermaidSequenceMessage: Equatable {
    let from: String
    let to: String
    let text: String
    let isDashed: Bool
}

struct MermaidSequence: Equatable {
    let participants: [MermaidSequenceParticipant]
    let messages: [MermaidSequenceMessage]
}

enum MermaidDiagramParser {
    static func parse(_ source: String) -> MermaidDiagram? {
        let rawLines = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }

        guard let header = rawLines.first else { return nil }
        let body = Array(rawLines.dropFirst())

        if header.lowercased().hasPrefix("sequencediagram") {
            return parseSequence(body).map(MermaidDiagram.sequence)
        }

        if let direction = parseFlowchartHeader(header) {
            return parseFlowchart(direction: direction, lines: body).map(MermaidDiagram.flowchart)
        }

        return nil
    }

    private static func parseFlowchartHeader(_ header: String) -> MermaidFlowDirection? {
        let trimmed = header.replacingOccurrences(of: ";", with: " ")
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let keyword = tokens.first?.lowercased(),
              keyword == "graph" || keyword == "flowchart" else {
            return nil
        }
        let dir = tokens.dropFirst().first?.uppercased() ?? "TD"
        switch dir {
        case "TD", "TB": return .topDown
        case "BT": return .bottomUp
        case "LR": return .leftRight
        case "RL": return .rightLeft
        default: return .topDown
        }
    }

    private static func parseFlowchart(direction: MermaidFlowDirection, lines: [String]) -> MermaidFlowchart? {
        var nodesByID: [String: MermaidFlowNode] = [:]
        var nodeOrder: [String] = []
        var edges: [MermaidFlowEdge] = []

        func upsertNode(_ node: MermaidFlowNode) {
            if var existing = nodesByID[node.id] {
                if existing.label == existing.id && node.label != node.id {
                    existing.label = node.label
                    existing.shape = node.shape
                    nodesByID[node.id] = existing
                }
            } else {
                nodesByID[node.id] = node
                nodeOrder.append(node.id)
            }
        }

        let statements = lines.flatMap { line -> [String] in
            // Support semicolon-separated statements on a single line (e.g. `graph TD; A-->B`).
            line.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        for statement in statements {
            let lower = statement.lowercased()
            if lower.hasPrefix("subgraph") || lower == "end" || lower.hasPrefix("classdef")
                || lower.hasPrefix("class ") || lower.hasPrefix("style ") || lower.hasPrefix("linkstyle")
                || lower.hasPrefix("click ") || lower.hasPrefix("direction ") {
                continue
            }

            if let parsed = parseEdgeStatement(statement) {
                upsertNode(parsed.from)
                upsertNode(parsed.to)
                edges.append(MermaidFlowEdge(
                    from: parsed.from.id,
                    to: parsed.to.id,
                    label: parsed.label,
                    style: parsed.style
                ))
            } else if let standalone = parseNodeToken(statement) {
                upsertNode(standalone)
            }
        }

        let nodes = nodeOrder.compactMap { nodesByID[$0] }
        guard !nodes.isEmpty else { return nil }
        return MermaidFlowchart(direction: direction, nodes: nodes, edges: edges)
    }

    private struct ParsedEdge {
        let from: MermaidFlowNode
        let to: MermaidFlowNode
        let label: String?
        let style: MermaidEdgeStyle
    }

    private static let arrowOperators: [(token: String, style: MermaidEdgeStyle)] = [
        ("-.->", .dottedArrow),
        ("==>", .thickArrow),
        ("-->", .solidArrow),
        ("---", .solidLine),
    ]

    private static func parseEdgeStatement(_ statement: String) -> ParsedEdge? {
        // Handle inline label form: `A -- label --> B`
        if let inlineRange = statement.range(of: "-->"),
           let dashRange = statement[..<inlineRange.lowerBound].range(of: " -- ") {
            let leftText = String(statement[..<dashRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let labelText = String(statement[dashRange.upperBound..<inlineRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rightText = String(statement[inlineRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let from = parseNodeToken(leftText), let to = parseNodeToken(rightText) {
                return ParsedEdge(from: from, to: to, label: labelText.isEmpty ? nil : labelText, style: .solidArrow)
            }
        }

        for (op, style) in arrowOperators {
            guard let range = statement.range(of: op) else { continue }
            let leftRaw = String(statement[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            var rightRaw = String(statement[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            var edgeLabel: String?

            if rightRaw.hasPrefix("|"), let closingPipe = rightRaw.dropFirst().firstIndex(of: "|") {
                edgeLabel = String(rightRaw[rightRaw.index(after: rightRaw.startIndex)..<closingPipe])
                    .trimmingCharacters(in: .whitespaces)
                rightRaw = String(rightRaw[rightRaw.index(after: closingPipe)...])
                    .trimmingCharacters(in: .whitespaces)
            }

            if let from = parseNodeToken(leftRaw), let to = parseNodeToken(rightRaw) {
                return ParsedEdge(from: from, to: to, label: edgeLabel, style: style)
            }
        }

        return nil
    }

    private static func parseNodeToken(_ raw: String) -> MermaidFlowNode? {
        let token = raw.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { return nil }

        let delimiters: [(open: String, close: String, shape: MermaidNodeShape)] = [
            ("([", "])", .stadium),
            ("((", "))", .circle),
            ("[", "]", .rectangle),
            ("(", ")", .rounded),
            ("{", "}", .diamond),
        ]

        for (open, close, shape) in delimiters {
            if let openRange = token.range(of: open), token.hasSuffix(close) {
                let id = String(token[..<openRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                guard !id.isEmpty else { continue }
                let labelStart = openRange.upperBound
                let labelEnd = token.index(token.endIndex, offsetBy: -close.count)
                guard labelStart <= labelEnd else { continue }
                var label = String(token[labelStart..<labelEnd]).trimmingCharacters(in: .whitespaces)
                if label.hasPrefix("\""), label.hasSuffix("\""), label.count >= 2 {
                    label = String(label.dropFirst().dropLast())
                }
                return MermaidFlowNode(id: id, label: label.isEmpty ? id : label, shape: shape)
            }
        }

        // Bare node identifier (no spaces).
        if token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
            return MermaidFlowNode(id: token, label: token, shape: .rectangle)
        }

        return nil
    }

    private static func parseSequence(_ lines: [String]) -> MermaidSequence? {
        var participantsByID: [String: MermaidSequenceParticipant] = [:]
        var participantOrder: [String] = []
        var messages: [MermaidSequenceMessage] = []

        func ensureParticipant(id: String, label: String? = nil) {
            if var existing = participantsByID[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                    participantsByID[id] = existing
                }
            } else {
                participantsByID[id] = MermaidSequenceParticipant(id: id, label: label ?? id)
                participantOrder.append(id)
            }
        }

        let seqArrows: [(token: String, dashed: Bool)] = [
            ("-->>", true),
            ("-->", true),
            ("--x", true),
            ("->>", false),
            ("->", false),
            ("-x", false),
        ]

        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("participant ") || lower.hasPrefix("actor ") {
                let rest = line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                if let asRange = rest.range(of: " as ", options: .caseInsensitive) {
                    let id = String(rest[..<asRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let alias = String(rest[asRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !id.isEmpty { ensureParticipant(id: id, label: alias.isEmpty ? id : alias) }
                } else {
                    let id = rest.trimmingCharacters(in: .whitespaces)
                    if !id.isEmpty { ensureParticipant(id: id) }
                }
                continue
            }

            for (arrow, dashed) in seqArrows {
                guard let arrowRange = line.range(of: arrow) else { continue }
                let from = String(line[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let afterArrow = String(line[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                let to: String
                let text: String
                if let colon = afterArrow.firstIndex(of: ":") {
                    to = String(afterArrow[..<colon]).trimmingCharacters(in: .whitespaces)
                    text = String(afterArrow[afterArrow.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    to = afterArrow
                    text = ""
                }
                guard !from.isEmpty, !to.isEmpty else { break }
                ensureParticipant(id: from)
                ensureParticipant(id: to)
                messages.append(MermaidSequenceMessage(from: from, to: to, text: text, isDashed: dashed))
                break
            }
        }

        let participants = participantOrder.compactMap { participantsByID[$0] }
        guard !participants.isEmpty else { return nil }
        return MermaidSequence(participants: participants, messages: messages)
    }
}

// MARK: - Native Flowchart Renderer

private struct MermaidFlowchartCanvasView: View {
    let chart: MermaidFlowchart
    let isDark: Bool

    private var layout: FlowchartLayout {
        FlowchartLayout.compute(for: chart)
    }

    var body: some View {
        let computed = layout
        ScrollView(.horizontal, showsIndicators: true) {
            Canvas { context, _ in
                drawEdges(in: &context, layout: computed)
                drawNodes(in: &context, layout: computed)
            }
            .frame(width: computed.canvasSize.width, height: computed.canvasSize.height)
            .padding(12)
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
    }

    private func drawEdges(in context: inout GraphicsContext, layout: FlowchartLayout) {
        let strokeColor = Color(nsColor: .secondaryLabelColor)
        for edge in chart.edges {
            guard let fromRect = layout.frames[edge.from],
                  let toRect = layout.frames[edge.to] else { continue }
            let (start, end) = connectionPoints(from: fromRect, to: toRect, direction: chart.direction)

            var path = Path()
            path.move(to: start)
            let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            switch chart.direction {
            case .topDown, .bottomUp:
                path.addCurve(
                    to: end,
                    control1: CGPoint(x: start.x, y: mid.y),
                    control2: CGPoint(x: end.x, y: mid.y)
                )
            case .leftRight, .rightLeft:
                path.addCurve(
                    to: end,
                    control1: CGPoint(x: mid.x, y: start.y),
                    control2: CGPoint(x: mid.x, y: end.y)
                )
            }

            let strokeStyle: StrokeStyle = {
                switch edge.style {
                case .dottedArrow: return StrokeStyle(lineWidth: 1.5, dash: [4, 4])
                case .thickArrow: return StrokeStyle(lineWidth: 2.5)
                case .solidArrow, .solidLine: return StrokeStyle(lineWidth: 1.5)
                }
            }()
            context.stroke(path, with: .color(strokeColor), style: strokeStyle)

            if edge.style != .solidLine {
                drawArrowhead(in: &context, tip: end, from: start, color: strokeColor)
            }

            if let label = edge.label, !label.isEmpty {
                let text = Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: .secondaryLabelColor))
                let resolved = context.resolve(text)
                let size = resolved.measure(in: CGSize(width: 180, height: 32))
                let pillRect = CGRect(
                    x: mid.x - size.width / 2 - 4,
                    y: mid.y - size.height / 2 - 2,
                    width: size.width + 8,
                    height: size.height + 4
                )
                context.fill(
                    Path(roundedRect: pillRect, cornerRadius: 4),
                    with: .color(Color(nsColor: .textBackgroundColor))
                )
                context.draw(resolved, at: mid, anchor: .center)
            }
        }
    }

    private func drawNodes(in context: inout GraphicsContext, layout: FlowchartLayout) {
        let fillColor = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
        let borderColor = Color.accentColor.opacity(0.65)
        let textColor = Color(nsColor: .labelColor)

        for node in chart.nodes {
            guard let rect = layout.frames[node.id] else { continue }
            let shapePath = path(for: node.shape, in: rect)
            context.fill(shapePath, with: .color(fillColor))
            context.stroke(shapePath, with: .color(borderColor), lineWidth: 1.25)

            let text = Text(node.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(textColor)
            context.draw(
                context.resolve(text),
                at: CGPoint(x: rect.midX, y: rect.midY),
                anchor: .center
            )
        }
    }

    private func path(for shape: MermaidNodeShape, in rect: CGRect) -> Path {
        switch shape {
        case .rectangle:
            return Path(roundedRect: rect, cornerRadius: 5)
        case .rounded:
            return Path(roundedRect: rect, cornerRadius: 12)
        case .stadium:
            return Path(roundedRect: rect, cornerRadius: rect.height / 2)
        case .circle:
            return Path(ellipseIn: rect)
        case .diamond:
            var path = Path()
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            path.closeSubpath()
            return path
        }
    }

    private func connectionPoints(
        from: CGRect,
        to: CGRect,
        direction: MermaidFlowDirection
    ) -> (CGPoint, CGPoint) {
        switch direction {
        case .topDown:
            return (CGPoint(x: from.midX, y: from.maxY), CGPoint(x: to.midX, y: to.minY))
        case .bottomUp:
            return (CGPoint(x: from.midX, y: from.minY), CGPoint(x: to.midX, y: to.maxY))
        case .leftRight:
            return (CGPoint(x: from.maxX, y: from.midY), CGPoint(x: to.minX, y: to.midY))
        case .rightLeft:
            return (CGPoint(x: from.minX, y: from.midY), CGPoint(x: to.maxX, y: to.midY))
        }
    }

    private func drawArrowhead(in context: inout GraphicsContext, tip: CGPoint, from: CGPoint, color: Color) {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let length: CGFloat = 7
        let spread: CGFloat = .pi / 6
        var arrow = Path()
        arrow.move(to: tip)
        arrow.addLine(to: CGPoint(
            x: tip.x - length * cos(angle - spread),
            y: tip.y - length * sin(angle - spread)
        ))
        arrow.addLine(to: CGPoint(
            x: tip.x - length * cos(angle + spread),
            y: tip.y - length * sin(angle + spread)
        ))
        arrow.closeSubpath()
        context.fill(arrow, with: .color(color))
    }
}

private struct FlowchartLayout {
    let frames: [String: CGRect]
    let canvasSize: CGSize

    static func compute(for chart: MermaidFlowchart) -> FlowchartLayout {
        var incomingCount: [String: Int] = [:]
        var outgoing: [String: [String]] = [:]
        for node in chart.nodes {
            incomingCount[node.id] = 0
            outgoing[node.id] = []
        }
        for edge in chart.edges where edge.from != edge.to {
            outgoing[edge.from, default: []].append(edge.to)
            incomingCount[edge.to, default: 0] += 1
        }

        // Assign topological layers with cycle protection.
        var layerByID: [String: Int] = [:]
        var queue = chart.nodes.filter { (incomingCount[$0.id] ?? 0) == 0 }.map(\.id)
        if queue.isEmpty, let first = chart.nodes.first?.id {
            queue = [first]
        }
        for id in queue { layerByID[id] = 0 }

        var visitedSteps = 0
        let maxSteps = max(chart.nodes.count * max(chart.edges.count, 1) * 2, 32)
        var head = 0
        while head < queue.count, visitedSteps < maxSteps {
            let current = queue[head]
            head += 1
            visitedSteps += 1
            let nextLayer = (layerByID[current] ?? 0) + 1
            for neighbor in outgoing[current] ?? [] {
                if nextLayer > (layerByID[neighbor] ?? -1) && nextLayer <= chart.nodes.count {
                    layerByID[neighbor] = nextLayer
                    queue.append(neighbor)
                }
            }
        }
        for node in chart.nodes where layerByID[node.id] == nil {
            layerByID[node.id] = 0
        }

        var grouped: [Int: [MermaidFlowNode]] = [:]
        for node in chart.nodes {
            grouped[layerByID[node.id] ?? 0, default: []].append(node)
        }
        let sortedLayers = grouped.keys.sorted()
        let orderedLayers: [Int] = (chart.direction == .bottomUp || chart.direction == .rightLeft)
            ? sortedLayers.reversed()
            : sortedLayers

        let nodeHeight: CGFloat = 38
        let horizontalGap: CGFloat = 36
        let verticalGap: CGFloat = 48
        let padding: CGFloat = 16

        func nodeWidth(for node: MermaidFlowNode) -> CGFloat {
            let base = max(92, min(220, CGFloat(node.label.count) * 7.8 + 28))
            return node.shape == .diamond ? base + 18 : base
        }

        var frames: [String: CGRect] = [:]
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0

        switch chart.direction {
        case .topDown, .bottomUp:
            var y = padding
            for layer in orderedLayers {
                let nodes = grouped[layer] ?? []
                var x = padding
                for node in nodes {
                    let w = nodeWidth(for: node)
                    let h = node.shape == .diamond ? nodeHeight + 10 : nodeHeight
                    let rect = CGRect(x: x, y: y, width: w, height: h)
                    frames[node.id] = rect
                    x += w + horizontalGap
                    maxX = max(maxX, rect.maxX)
                    maxY = max(maxY, rect.maxY)
                }
                y += nodeHeight + verticalGap
            }
        case .leftRight, .rightLeft:
            var x = padding
            for layer in orderedLayers {
                let nodes = grouped[layer] ?? []
                let columnWidth = nodes.map(nodeWidth).max() ?? 110
                var y = padding
                for node in nodes {
                    let w = nodeWidth(for: node)
                    let h = node.shape == .diamond ? nodeHeight + 10 : nodeHeight
                    let rect = CGRect(x: x + (columnWidth - w) / 2, y: y, width: w, height: h)
                    frames[node.id] = rect
                    y += h + verticalGap * 0.75
                    maxX = max(maxX, rect.maxX)
                    maxY = max(maxY, rect.maxY)
                }
                x += columnWidth + horizontalGap * 1.4
            }
        }

        return FlowchartLayout(
            frames: frames,
            canvasSize: CGSize(width: max(220, maxX + padding), height: max(90, maxY + padding))
        )
    }
}

// MARK: - Native Sequence Diagram Renderer

private struct MermaidSequenceCanvasView: View {
    let sequence: MermaidSequence
    let isDark: Bool

    var body: some View {
        let columnWidth: CGFloat = 148
        let headerHeight: CGFloat = 34
        let rowHeight: CGFloat = 44
        let padding: CGFloat = 16
        let width = max(240, CGFloat(sequence.participants.count) * columnWidth + padding * 2)
        let height = padding * 2 + headerHeight + CGFloat(max(sequence.messages.count, 1)) * rowHeight + 24

        let centers: [String: CGFloat] = Dictionary(uniqueKeysWithValues: sequence.participants.enumerated().map { idx, participant in
            (participant.id, padding + columnWidth * (CGFloat(idx) + 0.5))
        })

        ScrollView(.horizontal, showsIndicators: true) {
            Canvas { context, _ in
                let fillColor = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
                let borderColor = Color.accentColor.opacity(0.65)
                let lineColor = Color(nsColor: .separatorColor)
                let arrowColor = Color(nsColor: .secondaryLabelColor)
                let textColor = Color(nsColor: .labelColor)

                let lifelineTop = padding + headerHeight
                let lifelineBottom = height - padding

                for participant in sequence.participants {
                    guard let cx = centers[participant.id] else { continue }
                    var lifeline = Path()
                    lifeline.move(to: CGPoint(x: cx, y: lifelineTop))
                    lifeline.addLine(to: CGPoint(x: cx, y: lifelineBottom))
                    context.stroke(lifeline, with: .color(lineColor), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    let box = CGRect(x: cx - 58, y: padding, width: 116, height: headerHeight)
                    let boxPath = Path(roundedRect: box, cornerRadius: 6)
                    context.fill(boxPath, with: .color(fillColor))
                    context.stroke(boxPath, with: .color(borderColor), lineWidth: 1.25)

                    let label = Text(participant.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(textColor)
                    context.draw(context.resolve(label), at: CGPoint(x: box.midX, y: box.midY), anchor: .center)
                }

                for (index, message) in sequence.messages.enumerated() {
                    guard let fromX = centers[message.from], let toX = centers[message.to] else { continue }
                    let y = lifelineTop + 26 + CGFloat(index) * rowHeight
                    let style = message.isDashed
                        ? StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                        : StrokeStyle(lineWidth: 1.5)

                    if fromX == toX {
                        var loop = Path()
                        loop.move(to: CGPoint(x: fromX, y: y - 6))
                        loop.addLine(to: CGPoint(x: fromX + 34, y: y - 6))
                        loop.addLine(to: CGPoint(x: fromX + 34, y: y + 10))
                        loop.addLine(to: CGPoint(x: fromX, y: y + 10))
                        context.stroke(loop, with: .color(arrowColor), style: style)
                    } else {
                        var arrow = Path()
                        arrow.move(to: CGPoint(x: fromX, y: y))
                        arrow.addLine(to: CGPoint(x: toX, y: y))
                        context.stroke(arrow, with: .color(arrowColor), style: style)

                        let dir: CGFloat = toX > fromX ? 1 : -1
                        var head = Path()
                        head.move(to: CGPoint(x: toX, y: y))
                        head.addLine(to: CGPoint(x: toX - dir * 7, y: y - 4))
                        head.addLine(to: CGPoint(x: toX - dir * 7, y: y + 4))
                        head.closeSubpath()
                        context.fill(head, with: .color(arrowColor))
                    }

                    if !message.text.isEmpty {
                        let msgText = Text(message.text)
                            .font(.system(size: 11))
                            .foregroundColor(textColor)
                        let midX = fromX == toX ? fromX + 40 : (fromX + toX) / 2
                        context.draw(context.resolve(msgText), at: CGPoint(x: midX, y: y - 10), anchor: .center)
                    }
                }
            }
            .frame(width: width, height: height)
            .padding(8)
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
    }
}

// MARK: - Fallback Code View

private struct MermaidFallbackCodeView: View {
    let source: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(source)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(Color(nsColor: .labelColor))
                .padding(12)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
