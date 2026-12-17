import AppKit
import Foundation
import SwiftUI

/// Renders a fenced ` ```mermaid ` code block natively using SwiftUI `Canvas`
/// and Foundation parsing (no web view or JavaScript runtime). Supports
/// flowcharts (`graph` / `flowchart` with subgraphs), sequence diagrams
/// (`sequenceDiagram` with notes, blocks, and activations), state diagrams
/// (`stateDiagram` / `stateDiagram-v2`), class diagrams (`classDiagram`), and
/// entity-relationship diagrams (`erDiagram`). Unsupported or malformed
/// diagrams degrade gracefully to a monospaced code block.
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
            MermaidDiagramContainerView(source: source) { zoomScale, fontScale in
                MermaidFlowchartCanvasView(
                    chart: chart,
                    isDark: isDark,
                    zoomScale: zoomScale,
                    fontScale: fontScale
                )
            }
        case .sequence(let sequence):
            MermaidDiagramContainerView(source: source) { zoomScale, fontScale in
                MermaidSequenceCanvasView(
                    sequence: sequence,
                    isDark: isDark,
                    zoomScale: zoomScale,
                    fontScale: fontScale
                )
            }
        case .stateDiagram(let stateDiagram):
            MermaidDiagramContainerView(source: source) { zoomScale, fontScale in
                MermaidStateCanvasView(
                    diagram: stateDiagram,
                    isDark: isDark,
                    zoomScale: zoomScale,
                    fontScale: fontScale
                )
            }
        case .classDiagram(let classDiagram):
            MermaidDiagramContainerView(source: source) { zoomScale, fontScale in
                MermaidClassCanvasView(
                    diagram: classDiagram,
                    isDark: isDark,
                    zoomScale: zoomScale,
                    fontScale: fontScale
                )
            }
        case .erDiagram(let erDiagram):
            MermaidDiagramContainerView(source: source) { zoomScale, fontScale in
                MermaidERCanvasView(
                    diagram: erDiagram,
                    isDark: isDark,
                    zoomScale: zoomScale,
                    fontScale: fontScale
                )
            }
        case .none:
            MermaidFallbackCodeView(source: source)
        }
    }
}

// MARK: - Interactive Diagram Container & Hover Toolbar

private enum MermaidZoomLimits {
    static let min: CGFloat = 0.6
    static let max: CGFloat = 2.0
    static let step: CGFloat = 0.2
}

private struct MermaidDiagramContainerView<Content: View>: View {
    let source: String
    @ViewBuilder let content: (_ zoomScale: CGFloat, _ fontScale: CGFloat) -> Content

    @State private var zoomScale: CGFloat = 1.0
    @State private var isHovered: Bool = false
    @State private var didCopySource: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .callout) private var scaledBaseFontSize: CGFloat = 12

    private var fontScale: CGFloat {
        max(0.85, min(1.8, scaledBaseFontSize / 12.0))
    }

    private var isZoomed: Bool {
        abs(zoomScale - 1.0) > 0.001
    }

    private var showsToolbar: Bool {
        isHovered || isZoomed || didCopySource
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            content(zoomScale, fontScale)
        }
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            toolbar
                .padding(8)
                .opacity(showsToolbar ? 1.0 : 0.001)
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.15),
                    value: showsToolbar
                )
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            String(
                localized: "markdown.mermaid.diagram.accessibilityLabel",
                defaultValue: "Mermaid diagram"
            )
        )
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            toolbarIconButton(
                systemImage: "minus.magnifyingglass",
                label: String(
                    localized: "markdown.mermaid.zoomOut",
                    defaultValue: "Zoom out diagram"
                ),
                isDisabled: zoomScale <= MermaidZoomLimits.min + 0.001
            ) {
                let next = ((zoomScale - MermaidZoomLimits.step) * 10).rounded() / 10
                zoomScale = max(MermaidZoomLimits.min, next)
            }

            if isZoomed {
                let resetLabel = String(
                    localized: "markdown.mermaid.zoomReset.label",
                    defaultValue: "100%"
                )
                let resetHelp = String(
                    localized: "markdown.mermaid.zoomReset",
                    defaultValue: "Reset diagram zoom to 100%"
                )
                Button {
                    zoomScale = 1.0
                } label: {
                    Text(resetLabel)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundColor(Color(nsColor: .labelColor))
                        .padding(.horizontal, 6)
                        .frame(minHeight: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .safeHelp(resetHelp)
                .accessibilityLabel(resetHelp)
            }

            toolbarIconButton(
                systemImage: "plus.magnifyingglass",
                label: String(
                    localized: "markdown.mermaid.zoomIn",
                    defaultValue: "Zoom in diagram"
                ),
                isDisabled: zoomScale >= MermaidZoomLimits.max - 0.001
            ) {
                let next = ((zoomScale + MermaidZoomLimits.step) * 10).rounded() / 10
                zoomScale = min(MermaidZoomLimits.max, next)
            }

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            let copyLabel = didCopySource
                ? String(
                    localized: "markdown.mermaid.copiedSource",
                    defaultValue: "Copied Mermaid source"
                )
                : String(
                    localized: "markdown.mermaid.copySource",
                    defaultValue: "Copy Mermaid source"
                )
            toolbarIconButton(
                systemImage: didCopySource ? "checkmark" : "doc.on.doc",
                label: copyLabel,
                tint: didCopySource ? Color.accentColor : Color(nsColor: .labelColor)
            ) {
                copySourceToPasteboard()
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
        )
    }

    private func toolbarIconButton(
        systemImage: String,
        label: String,
        tint: Color = Color(nsColor: .labelColor),
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundColor(isDisabled ? Color(nsColor: .tertiaryLabelColor) : tint)
                .frame(minWidth: 22, minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .safeHelp(label)
        .accessibilityLabel(label)
    }

    private func copySourceToPasteboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
        didCopySource = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                didCopySource = false
            }
        }
    }
}

// MARK: - Diagram AST

enum MermaidDiagram: Equatable {
    case flowchart(MermaidFlowchart)
    case sequence(MermaidSequence)
    case stateDiagram(MermaidStateDiagram)
    case classDiagram(MermaidClassDiagram)
    case erDiagram(MermaidERDiagram)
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

struct MermaidSubgraph: Identifiable, Equatable {
    let id: String
    let title: String
    let nodeIDs: [String]
}

struct MermaidFlowchart: Equatable {
    let direction: MermaidFlowDirection
    let nodes: [MermaidFlowNode]
    let edges: [MermaidFlowEdge]
    let subgraphs: [MermaidSubgraph]

    init(
        direction: MermaidFlowDirection,
        nodes: [MermaidFlowNode],
        edges: [MermaidFlowEdge],
        subgraphs: [MermaidSubgraph] = []
    ) {
        self.direction = direction
        self.nodes = nodes
        self.edges = edges
        self.subgraphs = subgraphs
    }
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
    let rowIndex: Int

    init(from: String, to: String, text: String, isDashed: Bool, rowIndex: Int = 0) {
        self.from = from
        self.to = to
        self.text = text
        self.isDashed = isDashed
        self.rowIndex = rowIndex
    }
}

enum MermaidSequenceNotePlacement: Equatable {
    case left
    case right
    case over
}

struct MermaidSequenceNote: Equatable {
    let placement: MermaidSequenceNotePlacement
    let participants: [String]
    let text: String
    let rowIndex: Int
}

enum MermaidSequenceBlockKind: String, Equatable {
    case alt
    case opt
    case loop
    case par
    case critical
}

struct MermaidSequenceBlockDivider: Equatable {
    let rowIndex: Int
    let label: String
}

struct MermaidSequenceBlock: Equatable {
    let kind: MermaidSequenceBlockKind
    let label: String
    let startRow: Int
    let endRow: Int
    let dividers: [MermaidSequenceBlockDivider]
}

struct MermaidSequenceActivation: Equatable {
    let participantID: String
    let startRow: Int
    let endRow: Int
    let depth: Int
}

struct MermaidSequence: Equatable {
    let participants: [MermaidSequenceParticipant]
    let messages: [MermaidSequenceMessage]
    let notes: [MermaidSequenceNote]
    let blocks: [MermaidSequenceBlock]
    let activations: [MermaidSequenceActivation]

    init(
        participants: [MermaidSequenceParticipant],
        messages: [MermaidSequenceMessage],
        notes: [MermaidSequenceNote] = [],
        blocks: [MermaidSequenceBlock] = [],
        activations: [MermaidSequenceActivation] = []
    ) {
        self.participants = participants
        self.messages = messages
        self.notes = notes
        self.blocks = blocks
        self.activations = activations
    }
}

enum MermaidStateKind: Equatable {
    case normal
    case start
    case end
}

struct MermaidStateNode: Identifiable, Equatable {
    let id: String
    var label: String
    var description: String?
    var kind: MermaidStateKind
}

struct MermaidStateTransition: Equatable {
    let from: String
    let to: String
    let label: String?
}

struct MermaidStateDiagram: Equatable {
    let states: [MermaidStateNode]
    let transitions: [MermaidStateTransition]
    let direction: MermaidFlowDirection
}

enum MermaidClassRelationKind: Equatable {
    case inheritance
    case composition
    case aggregation
    case association
    case dependency
    case realization
}

enum MermaidClassMarkerPlacement: Equatable {
    case none
    case atStart
    case atEnd
}

struct MermaidClassEntity: Identifiable, Equatable {
    let id: String
    var name: String
    var stereotype: String?
    var fields: [String]
    var methods: [String]
}

struct MermaidClassRelation: Equatable {
    let from: String
    let to: String
    let kind: MermaidClassRelationKind
    let label: String?
    let fromCardinality: String?
    let toCardinality: String?
    let isDashed: Bool
    let markerPlacement: MermaidClassMarkerPlacement
}

struct MermaidClassDiagram: Equatable {
    let classes: [MermaidClassEntity]
    let relations: [MermaidClassRelation]
    let direction: MermaidFlowDirection
}

enum MermaidERCardinality: Equatable {
    case zeroOrOne
    case oneOnly
    case zeroOrMore
    case oneOrMore
}

struct MermaidERAttribute: Equatable {
    let type: String
    let name: String
    let keys: [String]
    let comment: String?
}

struct MermaidEREntity: Identifiable, Equatable {
    let id: String
    var name: String
    var attributes: [MermaidERAttribute]
}

struct MermaidERRelation: Equatable {
    let from: String
    let to: String
    let leftCardinality: MermaidERCardinality
    let rightCardinality: MermaidERCardinality
    let isIdentifying: Bool
    let label: String
}

struct MermaidERDiagram: Equatable {
    let entities: [MermaidEREntity]
    let relations: [MermaidERRelation]
}

// MARK: - Parser

enum MermaidDiagramParser {
    static let stateStartID = "[*]_start"
    static let stateEndID = "[*]_end"

    static func parse(_ source: String) -> MermaidDiagram? {
        let rawLines = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }

        guard let header = rawLines.first else { return nil }
        let body = Array(rawLines.dropFirst())
        let lowerHeader = header.lowercased()

        if lowerHeader == "sequencediagram" || lowerHeader.hasPrefix("sequencediagram ") || lowerHeader.hasPrefix("sequencediagram;") {
            return parseSequence(body).map(MermaidDiagram.sequence)
        }

        if lowerHeader == "statediagram-v2" || lowerHeader == "statediagram"
            || lowerHeader.hasPrefix("statediagram-v2 ") || lowerHeader.hasPrefix("statediagram ") {
            return parseStateDiagram(body).map(MermaidDiagram.stateDiagram)
        }

        if lowerHeader == "classdiagram" || lowerHeader == "classdiagram-v2"
            || lowerHeader.hasPrefix("classdiagram ") || lowerHeader.hasPrefix("classdiagram-v2 ") {
            return parseClassDiagram(body).map(MermaidDiagram.classDiagram)
        }

        if lowerHeader == "erdiagram" || lowerHeader.hasPrefix("erdiagram ") {
            return parseERDiagram(body).map(MermaidDiagram.erDiagram)
        }

        if let (direction, trailingHeaderStatements) = parseFlowchartHeader(header) {
            return parseFlowchart(direction: direction, lines: trailingHeaderStatements + body)
                .map(MermaidDiagram.flowchart)
        }

        return nil
    }

    static func normalizeMultilineLabel(_ raw: String) -> String {
        let withBreaks = raw.replacingOccurrences(
            of: "<br\\s*/?>",
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        return withBreaks.replacingOccurrences(of: "\\n", with: "\n")
    }

    private static func stripSurroundingQuotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func parseDirectionToken(_ token: String) -> MermaidFlowDirection? {
        switch token.uppercased() {
        case "TD", "TB": return .topDown
        case "BT": return .bottomUp
        case "LR": return .leftRight
        case "RL": return .rightLeft
        default: return nil
        }
    }

    // MARK: Flowchart Parser

    private static func parseFlowchartHeader(_ header: String) -> (MermaidFlowDirection, [String])? {
        let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let firstPart = parts.first else { return nil }
        let tokens = firstPart.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let keyword = tokens.first?.lowercased(),
              keyword == "graph" || keyword == "flowchart" else {
            return nil
        }
        let dir = tokens.dropFirst().first.flatMap(parseDirectionToken) ?? .topDown
        let trailing = Array(parts.dropFirst())
        return (dir, trailing)
    }

    private struct OpenSubgraph {
        let orderIndex: Int
        let id: String
        let title: String
        var nodeIDs: [String]
        var nodeSet: Set<String>
    }

    private static func parseFlowchart(direction: MermaidFlowDirection, lines: [String]) -> MermaidFlowchart? {
        var nodesByID: [String: MermaidFlowNode] = [:]
        var nodeOrder: [String] = []
        var edges: [MermaidFlowEdge] = []
        var openSubgraphs: [OpenSubgraph] = []
        var completedSubgraphs: [(orderIndex: Int, subgraph: MermaidSubgraph)] = []
        var nextSubgraphOrder = 0

        func recordNodeInOpenSubgraphs(_ id: String) {
            for idx in openSubgraphs.indices {
                if openSubgraphs[idx].nodeSet.insert(id).inserted {
                    openSubgraphs[idx].nodeIDs.append(id)
                }
            }
        }

        func upsertNode(_ node: MermaidFlowNode) {
            if var existing = nodesByID[node.id] {
                if existing.label == existing.id && node.label != node.id {
                    existing.label = node.label
                    existing.shape = node.shape
                    nodesByID[node.id] = existing
                } else if existing.shape == .rectangle && node.shape != .rectangle && existing.label == existing.id {
                    existing.shape = node.shape
                    nodesByID[node.id] = existing
                }
            } else {
                nodesByID[node.id] = node
                nodeOrder.append(node.id)
            }
            recordNodeInOpenSubgraphs(node.id)
        }

        let statements = lines.flatMap { line -> [String] in
            line.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        for statement in statements {
            let lower = statement.lowercased()
            if lower == "subgraph" || lower.hasPrefix("subgraph ") {
                let (sgID, sgTitle) = parseSubgraphHeader(statement, fallbackIndex: nextSubgraphOrder)
                openSubgraphs.append(OpenSubgraph(
                    orderIndex: nextSubgraphOrder,
                    id: sgID,
                    title: sgTitle,
                    nodeIDs: [],
                    nodeSet: []
                ))
                nextSubgraphOrder += 1
                continue
            }

            if lower == "end" {
                if let finished = openSubgraphs.popLast() {
                    if !finished.nodeIDs.isEmpty {
                        completedSubgraphs.append((
                            finished.orderIndex,
                            MermaidSubgraph(id: finished.id, title: finished.title, nodeIDs: finished.nodeIDs)
                        ))
                    }
                }
                continue
            }

            if lower.hasPrefix("classdef") || lower.hasPrefix("class ")
                || lower.hasPrefix("style ") || lower.hasPrefix("linkstyle")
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

        while let remaining = openSubgraphs.popLast() {
            if !remaining.nodeIDs.isEmpty {
                completedSubgraphs.append((
                    remaining.orderIndex,
                    MermaidSubgraph(id: remaining.id, title: remaining.title, nodeIDs: remaining.nodeIDs)
                ))
            }
        }

        let nodes = nodeOrder.compactMap { nodesByID[$0] }
        guard !nodes.isEmpty else { return nil }
        let orderedSubgraphs = completedSubgraphs
            .sorted { $0.orderIndex < $1.orderIndex }
            .map(\.subgraph)
        return MermaidFlowchart(direction: direction, nodes: nodes, edges: edges, subgraphs: orderedSubgraphs)
    }

    private static func parseSubgraphHeader(_ statement: String, fallbackIndex: Int) -> (id: String, title: String) {
        let rest = String(statement.dropFirst("subgraph".count)).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else {
            return ("subgraph-\(fallbackIndex)", "")
        }

        if let openBracket = rest.firstIndex(of: "["), rest.hasSuffix("]") {
            let idPart = String(rest[..<openBracket]).trimmingCharacters(in: .whitespaces)
            let titleStart = rest.index(after: openBracket)
            let titleEnd = rest.index(before: rest.endIndex)
            let rawTitle = titleStart <= titleEnd ? String(rest[titleStart..<titleEnd]) : ""
            let title = normalizeMultilineLabel(stripSurroundingQuotes(rawTitle))
            let id = idPart.isEmpty ? (title.isEmpty ? "subgraph-\(fallbackIndex)" : title) : idPart
            return (id, title.isEmpty ? id : title)
        }

        let cleaned = normalizeMultilineLabel(stripSurroundingQuotes(rest))
        return (cleaned, cleaned)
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
            let labelText = normalizeMultilineLabel(
                stripSurroundingQuotes(String(statement[dashRange.upperBound..<inlineRange.lowerBound]))
            )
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
                let rawLabel = String(rightRaw[rightRaw.index(after: rightRaw.startIndex)..<closingPipe])
                let cleaned = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
                edgeLabel = cleaned.isEmpty ? nil : cleaned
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
                let rawLabel = String(token[labelStart..<labelEnd]).trimmingCharacters(in: .whitespaces)
                let label = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
                return MermaidFlowNode(id: id, label: label.isEmpty ? id : label, shape: shape)
            }
        }

        if token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
            return MermaidFlowNode(id: token, label: token, shape: .rectangle)
        }

        return nil
    }

    // MARK: Sequence Diagram Parser

    private struct OpenSequenceBlock {
        let orderIndex: Int
        let kind: MermaidSequenceBlockKind
        let label: String
        let startRow: Int
        var dividers: [MermaidSequenceBlockDivider]
    }

    private static func parseSequence(_ lines: [String]) -> MermaidSequence? {
        var participantsByID: [String: MermaidSequenceParticipant] = [:]
        var participantOrder: [String] = []
        var messages: [MermaidSequenceMessage] = []
        var notes: [MermaidSequenceNote] = []
        var openBlocks: [OpenSequenceBlock] = []
        var completedBlocks: [(orderIndex: Int, block: MermaidSequenceBlock)] = []
        var nextBlockOrder = 0

        var activeStacks: [String: [(startRow: Int, depth: Int)]] = [:]
        var activations: [MermaidSequenceActivation] = []
        var currentRow = 0
        var lastMessageTarget: (participantID: String, row: Int)?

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

        func startActivation(for id: String, at row: Int) {
            ensureParticipant(id: id)
            let depth = activeStacks[id]?.count ?? 0
            activeStacks[id, default: []].append((startRow: row, depth: depth))
        }

        func endActivation(for id: String, at row: Int) {
            guard var stack = activeStacks[id], let started = stack.popLast() else { return }
            activeStacks[id] = stack
            activations.append(MermaidSequenceActivation(
                participantID: id,
                startRow: started.startRow,
                endRow: max(started.startRow, row),
                depth: started.depth
            ))
        }

        let seqArrows: [(token: String, dashed: Bool)] = [
            ("-->>", true),
            ("-->", true),
            ("--x", true),
            ("--)", true),
            ("->>", false),
            ("->", false),
            ("-x", false),
            ("-)", false),
        ]

        for line in lines {
            let lower = line.lowercased()

            if lower.hasPrefix("participant ") || lower.hasPrefix("actor ") {
                let rest = line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                if let asRange = rest.range(of: " as ", options: .caseInsensitive) {
                    let id = String(rest[..<asRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let alias = normalizeMultilineLabel(
                        stripSurroundingQuotes(String(rest[asRange.upperBound...]))
                    )
                    if !id.isEmpty { ensureParticipant(id: id, label: alias.isEmpty ? id : alias) }
                } else {
                    let id = rest.trimmingCharacters(in: .whitespaces)
                    if !id.isEmpty { ensureParticipant(id: id) }
                }
                continue
            }

            if lower.hasPrefix("activate ") {
                let id = String(line.dropFirst("activate ".count)).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty {
                    let startRow = (lastMessageTarget?.participantID == id)
                        ? lastMessageTarget!.row
                        : currentRow
                    startActivation(for: id, at: startRow)
                }
                continue
            }

            if lower.hasPrefix("deactivate ") {
                let id = String(line.dropFirst("deactivate ".count)).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty {
                    endActivation(for: id, at: max(0, currentRow - 1))
                }
                continue
            }

            if lower.hasPrefix("note ") {
                if let parsedNote = parseSequenceNote(line, rowIndex: currentRow) {
                    for pid in parsedNote.participants {
                        ensureParticipant(id: pid)
                    }
                    notes.append(parsedNote)
                    currentRow += 1
                    lastMessageTarget = nil
                }
                continue
            }

            if let (kind, label) = parseSequenceBlockStart(line) {
                openBlocks.append(OpenSequenceBlock(
                    orderIndex: nextBlockOrder,
                    kind: kind,
                    label: label,
                    startRow: currentRow,
                    dividers: []
                ))
                nextBlockOrder += 1
                lastMessageTarget = nil
                continue
            }

            if lower == "else" || lower.hasPrefix("else ")
                || lower == "and" || lower.hasPrefix("and ")
                || lower == "option" || lower.hasPrefix("option ") {
                if !openBlocks.isEmpty {
                    let dividerLabel = line.split(separator: " ", maxSplits: 1)
                        .dropFirst()
                        .first
                        .map { normalizeMultilineLabel(String($0).trimmingCharacters(in: .whitespaces)) } ?? ""
                    openBlocks[openBlocks.count - 1].dividers.append(
                        MermaidSequenceBlockDivider(rowIndex: currentRow, label: dividerLabel)
                    )
                }
                lastMessageTarget = nil
                continue
            }

            if lower == "end" {
                if let finished = openBlocks.popLast() {
                    let endRow = max(finished.startRow, currentRow - 1)
                    completedBlocks.append((
                        finished.orderIndex,
                        MermaidSequenceBlock(
                            kind: finished.kind,
                            label: finished.label,
                            startRow: finished.startRow,
                            endRow: endRow,
                            dividers: finished.dividers
                        )
                    ))
                }
                lastMessageTarget = nil
                continue
            }

            if lower == "autonumber" || lower.hasPrefix("title ") || lower.hasPrefix("box ") {
                continue
            }

            for (arrow, dashed) in seqArrows {
                guard let arrowRange = line.range(of: arrow) else { continue }
                let from = String(line[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                var afterArrow = String(line[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)

                var activatesTarget = false
                var deactivatesSource = false
                if afterArrow.hasPrefix("+") {
                    activatesTarget = true
                    afterArrow = String(afterArrow.dropFirst()).trimmingCharacters(in: .whitespaces)
                } else if afterArrow.hasPrefix("-") {
                    deactivatesSource = true
                    afterArrow = String(afterArrow.dropFirst()).trimmingCharacters(in: .whitespaces)
                }

                let to: String
                let text: String
                if let colon = afterArrow.firstIndex(of: ":") {
                    to = String(afterArrow[..<colon]).trimmingCharacters(in: .whitespaces)
                    let rawText = String(afterArrow[afterArrow.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    text = normalizeMultilineLabel(rawText)
                } else {
                    to = afterArrow
                    text = ""
                }
                guard !from.isEmpty, !to.isEmpty else { break }

                ensureParticipant(id: from)
                ensureParticipant(id: to)
                let row = currentRow
                messages.append(MermaidSequenceMessage(
                    from: from,
                    to: to,
                    text: text,
                    isDashed: dashed,
                    rowIndex: row
                ))
                if activatesTarget {
                    startActivation(for: to, at: row)
                }
                if deactivatesSource {
                    endActivation(for: from, at: row)
                }
                lastMessageTarget = (to, row)
                currentRow += 1
                break
            }
        }

        let lastRow = max(0, currentRow - 1)
        while let remaining = openBlocks.popLast() {
            completedBlocks.append((
                remaining.orderIndex,
                MermaidSequenceBlock(
                    kind: remaining.kind,
                    label: remaining.label,
                    startRow: remaining.startRow,
                    endRow: max(remaining.startRow, lastRow),
                    dividers: remaining.dividers
                )
            ))
        }

        for (participantID, stack) in activeStacks {
            for started in stack {
                activations.append(MermaidSequenceActivation(
                    participantID: participantID,
                    startRow: started.startRow,
                    endRow: max(started.startRow, lastRow),
                    depth: started.depth
                ))
            }
        }

        let participants = participantOrder.compactMap { participantsByID[$0] }
        guard !participants.isEmpty else { return nil }
        let orderedBlocks = completedBlocks.sorted { $0.orderIndex < $1.orderIndex }.map(\.block)
        let orderedActivations = activations.sorted {
            if $0.startRow != $1.startRow { return $0.startRow < $1.startRow }
            return $0.participantID < $1.participantID
        }
        return MermaidSequence(
            participants: participants,
            messages: messages,
            notes: notes,
            blocks: orderedBlocks,
            activations: orderedActivations
        )
    }

    private static func parseSequenceNote(_ line: String, rowIndex: Int) -> MermaidSequenceNote? {
        let rest = String(line.dropFirst("note ".count)).trimmingCharacters(in: .whitespaces)
        guard let colonIndex = rest.firstIndex(of: ":") else { return nil }
        let headerPart = String(rest[..<colonIndex]).trimmingCharacters(in: .whitespaces)
        let noteText = normalizeMultilineLabel(
            String(rest[rest.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
        )
        let lowerHeader = headerPart.lowercased()

        let placement: MermaidSequenceNotePlacement
        let targetsPart: String
        if lowerHeader.hasPrefix("left of ") {
            placement = .left
            targetsPart = String(headerPart.dropFirst("left of ".count))
        } else if lowerHeader.hasPrefix("right of ") {
            placement = .right
            targetsPart = String(headerPart.dropFirst("right of ".count))
        } else if lowerHeader.hasPrefix("over ") {
            placement = .over
            targetsPart = String(headerPart.dropFirst("over ".count))
        } else {
            return nil
        }

        let participants = targetsPart
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !participants.isEmpty else { return nil }

        return MermaidSequenceNote(
            placement: placement,
            participants: participants,
            text: noteText,
            rowIndex: rowIndex
        )
    }

    private static func parseSequenceBlockStart(_ line: String) -> (MermaidSequenceBlockKind, String)? {
        let lower = line.lowercased()
        let kinds: [(String, MermaidSequenceBlockKind)] = [
            ("alt", .alt),
            ("opt", .opt),
            ("loop", .loop),
            ("par", .par),
            ("critical", .critical),
        ]
        for (keyword, kind) in kinds {
            if lower == keyword {
                return (kind, "")
            }
            if lower.hasPrefix(keyword + " ") {
                let label = normalizeMultilineLabel(
                    String(line.dropFirst(keyword.count)).trimmingCharacters(in: .whitespaces)
                )
                return (kind, label)
            }
        }
        return nil
    }

    // MARK: State Diagram Parser

    private static func parseStateDiagram(_ lines: [String]) -> MermaidStateDiagram? {
        var statesByID: [String: MermaidStateNode] = [:]
        var stateOrder: [String] = []
        var transitions: [MermaidStateTransition] = []
        var direction: MermaidFlowDirection = .topDown

        func ensureState(id: String, label: String? = nil, kind: MermaidStateKind = .normal) {
            if var existing = statesByID[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                    statesByID[id] = existing
                }
            } else {
                let resolvedLabel = kind == .normal ? (label ?? id) : ""
                statesByID[id] = MermaidStateNode(id: id, label: resolvedLabel, description: nil, kind: kind)
                stateOrder.append(id)
            }
        }

        func appendDescription(for id: String, text: String) {
            ensureState(id: id)
            guard var state = statesByID[id] else { return }
            if let existing = state.description, !existing.isEmpty {
                state.description = existing + "\n" + text
            } else {
                state.description = text
            }
            statesByID[id] = state
        }

        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("direction ") {
                let dirToken = String(line.dropFirst("direction ".count)).trimmingCharacters(in: .whitespaces)
                if let parsedDir = parseDirectionToken(dirToken) {
                    direction = parsedDir
                }
                continue
            }

            if lower == "}" || lower.hasPrefix("note ") || lower == "end note"
                || lower.hasPrefix("classdef ") || lower.hasPrefix("class ") {
                continue
            }

            // `state "Display Label" as id` or `state "Display Label" as id {`
            if lower.hasPrefix("state ") {
                let rest = String(line.dropFirst("state ".count)).trimmingCharacters(in: .whitespaces)
                let cleanedRest = rest.hasSuffix("{")
                    ? String(rest.dropLast()).trimmingCharacters(in: .whitespaces)
                    : rest
                if let asRange = cleanedRest.range(of: " as ", options: .caseInsensitive) {
                    let rawLabel = String(cleanedRest[..<asRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let id = String(cleanedRest[asRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !id.isEmpty {
                        let label = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
                        ensureState(id: id, label: label.isEmpty ? id : label)
                    }
                } else if !cleanedRest.isEmpty, !cleanedRest.contains(" ") {
                    ensureState(id: cleanedRest)
                }
                continue
            }

            // Transition: `A --> B` or `A --> B : label`
            if let arrowRange = line.range(of: "-->") ?? line.range(of: "->") {
                let rawFrom = String(line[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let afterArrow = String(line[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                let rawTo: String
                let label: String?
                if let colonIndex = afterArrow.firstIndex(of: ":") {
                    rawTo = String(afterArrow[..<colonIndex]).trimmingCharacters(in: .whitespaces)
                    let rawLabel = String(afterArrow[afterArrow.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                    let normalized = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
                    label = normalized.isEmpty ? nil : normalized
                } else {
                    rawTo = afterArrow
                    label = nil
                }

                guard !rawFrom.isEmpty, !rawTo.isEmpty else { continue }

                let fromID: String
                if rawFrom == "[*]" {
                    fromID = stateStartID
                    ensureState(id: fromID, kind: .start)
                } else {
                    fromID = rawFrom
                    ensureState(id: fromID)
                }

                let toID: String
                if rawTo == "[*]" {
                    toID = stateEndID
                    ensureState(id: toID, kind: .end)
                } else {
                    toID = rawTo
                    ensureState(id: toID)
                }

                transitions.append(MermaidStateTransition(from: fromID, to: toID, label: label))
                continue
            }

            // State description: `id : description`
            if let colonIndex = line.firstIndex(of: ":") {
                let id = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
                let desc = normalizeMultilineLabel(
                    String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                )
                if !id.isEmpty, !id.contains(" "), !desc.isEmpty {
                    appendDescription(for: id, text: desc)
                }
            }
        }

        let states = stateOrder.compactMap { statesByID[$0] }
        guard !states.isEmpty else { return nil }
        return MermaidStateDiagram(states: states, transitions: transitions, direction: direction)
    }

    // MARK: Class Diagram Parser

    private static let classRelationOperators: [(
        token: String,
        kind: MermaidClassRelationKind,
        isDashed: Bool,
        placement: MermaidClassMarkerPlacement
    )] = [
        ("<|--", .inheritance, false, .atStart),
        ("--|>", .inheritance, false, .atEnd),
        ("<|..", .realization, true, .atStart),
        ("..|>", .realization, true, .atEnd),
        ("*--", .composition, false, .atStart),
        ("--*", .composition, false, .atEnd),
        ("o--", .aggregation, false, .atStart),
        ("--o", .aggregation, false, .atEnd),
        ("<--", .association, false, .atStart),
        ("-->", .association, false, .atEnd),
        ("<..", .dependency, true, .atStart),
        ("..>", .dependency, true, .atEnd),
        ("--", .association, false, .none),
        ("..", .dependency, true, .none),
    ]

    private static func parseClassDiagram(_ lines: [String]) -> MermaidClassDiagram? {
        var classesByID: [String: MermaidClassEntity] = [:]
        var classOrder: [String] = []
        var relations: [MermaidClassRelation] = []
        var direction: MermaidFlowDirection = .topDown
        var activeClassID: String?

        func ensureClass(id: String, name: String? = nil) {
            if var existing = classesByID[id] {
                if let name, !name.isEmpty, existing.name == existing.id {
                    existing.name = name
                    classesByID[id] = existing
                }
            } else {
                classesByID[id] = MermaidClassEntity(
                    id: id,
                    name: name ?? id,
                    stereotype: nil,
                    fields: [],
                    methods: []
                )
                classOrder.append(id)
            }
        }

        func addMember(to classID: String, rawLine: String) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            ensureClass(id: classID)
            guard var entity = classesByID[classID] else { return }
            if trimmed.hasPrefix("<<"), trimmed.hasSuffix(">>") {
                entity.stereotype = trimmed
            } else if trimmed.contains("("), trimmed.contains(")") {
                entity.methods.append(trimmed)
            } else {
                entity.fields.append(trimmed)
            }
            classesByID[classID] = entity
        }

        for line in lines {
            if let currentClass = activeClassID {
                if line == "}" {
                    activeClassID = nil
                    continue
                }
                if line.hasSuffix("}") {
                    let beforeBrace = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
                    if !beforeBrace.isEmpty {
                        addMember(to: currentClass, rawLine: beforeBrace)
                    }
                    activeClassID = nil
                    continue
                }
                addMember(to: currentClass, rawLine: line)
                continue
            }

            let lower = line.lowercased()
            if lower.hasPrefix("direction ") {
                let dirToken = String(line.dropFirst("direction ".count)).trimmingCharacters(in: .whitespaces)
                if let parsedDir = parseDirectionToken(dirToken) {
                    direction = parsedDir
                }
                continue
            }

            if lower.hasPrefix("note ") || lower.hasPrefix("namespace ") || line == "}" {
                continue
            }

            // `<<interface>> ClassName`
            if line.hasPrefix("<<"), let endRange = line.range(of: ">>") {
                let stereotype = String(line[..<endRange.upperBound]).trimmingCharacters(in: .whitespaces)
                let targetClass = String(line[endRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !targetClass.isEmpty {
                    ensureClass(id: targetClass)
                    classesByID[targetClass]?.stereotype = stereotype
                }
                continue
            }

            // `class Name {` or `class Name["Display"] {` or `class Name`
            if lower.hasPrefix("class ") {
                let rest = String(line.dropFirst("class ".count)).trimmingCharacters(in: .whitespaces)
                let opensBlock = rest.hasSuffix("{")
                let emptyInlineBlock = rest.hasSuffix("{}")
                let headerPart: String
                if emptyInlineBlock {
                    headerPart = String(rest.dropLast(2)).trimmingCharacters(in: .whitespaces)
                } else if opensBlock {
                    headerPart = String(rest.dropLast()).trimmingCharacters(in: .whitespaces)
                } else {
                    headerPart = rest
                }

                let (classID, displayName) = parseClassHeaderIdentifier(headerPart)
                if !classID.isEmpty {
                    ensureClass(id: classID, name: displayName)
                    if opensBlock && !emptyInlineBlock {
                        activeClassID = classID
                    }
                }
                continue
            }

            // Relationships must be checked BEFORE `ClassName : member`
            if let relation = parseClassRelation(line) {
                ensureClass(id: relation.from)
                ensureClass(id: relation.to)
                relations.append(relation)
                continue
            }

            // Inline member: `Name : +field` or `Name : +method()`
            if let colonIndex = line.firstIndex(of: ":") {
                let classID = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
                let member = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                if !classID.isEmpty, !classID.contains(" "), !member.isEmpty {
                    addMember(to: classID, rawLine: member)
                }
            }
        }

        let classes = classOrder.compactMap { classesByID[$0] }
        guard !classes.isEmpty else { return nil }
        return MermaidClassDiagram(classes: classes, relations: relations, direction: direction)
    }

    private static func parseClassHeaderIdentifier(_ raw: String) -> (id: String, displayName: String) {
        if let openBracket = raw.firstIndex(of: "["), raw.hasSuffix("]") {
            let id = String(raw[..<openBracket]).trimmingCharacters(in: .whitespaces)
            let start = raw.index(after: openBracket)
            let end = raw.index(before: raw.endIndex)
            let display = start <= end ? stripSurroundingQuotes(String(raw[start..<end])) : id
            return (id, display.isEmpty ? id : display)
        }
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
        return (cleaned, cleaned)
    }

    private static func parseClassRelation(_ line: String) -> MermaidClassRelation? {
        let relationPart: String
        let label: String?
        if let colonIndex = line.firstIndex(of: ":") {
            relationPart = String(line[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let rawLabel = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            let normalized = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
            label = normalized.isEmpty ? nil : normalized
        } else {
            relationPart = line
            label = nil
        }

        for spec in classRelationOperators {
            guard let opRange = relationPart.range(of: spec.token) else { continue }
            let leftPart = String(relationPart[..<opRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rightPart = String(relationPart[opRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !leftPart.isEmpty, !rightPart.isEmpty else { continue }

            let (fromID, fromCard) = splitClassEndpoint(leftPart, cardinalityOnRight: true)
            let (toID, toCard) = splitClassEndpoint(rightPart, cardinalityOnRight: false)
            guard isValidClassIdentifier(fromID), isValidClassIdentifier(toID) else { continue }

            return MermaidClassRelation(
                from: fromID,
                to: toID,
                kind: spec.kind,
                label: label,
                fromCardinality: fromCard,
                toCardinality: toCard,
                isDashed: spec.isDashed,
                markerPlacement: spec.placement
            )
        }

        return nil
    }

    private static func splitClassEndpoint(_ raw: String, cardinalityOnRight: Bool) -> (id: String, cardinality: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if cardinalityOnRight {
            if trimmed.hasSuffix("\""),
               let firstQuote = trimmed.dropLast().lastIndex(of: "\"") {
                let id = String(trimmed[..<firstQuote]).trimmingCharacters(in: .whitespaces)
                let card = String(trimmed[trimmed.index(after: firstQuote)..<trimmed.index(before: trimmed.endIndex)])
                return (id, card.isEmpty ? nil : card)
            }
        } else {
            if trimmed.hasPrefix("\""),
               let secondQuote = trimmed.dropFirst().firstIndex(of: "\"") {
                let card = String(trimmed[trimmed.index(after: trimmed.startIndex)..<secondQuote])
                let id = String(trimmed[trimmed.index(after: secondQuote)...]).trimmingCharacters(in: .whitespaces)
                return (id, card.isEmpty ? nil : card)
            }
        }
        return (trimmed, nil)
    }

    private static func isValidClassIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "~" || $0 == "`" }
    }

    // MARK: ER Diagram Parser

    private static let erRelationRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([^\s{}]+)\s+([|o}]{2})(--|\.\.)([|o{]{2})\s+([^\s{}:]+)(?:\s*:\s*(.*))?$"#
    )

    private static func parseERDiagram(_ lines: [String]) -> MermaidERDiagram? {
        var entitiesByID: [String: MermaidEREntity] = [:]
        var entityOrder: [String] = []
        var relations: [MermaidERRelation] = []
        var activeEntityID: String?

        func ensureEntity(id: String) {
            if entitiesByID[id] == nil {
                entitiesByID[id] = MermaidEREntity(id: id, name: id, attributes: [])
                entityOrder.append(id)
            }
        }

        func addAttribute(to entityID: String, rawLine: String) {
            guard let attribute = parseERAttribute(rawLine) else { return }
            ensureEntity(id: entityID)
            entitiesByID[entityID]?.attributes.append(attribute)
        }

        for line in lines {
            if let currentEntity = activeEntityID {
                if line == "}" {
                    activeEntityID = nil
                    continue
                }
                if line.hasSuffix("}") {
                    let beforeBrace = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
                    if !beforeBrace.isEmpty {
                        addAttribute(to: currentEntity, rawLine: beforeBrace)
                    }
                    activeEntityID = nil
                    continue
                }
                addAttribute(to: currentEntity, rawLine: line)
                continue
            }

            if line.hasSuffix("{}") {
                let id = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty { ensureEntity(id: id) }
                continue
            }

            if line.hasSuffix("{") {
                let id = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
                if !id.isEmpty, !id.contains(" ") {
                    ensureEntity(id: id)
                    activeEntityID = id
                }
                continue
            }

            if let relation = parseERRelation(line) {
                ensureEntity(id: relation.from)
                ensureEntity(id: relation.to)
                relations.append(relation)
                continue
            }
        }

        let entities = entityOrder.compactMap { entitiesByID[$0] }
        guard !entities.isEmpty else { return nil }
        return MermaidERDiagram(entities: entities, relations: relations)
    }

    private static func parseERAttribute(_ rawLine: String) -> MermaidERAttribute? {
        var working = rawLine.trimmingCharacters(in: .whitespaces)
        var comment: String?
        if working.hasSuffix("\""),
           let openQuote = working.dropLast().lastIndex(of: "\"") {
            let extracted = String(working[working.index(after: openQuote)..<working.index(before: working.endIndex)])
            comment = extracted.isEmpty ? nil : extracted
            working = String(working[..<openQuote]).trimmingCharacters(in: .whitespaces)
        }

        let tokens = working.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return nil }
        let type = tokens[0]
        let name = tokens[1]
        let keys = tokens.dropFirst(2)
            .flatMap { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces).uppercased() } }
            .filter { !$0.isEmpty }
        return MermaidERAttribute(type: type, name: name, keys: keys, comment: comment)
    }

    private static func parseERRelation(_ line: String) -> MermaidERRelation? {
        guard let regex = erRelationRegex else { return nil }
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        guard let match = regex.firstMatch(in: line, range: range), match.numberOfRanges >= 6 else {
            return nil
        }

        let from = nsLine.substring(with: match.range(at: 1))
        let leftRaw = nsLine.substring(with: match.range(at: 2))
        let connector = nsLine.substring(with: match.range(at: 3))
        let rightRaw = nsLine.substring(with: match.range(at: 4))
        let to = nsLine.substring(with: match.range(at: 5))
        let rawLabel = match.range(at: 6).location != NSNotFound
            ? nsLine.substring(with: match.range(at: 6))
            : ""

        guard let leftCard = parseERCardinality(leftRaw),
              let rightCard = parseERCardinality(rightRaw) else {
            return nil
        }

        let label = normalizeMultilineLabel(stripSurroundingQuotes(rawLabel))
        return MermaidERRelation(
            from: from,
            to: to,
            leftCardinality: leftCard,
            rightCardinality: rightCard,
            isIdentifying: connector == "--",
            label: label
        )
    }

    private static func parseERCardinality(_ token: String) -> MermaidERCardinality? {
        switch token {
        case "||": return .oneOnly
        case "|o", "o|": return .zeroOrOne
        case "}o", "o{": return .zeroOrMore
        case "}|", "|{": return .oneOrMore
        default: return nil
        }
    }
}

// MARK: - Shared Cycle-Safe Layered Layout Engine (with 2-Pass Barycenter Crossing Reduction)

struct MermaidLayeredGraphEdge {
    let from: String
    let to: String
}

struct MermaidLayeredGraphLayout {
    let frames: [String: CGRect]
    let subgraphFrames: [String: CGRect]
    let logicalLayerByID: [String: Int]
    let canvasSize: CGSize

    static func compute(
        nodeIDs: [String],
        nodeSizes: [String: CGSize],
        edges: [MermaidLayeredGraphEdge],
        direction: MermaidFlowDirection,
        horizontalGap: CGFloat,
        verticalGap: CGFloat,
        padding: CGFloat,
        subgraphs: [MermaidSubgraph] = []
    ) -> MermaidLayeredGraphLayout {
        guard !nodeIDs.isEmpty else {
            return MermaidLayeredGraphLayout(
                frames: [:],
                subgraphFrames: [:],
                logicalLayerByID: [:],
                canvasSize: CGSize(width: 220, height: 90)
            )
        }

        let nodeSet = Set(nodeIDs)
        var outgoing: [String: [(target: String, edgeIndex: Int)]] = [:]
        for id in nodeIDs { outgoing[id] = [] }
        for (idx, edge) in edges.enumerated() where edge.from != edge.to && nodeSet.contains(edge.from) && nodeSet.contains(edge.to) {
            outgoing[edge.from, default: []].append((edge.to, idx))
        }

        // 1. Iterative DFS back-edge detection so cycles never cause unbounded layering.
        var visitState: [String: UInt8] = [:] // 0 unvisited, 1 visiting, 2 visited
        var backEdgeIndices: Set<Int> = []
        for startID in nodeIDs where (visitState[startID] ?? 0) == 0 {
            var stack: [(id: String, nextIndex: Int)] = [(startID, 0)]
            visitState[startID] = 1
            while !stack.isEmpty {
                let topIdx = stack.count - 1
                let currentID = stack[topIdx].id
                let edgePos = stack[topIdx].nextIndex
                let neighbors = outgoing[currentID] ?? []
                if edgePos < neighbors.count {
                    stack[topIdx].nextIndex = edgePos + 1
                    let (target, edgeIndex) = neighbors[edgePos]
                    let state = visitState[target] ?? 0
                    if state == 1 {
                        backEdgeIndices.insert(edgeIndex)
                    } else if state == 0 {
                        visitState[target] = 1
                        stack.append((target, 0))
                    }
                } else {
                    visitState[currentID] = 2
                    stack.removeLast()
                }
            }
        }

        // 2. Kahn's topological longest-path layer assignment on the acyclic edge subset.
        var dagOutgoing: [String: [String]] = [:]
        var inDegree: [String: Int] = [:]
        for id in nodeIDs {
            dagOutgoing[id] = []
            inDegree[id] = 0
        }
        for (idx, edge) in edges.enumerated()
            where edge.from != edge.to && !backEdgeIndices.contains(idx) && nodeSet.contains(edge.from) && nodeSet.contains(edge.to) {
            dagOutgoing[edge.from, default: []].append(edge.to)
            inDegree[edge.to, default: 0] += 1
        }

        var logicalLayerByID: [String: Int] = Dictionary(uniqueKeysWithValues: nodeIDs.map { ($0, 0) })
        var queue = nodeIDs.filter { (inDegree[$0] ?? 0) == 0 }
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            let nextLayer = (logicalLayerByID[current] ?? 0) + 1
            for neighbor in dagOutgoing[current] ?? [] {
                if nextLayer > (logicalLayerByID[neighbor] ?? 0) {
                    logicalLayerByID[neighbor] = nextLayer
                }
                let updated = (inDegree[neighbor] ?? 1) - 1
                inDegree[neighbor] = updated
                if updated == 0 {
                    queue.append(neighbor)
                }
            }
        }

        // 3. Group into visually ordered layers.
        var grouped: [Int: [String]] = [:]
        for id in nodeIDs {
            grouped[logicalLayerByID[id] ?? 0, default: []].append(id)
        }
        let sortedKeys = grouped.keys.sorted()
        let orderedKeys: [Int] = (direction == .bottomUp || direction == .rightLeft)
            ? sortedKeys.reversed()
            : sortedKeys
        var layers: [[String]] = orderedKeys.map { grouped[$0] ?? [] }

        // 4. 2-pass barycenter crossing reduction (2 full forward+backward sweeps).
        var neighborsByNode: [String: Set<String>] = [:]
        for edge in edges where edge.from != edge.to && nodeSet.contains(edge.from) && nodeSet.contains(edge.to) {
            neighborsByNode[edge.from, default: []].insert(edge.to)
            neighborsByNode[edge.to, default: []].insert(edge.from)
        }

        if layers.count > 1 {
            for _ in 0..<2 {
                // Forward sweep
                for layerIdx in 1..<layers.count {
                    let prevIndex = Dictionary(uniqueKeysWithValues: layers[layerIdx - 1].enumerated().map { ($1, $0) })
                    layers[layerIdx] = sortLayerByBarycenter(
                        layers[layerIdx],
                        referenceIndex: prevIndex,
                        neighborsByNode: neighborsByNode
                    )
                }
                // Backward sweep
                for layerIdx in stride(from: layers.count - 2, through: 0, by: -1) {
                    let nextIndex = Dictionary(uniqueKeysWithValues: layers[layerIdx + 1].enumerated().map { ($1, $0) })
                    layers[layerIdx] = sortLayerByBarycenter(
                        layers[layerIdx],
                        referenceIndex: nextIndex,
                        neighborsByNode: neighborsByNode
                    )
                }
            }
        }

        // 5. Assign centered layer coordinates.
        var frames: [String: CGRect] = [:]
        let defaultSize = CGSize(width: 110, height: 38)

        switch direction {
        case .topDown, .bottomUp:
            let layerWidths: [CGFloat] = layers.map { layer in
                let widths = layer.map { (nodeSizes[$0] ?? defaultSize).width }
                return widths.reduce(0, +) + horizontalGap * CGFloat(max(0, layer.count - 1))
            }
            let maxLayerWidth = layerWidths.max() ?? 110
            var y = padding
            for (idx, layer) in layers.enumerated() {
                let rowHeight = layer.map { (nodeSizes[$0] ?? defaultSize).height }.max() ?? defaultSize.height
                var x = padding + (maxLayerWidth - layerWidths[idx]) / 2
                for id in layer {
                    let size = nodeSizes[id] ?? defaultSize
                    frames[id] = CGRect(
                        x: x,
                        y: y + (rowHeight - size.height) / 2,
                        width: size.width,
                        height: size.height
                    )
                    x += size.width + horizontalGap
                }
                y += rowHeight + verticalGap
            }
        case .leftRight, .rightLeft:
            let layerHeights: [CGFloat] = layers.map { layer in
                let heights = layer.map { (nodeSizes[$0] ?? defaultSize).height }
                return heights.reduce(0, +) + verticalGap * CGFloat(max(0, layer.count - 1))
            }
            let maxLayerHeight = layerHeights.max() ?? 60
            var x = padding
            for (idx, layer) in layers.enumerated() {
                let columnWidth = layer.map { (nodeSizes[$0] ?? defaultSize).width }.max() ?? defaultSize.width
                var y = padding + (maxLayerHeight - layerHeights[idx]) / 2
                for id in layer {
                    let size = nodeSizes[id] ?? defaultSize
                    frames[id] = CGRect(
                        x: x + (columnWidth - size.width) / 2,
                        y: y,
                        width: size.width,
                        height: size.height
                    )
                    y += size.height + verticalGap
                }
                x += columnWidth + horizontalGap
            }
        }

        // 6. Compute subgraph bounding boxes (innermost first so outer subgraphs wrap inner ones cleanly).
        var subgraphFrames: [String: CGRect] = [:]
        if !subgraphs.isEmpty {
            let memberSets: [String: Set<String>] = Dictionary(
                uniqueKeysWithValues: subgraphs.map { ($0.id, Set($0.nodeIDs)) }
            )
            for subgraph in subgraphs.reversed() {
                var unionRect: CGRect?
                for nodeID in subgraph.nodeIDs {
                    guard let rect = frames[nodeID] else { continue }
                    unionRect = unionRect.map { $0.union(rect) } ?? rect
                }
                if let myMembers = memberSets[subgraph.id] {
                    for (otherID, otherRect) in subgraphFrames where otherID != subgraph.id {
                        if let otherMembers = memberSets[otherID], !otherMembers.isEmpty, otherMembers.isSubset(of: myMembers) {
                            unionRect = unionRect.map { $0.union(otherRect) } ?? otherRect
                        }
                    }
                }
                if let box = unionRect {
                    let topHeaderPad: CGFloat = subgraph.title.isEmpty ? 14 : 30
                    subgraphFrames[subgraph.id] = CGRect(
                        x: box.minX - 14,
                        y: box.minY - topHeaderPad,
                        width: box.width + 28,
                        height: box.height + topHeaderPad + 14
                    )
                }
            }
        }

        // Normalize origin so every node and subgraph sits cleanly inside `padding`.
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        for rect in frames.values {
            minX = min(minX, rect.minX)
            minY = min(minY, rect.minY)
        }
        for rect in subgraphFrames.values {
            minX = min(minX, rect.minX)
            minY = min(minY, rect.minY)
        }

        let shiftX = minX < padding ? (padding - minX) : 0
        let shiftY = minY < padding ? (padding - minY) : 0
        if shiftX > 0 || shiftY > 0 {
            for (id, rect) in frames {
                frames[id] = rect.offsetBy(dx: shiftX, dy: shiftY)
            }
            for (id, rect) in subgraphFrames {
                subgraphFrames[id] = rect.offsetBy(dx: shiftX, dy: shiftY)
            }
        }

        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        for rect in frames.values {
            maxX = max(maxX, rect.maxX)
            maxY = max(maxY, rect.maxY)
        }
        for rect in subgraphFrames.values {
            maxX = max(maxX, rect.maxX)
            maxY = max(maxY, rect.maxY)
        }

        // Reserve extra side room if back-edges or self-loops arc outside nodes.
        let hasBackOrSelfEdge = edges.contains { edge in
            if edge.from == edge.to { return true }
            return (logicalLayerByID[edge.to] ?? 0) < (logicalLayerByID[edge.from] ?? 0)
        }
        let extraRight: CGFloat = (hasBackOrSelfEdge && (direction == .topDown || direction == .bottomUp)) ? 42 : 0
        let extraBottom: CGFloat = (hasBackOrSelfEdge && (direction == .leftRight || direction == .rightLeft)) ? 42 : 0

        return MermaidLayeredGraphLayout(
            frames: frames,
            subgraphFrames: subgraphFrames,
            logicalLayerByID: logicalLayerByID,
            canvasSize: CGSize(
                width: max(220, maxX + padding + extraRight),
                height: max(90, maxY + padding + extraBottom)
            )
        )
    }

    private static func sortLayerByBarycenter(
        _ layer: [String],
        referenceIndex: [String: Int],
        neighborsByNode: [String: Set<String>]
    ) -> [String] {
        let scored: [(id: String, score: Double, originalIndex: Int)] = layer.enumerated().map { idx, id in
            let connected = (neighborsByNode[id] ?? []).compactMap { referenceIndex[$0] }
            let score: Double = connected.isEmpty
                ? Double(idx)
                : Double(connected.reduce(0, +)) / Double(connected.count)
            return (id, score, idx)
        }
        return scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.0001 {
                return lhs.score < rhs.score
            }
            return lhs.originalIndex < rhs.originalIndex
        }.map(\.id)
    }
}

// MARK: - Shared Curve & Vector Drawing Primitives

private struct RoutedCurve {
    let path: Path
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
    let labelPoint: CGPoint

    var endAngle: CGFloat {
        let dx = end.x - control2.x
        let dy = end.y - control2.y
        if hypot(dx, dy) > 0.01 {
            return atan2(dy, dx)
        }
        return atan2(end.y - start.y, end.x - start.x)
    }

    /// Angle pointing INTO `start` from the curve (for start-side markers like `<|--`).
    var startIncomingAngle: CGFloat {
        let dx = start.x - control1.x
        let dy = start.y - control1.y
        if hypot(dx, dy) > 0.01 {
            return atan2(dy, dx)
        }
        return atan2(start.y - end.y, start.x - end.x)
    }
}

private enum MermaidVectorDrawing {
    static func routeEdge(
        from fromID: String,
        to toID: String,
        fromRect: CGRect,
        toRect: CGRect,
        layout: MermaidLayeredGraphLayout,
        direction: MermaidFlowDirection
    ) -> RoutedCurve {
        if fromID == toID {
            let start = CGPoint(x: fromRect.maxX, y: fromRect.midY - 6)
            let end = CGPoint(x: fromRect.maxX, y: fromRect.midY + 6)
            let c1 = CGPoint(x: fromRect.maxX + 34, y: fromRect.midY - 22)
            let c2 = CGPoint(x: fromRect.maxX + 34, y: fromRect.midY + 22)
            var path = Path()
            path.move(to: start)
            path.addCurve(to: end, control1: c1, control2: c2)
            let mid = cubicMidpoint(p0: start, p1: c1, p2: c2, p3: end)
            return RoutedCurve(path: path, start: start, control1: c1, control2: c2, end: end, labelPoint: mid)
        }

        let fromLayer = layout.logicalLayerByID[fromID] ?? 0
        let toLayer = layout.logicalLayerByID[toID] ?? 0

        let start: CGPoint
        let end: CGPoint
        let c1: CGPoint
        let c2: CGPoint

        if toLayer > fromLayer {
            switch direction {
            case .topDown:
                start = CGPoint(x: fromRect.midX, y: fromRect.maxY)
                end = CGPoint(x: toRect.midX, y: toRect.minY)
                let midY = (start.y + end.y) / 2
                c1 = CGPoint(x: start.x, y: midY)
                c2 = CGPoint(x: end.x, y: midY)
            case .bottomUp:
                start = CGPoint(x: fromRect.midX, y: fromRect.minY)
                end = CGPoint(x: toRect.midX, y: toRect.maxY)
                let midY = (start.y + end.y) / 2
                c1 = CGPoint(x: start.x, y: midY)
                c2 = CGPoint(x: end.x, y: midY)
            case .leftRight:
                start = CGPoint(x: fromRect.maxX, y: fromRect.midY)
                end = CGPoint(x: toRect.minX, y: toRect.midY)
                let midX = (start.x + end.x) / 2
                c1 = CGPoint(x: midX, y: start.y)
                c2 = CGPoint(x: midX, y: end.y)
            case .rightLeft:
                start = CGPoint(x: fromRect.minX, y: fromRect.midY)
                end = CGPoint(x: toRect.maxX, y: toRect.midY)
                let midX = (start.x + end.x) / 2
                c1 = CGPoint(x: midX, y: start.y)
                c2 = CGPoint(x: midX, y: end.y)
            }
        } else if toLayer == fromLayer {
            switch direction {
            case .topDown, .bottomUp:
                if toRect.midX >= fromRect.midX {
                    start = CGPoint(x: fromRect.maxX, y: fromRect.midY)
                    end = CGPoint(x: toRect.minX, y: toRect.midY)
                } else {
                    start = CGPoint(x: fromRect.minX, y: fromRect.midY)
                    end = CGPoint(x: toRect.maxX, y: toRect.midY)
                }
                let midX = (start.x + end.x) / 2
                c1 = CGPoint(x: midX, y: start.y - 12)
                c2 = CGPoint(x: midX, y: end.y - 12)
            case .leftRight, .rightLeft:
                if toRect.midY >= fromRect.midY {
                    start = CGPoint(x: fromRect.midX, y: fromRect.maxY)
                    end = CGPoint(x: toRect.midX, y: toRect.minY)
                } else {
                    start = CGPoint(x: fromRect.midX, y: fromRect.minY)
                    end = CGPoint(x: toRect.midX, y: toRect.maxY)
                }
                let midY = (start.y + end.y) / 2
                c1 = CGPoint(x: start.x + 12, y: midY)
                c2 = CGPoint(x: end.x + 12, y: midY)
            }
        } else {
            // Back-edge: arc gracefully around the outside of the graph.
            switch direction {
            case .topDown, .bottomUp:
                start = CGPoint(x: fromRect.maxX, y: fromRect.midY)
                end = CGPoint(x: toRect.maxX, y: toRect.midY)
                let outerX = max(fromRect.maxX, toRect.maxX) + 34
                c1 = CGPoint(x: outerX, y: start.y)
                c2 = CGPoint(x: outerX, y: end.y)
            case .leftRight, .rightLeft:
                start = CGPoint(x: fromRect.midX, y: fromRect.maxY)
                end = CGPoint(x: toRect.midX, y: toRect.maxY)
                let outerY = max(fromRect.maxY, toRect.maxY) + 34
                c1 = CGPoint(x: start.x, y: outerY)
                c2 = CGPoint(x: end.x, y: outerY)
            }
        }

        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: c1, control2: c2)
        let mid = cubicMidpoint(p0: start, p1: c1, p2: c2, p3: end)
        return RoutedCurve(path: path, start: start, control1: c1, control2: c2, end: end, labelPoint: mid)
    }

    static func cubicMidpoint(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint) -> CGPoint {
        CGPoint(
            x: 0.125 * p0.x + 0.375 * p1.x + 0.375 * p2.x + 0.125 * p3.x,
            y: 0.125 * p0.y + 0.375 * p1.y + 0.375 * p2.y + 0.125 * p3.y
        )
    }

    static func drawFilledArrowhead(in context: inout GraphicsContext, tip: CGPoint, angle: CGFloat, color: Color, length: CGFloat = 7.5) {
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

    static func drawOpenArrowhead(in context: inout GraphicsContext, tip: CGPoint, angle: CGFloat, color: Color, length: CGFloat = 8) {
        let spread: CGFloat = .pi / 6
        var arrow = Path()
        arrow.move(to: CGPoint(
            x: tip.x - length * cos(angle - spread),
            y: tip.y - length * sin(angle - spread)
        ))
        arrow.addLine(to: tip)
        arrow.addLine(to: CGPoint(
            x: tip.x - length * cos(angle + spread),
            y: tip.y - length * sin(angle + spread)
        ))
        context.stroke(arrow, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }

    static func drawHollowTriangle(in context: inout GraphicsContext, tip: CGPoint, angle: CGFloat, stroke: Color, fill: Color) {
        let length: CGFloat = 10
        let spread: CGFloat = .pi / 5.5
        var triangle = Path()
        triangle.move(to: tip)
        triangle.addLine(to: CGPoint(
            x: tip.x - length * cos(angle - spread),
            y: tip.y - length * sin(angle - spread)
        ))
        triangle.addLine(to: CGPoint(
            x: tip.x - length * cos(angle + spread),
            y: tip.y - length * sin(angle + spread)
        ))
        triangle.closeSubpath()
        context.fill(triangle, with: .color(fill))
        context.stroke(triangle, with: .color(stroke), lineWidth: 1.4)
    }

    static func drawDiamondMarker(in context: inout GraphicsContext, tip: CGPoint, angle: CGFloat, stroke: Color, fill: Color) {
        let halfLength: CGFloat = 6.5
        let halfWidth: CGFloat = 4.2
        let ux = cos(angle)
        let uy = sin(angle)
        let px = -uy
        let py = ux

        let mid = CGPoint(x: tip.x - ux * halfLength, y: tip.y - uy * halfLength)
        let tail = CGPoint(x: tip.x - ux * halfLength * 2, y: tip.y - uy * halfLength * 2)
        let left = CGPoint(x: mid.x + px * halfWidth, y: mid.y + py * halfWidth)
        let right = CGPoint(x: mid.x - px * halfWidth, y: mid.y - py * halfWidth)

        var diamond = Path()
        diamond.move(to: tip)
        diamond.addLine(to: left)
        diamond.addLine(to: tail)
        diamond.addLine(to: right)
        diamond.closeSubpath()
        context.fill(diamond, with: .color(fill))
        context.stroke(diamond, with: .color(stroke), lineWidth: 1.3)
    }

    static func drawCenteredText(
        in context: inout GraphicsContext,
        text: String,
        at center: CGPoint,
        font: Font,
        color: Color,
        lineHeight: CGFloat
    ) {
        let lines = text.components(separatedBy: "\n")
        if lines.count <= 1 {
            let single = Text(verbatim: text).font(font).foregroundColor(color)
            context.draw(context.resolve(single), at: center, anchor: .center)
            return
        }
        let totalHeight = CGFloat(lines.count - 1) * lineHeight
        let startY = center.y - totalHeight / 2
        for (idx, line) in lines.enumerated() {
            let lineText = Text(verbatim: line).font(font).foregroundColor(color)
            context.draw(
                context.resolve(lineText),
                at: CGPoint(x: center.x, y: startY + CGFloat(idx) * lineHeight),
                anchor: .center
            )
        }
    }

    static func drawLabelPill(
        in context: inout GraphicsContext,
        text: String,
        at point: CGPoint,
        fontSize: CGFloat,
        textColor: Color = Color(nsColor: .secondaryLabelColor)
    ) {
        let font = Font.system(size: fontSize)
        let lines = text.components(separatedBy: "\n")
        let lineHeight = fontSize * 1.28
        var maxWidth: CGFloat = 0
        var measuredLineHeight = lineHeight
        let resolvedLines: [GraphicsContext.ResolvedText] = lines.map { line in
            let resolved = context.resolve(Text(verbatim: line).font(font).foregroundColor(textColor))
            let size = resolved.measure(in: CGSize(width: 220, height: 40))
            maxWidth = max(maxWidth, size.width)
            measuredLineHeight = max(measuredLineHeight, size.height)
            return resolved
        }
        let totalHeight = CGFloat(max(1, resolvedLines.count)) * measuredLineHeight
        let pillRect = CGRect(
            x: point.x - maxWidth / 2 - 5,
            y: point.y - totalHeight / 2 - 2,
            width: maxWidth + 10,
            height: totalHeight + 4
        )
        context.fill(
            Path(roundedRect: pillRect, cornerRadius: 4),
            with: .color(Color(nsColor: .textBackgroundColor))
        )
        let startY = point.y - CGFloat(resolvedLines.count - 1) * measuredLineHeight / 2
        for (idx, resolved) in resolvedLines.enumerated() {
            context.draw(
                resolved,
                at: CGPoint(x: point.x, y: startY + CGFloat(idx) * measuredLineHeight),
                anchor: .center
            )
        }
    }

    static func multilineBoxSize(
        text: String,
        fontScale: CGFloat,
        minWidth: CGFloat = 92,
        maxWidth: CGFloat = 260,
        minHeight: CGFloat = 38,
        horizontalPadding: CGFloat = 28,
        verticalPadding: CGFloat = 18
    ) -> CGSize {
        let lines = text.components(separatedBy: "\n")
        let maxChars = lines.map(\.count).max() ?? 1
        let lineCount = max(1, lines.count)
        let charWidth: CGFloat = 7.6 * fontScale
        let lineHeight: CGFloat = 15.5 * fontScale
        let width = max(minWidth * fontScale, min(maxWidth * fontScale, CGFloat(maxChars) * charWidth + horizontalPadding))
        let height = max(minHeight * fontScale, CGFloat(lineCount) * lineHeight + verticalPadding)
        return CGSize(width: width, height: height)
    }
}

// MARK: - Native Flowchart Renderer

private struct MermaidFlowchartCanvasView: View {
    let chart: MermaidFlowchart
    let isDark: Bool
    let zoomScale: CGFloat
    let fontScale: CGFloat

    private var layout: MermaidLayeredGraphLayout {
        var sizes: [String: CGSize] = [:]
        for node in chart.nodes {
            var size = MermaidVectorDrawing.multilineBoxSize(text: node.label, fontScale: fontScale)
            if node.shape == .diamond {
                size.width += 24
                size.height += 16
            } else if node.shape == .circle {
                let diameter = max(size.width, size.height)
                size = CGSize(width: diameter, height: diameter)
            }
            sizes[node.id] = size
        }

        let isHorizontal = chart.direction == .leftRight || chart.direction == .rightLeft
        return MermaidLayeredGraphLayout.compute(
            nodeIDs: chart.nodes.map(\.id),
            nodeSizes: sizes,
            edges: chart.edges.map { MermaidLayeredGraphEdge(from: $0.from, to: $0.to) },
            direction: chart.direction,
            horizontalGap: isHorizontal ? 50 : 36,
            verticalGap: isHorizontal ? 34 : 46,
            padding: 18,
            subgraphs: chart.subgraphs
        )
    }

    var body: some View {
        let computed = layout
        Canvas { context, _ in
            context.scaleBy(x: zoomScale, y: zoomScale)
            drawSubgraphs(in: &context, layout: computed)
            drawEdges(in: &context, layout: computed)
            drawNodes(in: &context, layout: computed)
        }
        .frame(
            width: computed.canvasSize.width * zoomScale,
            height: computed.canvasSize.height * zoomScale
        )
        .padding(12)
    }

    private func drawSubgraphs(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let containerFill = Color.accentColor.opacity(isDark ? 0.08 : 0.06)
        let containerStroke = Color.accentColor.opacity(isDark ? 0.35 : 0.28)
        let titleColor = Color(nsColor: .secondaryLabelColor)

        for subgraph in chart.subgraphs {
            guard let rect = layout.subgraphFrames[subgraph.id] else { continue }
            let path = Path(roundedRect: rect, cornerRadius: 8)
            context.fill(path, with: .color(containerFill))
            context.stroke(path, with: .color(containerStroke), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))

            if !subgraph.title.isEmpty {
                let title = Text(verbatim: subgraph.title)
                    .font(.system(size: 11 * fontScale, weight: .semibold))
                    .foregroundColor(titleColor)
                context.draw(
                    context.resolve(title),
                    at: CGPoint(x: rect.minX + 10, y: rect.minY + 14),
                    anchor: .leading
                )
            }
        }
    }

    private func drawEdges(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let strokeColor = Color(nsColor: .secondaryLabelColor)
        for edge in chart.edges {
            guard let fromRect = layout.frames[edge.from],
                  let toRect = layout.frames[edge.to] else { continue }

            let curve = MermaidVectorDrawing.routeEdge(
                from: edge.from,
                to: edge.to,
                fromRect: fromRect,
                toRect: toRect,
                layout: layout,
                direction: chart.direction
            )

            let strokeStyle: StrokeStyle = {
                switch edge.style {
                case .dottedArrow: return StrokeStyle(lineWidth: 1.5, dash: [4, 4])
                case .thickArrow: return StrokeStyle(lineWidth: 2.5)
                case .solidArrow, .solidLine: return StrokeStyle(lineWidth: 1.5)
                }
            }()
            context.stroke(curve.path, with: .color(strokeColor), style: strokeStyle)

            if edge.style != .solidLine {
                MermaidVectorDrawing.drawFilledArrowhead(
                    in: &context,
                    tip: curve.end,
                    angle: curve.endAngle,
                    color: strokeColor
                )
            }

            if let label = edge.label, !label.isEmpty {
                MermaidVectorDrawing.drawLabelPill(
                    in: &context,
                    text: label,
                    at: curve.labelPoint,
                    fontSize: 11 * fontScale
                )
            }
        }
    }

    private func drawNodes(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let fillColor = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
        let borderColor = Color.accentColor.opacity(0.65)
        let textColor = Color(nsColor: .labelColor)

        for node in chart.nodes {
            guard let rect = layout.frames[node.id] else { continue }
            let shapePath = path(for: node.shape, in: rect)
            context.fill(shapePath, with: .color(fillColor))
            context.stroke(shapePath, with: .color(borderColor), lineWidth: 1.25)

            MermaidVectorDrawing.drawCenteredText(
                in: &context,
                text: node.label,
                at: CGPoint(x: rect.midX, y: rect.midY),
                font: .system(size: 12 * fontScale, weight: .medium),
                color: textColor,
                lineHeight: 15.5 * fontScale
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
}

// MARK: - Native Sequence Diagram Renderer

private struct MermaidSequenceCanvasView: View {
    let sequence: MermaidSequence
    let isDark: Bool
    let zoomScale: CGFloat
    let fontScale: CGFloat

    var body: some View {
        let columnWidth: CGFloat = max(148, 148 * fontScale)
        let headerHeight: CGFloat = max(34, 34 * fontScale)
        let rowHeight: CGFloat = max(46, 46 * fontScale)
        let leftMargin: CGFloat = sequence.notes.contains(where: { $0.placement == .left }) ? 110 : 20
        let rightMargin: CGFloat = sequence.notes.contains(where: { $0.placement == .right }) ? 110 : 20
        let topPadding: CGFloat = 18
        let bottomPadding: CGFloat = 20

        let maxMessageRow = sequence.messages.map(\.rowIndex).max() ?? -1
        let maxNoteRow = sequence.notes.map(\.rowIndex).max() ?? -1
        let maxBlockRow = sequence.blocks.map(\.endRow).max() ?? -1
        let totalRows = max(1, max(maxMessageRow, max(maxNoteRow, maxBlockRow)) + 1)

        let width = max(
            260,
            leftMargin + rightMargin + CGFloat(sequence.participants.count) * columnWidth
        )
        let height = topPadding + headerHeight + 24 + CGFloat(totalRows) * rowHeight + bottomPadding

        let centers: [String: CGFloat] = Dictionary(uniqueKeysWithValues: sequence.participants.enumerated().map { idx, participant in
            (participant.id, leftMargin + columnWidth * (CGFloat(idx) + 0.5))
        })

        let lifelineTop = topPadding + headerHeight
        let lifelineBottom = height - bottomPadding

        func rowCenterY(_ row: Int) -> CGFloat {
            lifelineTop + 28 + CGFloat(row) * rowHeight
        }

        return Canvas { context, _ in
            context.scaleBy(x: zoomScale, y: zoomScale)

            let fillColor = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
            let borderColor = Color.accentColor.opacity(0.65)
            let lineColor = Color(nsColor: .separatorColor)
            let arrowColor = Color(nsColor: .secondaryLabelColor)
            let textColor = Color(nsColor: .labelColor)

            // 1. Sequence blocks (`alt` / `opt` / `loop` / `par` / `critical`) behind lifelines.
            drawBlocks(
                in: &context,
                width: width,
                leftMargin: leftMargin,
                rightMargin: rightMargin,
                rowHeight: rowHeight,
                rowCenterY: rowCenterY
            )

            // 2. Lifelines and participant header boxes.
            for participant in sequence.participants {
                guard let cx = centers[participant.id] else { continue }
                var lifeline = Path()
                lifeline.move(to: CGPoint(x: cx, y: lifelineTop))
                lifeline.addLine(to: CGPoint(x: cx, y: lifelineBottom))
                context.stroke(lifeline, with: .color(lineColor), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                let boxWidth = min(columnWidth - 16, max(108, CGFloat(participant.label.count) * 7.5 * fontScale + 24))
                let box = CGRect(x: cx - boxWidth / 2, y: topPadding, width: boxWidth, height: headerHeight)
                let boxPath = Path(roundedRect: box, cornerRadius: 6)
                context.fill(boxPath, with: .color(fillColor))
                context.stroke(boxPath, with: .color(borderColor), lineWidth: 1.25)

                MermaidVectorDrawing.drawCenteredText(
                    in: &context,
                    text: participant.label,
                    at: CGPoint(x: box.midX, y: box.midY),
                    font: .system(size: 12 * fontScale, weight: .medium),
                    color: textColor,
                    lineHeight: 15 * fontScale
                )
            }

            // 3. Activation bars on lifelines.
            for activation in sequence.activations {
                guard let cx = centers[activation.participantID] else { continue }
                let barWidth: CGFloat = 10
                let offsetX = CGFloat(activation.depth) * 5
                let topY = rowCenterY(activation.startRow) - 8
                let bottomY = rowCenterY(activation.endRow) + 10
                let barRect = CGRect(
                    x: cx - barWidth / 2 + offsetX,
                    y: topY,
                    width: barWidth,
                    height: max(18, bottomY - topY)
                )
                let barPath = Path(roundedRect: barRect, cornerRadius: 2.5)
                context.fill(barPath, with: .color(Color.accentColor.opacity(isDark ? 0.35 : 0.22)))
                context.stroke(barPath, with: .color(Color.accentColor.opacity(0.8)), lineWidth: 1)
            }

            // 4. Messages.
            for message in sequence.messages {
                guard let fromX = centers[message.from], let toX = centers[message.to] else { continue }
                let y = rowCenterY(message.rowIndex)
                let style = message.isDashed
                    ? StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                    : StrokeStyle(lineWidth: 1.5)

                if fromX == toX {
                    var loop = Path()
                    loop.move(to: CGPoint(x: fromX, y: y - 6))
                    loop.addLine(to: CGPoint(x: fromX + 36, y: y - 6))
                    loop.addLine(to: CGPoint(x: fromX + 36, y: y + 10))
                    loop.addLine(to: CGPoint(x: fromX, y: y + 10))
                    context.stroke(loop, with: .color(arrowColor), style: style)
                    MermaidVectorDrawing.drawFilledArrowhead(
                        in: &context,
                        tip: CGPoint(x: fromX, y: y + 10),
                        angle: .pi,
                        color: arrowColor
                    )
                } else {
                    var arrow = Path()
                    arrow.move(to: CGPoint(x: fromX, y: y))
                    arrow.addLine(to: CGPoint(x: toX, y: y))
                    context.stroke(arrow, with: .color(arrowColor), style: style)
                    MermaidVectorDrawing.drawFilledArrowhead(
                        in: &context,
                        tip: CGPoint(x: toX, y: y),
                        angle: toX > fromX ? 0 : .pi,
                        color: arrowColor
                    )
                }

                if !message.text.isEmpty {
                    let midX = fromX == toX ? fromX + 46 : (fromX + toX) / 2
                    MermaidVectorDrawing.drawCenteredText(
                        in: &context,
                        text: message.text,
                        at: CGPoint(x: midX, y: y - 12),
                        font: .system(size: 11 * fontScale),
                        color: textColor,
                        lineHeight: 14 * fontScale
                    )
                }
            }

            // 5. Notes (`left`, `right`, `over`).
            drawNotes(
                in: &context,
                centers: centers,
                rowCenterY: rowCenterY
            )
        }
        .frame(width: width * zoomScale, height: height * zoomScale)
        .padding(8)
    }

    private func drawBlocks(
        in context: inout GraphicsContext,
        width: CGFloat,
        leftMargin: CGFloat,
        rightMargin: CGFloat,
        rowHeight: CGFloat,
        rowCenterY: (Int) -> CGFloat
    ) {
        let blockFill = Color.accentColor.opacity(isDark ? 0.07 : 0.05)
        let blockStroke = Color.accentColor.opacity(isDark ? 0.42 : 0.35)
        let tabFill = Color.accentColor.opacity(isDark ? 0.24 : 0.16)
        let labelColor = Color(nsColor: .secondaryLabelColor)

        for block in sequence.blocks {
            let topY = rowCenterY(block.startRow) - rowHeight * 0.52
            let bottomY = rowCenterY(block.endRow) + rowHeight * 0.44
            let rect = CGRect(
                x: max(10, leftMargin - 10),
                y: topY,
                width: max(160, width - max(10, leftMargin - 10) - max(10, rightMargin - 10)),
                height: max(36, bottomY - topY)
            )
            let framePath = Path(roundedRect: rect, cornerRadius: 5)
            context.fill(framePath, with: .color(blockFill))
            context.stroke(framePath, with: .color(blockStroke), lineWidth: 1)

            // Corner kind badge tab.
            let kindText = Text(verbatim: block.kind.rawValue)
                .font(.system(size: 10 * fontScale, weight: .semibold))
                .foregroundColor(Color(nsColor: .labelColor))
            let resolvedKind = context.resolve(kindText)
            let kindSize = resolvedKind.measure(in: CGSize(width: 90, height: 24))
            let tabWidth = max(36, kindSize.width + 14)
            let tabHeight: CGFloat = max(18, kindSize.height + 4)

            var tab = Path()
            tab.move(to: CGPoint(x: rect.minX, y: rect.minY))
            tab.addLine(to: CGPoint(x: rect.minX + tabWidth, y: rect.minY))
            tab.addLine(to: CGPoint(x: rect.minX + tabWidth, y: rect.minY + tabHeight - 5))
            tab.addLine(to: CGPoint(x: rect.minX + tabWidth - 5, y: rect.minY + tabHeight))
            tab.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tabHeight))
            tab.closeSubpath()
            context.fill(tab, with: .color(tabFill))
            context.stroke(tab, with: .color(blockStroke), lineWidth: 1)
            context.draw(resolvedKind, at: CGPoint(x: rect.minX + tabWidth / 2 - 2, y: rect.minY + tabHeight / 2), anchor: .center)

            if !block.label.isEmpty {
                let condition = Text(verbatim: "[\(block.label)]")
                    .font(.system(size: 10.5 * fontScale, weight: .medium))
                    .foregroundColor(labelColor)
                context.draw(
                    context.resolve(condition),
                    at: CGPoint(x: rect.minX + tabWidth + 8, y: rect.minY + tabHeight / 2),
                    anchor: .leading
                )
            }

            // `else` / `and` / `option` horizontal dividers.
            for divider in block.dividers {
                let dividerY = rowCenterY(divider.rowIndex) - rowHeight * 0.44
                var line = Path()
                line.move(to: CGPoint(x: rect.minX, y: dividerY))
                line.addLine(to: CGPoint(x: rect.maxX, y: dividerY))
                context.stroke(line, with: .color(blockStroke), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))

                if !divider.label.isEmpty {
                    let dividerText = Text(verbatim: "[\(divider.label)]")
                        .font(.system(size: 10 * fontScale, weight: .medium))
                        .foregroundColor(labelColor)
                    context.draw(
                        context.resolve(dividerText),
                        at: CGPoint(x: rect.minX + 8, y: dividerY + 10),
                        anchor: .leading
                    )
                }
            }
        }
    }

    private func drawNotes(
        in context: inout GraphicsContext,
        centers: [String: CGFloat],
        rowCenterY: (Int) -> CGFloat
    ) {
        let noteFill = Color(nsColor: .systemYellow).opacity(isDark ? 0.18 : 0.16)
        let noteBorder = Color(nsColor: .systemYellow).opacity(isDark ? 0.55 : 0.65)
        let textColor = Color(nsColor: .labelColor)

        for note in sequence.notes {
            let xs = note.participants.compactMap { centers[$0] }
            guard let firstX = xs.first else { continue }
            let y = rowCenterY(note.rowIndex)
            let measuredSize = MermaidVectorDrawing.multilineBoxSize(
                text: note.text,
                fontScale: fontScale,
                minWidth: 96,
                maxWidth: 240,
                minHeight: 28,
                horizontalPadding: 18,
                verticalPadding: 10
            )

            let rect: CGRect
            switch note.placement {
            case .left:
                rect = CGRect(
                    x: firstX - measuredSize.width - 14,
                    y: y - measuredSize.height / 2,
                    width: measuredSize.width,
                    height: measuredSize.height
                )
            case .right:
                rect = CGRect(
                    x: firstX + 14,
                    y: y - measuredSize.height / 2,
                    width: measuredSize.width,
                    height: measuredSize.height
                )
            case .over:
                let minX = xs.min() ?? firstX
                let maxX = xs.max() ?? firstX
                let spanWidth = max(measuredSize.width, (maxX - minX) + 84)
                let centerX = (minX + maxX) / 2
                rect = CGRect(
                    x: centerX - spanWidth / 2,
                    y: y - measuredSize.height / 2,
                    width: spanWidth,
                    height: measuredSize.height
                )
            }

            let notePath = Path(roundedRect: rect, cornerRadius: 5)
            context.fill(notePath, with: .color(noteFill))
            context.stroke(notePath, with: .color(noteBorder), lineWidth: 1)

            MermaidVectorDrawing.drawCenteredText(
                in: &context,
                text: note.text,
                at: CGPoint(x: rect.midX, y: rect.midY),
                font: .system(size: 11 * fontScale),
                color: textColor,
                lineHeight: 14 * fontScale
            )
        }
    }
}

// MARK: - Native State Diagram Renderer

private struct MermaidStateCanvasView: View {
    let diagram: MermaidStateDiagram
    let isDark: Bool
    let zoomScale: CGFloat
    let fontScale: CGFloat

    private var layout: MermaidLayeredGraphLayout {
        var sizes: [String: CGSize] = [:]
        for state in diagram.states {
            switch state.kind {
            case .start:
                sizes[state.id] = CGSize(width: 20, height: 20)
            case .end:
                sizes[state.id] = CGSize(width: 24, height: 24)
            case .normal:
                let titleSize = MermaidVectorDrawing.multilineBoxSize(
                    text: state.label,
                    fontScale: fontScale,
                    minWidth: 98,
                    maxWidth: 240,
                    minHeight: 38
                )
                if let desc = state.description, !desc.isEmpty {
                    let descSize = MermaidVectorDrawing.multilineBoxSize(
                        text: desc,
                        fontScale: fontScale * 0.92,
                        minWidth: 98,
                        maxWidth: 260,
                        minHeight: 24,
                        horizontalPadding: 24,
                        verticalPadding: 12
                    )
                    sizes[state.id] = CGSize(
                        width: max(titleSize.width, descSize.width),
                        height: titleSize.height + descSize.height + 6
                    )
                } else {
                    sizes[state.id] = titleSize
                }
            }
        }

        let isHorizontal = diagram.direction == .leftRight || diagram.direction == .rightLeft
        return MermaidLayeredGraphLayout.compute(
            nodeIDs: diagram.states.map(\.id),
            nodeSizes: sizes,
            edges: diagram.transitions.map { MermaidLayeredGraphEdge(from: $0.from, to: $0.to) },
            direction: diagram.direction,
            horizontalGap: isHorizontal ? 54 : 38,
            verticalGap: isHorizontal ? 34 : 48,
            padding: 18
        )
    }

    var body: some View {
        let computed = layout
        Canvas { context, _ in
            context.scaleBy(x: zoomScale, y: zoomScale)
            drawTransitions(in: &context, layout: computed)
            drawStates(in: &context, layout: computed)
        }
        .frame(
            width: computed.canvasSize.width * zoomScale,
            height: computed.canvasSize.height * zoomScale
        )
        .padding(12)
    }

    private func drawTransitions(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let strokeColor = Color(nsColor: .secondaryLabelColor)
        for transition in diagram.transitions {
            guard let fromRect = layout.frames[transition.from],
                  let toRect = layout.frames[transition.to] else { continue }
            let curve = MermaidVectorDrawing.routeEdge(
                from: transition.from,
                to: transition.to,
                fromRect: fromRect,
                toRect: toRect,
                layout: layout,
                direction: diagram.direction
            )
            context.stroke(curve.path, with: .color(strokeColor), lineWidth: 1.5)
            MermaidVectorDrawing.drawFilledArrowhead(
                in: &context,
                tip: curve.end,
                angle: curve.endAngle,
                color: strokeColor
            )
            if let label = transition.label, !label.isEmpty {
                MermaidVectorDrawing.drawLabelPill(
                    in: &context,
                    text: label,
                    at: curve.labelPoint,
                    fontSize: 11 * fontScale
                )
            }
        }
    }

    private func drawStates(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let fillColor = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
        let borderColor = Color.accentColor.opacity(0.7)
        let markerColor = Color(nsColor: .labelColor)
        let separatorColor = Color(nsColor: .separatorColor)

        for state in diagram.states {
            guard let rect = layout.frames[state.id] else { continue }
            switch state.kind {
            case .start:
                context.fill(Path(ellipseIn: rect), with: .color(markerColor))
            case .end:
                context.stroke(Path(ellipseIn: rect), with: .color(markerColor), lineWidth: 1.8)
                let inner = rect.insetBy(dx: 5, dy: 5)
                context.fill(Path(ellipseIn: inner), with: .color(markerColor))
            case .normal:
                let pillPath = Path(roundedRect: rect, cornerRadius: 14)
                context.fill(pillPath, with: .color(fillColor))
                context.stroke(pillPath, with: .color(borderColor), lineWidth: 1.3)

                if let desc = state.description, !desc.isEmpty {
                    let headerHeight = max(28, 28 * fontScale)
                    MermaidVectorDrawing.drawCenteredText(
                        in: &context,
                        text: state.label,
                        at: CGPoint(x: rect.midX, y: rect.minY + headerHeight / 2 + 2),
                        font: .system(size: 12 * fontScale, weight: .semibold),
                        color: markerColor,
                        lineHeight: 15 * fontScale
                    )

                    var divider = Path()
                    divider.move(to: CGPoint(x: rect.minX + 6, y: rect.minY + headerHeight + 2))
                    divider.addLine(to: CGPoint(x: rect.maxX - 6, y: rect.minY + headerHeight + 2))
                    context.stroke(divider, with: .color(separatorColor), lineWidth: 1)

                    let bodyMidY = rect.minY + headerHeight + 2 + (rect.height - headerHeight - 2) / 2
                    MermaidVectorDrawing.drawCenteredText(
                        in: &context,
                        text: desc,
                        at: CGPoint(x: rect.midX, y: bodyMidY),
                        font: .system(size: 11 * fontScale),
                        color: Color(nsColor: .secondaryLabelColor),
                        lineHeight: 14 * fontScale
                    )
                } else {
                    MermaidVectorDrawing.drawCenteredText(
                        in: &context,
                        text: state.label,
                        at: CGPoint(x: rect.midX, y: rect.midY),
                        font: .system(size: 12 * fontScale, weight: .medium),
                        color: markerColor,
                        lineHeight: 15 * fontScale
                    )
                }
            }
        }
    }
}

// MARK: - Native Class Diagram Renderer

private struct MermaidClassCanvasView: View {
    let diagram: MermaidClassDiagram
    let isDark: Bool
    let zoomScale: CGFloat
    let fontScale: CGFloat

    private struct ClassBoxMetrics {
        let size: CGSize
        let headerHeight: CGFloat
        let fieldsHeight: CGFloat
        let methodsHeight: CGFloat
        let rowHeight: CGFloat
    }

    private func metrics(for entity: MermaidClassEntity) -> ClassBoxMetrics {
        let rowHeight = max(17, 17 * fontScale)
        let headerHeight: CGFloat = (entity.stereotype != nil ? 42 : 30) * fontScale
        let fieldsHeight: CGFloat = entity.fields.isEmpty ? 0 : CGFloat(entity.fields.count) * rowHeight + 12
        let methodsHeight: CGFloat = entity.methods.isEmpty ? 0 : CGFloat(entity.methods.count) * rowHeight + 12

        var maxChars = max(entity.name.count + 4, entity.stereotype?.count ?? 0)
        for field in entity.fields { maxChars = max(maxChars, field.count) }
        for method in entity.methods { maxChars = max(maxChars, method.count) }

        let width = max(126 * fontScale, min(300 * fontScale, CGFloat(maxChars) * 7.2 * fontScale + 28))
        let totalHeight = max(36 * fontScale, headerHeight + fieldsHeight + methodsHeight)
        return ClassBoxMetrics(
            size: CGSize(width: width, height: totalHeight),
            headerHeight: headerHeight,
            fieldsHeight: fieldsHeight,
            methodsHeight: methodsHeight,
            rowHeight: rowHeight
        )
    }

    private var layoutAndMetrics: (MermaidLayeredGraphLayout, [String: ClassBoxMetrics]) {
        var boxMetrics: [String: ClassBoxMetrics] = [:]
        var sizes: [String: CGSize] = [:]
        for entity in diagram.classes {
            let m = metrics(for: entity)
            boxMetrics[entity.id] = m
            sizes[entity.id] = m.size
        }
        let isHorizontal = diagram.direction == .leftRight || diagram.direction == .rightLeft
        let layout = MermaidLayeredGraphLayout.compute(
            nodeIDs: diagram.classes.map(\.id),
            nodeSizes: sizes,
            edges: diagram.relations.map { MermaidLayeredGraphEdge(from: $0.from, to: $0.to) },
            direction: diagram.direction,
            horizontalGap: isHorizontal ? 60 : 42,
            verticalGap: isHorizontal ? 38 : 54,
            padding: 18
        )
        return (layout, boxMetrics)
    }

    var body: some View {
        let (computed, boxMetrics) = layoutAndMetrics
        Canvas { context, _ in
            context.scaleBy(x: zoomScale, y: zoomScale)
            drawRelations(in: &context, layout: computed)
            drawClasses(in: &context, layout: computed, metrics: boxMetrics)
        }
        .frame(
            width: computed.canvasSize.width * zoomScale,
            height: computed.canvasSize.height * zoomScale
        )
        .padding(12)
    }

    private func drawRelations(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let strokeColor = Color(nsColor: .secondaryLabelColor)
        let bgFill = Color(nsColor: .textBackgroundColor)

        for relation in diagram.relations {
            guard let fromRect = layout.frames[relation.from],
                  let toRect = layout.frames[relation.to] else { continue }
            let curve = MermaidVectorDrawing.routeEdge(
                from: relation.from,
                to: relation.to,
                fromRect: fromRect,
                toRect: toRect,
                layout: layout,
                direction: diagram.direction
            )

            let style = relation.isDashed
                ? StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                : StrokeStyle(lineWidth: 1.5)
            context.stroke(curve.path, with: .color(strokeColor), style: style)

            switch relation.markerPlacement {
            case .none:
                break
            case .atStart:
                drawClassMarker(
                    in: &context,
                    kind: relation.kind,
                    tip: curve.start,
                    angle: curve.startIncomingAngle,
                    stroke: strokeColor,
                    bgFill: bgFill
                )
            case .atEnd:
                drawClassMarker(
                    in: &context,
                    kind: relation.kind,
                    tip: curve.end,
                    angle: curve.endAngle,
                    stroke: strokeColor,
                    bgFill: bgFill
                )
            }

            if let label = relation.label, !label.isEmpty {
                MermaidVectorDrawing.drawLabelPill(
                    in: &context,
                    text: label,
                    at: curve.labelPoint,
                    fontSize: 10.5 * fontScale
                )
            }

            if let fromCard = relation.fromCardinality, !fromCard.isEmpty {
                let pt = CGPoint(
                    x: curve.start.x + (curve.control1.x - curve.start.x) * 0.22,
                    y: curve.start.y + (curve.control1.y - curve.start.y) * 0.22 - 8
                )
                MermaidVectorDrawing.drawLabelPill(in: &context, text: fromCard, at: pt, fontSize: 10 * fontScale)
            }

            if let toCard = relation.toCardinality, !toCard.isEmpty {
                let pt = CGPoint(
                    x: curve.end.x + (curve.control2.x - curve.end.x) * 0.22,
                    y: curve.end.y + (curve.control2.y - curve.end.y) * 0.22 - 8
                )
                MermaidVectorDrawing.drawLabelPill(in: &context, text: toCard, at: pt, fontSize: 10 * fontScale)
            }
        }
    }

    private func drawClassMarker(
        in context: inout GraphicsContext,
        kind: MermaidClassRelationKind,
        tip: CGPoint,
        angle: CGFloat,
        stroke: Color,
        bgFill: Color
    ) {
        switch kind {
        case .inheritance, .realization:
            MermaidVectorDrawing.drawHollowTriangle(in: &context, tip: tip, angle: angle, stroke: stroke, fill: bgFill)
        case .composition:
            MermaidVectorDrawing.drawDiamondMarker(in: &context, tip: tip, angle: angle, stroke: stroke, fill: stroke)
        case .aggregation:
            MermaidVectorDrawing.drawDiamondMarker(in: &context, tip: tip, angle: angle, stroke: stroke, fill: bgFill)
        case .association, .dependency:
            MermaidVectorDrawing.drawOpenArrowhead(in: &context, tip: tip, angle: angle, color: stroke)
        }
    }

    private func drawClasses(
        in context: inout GraphicsContext,
        layout: MermaidLayeredGraphLayout,
        metrics: [String: ClassBoxMetrics]
    ) {
        let boxFill = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
        let headerFill = Color.accentColor.opacity(isDark ? 0.16 : 0.10)
        let borderColor = Color.accentColor.opacity(0.65)
        let dividerColor = Color(nsColor: .separatorColor)
        let textColor = Color(nsColor: .labelColor)
        let secondaryColor = Color(nsColor: .secondaryLabelColor)

        for entity in diagram.classes {
            guard let rect = layout.frames[entity.id], let m = metrics[entity.id] else { continue }
            let boxPath = Path(roundedRect: rect, cornerRadius: 6)
            context.fill(boxPath, with: .color(boxFill))

            // Shaded header clipped to box outline.
            context.drawLayer { layer in
                layer.clip(to: boxPath)
                let headerRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: m.headerHeight)
                layer.fill(Path(headerRect), with: .color(headerFill))
            }
            context.stroke(boxPath, with: .color(borderColor), lineWidth: 1.25)

            if let stereotype = entity.stereotype {
                let stereoText = Text(verbatim: stereotype)
                    .font(.system(size: 10 * fontScale, weight: .regular))
                    .italic()
                    .foregroundColor(secondaryColor)
                context.draw(
                    context.resolve(stereoText),
                    at: CGPoint(x: rect.midX, y: rect.minY + 12 * fontScale),
                    anchor: .center
                )
                let titleText = Text(verbatim: entity.name)
                    .font(.system(size: 12 * fontScale, weight: .semibold))
                    .foregroundColor(textColor)
                context.draw(
                    context.resolve(titleText),
                    at: CGPoint(x: rect.midX, y: rect.minY + 28 * fontScale),
                    anchor: .center
                )
            } else {
                let titleText = Text(verbatim: entity.name)
                    .font(.system(size: 12 * fontScale, weight: .semibold))
                    .foregroundColor(textColor)
                context.draw(
                    context.resolve(titleText),
                    at: CGPoint(x: rect.midX, y: rect.minY + m.headerHeight / 2),
                    anchor: .center
                )
            }

            var cursorY = rect.minY + m.headerHeight

            if !entity.fields.isEmpty {
                var div = Path()
                div.move(to: CGPoint(x: rect.minX, y: cursorY))
                div.addLine(to: CGPoint(x: rect.maxX, y: cursorY))
                context.stroke(div, with: .color(dividerColor), lineWidth: 1)

                var rowY = cursorY + 6 + m.rowHeight / 2
                for field in entity.fields {
                    let fieldText = Text(verbatim: field)
                        .font(.system(size: 11 * fontScale, design: .monospaced))
                        .foregroundColor(textColor)
                    context.draw(
                        context.resolve(fieldText),
                        at: CGPoint(x: rect.minX + 10, y: rowY),
                        anchor: .leading
                    )
                    rowY += m.rowHeight
                }
                cursorY += m.fieldsHeight
            }

            if !entity.methods.isEmpty {
                var div = Path()
                div.move(to: CGPoint(x: rect.minX, y: cursorY))
                div.addLine(to: CGPoint(x: rect.maxX, y: cursorY))
                context.stroke(div, with: .color(dividerColor), lineWidth: 1)

                var rowY = cursorY + 6 + m.rowHeight / 2
                for method in entity.methods {
                    let methodText = Text(verbatim: method)
                        .font(.system(size: 11 * fontScale, design: .monospaced))
                        .foregroundColor(textColor)
                    context.draw(
                        context.resolve(methodText),
                        at: CGPoint(x: rect.minX + 10, y: rowY),
                        anchor: .leading
                    )
                    rowY += m.rowHeight
                }
            }
        }
    }
}

// MARK: - Native ER Diagram Renderer

private struct MermaidERCanvasView: View {
    let diagram: MermaidERDiagram
    let isDark: Bool
    let zoomScale: CGFloat
    let fontScale: CGFloat

    private struct ERBoxMetrics {
        let size: CGSize
        let headerHeight: CGFloat
        let rowHeight: CGFloat
    }

    private func metrics(for entity: MermaidEREntity) -> ERBoxMetrics {
        let headerHeight = max(30, 30 * fontScale)
        let rowHeight = max(21, 21 * fontScale)
        let bodyHeight: CGFloat = entity.attributes.isEmpty
            ? 0
            : CGFloat(entity.attributes.count) * rowHeight + 8

        var maxWidth = CGFloat(entity.name.count) * 8.2 * fontScale + 30
        for attr in entity.attributes {
            let keyWidth = CGFloat(attr.keys.joined(separator: " ").count) * 7.2 * fontScale + (attr.keys.isEmpty ? 0 : 22)
            let attrWidth = CGFloat(attr.type.count + attr.name.count + 2) * 7.2 * fontScale + keyWidth + 28
            maxWidth = max(maxWidth, attrWidth)
        }

        let width = max(142 * fontScale, min(320 * fontScale, maxWidth))
        return ERBoxMetrics(
            size: CGSize(width: width, height: headerHeight + bodyHeight),
            headerHeight: headerHeight,
            rowHeight: rowHeight
        )
    }

    private var layoutAndMetrics: (MermaidLayeredGraphLayout, [String: ERBoxMetrics]) {
        var boxMetrics: [String: ERBoxMetrics] = [:]
        var sizes: [String: CGSize] = [:]
        for entity in diagram.entities {
            let m = metrics(for: entity)
            boxMetrics[entity.id] = m
            sizes[entity.id] = m.size
        }
        let layout = MermaidLayeredGraphLayout.compute(
            nodeIDs: diagram.entities.map(\.id),
            nodeSizes: sizes,
            edges: diagram.relations.map { MermaidLayeredGraphEdge(from: $0.from, to: $0.to) },
            direction: .leftRight,
            horizontalGap: 84,
            verticalGap: 44,
            padding: 20
        )
        return (layout, boxMetrics)
    }

    var body: some View {
        let (computed, boxMetrics) = layoutAndMetrics
        Canvas { context, _ in
            context.scaleBy(x: zoomScale, y: zoomScale)
            drawRelations(in: &context, layout: computed)
            drawEntities(in: &context, layout: computed, metrics: boxMetrics)
        }
        .frame(
            width: computed.canvasSize.width * zoomScale,
            height: computed.canvasSize.height * zoomScale
        )
        .padding(12)
    }

    private func drawRelations(in context: inout GraphicsContext, layout: MermaidLayeredGraphLayout) {
        let strokeColor = Color(nsColor: .secondaryLabelColor)
        let bgFill = Color(nsColor: .textBackgroundColor)

        for relation in diagram.relations {
            guard let fromRect = layout.frames[relation.from],
                  let toRect = layout.frames[relation.to] else { continue }
            let curve = MermaidVectorDrawing.routeEdge(
                from: relation.from,
                to: relation.to,
                fromRect: fromRect,
                toRect: toRect,
                layout: layout,
                direction: .leftRight
            )

            let style = relation.isIdentifying
                ? StrokeStyle(lineWidth: 1.5)
                : StrokeStyle(lineWidth: 1.5, dash: [5, 4])
            context.stroke(curve.path, with: .color(strokeColor), style: style)

            drawCrowsFoot(
                in: &context,
                cardinality: relation.leftCardinality,
                anchor: curve.start,
                outwardAngle: curve.startIncomingAngle + .pi,
                stroke: strokeColor,
                fill: bgFill
            )
            drawCrowsFoot(
                in: &context,
                cardinality: relation.rightCardinality,
                anchor: curve.end,
                outwardAngle: curve.endAngle + .pi,
                stroke: strokeColor,
                fill: bgFill
            )

            if !relation.label.isEmpty {
                MermaidVectorDrawing.drawLabelPill(
                    in: &context,
                    text: relation.label,
                    at: curve.labelPoint,
                    fontSize: 10.5 * fontScale
                )
            }
        }
    }

    /// Draws crow's-foot cardinality notation at an entity edge anchor.
    /// `outwardAngle` points away from the entity along the relationship line.
    private func drawCrowsFoot(
        in context: inout GraphicsContext,
        cardinality: MermaidERCardinality,
        anchor: CGPoint,
        outwardAngle: CGFloat,
        stroke: Color,
        fill: Color
    ) {
        let ux = cos(outwardAngle)
        let uy = sin(outwardAngle)
        let px = -uy
        let py = ux

        func point(along d: CGFloat, perp p: CGFloat = 0) -> CGPoint {
            CGPoint(x: anchor.x + ux * d + px * p, y: anchor.y + uy * d + py * p)
        }

        func drawBar(at distance: CGFloat) {
            var bar = Path()
            bar.move(to: point(along: distance, perp: -6))
            bar.addLine(to: point(along: distance, perp: 6))
            context.stroke(bar, with: .color(stroke), lineWidth: 1.4)
        }

        func drawZeroCircle(at distance: CGFloat) {
            let center = point(along: distance)
            let circleRect = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
            let circle = Path(ellipseIn: circleRect)
            context.fill(circle, with: .color(fill))
            context.stroke(circle, with: .color(stroke), lineWidth: 1.4)
        }

        func drawManyFoot() {
            let stem = point(along: 11)
            var foot = Path()
            foot.move(to: stem)
            foot.addLine(to: point(along: 1, perp: -6.5))
            foot.move(to: stem)
            foot.addLine(to: point(along: 1, perp: 6.5))
            context.stroke(foot, with: .color(stroke), lineWidth: 1.4)
        }

        switch cardinality {
        case .oneOnly:
            drawBar(at: 6)
            drawBar(at: 11)
        case .zeroOrOne:
            drawBar(at: 6)
            drawZeroCircle(at: 14)
        case .oneOrMore:
            drawManyFoot()
            drawBar(at: 12)
        case .zeroOrMore:
            drawManyFoot()
            drawZeroCircle(at: 16)
        }
    }

    private func drawEntities(
        in context: inout GraphicsContext,
        layout: MermaidLayeredGraphLayout,
        metrics: [String: ERBoxMetrics]
    ) {
        let boxFill = Color(nsColor: isDark ? .controlBackgroundColor : .windowBackgroundColor)
        let headerFill = Color.accentColor.opacity(isDark ? 0.20 : 0.12)
        let borderColor = Color.accentColor.opacity(0.68)
        let dividerColor = Color(nsColor: .separatorColor)
        let textColor = Color(nsColor: .labelColor)
        let typeColor = Color(nsColor: .secondaryLabelColor)

        for entity in diagram.entities {
            guard let rect = layout.frames[entity.id], let m = metrics[entity.id] else { continue }
            let boxPath = Path(roundedRect: rect, cornerRadius: 6)
            context.fill(boxPath, with: .color(boxFill))

            context.drawLayer { layer in
                layer.clip(to: boxPath)
                let headerRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: m.headerHeight)
                layer.fill(Path(headerRect), with: .color(headerFill))
            }
            context.stroke(boxPath, with: .color(borderColor), lineWidth: 1.25)

            let title = Text(verbatim: entity.name)
                .font(.system(size: 12 * fontScale, weight: .semibold))
                .foregroundColor(textColor)
            context.draw(
                context.resolve(title),
                at: CGPoint(x: rect.midX, y: rect.minY + m.headerHeight / 2),
                anchor: .center
            )

            guard !entity.attributes.isEmpty else { continue }

            var headerDiv = Path()
            headerDiv.move(to: CGPoint(x: rect.minX, y: rect.minY + m.headerHeight))
            headerDiv.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + m.headerHeight))
            context.stroke(headerDiv, with: .color(dividerColor), lineWidth: 1)

            var rowY = rect.minY + m.headerHeight + 4
            for (idx, attr) in entity.attributes.enumerated() {
                if idx % 2 == 1 {
                    let stripe = CGRect(x: rect.minX + 1, y: rowY, width: rect.width - 2, height: m.rowHeight)
                    context.fill(Path(stripe), with: .color(Color(nsColor: .separatorColor).opacity(0.12)))
                }

                let midY = rowY + m.rowHeight / 2
                let typeText = Text(verbatim: attr.type)
                    .font(.system(size: 10.5 * fontScale, design: .monospaced))
                    .foregroundColor(typeColor)
                let resolvedType = context.resolve(typeText)
                let typeSize = resolvedType.measure(in: CGSize(width: 120, height: m.rowHeight))
                context.draw(resolvedType, at: CGPoint(x: rect.minX + 10, y: midY), anchor: .leading)

                let nameText = Text(verbatim: attr.name)
                    .font(.system(size: 11 * fontScale, weight: attr.keys.contains("PK") ? .semibold : .regular))
                    .foregroundColor(textColor)
                context.draw(
                    context.resolve(nameText),
                    at: CGPoint(x: rect.minX + 16 + typeSize.width, y: midY),
                    anchor: .leading
                )

                if !attr.keys.isEmpty {
                    var badgeRight = rect.maxX - 8
                    for key in attr.keys.reversed() {
                        let badgeText = Text(verbatim: key)
                            .font(.system(size: 9.5 * fontScale, weight: .bold, design: .monospaced))
                            .foregroundColor(key == "PK" ? Color.accentColor : Color(nsColor: .secondaryLabelColor))
                        let resolvedBadge = context.resolve(badgeText)
                        let badgeSize = resolvedBadge.measure(in: CGSize(width: 50, height: m.rowHeight))
                        let pillWidth = badgeSize.width + 8
                        let pillHeight = min(m.rowHeight - 4, badgeSize.height + 3)
                        let pillRect = CGRect(
                            x: badgeRight - pillWidth,
                            y: midY - pillHeight / 2,
                            width: pillWidth,
                            height: pillHeight
                        )
                        let pillFill = key == "PK"
                            ? Color.accentColor.opacity(isDark ? 0.24 : 0.14)
                            : Color(nsColor: .separatorColor).opacity(0.28)
                        context.fill(Path(roundedRect: pillRect, cornerRadius: 3), with: .color(pillFill))
                        context.draw(resolvedBadge, at: CGPoint(x: pillRect.midX, y: pillRect.midY), anchor: .center)
                        badgeRight -= pillWidth + 4
                    }
                }

                rowY += m.rowHeight
            }
        }
    }
}

// MARK: - Fallback Code View

private struct MermaidFallbackCodeView: View {
    let source: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(verbatim: source)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(Color(nsColor: .labelColor))
                .padding(12)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
