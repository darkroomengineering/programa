import Foundation

// MARK: - GLTFLimits

/// Ceilings for glTF/GLB loading. Every count and offset read from a file is checked against these
/// before memory is allocated, so a crafted file fails with an error instead of exhausting memory.
enum GLTFLimits {
    /// Per external file (`.bin` or image), matching the panel's 50 MB model file cap.
    static let maxExternalFileBytes = 50 * 1024 * 1024
    // SHORTCUT: one flat budget for all sidecar files of a .gltf. ceiling: 200 MB of external
    // buffers and images per model. upgrade: memory-map buffers instead of reading them when real
    // exports hit this limit.
    static let maxTotalExternalBytes = 200 * 1024 * 1024
    // SHORTCUT: fixed geometry ceilings. ceiling: 20M vertices and 60M indices per model, about
    // 1.5 GB of vertex data in the worst case. upgrade: decimate on load when large scans need more.
    static let maxVertices = 20_000_000
    static let maxIndices = 60_000_000
    /// Textures larger than this on either side are downsampled while decoding.
    static let maxTextureDimension = 4096
    // SHORTCUT: one decoded-texel budget per model. ceiling: 128M texels (512 MB RGBA); textures
    // past it render untextured with a warning. upgrade: share a GPU texture cache across panels.
    static let maxTotalTexturePixels = 128 * 1024 * 1024
    /// Node hierarchies deeper than this are cut off, keeping recursion off the stack limit.
    static let maxNodeDepth = 256
    // SHORTCUT: instancing caps. Cached meshes share geometry memory, but every node that places a
    // mesh adds one SceneKit node and one draw per primitive, and renders all its vertices again.
    // ceiling: 100k placed primitives and 60M drawn vertices / 180M drawn indices per model.
    // upgrade: merge static instances or use SCNNode cloning with flattening when large instanced
    // scenes (forests, CAD assemblies) need more.
    static let maxInstancedPrimitives = 100_000
    static let maxDrawnVertices = 60_000_000
    static let maxDrawnIndices = 180_000_000
}

// MARK: - GLTFGeometryBudget

/// Running vertex/index totals for one model, checked against `GLTFLimits` before allocation.
struct GLTFGeometryBudget {
    private(set) var vertices = 0
    private(set) var indices = 0

    mutating func reserve(vertices addedVertices: Int, indices addedIndices: Int) throws {
        let (nextVertices, vertexOverflow) = vertices.addingReportingOverflow(addedVertices)
        let (nextIndices, indexOverflow) = indices.addingReportingOverflow(addedIndices)
        guard !vertexOverflow, !indexOverflow,
              addedVertices >= 0, addedIndices >= 0,
              nextVertices <= GLTFLimits.maxVertices,
              nextIndices <= GLTFLimits.maxIndices else {
            throw ModelMeshLoaderError.geometryOverBudget
        }
        vertices = nextVertices
        indices = nextIndices
    }
}

// MARK: - GLTFInstanceBudget

/// Running totals for what the scene draws once meshes are placed by nodes, checked against the
/// instancing caps in `GLTFLimits` before each placement.
struct GLTFInstanceBudget {
    private(set) var primitives = 0
    private(set) var vertices = 0
    private(set) var indices = 0

    mutating func place(primitives addedPrimitives: Int, vertices addedVertices: Int, indices addedIndices: Int) throws {
        let (nextPrimitives, primitiveOverflow) = primitives.addingReportingOverflow(addedPrimitives)
        let (nextVertices, vertexOverflow) = vertices.addingReportingOverflow(addedVertices)
        let (nextIndices, indexOverflow) = indices.addingReportingOverflow(addedIndices)
        guard !primitiveOverflow, !vertexOverflow, !indexOverflow,
              nextPrimitives <= GLTFLimits.maxInstancedPrimitives,
              nextVertices <= GLTFLimits.maxDrawnVertices,
              nextIndices <= GLTFLimits.maxDrawnIndices else {
            throw ModelMeshLoaderError.sceneOverBudget
        }
        primitives = nextPrimitives
        vertices = nextVertices
        indices = nextIndices
    }
}

// MARK: - Accessor model

enum GLTFComponentType: Int {
    case int8 = 5120
    case uint8 = 5121
    case int16 = 5122
    case uint16 = 5123
    case uint32 = 5125
    case float32 = 5126

    var byteSize: Int {
        switch self {
        case .int8, .uint8: return 1
        case .int16, .uint16: return 2
        case .uint32, .float32: return 4
        }
    }
}

enum GLTFElementType: String {
    case scalar = "SCALAR"
    case vec2 = "VEC2"
    case vec3 = "VEC3"
    case vec4 = "VEC4"
    case mat2 = "MAT2"
    case mat3 = "MAT3"
    case mat4 = "MAT4"

    var componentCount: Int {
        switch self {
        case .scalar: return 1
        case .vec2: return 2
        case .vec3: return 3
        case .vec4, .mat2: return 4
        case .mat3: return 9
        case .mat4: return 16
        }
    }
}

struct GLTFBufferView {
    let buffer: Int
    let byteOffset: Int
    let byteLength: Int
    let byteStride: Int?
}

struct GLTFSparseAccessor {
    let count: Int
    let indicesView: Int
    let indicesOffset: Int
    let indicesType: GLTFComponentType
    let valuesView: Int
    let valuesOffset: Int
}

struct GLTFAccessor {
    /// `nil` means the accessor is all zeros (optionally overridden by `sparse`).
    let bufferView: Int?
    let byteOffset: Int
    let componentType: GLTFComponentType
    let normalized: Bool
    let count: Int
    let elementType: GLTFElementType
    let sparse: GLTFSparseAccessor?
}

/// Decoded float attribute data, flattened as `count * components` values.
struct GLTFFloatAttribute {
    let values: [Float]
    let components: Int

    var count: Int { components > 0 ? values.count / components : 0 }
}

// MARK: - GLTFMessages

enum GLTFMessages {
    static var dataOutOfBounds: String {
        String(
            localized: "model.error.gltfDataOutOfBounds",
            defaultValue: "The glTF file references data outside its buffers. It may be truncated or corrupt."
        )
    }

    static var invalidJSON: String {
        String(localized: "model.error.gltfInvalidJSON", defaultValue: "Could not parse glTF JSON.")
    }

    static var invalidGLB: String {
        String(localized: "model.error.glbInvalidHeader", defaultValue: "Unsupported or invalid GLB file.")
    }

    static var unsupportedVersion: String {
        String(localized: "model.error.gltfUnsupportedVersion", defaultValue: "Only glTF 2.0 files are supported.")
    }

    static var invalidDataURI: String {
        String(localized: "model.error.gltfInvalidDataURI", defaultValue: "Invalid embedded data URI in glTF.")
    }

    static func invalid(_ message: String) -> ModelMeshLoaderError {
        .invalidFormat(message)
    }
}

// MARK: - JSON helpers

enum GLTFJSON {
    /// A non-negative integral JSON number, or `nil`. Rejects fractions, negatives and values too
    /// large to be a real offset or count so later arithmetic starts from sane inputs.
    static func index(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double <= 9_007_199_254_740_991, double.rounded() == double else {
            return nil
        }
        return Int(double)
    }

    static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    static func doubles(_ value: Any?, count: Int) -> [Double]? {
        guard let array = value as? [Any], array.count == count else { return nil }
        let doubles = array.compactMap(double)
        return doubles.count == count ? doubles : nil
    }

    static func object(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func objects(_ value: Any?) -> [[String: Any]] {
        (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }
}

// MARK: - GLTFResourceResolver

/// Loads `data:` URIs and sibling files referenced by a glTF document. External files must stay
/// inside the model's folder (after resolving `..` and symlinks), must be regular files, and are
/// capped per file and per model.
final class GLTFResourceResolver {
    private let lexicalBase: String
    private let resolvedBase: String?
    private let baseDirectory: URL
    private var remainingBytes = GLTFLimits.maxTotalExternalBytes

    init(modelFileURL: URL) {
        baseDirectory = modelFileURL.deletingLastPathComponent().standardizedFileURL
        lexicalBase = Self.directoryPrefix(baseDirectory.path)
        resolvedBase = Self.realPath(baseDirectory.path).map(Self.directoryPrefix)
    }

    func load(uri: String) throws -> Data {
        if uri.hasPrefix("data:") {
            return try Self.decodeDataURI(uri)
        }
        return try loadExternal(uri)
    }

    static func decodeDataURI(_ uri: String) throws -> Data {
        guard let comma = uri.firstIndex(of: ",") else {
            throw GLTFMessages.invalid(GLTFMessages.invalidDataURI)
        }
        let header = uri[..<comma]
        let payload = String(uri[uri.index(after: comma)...])
        if header.hasSuffix(";base64") {
            guard let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else {
                throw GLTFMessages.invalid(GLTFMessages.invalidDataURI)
            }
            return decoded
        }
        guard let text = payload.removingPercentEncoding else {
            throw GLTFMessages.invalid(GLTFMessages.invalidDataURI)
        }
        return Data(text.utf8)
    }

    private func loadExternal(_ uri: String) throws -> Data {
        let relativePath = uri.removingPercentEncoding ?? uri
        if let scheme = URL(string: uri)?.scheme, !scheme.isEmpty {
            throw ModelMeshLoaderError.unsafeExternalResource(relativePath)
        }
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.hasPrefix("~"),
              !relativePath.contains("\0") else {
            throw ModelMeshLoaderError.unsafeExternalResource(relativePath)
        }

        // Lexical containment catches `..` escapes even when the target does not exist.
        let candidate = baseDirectory.appendingPathComponent(relativePath).standardizedFileURL.path
        guard candidate.hasPrefix(lexicalBase) else {
            throw ModelMeshLoaderError.unsafeExternalResource(relativePath)
        }
        guard let resolved = Self.realPath(candidate) else {
            throw ModelMeshLoaderError.externalResourceMissing(relativePath)
        }
        // Resolved containment catches symlinks that point outside the folder.
        guard let resolvedBase, resolved.hasPrefix(resolvedBase) else {
            throw ModelMeshLoaderError.unsafeExternalResource(relativePath)
        }

        var info = stat()
        guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ModelMeshLoaderError.externalResourceMissing(relativePath)
        }
        let limit = GLTFLimits.maxExternalFileBytes
        guard info.st_size <= Int64(limit) else {
            throw ModelMeshLoaderError.externalResourceTooLarge(relativePath)
        }
        guard info.st_size <= Int64(remainingBytes) else {
            throw ModelMeshLoaderError.externalResourcesOverBudget
        }
        guard let handle = FileHandle(forReadingAtPath: resolved) else {
            throw ModelMeshLoaderError.externalResourceMissing(relativePath)
        }
        defer { try? handle.close() }
        // Read one byte past the cap so a file that grew after `stat` is still rejected.
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data() else {
            throw ModelMeshLoaderError.externalResourceMissing(relativePath)
        }
        guard data.count <= limit else {
            throw ModelMeshLoaderError.externalResourceTooLarge(relativePath)
        }
        guard data.count <= remainingBytes else {
            throw ModelMeshLoaderError.externalResourcesOverBudget
        }
        remainingBytes -= data.count
        return data
    }

    private static func directoryPrefix(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

// MARK: - GLTFDocument

/// A parsed glTF 2.0 document: JSON root, loaded buffers, and validated buffer views and accessors.
struct GLTFDocument {
    /// Extensions this loader understands well enough to honour when a file marks them required.
    static let supportedRequiredExtensions: Set<String> = [
        "KHR_materials_unlit",
        "KHR_materials_emissive_strength",
        "KHR_texture_transform",
        "KHR_mesh_quantization",
        "EXT_texture_webp",
    ]

    let json: [String: Any]
    let buffers: [Data]
    let bufferViews: [GLTFBufferView]
    let accessors: [GLTFAccessor]
    let resolver: GLTFResourceResolver

    static func parse(data: Data, fileURL: URL, isBinary: Bool) throws -> GLTFDocument {
        let jsonData: Data
        let binChunk: Data?
        if isBinary {
            (jsonData, binChunk) = try splitGLB(data)
        } else {
            jsonData = data
            binChunk = nil
        }

        guard let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            throw GLTFMessages.invalid(GLTFMessages.invalidJSON)
        }

        if let version = GLTFJSON.object(root["asset"])?["version"] as? String,
           version.split(separator: ".").first != "2" {
            throw GLTFMessages.invalid(GLTFMessages.unsupportedVersion)
        }

        let required = (root["extensionsRequired"] as? [Any])?.compactMap { $0 as? String } ?? []
        let unsupported = required.filter { !supportedRequiredExtensions.contains($0) }
        if !unsupported.isEmpty {
            throw ModelMeshLoaderError.unsupportedRequiredExtension(unsupported.joined(separator: ", "))
        }

        let resolver = GLTFResourceResolver(modelFileURL: fileURL)
        var buffers: [Data] = []
        for (index, buffer) in GLTFJSON.objects(root["buffers"]).enumerated() {
            if let uri = buffer["uri"] as? String {
                buffers.append(try resolver.load(uri: uri))
            } else if index == 0, let binChunk {
                buffers.append(binChunk)
            } else {
                // No data (e.g. an EXT_meshopt_compression fallback buffer). Views into it fail
                // bounds validation below.
                buffers.append(Data())
            }
        }

        let bufferViews = try GLTFJSON.objects(root["bufferViews"]).map { view in
            try parseBufferView(view, buffers: buffers)
        }
        let accessors = try GLTFJSON.objects(root["accessors"]).map { accessor in
            try parseAccessor(accessor, viewCount: bufferViews.count)
        }

        return GLTFDocument(
            json: root,
            buffers: buffers,
            bufferViews: bufferViews,
            accessors: accessors,
            resolver: resolver
        )
    }

    // MARK: GLB container

    private static func splitGLB(_ data: Data) throws -> (json: Data, bin: Data?) {
        guard data.count >= 20,
              readUInt32(data, at: 0) == 0x4654_6C67, // "glTF"
              readUInt32(data, at: 4) == 2 else {
            throw GLTFMessages.invalid(GLTFMessages.invalidGLB)
        }
        let declaredLength = Int(readUInt32(data, at: 8))
        let end = min(declaredLength, data.count)

        var json: Data?
        var bin: Data?
        var offset = 12
        while offset + 8 <= end {
            let chunkLength = Int(readUInt32(data, at: offset))
            let chunkType = readUInt32(data, at: offset + 4)
            let chunkStart = offset + 8
            let (chunkEnd, overflow) = chunkStart.addingReportingOverflow(chunkLength)
            guard !overflow, chunkEnd <= end else {
                throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
            }
            let range = (data.startIndex + chunkStart)..<(data.startIndex + chunkEnd)
            if chunkType == 0x4E4F_534A, json == nil { // "JSON"
                json = data[range]
            } else if chunkType == 0x004E_4942, bin == nil { // "BIN\0"
                bin = data[range]
            }
            offset = chunkEnd
        }

        guard let json else {
            throw GLTFMessages.invalid(GLTFMessages.invalidGLB)
        }
        return (json, bin)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    // MARK: Validation

    private static func parseBufferView(_ view: [String: Any], buffers: [Data]) throws -> GLTFBufferView {
        let usesMeshopt = GLTFJSON.object(view["extensions"])?["EXT_meshopt_compression"] != nil
        guard let buffer = GLTFJSON.index(view["buffer"]),
              let byteLength = GLTFJSON.index(view["byteLength"]) else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        let byteOffset = view["byteOffset"] == nil ? 0 : GLTFJSON.index(view["byteOffset"])
        let byteStride: Int?
        if view["byteStride"] == nil {
            byteStride = nil
        } else if let stride = GLTFJSON.index(view["byteStride"]), stride >= 1, stride <= 252 {
            byteStride = stride
        } else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        guard let byteOffset, buffer < buffers.count else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        let (end, overflow) = byteOffset.addingReportingOverflow(byteLength)
        guard !overflow, end <= buffers[buffer].count else {
            if usesMeshopt {
                throw ModelMeshLoaderError.unsupportedRequiredExtension("EXT_meshopt_compression")
            }
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        return GLTFBufferView(buffer: buffer, byteOffset: byteOffset, byteLength: byteLength, byteStride: byteStride)
    }

    private static func parseAccessor(_ accessor: [String: Any], viewCount: Int) throws -> GLTFAccessor {
        guard let rawComponent = GLTFJSON.index(accessor["componentType"]),
              let componentType = GLTFComponentType(rawValue: rawComponent),
              let elementType = (accessor["type"] as? String).flatMap(GLTFElementType.init(rawValue:)),
              let count = GLTFJSON.index(accessor["count"]) else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        guard count <= GLTFLimits.maxIndices else {
            throw ModelMeshLoaderError.geometryOverBudget
        }
        let bufferView: Int?
        if accessor["bufferView"] == nil {
            bufferView = nil
        } else if let view = GLTFJSON.index(accessor["bufferView"]), view < viewCount {
            bufferView = view
        } else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        guard let byteOffset = accessor["byteOffset"] == nil ? 0 : GLTFJSON.index(accessor["byteOffset"]) else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }

        var sparse: GLTFSparseAccessor?
        if let sparseDict = GLTFJSON.object(accessor["sparse"]) {
            guard let sparseCount = GLTFJSON.index(sparseDict["count"]), sparseCount <= count,
                  let indices = GLTFJSON.object(sparseDict["indices"]),
                  let values = GLTFJSON.object(sparseDict["values"]),
                  let indicesView = GLTFJSON.index(indices["bufferView"]), indicesView < viewCount,
                  let valuesView = GLTFJSON.index(values["bufferView"]), valuesView < viewCount,
                  let rawIndexType = GLTFJSON.index(indices["componentType"]),
                  let indicesType = GLTFComponentType(rawValue: rawIndexType),
                  [GLTFComponentType.uint8, .uint16, .uint32].contains(indicesType),
                  let indicesOffset = indices["byteOffset"] == nil ? 0 : GLTFJSON.index(indices["byteOffset"]),
                  let valuesOffset = values["byteOffset"] == nil ? 0 : GLTFJSON.index(values["byteOffset"]) else {
                throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
            }
            sparse = GLTFSparseAccessor(
                count: sparseCount,
                indicesView: indicesView,
                indicesOffset: indicesOffset,
                indicesType: indicesType,
                valuesView: valuesView,
                valuesOffset: valuesOffset
            )
        }

        return GLTFAccessor(
            bufferView: bufferView,
            byteOffset: byteOffset,
            componentType: componentType,
            normalized: (accessor["normalized"] as? Bool) ?? false,
            count: count,
            elementType: elementType,
            sparse: sparse
        )
    }

    // MARK: Reading

    func accessor(_ index: Int) throws -> GLTFAccessor {
        guard index >= 0, index < accessors.count else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        return accessors[index]
    }

    /// Bytes of a buffer view, used for embedded images.
    func bufferViewBytes(_ index: Int) throws -> Data {
        guard index >= 0, index < bufferViews.count else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        let view = bufferViews[index]
        let buffer = buffers[view.buffer]
        let start = buffer.startIndex + view.byteOffset
        return buffer[start..<(start + view.byteLength)]
    }

    /// Decodes a vertex attribute into floats, applying `normalized` integer scaling, accessors
    /// without a buffer view (zeros) and sparse substitution.
    func readFloats(_ index: Int, allowed: Set<GLTFElementType>) throws -> GLTFFloatAttribute {
        let accessor = try accessor(index)
        guard allowed.contains(accessor.elementType),
              ![GLTFElementType.mat2, .mat3, .mat4].contains(accessor.elementType) else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        guard accessor.count <= GLTFLimits.maxVertices else {
            throw ModelMeshLoaderError.geometryOverBudget
        }
        let components = accessor.elementType.componentCount
        let total = accessor.count * components
        var values = [Float](repeating: 0, count: total)
        if let viewIndex = accessor.bufferView, accessor.count > 0 {
            try decodeFloats(
                into: &values,
                viewIndex: viewIndex,
                offset: accessor.byteOffset,
                count: accessor.count,
                components: components,
                componentType: accessor.componentType,
                normalized: accessor.normalized,
                honourStride: true
            )
        }

        if let sparse = accessor.sparse, sparse.count > 0 {
            let targets = try decodeIndices(
                viewIndex: sparse.indicesView,
                offset: sparse.indicesOffset,
                count: sparse.count,
                componentType: sparse.indicesType,
                honourStride: false
            )
            var replacements = [Float](repeating: 0, count: sparse.count * components)
            try decodeFloats(
                into: &replacements,
                viewIndex: sparse.valuesView,
                offset: sparse.valuesOffset,
                count: sparse.count,
                components: components,
                componentType: accessor.componentType,
                normalized: accessor.normalized,
                honourStride: false
            )
            for (k, target) in targets.enumerated() {
                let element = Int(target)
                guard element < accessor.count else {
                    throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
                }
                for c in 0..<components {
                    values[element * components + c] = replacements[k * components + c]
                }
            }
        }

        return GLTFFloatAttribute(values: values, components: components)
    }

    /// Decodes a SCALAR unsigned-integer index accessor.
    func readIndices(_ index: Int) throws -> [UInt32] {
        let accessor = try accessor(index)
        guard accessor.elementType == .scalar,
              [GLTFComponentType.uint8, .uint16, .uint32].contains(accessor.componentType) else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        var indices: [UInt32]
        if let viewIndex = accessor.bufferView, accessor.count > 0 {
            indices = try decodeIndices(
                viewIndex: viewIndex,
                offset: accessor.byteOffset,
                count: accessor.count,
                componentType: accessor.componentType,
                honourStride: false
            )
        } else {
            indices = [UInt32](repeating: 0, count: accessor.count)
        }
        if let sparse = accessor.sparse, sparse.count > 0 {
            let targets = try decodeIndices(
                viewIndex: sparse.indicesView,
                offset: sparse.indicesOffset,
                count: sparse.count,
                componentType: sparse.indicesType,
                honourStride: false
            )
            let replacements = try decodeIndices(
                viewIndex: sparse.valuesView,
                offset: sparse.valuesOffset,
                count: sparse.count,
                componentType: accessor.componentType,
                honourStride: false
            )
            for (k, target) in targets.enumerated() {
                guard Int(target) < indices.count else {
                    throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
                }
                indices[Int(target)] = replacements[k]
            }
        }
        return indices
    }

    /// Validates that `count` elements of `elementSize` bytes, `stride` apart, starting `offset`
    /// bytes into the view all lie inside it. Returns the absolute start offset in the buffer.
    private func checkedStart(view: GLTFBufferView, offset: Int, count: Int, elementSize: Int, stride: Int) throws -> Int {
        let (spanBeforeLast, overflowA) = (count - 1).multipliedReportingOverflow(by: stride)
        let (span, overflowB) = spanBeforeLast.addingReportingOverflow(elementSize)
        let (end, overflowC) = offset.addingReportingOverflow(span)
        guard count > 0, !overflowA, !overflowB, !overflowC, end <= view.byteLength else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        return view.byteOffset + offset
    }

    private func layout(viewIndex: Int, offset: Int, count: Int, elementSize: Int, honourStride: Bool) throws -> (view: GLTFBufferView, start: Int, stride: Int) {
        guard viewIndex >= 0, viewIndex < bufferViews.count else {
            throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
        }
        let view = bufferViews[viewIndex]
        let stride: Int
        if honourStride, let byteStride = view.byteStride {
            guard byteStride >= elementSize else {
                throw GLTFMessages.invalid(GLTFMessages.dataOutOfBounds)
            }
            stride = byteStride
        } else {
            stride = elementSize
        }
        let start = try checkedStart(view: view, offset: offset, count: count, elementSize: elementSize, stride: stride)
        return (view, start, stride)
    }

    private func decodeFloats(
        into out: inout [Float],
        viewIndex: Int,
        offset: Int,
        count: Int,
        components: Int,
        componentType: GLTFComponentType,
        normalized: Bool,
        honourStride: Bool
    ) throws {
        let size = componentType.byteSize
        let (view, start, stride) = try layout(
            viewIndex: viewIndex,
            offset: offset,
            count: count,
            elementSize: size * components,
            honourStride: honourStride
        )
        buffers[view.buffer].withUnsafeBytes { raw in
            out.withUnsafeMutableBufferPointer { dst in
                func decode<T: FixedWidthInteger>(_: T.Type, _ convert: (T) -> Float) {
                    for i in 0..<count {
                        let base = start + i * stride
                        for c in 0..<components {
                            let bits = T(littleEndian: raw.loadUnaligned(fromByteOffset: base + c * size, as: T.self))
                            dst[i * components + c] = convert(bits)
                        }
                    }
                }
                switch componentType {
                case .float32:
                    decode(UInt32.self) { Float(bitPattern: $0) }
                case .int8:
                    decode(Int8.self) { normalized ? max(Float($0) / 127, -1) : Float($0) }
                case .uint8:
                    decode(UInt8.self) { normalized ? Float($0) / 255 : Float($0) }
                case .int16:
                    decode(Int16.self) { normalized ? max(Float($0) / 32767, -1) : Float($0) }
                case .uint16:
                    decode(UInt16.self) { normalized ? Float($0) / 65535 : Float($0) }
                case .uint32:
                    decode(UInt32.self) { normalized ? Float(Double($0) / 4_294_967_295) : Float($0) }
                }
            }
        }
    }

    private func decodeIndices(
        viewIndex: Int,
        offset: Int,
        count: Int,
        componentType: GLTFComponentType,
        honourStride: Bool
    ) throws -> [UInt32] {
        let size = componentType.byteSize
        let (view, start, stride) = try layout(
            viewIndex: viewIndex,
            offset: offset,
            count: count,
            elementSize: size,
            honourStride: honourStride
        )
        var out = [UInt32](repeating: 0, count: count)
        buffers[view.buffer].withUnsafeBytes { raw in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<count {
                    let at = start + i * stride
                    switch componentType {
                    case .uint8:
                        dst[i] = UInt32(raw.load(fromByteOffset: at, as: UInt8.self))
                    case .uint16:
                        dst[i] = UInt32(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self)))
                    default:
                        dst[i] = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                    }
                }
            }
        }
        return out
    }
}
