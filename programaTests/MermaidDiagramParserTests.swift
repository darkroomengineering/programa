import CoreGraphics
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Named `MermaidDiagramExtendedParserTests` to avoid colliding with the existing
/// `MermaidDiagramParserTests` class in `SidebarMarkdownRendererTests.swift`.
final class MermaidDiagramExtendedParserTests: XCTestCase {
    // MARK: - Flowchart

    func testFlowchartParsesSubgraphsAndMultilineLabels() throws {
        let source = """
        flowchart TD
        subgraph api [API Layer]
            GW[Gateway<br/>Ingress] --> Auth(Auth<br />Service)
        end
        subgraph Storage
            DB[Postgres]
            Cache[Redis<br>Layer\\nPrimary]
        end
        Auth -->|token| Cache
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .flowchart(let chart) = diagram else {
            return XCTFail("Expected flowchart diagram")
        }

        XCTAssertEqual(chart.direction, .topDown)
        XCTAssertEqual(chart.subgraphs.count, 2)

        XCTAssertEqual(chart.subgraphs[0].id, "api")
        XCTAssertEqual(chart.subgraphs[0].title, "API Layer")
        XCTAssertEqual(chart.subgraphs[0].nodeIDs, ["GW", "Auth"])

        XCTAssertEqual(chart.subgraphs[1].id, "Storage")
        XCTAssertEqual(chart.subgraphs[1].title, "Storage")
        XCTAssertTrue(chart.subgraphs[1].nodeIDs.contains("Cache"))

        let gw = try XCTUnwrap(chart.nodes.first { $0.id == "GW" })
        XCTAssertEqual(gw.label, "Gateway\nIngress")

        let auth = try XCTUnwrap(chart.nodes.first { $0.id == "Auth" })
        XCTAssertEqual(auth.label, "Auth\nService")
        XCTAssertEqual(auth.shape, .rounded)

        let cache = try XCTUnwrap(chart.nodes.first { $0.id == "Cache" })
        XCTAssertEqual(cache.label, "Redis\nLayer\nPrimary")
    }

    func testFlowchartCyclicGraphTerminatesWithBoundedLayoutAndSubgraphBounds() throws {
        let source = """
        flowchart LR
        subgraph loopGroup [Retry Loop]
            A[Start] --> B[Attempt]
            B --> C[Verify]
            C --> A
        end
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .flowchart(let chart) = diagram else {
            return XCTFail("Expected flowchart diagram")
        }

        XCTAssertEqual(chart.nodes.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(chart.edges.count, 3)

        let sizes = Dictionary(uniqueKeysWithValues: chart.nodes.map { ($0.id, CGSize(width: 100, height: 38)) })
        let layout = MermaidLayeredGraphLayout.compute(
            nodeIDs: chart.nodes.map(\.id),
            nodeSizes: sizes,
            edges: chart.edges.map { MermaidLayeredGraphEdge(from: $0.from, to: $0.to) },
            direction: chart.direction,
            horizontalGap: 48,
            verticalGap: 36,
            padding: 16,
            subgraphs: chart.subgraphs
        )

        XCTAssertEqual(layout.frames.count, 3)
        XCTAssertEqual(layout.logicalLayerByID["A"], 0)
        XCTAssertEqual(layout.logicalLayerByID["B"], 1)
        XCTAssertEqual(layout.logicalLayerByID["C"], 2)
        XCTAssertGreaterThan(layout.canvasSize.width, 0)
        XCTAssertGreaterThan(layout.canvasSize.height, 0)

        let sgFrame = try XCTUnwrap(layout.subgraphFrames["loopGroup"])
        for id in ["A", "B", "C"] {
            let nodeFrame = try XCTUnwrap(layout.frames[id])
            XCTAssertTrue(sgFrame.contains(nodeFrame), "Subgraph container must enclose member node \(id)")
        }
    }

    func testBarycenterPassReducesCrossingsAcrossLayers() throws {
        // Layer 0: [A, B], Layer 1 initially [C, D], edges A -> D and B -> C cross unless reordered to [D, C].
        let nodeIDs = ["A", "B", "C", "D"]
        let sizes = Dictionary(uniqueKeysWithValues: nodeIDs.map { ($0, CGSize(width: 100, height: 38)) })
        let layout = MermaidLayeredGraphLayout.compute(
            nodeIDs: nodeIDs,
            nodeSizes: sizes,
            edges: [
                MermaidLayeredGraphEdge(from: "A", to: "D"),
                MermaidLayeredGraphEdge(from: "B", to: "C"),
            ],
            direction: .topDown,
            horizontalGap: 36,
            verticalGap: 46,
            padding: 16
        )

        let frameA = try XCTUnwrap(layout.frames["A"])
        let frameB = try XCTUnwrap(layout.frames["B"])
        let frameC = try XCTUnwrap(layout.frames["C"])
        let frameD = try XCTUnwrap(layout.frames["D"])
        XCTAssertLessThan(frameA.midX, frameB.midX)
        XCTAssertLessThan(frameD.midX, frameC.midX, "Barycenter crossing reduction should place D beneath A and C beneath B")
    }

    // MARK: - Sequence Diagram

    func testSequenceDiagramParsesParticipantsNotesBlocksAndActivations() throws {
        let source = """
        sequenceDiagram
        participant C as Client App
        participant S as API Server
        C->>+S: POST /login
        Note over C,S: TLS Handshake
        alt Valid credentials
            S-->>-C: 200 OK
        else Invalid credentials
            activate S
            Note right of S: Log failure
            S-->>C: 401 Unauthorized
            deactivate S
        end
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .sequence(let sequence) = diagram else {
            return XCTFail("Expected sequence diagram")
        }

        XCTAssertEqual(sequence.participants.map(\.id), ["C", "S"])
        XCTAssertEqual(sequence.participants.map(\.label), ["Client App", "API Server"])
        XCTAssertEqual(sequence.messages.count, 3)
        XCTAssertFalse(sequence.messages[0].isDashed)
        XCTAssertTrue(sequence.messages[1].isDashed)
        XCTAssertTrue(sequence.messages[2].isDashed)

        XCTAssertEqual(sequence.notes.count, 2)
        XCTAssertEqual(sequence.notes[0].placement, .over)
        XCTAssertEqual(sequence.notes[0].participants, ["C", "S"])
        XCTAssertEqual(sequence.notes[0].text, "TLS Handshake")
        XCTAssertEqual(sequence.notes[1].placement, .right)
        XCTAssertEqual(sequence.notes[1].participants, ["S"])
        XCTAssertEqual(sequence.notes[1].text, "Log failure")

        XCTAssertEqual(sequence.blocks.count, 1)
        let altBlock = try XCTUnwrap(sequence.blocks.first)
        XCTAssertEqual(altBlock.kind, .alt)
        XCTAssertEqual(altBlock.label, "Valid credentials")
        XCTAssertEqual(altBlock.dividers.count, 1)
        XCTAssertEqual(altBlock.dividers[0].label, "Invalid credentials")
        XCTAssertLessThanOrEqual(altBlock.startRow, altBlock.endRow)

        XCTAssertEqual(sequence.activations.count, 2)
        XCTAssertEqual(sequence.activations[0].participantID, "S")
        XCTAssertEqual(sequence.activations[0].startRow, 0)
        XCTAssertEqual(sequence.activations[0].endRow, 2)
        XCTAssertEqual(sequence.activations[1].participantID, "S")
        XCTAssertEqual(sequence.activations[1].startRow, 3)
        XCTAssertEqual(sequence.activations[1].endRow, 4)
    }

    // MARK: - State Diagram

    func testStateDiagramV2ParsesPseudoStatesAliasesDescriptionsAndTransitions() throws {
        let source = """
        stateDiagram-v2
        state "Waiting for Input" as Idle
        Idle : Ready to receive events
        [*] --> Idle
        Idle --> Running : start
        Running --> [*] : complete
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .stateDiagram(let stateDiagram) = diagram else {
            return XCTFail("Expected state diagram")
        }

        let startState = try XCTUnwrap(stateDiagram.states.first { $0.kind == .start })
        let endState = try XCTUnwrap(stateDiagram.states.first { $0.kind == .end })
        let idleState = try XCTUnwrap(stateDiagram.states.first { $0.id == "Idle" })
        let runningState = try XCTUnwrap(stateDiagram.states.first { $0.id == "Running" })

        XCTAssertEqual(idleState.label, "Waiting for Input")
        XCTAssertEqual(idleState.description, "Ready to receive events")
        XCTAssertEqual(runningState.kind, .normal)

        XCTAssertEqual(stateDiagram.transitions.count, 3)
        XCTAssertEqual(stateDiagram.transitions[0], MermaidStateTransition(from: startState.id, to: "Idle", label: nil))
        XCTAssertEqual(stateDiagram.transitions[1], MermaidStateTransition(from: "Idle", to: "Running", label: "start"))
        XCTAssertEqual(stateDiagram.transitions[2], MermaidStateTransition(from: "Running", to: endState.id, label: "complete"))
    }

    // MARK: - Class Diagram

    func testClassDiagramParsesFieldsMethodsAndRelationships() throws {
        let source = """
        classDiagram
        class Animal {
            +String name
            +int age
            +eat()
            +sleep() void
        }
        Dog : +String breed
        Dog : +bark()
        Animal <|-- Dog : inherits
        Car *-- Engine : owns
        Library o-- Book
        Service ..> Logger : logs
        Concrete ..|> Protocol
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .classDiagram(let classDiagram) = diagram else {
            return XCTFail("Expected class diagram")
        }

        let animal = try XCTUnwrap(classDiagram.classes.first { $0.id == "Animal" })
        XCTAssertEqual(animal.fields, ["+String name", "+int age"])
        XCTAssertEqual(animal.methods, ["+eat()", "+sleep() void"])

        let dog = try XCTUnwrap(classDiagram.classes.first { $0.id == "Dog" })
        XCTAssertEqual(dog.fields, ["+String breed"])
        XCTAssertEqual(dog.methods, ["+bark()"])

        XCTAssertEqual(classDiagram.relations.count, 5)
        XCTAssertEqual(classDiagram.relations[0].kind, .inheritance)
        XCTAssertEqual(classDiagram.relations[0].from, "Animal")
        XCTAssertEqual(classDiagram.relations[0].to, "Dog")
        XCTAssertEqual(classDiagram.relations[0].label, "inherits")
        XCTAssertEqual(classDiagram.relations[0].markerPlacement, .atStart)

        XCTAssertEqual(classDiagram.relations[1].kind, .composition)
        XCTAssertEqual(classDiagram.relations[1].label, "owns")

        XCTAssertEqual(classDiagram.relations[2].kind, .aggregation)

        XCTAssertEqual(classDiagram.relations[3].kind, .dependency)
        XCTAssertTrue(classDiagram.relations[3].isDashed)

        XCTAssertEqual(classDiagram.relations[4].kind, .realization)
        XCTAssertTrue(classDiagram.relations[4].isDashed)
    }

    // MARK: - ER Diagram

    func testERDiagramParsesEntityAttributesAndCardinalities() throws {
        let source = """
        erDiagram
        USER {
            uuid id PK
            string email UK "Primary contact"
            uuid org_id FK
        }
        ORDER {
            uuid id PK
            uuid user_id FK
        }
        USER ||--o{ ORDER : places
        ORDER }|..|| INVOICE : "billed by"
        PERSON |o--|| PASSPORT : holds
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .erDiagram(let erDiagram) = diagram else {
            return XCTFail("Expected ER diagram")
        }

        let user = try XCTUnwrap(erDiagram.entities.first { $0.id == "USER" })
        XCTAssertEqual(user.attributes.count, 3)
        XCTAssertEqual(user.attributes[0], MermaidERAttribute(type: "uuid", name: "id", keys: ["PK"], comment: nil))
        XCTAssertEqual(user.attributes[1], MermaidERAttribute(type: "string", name: "email", keys: ["UK"], comment: "Primary contact"))
        XCTAssertEqual(user.attributes[2], MermaidERAttribute(type: "uuid", name: "org_id", keys: ["FK"], comment: nil))

        XCTAssertEqual(erDiagram.relations.count, 3)
        XCTAssertEqual(erDiagram.relations[0].from, "USER")
        XCTAssertEqual(erDiagram.relations[0].to, "ORDER")
        XCTAssertEqual(erDiagram.relations[0].leftCardinality, .oneOnly)
        XCTAssertEqual(erDiagram.relations[0].rightCardinality, .zeroOrMore)
        XCTAssertTrue(erDiagram.relations[0].isIdentifying)
        XCTAssertEqual(erDiagram.relations[0].label, "places")

        XCTAssertEqual(erDiagram.relations[1].leftCardinality, .oneOrMore)
        XCTAssertEqual(erDiagram.relations[1].rightCardinality, .oneOnly)
        XCTAssertFalse(erDiagram.relations[1].isIdentifying)
        XCTAssertEqual(erDiagram.relations[1].label, "billed by")

        XCTAssertEqual(erDiagram.relations[2].leftCardinality, .zeroOrOne)
        XCTAssertEqual(erDiagram.relations[2].rightCardinality, .oneOnly)
    }

    // MARK: - Unsupported Syntax

    func testUnsupportedAndEmptyDiagramsReturnNil() {
        XCTAssertNil(MermaidDiagramParser.parse(""))
        XCTAssertNil(MermaidDiagramParser.parse("%% comment only"))
        XCTAssertNil(MermaidDiagramParser.parse("gantt\ntitle Roadmap"))
        XCTAssertNil(MermaidDiagramParser.parse("pie\n\"A\" : 40\n\"B\" : 60"))
        XCTAssertNil(MermaidDiagramParser.parse("flowchart TD"))
    }
}
