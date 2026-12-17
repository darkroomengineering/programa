import Foundation
import MCP

/// A single entry in the MCP tool catalog: one Programa control-socket method exposed as one
/// MCP tool, with a JSON Schema for its inputs and a closure that turns MCP `tools/call`
/// arguments into the socket `params` dictionary `MCPSocketBridge.send` expects.
///
/// The socket tool table drives both `ListTools` and `CallTool`.
struct ProgramaTool {
    /// The MCP tool name, e.g. `surface_read_text` or `focus_window`. Never contains a `.`.
    let name: String
    /// The Programa v2 socket method this tool calls, e.g. `surface.read_text`.
    let socketMethod: String
    /// Shown to MCP clients in `tools/list`. Focus-stealing tools (see `FocusTools.swift`)
    /// must contain the literal substring "may raise/activate the Programa window".
    let description: String
    /// JSON Schema (as an MCP SDK `Value`) describing this tool's input object.
    let inputSchema: Value
    /// Converts `tools/call` arguments into the socket `params` dictionary. Defaults to a
    /// structural `Value` -> `Any` conversion that drops explicit JSON `null`s (treating them
    /// the same as an omitted key, matching every v2 handler's optional-param convention).
    /// Overridden only where a tool must never forward a particular argument to the socket
    /// even if a caller supplies one -- see `worktree_create` in `WorktreeTools.swift`.
    let makeParams: ([String: Value]) -> [String: Any]

    init(
        name: String,
        socketMethod: String,
        description: String,
        inputSchema: Value,
        makeParams: (([String: Value]) -> [String: Any])? = nil
    ) {
        self.name = name
        self.socketMethod = socketMethod
        self.description = description
        self.inputSchema = inputSchema
        self.makeParams = makeParams ?? ProgramaTool.defaultMakeParams
        precondition(!name.contains("."), "ProgramaTool name must not contain '.': \(name)")
    }

    private static func defaultMakeParams(_ arguments: [String: Value]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in arguments {
            if case .null = value { continue }
            result[key] = ToolCatalog.valueToAny(value)
        }
        return result
    }
}

/// JSON Schema building blocks shared by every `*Tools.swift` file. Kept minimal on purpose --
/// only the shapes this catalog's tools actually need; add a builder here when a handler
/// needs something richer.
enum ProgramaToolSchema {
    static func string(_ description: String) -> Value {
        ["type": "string", "description": .string(description)]
    }

    static func stringEnum(_ description: String, _ values: [String]) -> Value {
        ["type": "string", "description": .string(description), "enum": .array(values.map { Value.string($0) })]
    }

    static func boolean(_ description: String) -> Value {
        ["type": "boolean", "description": .string(description)]
    }

    static func integer(_ description: String) -> Value {
        ["type": "integer", "description": .string(description)]
    }

    static func number(_ description: String) -> Value {
        ["type": "number", "description": .string(description)]
    }

    static func integerArray(_ description: String) -> Value {
        ["type": "array", "items": ["type": "integer"], "description": .string(description)]
    }

    static func stringMap(_ description: String) -> Value {
        ["type": "object", "additionalProperties": ["type": "string"], "description": .string(description)]
    }

    /// Builds an `object` JSON Schema from a property table. `required` lists the property
    /// names that must be present -- everything else is optional.
    static func object(properties: [String: Value], required: [String] = []) -> Value {
        var dict: [String: Value] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty {
            dict["required"] = .array(required.map { Value.string($0) })
        }
        return .object(dict)
    }

    /// For tools that take no arguments at all.
    static let empty: Value = ["type": "object", "properties": [:]]

    // MARK: - Shared context-routing properties
    //
    // Most v2 handlers resolve their target `TabManager`/`Workspace` via
    // `v2ResolveTabManager(params:)`/`v2ResolveWorkspace(params:tabManager:)`
    // (`Sources/TerminalController.swift`), which fall back through `window_id` ->
    // `workspace_id` -> `surface_id`/`tab_id` -> the app's currently active window/workspace.
    // These three property definitions are reused verbatim across tools that support that same
    // fallback chain, so the wording (and therefore the model's understanding of it) stays
    // consistent tool to tool.

    static let windowIdProperty = string(
        "Optional window UUID or short ref (e.g. window:1) to route this call to. If omitted, falls back to the workspace's/surface's owning window, then the active window."
    )

    static let workspaceIdProperty = string(
        "Optional workspace UUID or short ref (e.g. workspace:2) to route this call to. If omitted, falls back to the surface's owning workspace, then the active window's selected workspace."
    )

    /// Used only where `surface_id` is a routing fallback (not the tool's primary target).
    static let surfaceRoutingIdProperty = string(
        "Optional surface UUID or short ref (e.g. surface:3) used only to resolve which window/workspace to route this call to, when window_id/workspace_id are omitted."
    )
}

/// Converts an MCP SDK `Value` into the `Any` shape `MCPSocketBridge.send(method:params:)`
/// expects (a plain `[String: Any]` built the same way `JSONSerialization` would decode it).
/// This is the inverse of `jsonObjectToValue` below.
enum ToolCatalog {
    static func valueToAny(_ value: Value) -> Any {
        switch value {
        case .null:
            return NSNull()
        case .bool(let boolValue):
            return boolValue
        case .int(let intValue):
            return intValue
        case .double(let doubleValue):
            return doubleValue
        case .string(let stringValue):
            return stringValue
        case .data(let mimeType, let data):
            // The SDK decodes any `data:` URL string argument (e.g. a resource URL) as `.data`,
            // so re-encode it as a data URL; bare base64 would drop the scheme and MIME type.
            return data.dataURLEncoded(mimeType: mimeType)
        case .array(let array):
            return array.map { valueToAny($0) }
        case .object(let object):
            return object.mapValues { valueToAny($0) }
        }
    }

    /// Converts a `[String: Any]` decoded via `JSONSerialization` (the shape
    /// `MCPSocketBridge.send` returns) into the MCP SDK's `Value` type, by round-tripping
    /// through JSON. `Value` already decodes any JSON document, so this avoids a
    /// hand-written case-by-case `Any` -> `Value` mapping.
    static func jsonObjectToValue(_ object: [String: Any]) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        return try JSONDecoder().decode(Value.self, from: data)
    }

    /// The ordered catalog of socket-backed tools.
    ///
    /// Deliberately excludes (so a future reader doesn't mistake these for oversights):
    /// - `debug.*`: DEBUG-build-only test-harness hooks that can simulate keystrokes and
    ///   activate the app.
    /// - `auth.login`, `settings.open`, `feedback.open`, `feedback.submit`, `markdown.open`:
    ///   app chrome, not terminal control.
    /// - `app.*`: app-wide test-harness side effects.
    /// - `agent.detection.*`: deferred for MVP scope only (not a risk exclusion).
    /// - `surface.drag_to_split`: UI gesture simulation.
    static let all: [ProgramaTool] =
        SystemTools.tools
        + WindowTools.tools
        + WorkspaceTools.tools
        + WorktreeTools.tools
        + LayoutTools.tools
        + SnapshotTools.tools
        + SurfaceTools.tools
        + PaneTools.tools
        + NotificationTools.tools
        + ReviewTools.tools
        + UltronReceiptTools.tools
        + [
            ProgramaTool(
                name: "asset_open",
                socketMethod: V2MethodNames.assetOpen,
                description: "Open an image (.png, .jpg, .jpeg, .heic, .heif, .gif, .webp, .avif, .jxl, .tiff, .tif, .bmp, .ico, .svg) or a 3D model (.glb, .gltf, .stl, .obj, .3mf, .usdz) in a live-reloading native preview panel: images with zoom and pixel dimensions, models in the Metal viewer with mm dimensions.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Absolute path to the image or 3D model file.")
                        ]),
                        "direction": .object([
                            "type": .string("string"),
                            "description": .string("Split direction relative to the current surface: left, right, up, or down (default: right).")
                        ]),
                        "workspace_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional workspace ID or ref (workspace:N).")
                        ]),
                        "surface_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional source surface ID or ref (surface:N) to split from.")
                        ])
                    ]),
                    "required": .array([.string("path")])
                ])
            ),
            ProgramaTool(
                name: "model_open",
                socketMethod: V2MethodNames.modelOpen,
                description: "Open a 3D model (.glb, .gltf, .stl, .obj, .3mf, .usdz) in a live-reloading native Metal viewer panel with mm bounding-box dimensions and print review controls.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object([
                            "type": .string("string"),
                            "description": .string("Absolute path to the 3D model file (.glb, .gltf, .stl, .obj, .3mf, or .usdz).")
                        ]),
                        "direction": .object([
                            "type": .string("string"),
                            "description": .string("Split direction relative to the current surface: left, right, up, or down (default: right).")
                        ]),
                        "workspace_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional workspace ID or ref (workspace:N).")
                        ]),
                        "surface_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional source surface ID or ref (surface:N) to split from.")
                        ])
                    ]),
                    "required": .array([.string("path")])
                ])
            )
        ]
        + FocusTools.tools

    static func register(on server: Server, tier: MCPCapabilityTier = .full) async {
        let allByName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        let allowedTools = all.filter { tier.allows(toolName: $0.name, socketMethod: $0.socketMethod) }
        let allowedByName = Dictionary(uniqueKeysWithValues: allowedTools.map { ($0.name, $0) })
        let allowedSocketMethodsByToolName = allowedByName.mapValues(\.socketMethod)

        let docsSearchName = DocsSearchTool.definition.name
        let docsSearchAllowed = tier.allows(toolName: docsSearchName, socketMethod: nil)
        let skillsSearchName = SkillsSearchTool.definition.name
        let skillsSearchAllowed = tier.allows(toolName: skillsSearchName, socketMethod: nil)
        let memoryRecallName = MemoryRecallTool.definition.name
        let memoryRecallAllowed = tier.allows(toolName: memoryRecallName, socketMethod: nil)
        let memoryAppendName = MemoryAppendTool.definition.name
        let memoryAppendAllowed = tier.allows(toolName: memoryAppendName, socketMethod: nil)
        var localTools: [Tool] = []
        if docsSearchAllowed { localTools.append(DocsSearchTool.definition) }
        if skillsSearchAllowed { localTools.append(SkillsSearchTool.definition) }
        if memoryRecallAllowed { localTools.append(MemoryRecallTool.definition) }
        if memoryAppendAllowed { localTools.append(MemoryAppendTool.definition) }
        let mcpTools = allowedTools.map { tool in
            Tool(name: tool.name, description: tool.description, inputSchema: tool.inputSchema)
        } + localTools

        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: mcpTools)
        }

        await server.withMethodHandler(CallTool.self) { params in
            let arguments = params.arguments ?? [:]
            if params.name == docsSearchName {
                guard docsSearchAllowed else {
                    let required = MCPCapabilityTier.minimumTier(forToolName: docsSearchName, socketMethod: nil)
                    return Self.tierDeniedResult(toolName: docsSearchName, requiredTier: required, currentTier: tier)
                }
                do {
                    return Self.successResult(try DocsSearchTool.search(arguments, socketMethodsByToolName: allowedSocketMethodsByToolName))
                } catch MCPError.invalidParams(let detail) {
                    let message = detail ?? MCPError.invalidParams(nil).localizedDescription
                    return CallTool.Result(
                        content: [.text(text: message, annotations: nil, _meta: nil)],
                        structuredContent: .object(["code": .string("invalid_params"), "message": .string(message)]),
                        isError: true
                    )
                }
            }
            if params.name == skillsSearchName {
                guard skillsSearchAllowed else {
                    let required = MCPCapabilityTier.minimumTier(forToolName: skillsSearchName, socketMethod: nil)
                    return Self.tierDeniedResult(toolName: skillsSearchName, requiredTier: required, currentTier: tier)
                }
                do {
                    return Self.successResult(try SkillsSearchTool.search(arguments))
                } catch MCPError.invalidParams(let detail) {
                    let message = detail ?? MCPError.invalidParams(nil).localizedDescription
                    return CallTool.Result(
                        content: [.text(text: message, annotations: nil, _meta: nil)],
                        structuredContent: .object(["code": .string("invalid_params"), "message": .string(message)]),
                        isError: true
                    )
                }
            }
            if params.name == memoryRecallName {
                guard memoryRecallAllowed else {
                    let required = MCPCapabilityTier.minimumTier(forToolName: memoryRecallName, socketMethod: nil)
                    return Self.tierDeniedResult(toolName: memoryRecallName, requiredTier: required, currentTier: tier)
                }
                do {
                    return Self.successResult(try MemoryRecallTool.search(arguments))
                } catch MCPError.invalidParams(let detail) {
                    let message = detail ?? MCPError.invalidParams(nil).localizedDescription
                    return CallTool.Result(
                        content: [.text(text: message, annotations: nil, _meta: nil)],
                        structuredContent: .object(["code": .string("invalid_params"), "message": .string(message)]),
                        isError: true
                    )
                }
            }
            if params.name == memoryAppendName {
                guard memoryAppendAllowed else {
                    let required = MCPCapabilityTier.minimumTier(forToolName: memoryAppendName, socketMethod: nil)
                    return Self.tierDeniedResult(toolName: memoryAppendName, requiredTier: required, currentTier: tier)
                }
                do {
                    return Self.successResult(try MemoryAppendTool.append(arguments))
                } catch MCPError.invalidParams(let detail) {
                    let message = detail ?? MCPError.invalidParams(nil).localizedDescription
                    return CallTool.Result(
                        content: [.text(text: message, annotations: nil, _meta: nil)],
                        structuredContent: .object(["code": .string("invalid_params"), "message": .string(message)]),
                        isError: true
                    )
                } catch {
                    let message = error.localizedDescription
                    return CallTool.Result(
                        content: [.text(text: message, annotations: nil, _meta: nil)],
                        structuredContent: .object(["code": .string("memory_append_failed"), "message": .string(message)]),
                        isError: true
                    )
                }
            }

            guard let tool = allowedByName[params.name] else {
                if let disallowed = allByName[params.name] {
                    let required = MCPCapabilityTier.minimumTier(
                        forToolName: disallowed.name,
                        socketMethod: disallowed.socketMethod
                    )
                    return Self.tierDeniedResult(toolName: disallowed.name, requiredTier: required, currentTier: tier)
                }
                return CallTool.Result(
                    content: [.text(text: "Unknown tool: \(params.name)", annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            let socketParams = tool.makeParams(arguments)
            let bridge = MCPSocketBridge()
            do {
                let result = try await bridge.sendAsync(method: tool.socketMethod, params: socketParams)
                return Self.successResult(result)
            } catch {
                return MCPErrorMapping.toolResult(for: error)
            }
        }
    }

    private static func tierDeniedResult(
        toolName: String,
        requiredTier: MCPCapabilityTier,
        currentTier: MCPCapabilityTier
    ) -> CallTool.Result {
        let message = "Tool '\(toolName)' requires MCP capability tier '\(requiredTier.rawValue)' (current tier: '\(currentTier.rawValue)')."
        return CallTool.Result(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            structuredContent: .object([
                "code": .string("capability_tier_denied"),
                "message": .string(message),
                "tool": .string(toolName),
                "required_tier": .string(requiredTier.rawValue),
                "current_tier": .string(currentTier.rawValue),
            ]),
            isError: true
        )
    }

    /// Builds a `CallTool.Result` for a successful call: a compact JSON text
    /// summary (so a plain-text MCP client can still read it) plus `structuredContent` with
    /// the full decoded result, mirroring `programa-mcp.swift`'s `handleSystemPing`.
    private static func successResult(_ result: [String: Any]) -> CallTool.Result {
        let structured = try? jsonObjectToValue(result)
        let text: String
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
           let encoded = String(data: data, encoding: .utf8) {
            text = encoded
        } else {
            text = "{}"
        }
        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            structuredContent: structured,
            isError: false
        )
    }
}
