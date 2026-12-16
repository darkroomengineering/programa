import Foundation
import SceneKit
import simd

// MARK: - GLTFSceneBuilder

/// Builds a SceneKit scene from a glTF 2.0 / GLB file: triangle, strip and fan primitives with
/// normals, vertex colors and two UV sets, PBR materials, and the node hierarchy of the default scene.
enum GLTFSceneBuilder {
    static func load(data: Data, fileURL: URL, isBinary: Bool) throws -> LoadedModelScene {
        let document = try GLTFDocument.parse(data: data, fileURL: fileURL, isBinary: isBinary)
        let assembler = GLTFSceneAssembler(document: document)
        let content = try assembler.assemble()

        let dims = content.bounds.size
        let format = isBinary ? ModelFileFormat.glb : ModelFileFormat.gltf
        return try ModelMeshLoader.finalizeCenteredScene(
            contentNode: content.node,
            sceneBounds: content.bounds,
            format: format.rawValue,
            sizeX: Double(dims.x),
            sizeY: Double(dims.y),
            sizeZ: Double(dims.z),
            unit: "m",
            triangles: content.triangles,
            volumeCm3: nil,
            fileSizeBytes: Int64(data.count),
            warnings: content.warnings.map(\.message)
        )
    }
}

// MARK: - GLTFSceneAssembler

private final class GLTFSceneAssembler {
    typealias Bounds3 = ModelMeshLoader.Bounds3

    struct Content {
        let node: SCNNode
        let bounds: Bounds3
        let triangles: Int
        let warnings: [GLTFLoadWarning]
    }

    private struct ParsedMesh {
        let geometries: [SCNGeometry]
        let bounds: Bounds3
        let triangles: Int
        /// Vertices and indices one placement of this mesh draws, charged per instance.
        let vertices: Int
        let indices: Int
    }

    private struct ParsedPrimitive {
        let geometry: SCNGeometry
        let bounds: Bounds3
        let triangles: Int
        let vertices: Int
        let indices: Int
    }

    private enum PrimitiveMode {
        case triangles
        case triangleStrip
        case triangleFan
        case pointsOrLines

        init(rawValue: Int) {
            switch rawValue {
            case 4: self = .triangles
            case 5: self = .triangleStrip
            case 6: self = .triangleFan
            default: self = .pointsOrLines
            }
        }
    }

    private let document: GLTFDocument
    private let materials: GLTFMaterialBuilder
    private let rawMeshes: [[String: Any]]
    private let rawNodes: [[String: Any]]
    private var budget = GLTFGeometryBudget()
    private var instances = GLTFInstanceBudget()
    private var meshCache: [Int: ParsedMesh] = [:]
    private var visitedNodes = Set<Int>()
    private var skippedPrimitives = 0
    private var worldBounds = Bounds3()
    private var totalTriangles = 0

    init(document: GLTFDocument) {
        self.document = document
        materials = GLTFMaterialBuilder(document: document)
        rawMeshes = GLTFJSON.objects(document.json["meshes"])
        rawNodes = GLTFJSON.objects(document.json["nodes"])
    }

    func assemble() throws -> Content {
        let container = SCNNode()

        if rawNodes.isEmpty {
            for meshIndex in rawMeshes.indices {
                try place(mesh(at: meshIndex), in: container, worldTransform: matrix_identity_float4x4)
            }
        } else {
            for index in rootNodeIndices() {
                if let node = try buildNode(index, parentTransform: matrix_identity_float4x4, depth: 0) {
                    container.addChildNode(node)
                }
            }
        }

        if totalTriangles == 0 {
            throw skippedPrimitives > 0
                ? ModelMeshLoaderError.onlyUnsupportedPrimitives
                : ModelMeshLoaderError.emptyModel
        }
        // Finite but extreme coordinates can still overflow the extent or the framing radius.
        let size = worldBounds.size
        guard size.x.isFinite, size.y.isFinite, size.z.isFinite, simd_length(size * 0.5).isFinite else {
            throw ModelMeshLoaderError.nonFiniteGeometry
        }
        if skippedPrimitives > 0 {
            materials.note(.unsupportedPrimitivesSkipped(skippedPrimitives))
        }
        return Content(node: container, bounds: worldBounds, triangles: totalTriangles, warnings: materials.warnings)
    }

    // MARK: Nodes

    /// Roots of the default scene (`scene`, else the first). A declared scene with no nodes is empty;
    /// roots are inferred from parentless nodes only when the document declares no scenes at all.
    private func rootNodeIndices() -> [Int] {
        let scenes = GLTFJSON.objects(document.json["scenes"])
        if !scenes.isEmpty {
            let requested = GLTFJSON.index(document.json["scene"]) ?? 0
            let scene = requested < scenes.count ? scenes[requested] : scenes[0]
            return (scene["nodes"] as? [Any])?.compactMap(GLTFJSON.index) ?? []
        }
        var children = Set<Int>()
        for node in rawNodes {
            for child in (node["children"] as? [Any])?.compactMap(GLTFJSON.index) ?? [] {
                children.insert(child)
            }
        }
        return rawNodes.indices.filter { !children.contains($0) }
    }

    /// glTF nodes form strict trees, so each node is instantiated once; this also stops cycles and
    /// shared-child graphs from multiplying work.
    private func buildNode(_ index: Int, parentTransform: simd_float4x4, depth: Int) throws -> SCNNode? {
        guard index >= 0, index < rawNodes.count, depth < GLTFLimits.maxNodeDepth,
              visitedNodes.insert(index).inserted else {
            return nil
        }
        let dict = rawNodes[index]
        let local = Self.localTransform(dict)
        let world = simd_mul(parentTransform, local)

        let node = SCNNode()
        node.simdTransform = local

        if let meshIndex = GLTFJSON.index(dict["mesh"]), meshIndex < rawMeshes.count {
            try place(mesh(at: meshIndex), in: node, worldTransform: world)
        }

        for child in (dict["children"] as? [Any])?.compactMap(GLTFJSON.index) ?? [] {
            if let childNode = try buildNode(child, parentTransform: world, depth: depth + 1) {
                node.addChildNode(childNode)
            }
        }
        return node
    }

    private static func localTransform(_ dict: [String: Any]) -> simd_float4x4 {
        if let m = GLTFJSON.doubles(dict["matrix"], count: 16)?.map(Float.init) {
            return simd_float4x4(columns: (
                SIMD4<Float>(m[0], m[1], m[2], m[3]),
                SIMD4<Float>(m[4], m[5], m[6], m[7]),
                SIMD4<Float>(m[8], m[9], m[10], m[11]),
                SIMD4<Float>(m[12], m[13], m[14], m[15])
            ))
        }

        var translation = matrix_identity_float4x4
        if let t = GLTFJSON.doubles(dict["translation"], count: 3)?.map(Float.init) {
            translation.columns.3 = SIMD4<Float>(t[0], t[1], t[2], 1)
        }

        var rotation = matrix_identity_float4x4
        if let r = GLTFJSON.doubles(dict["rotation"], count: 4)?.map(Float.init) {
            let quaternion = simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])
            if quaternion.length > 1e-6 {
                rotation = simd_float4x4(quaternion.normalized)
            }
        }

        var scale = matrix_identity_float4x4
        if let s = GLTFJSON.doubles(dict["scale"], count: 3)?.map(Float.init) {
            scale.columns.0.x = s[0]
            scale.columns.1.y = s[1]
            scale.columns.2.z = s[2]
        }

        return simd_mul(translation, simd_mul(rotation, scale))
    }

    /// Adds one placement of `mesh` under `parent`, charging its draws to the instance budget.
    private func place(_ mesh: ParsedMesh, in parent: SCNNode, worldTransform: simd_float4x4) throws {
        guard !mesh.geometries.isEmpty else { return }
        try instances.place(primitives: mesh.geometries.count, vertices: mesh.vertices, indices: mesh.indices)
        try expandWorldBounds(mesh.bounds, by: worldTransform)
        for geometry in mesh.geometries {
            parent.addChildNode(SCNNode(geometry: geometry))
        }
        totalTriangles += mesh.triangles
    }

    /// Rejects transforms that turn finite mesh bounds into infinite or NaN world coordinates.
    private func expandWorldBounds(_ local: Bounds3, by transform: simd_float4x4) throws {
        guard !local.isEmpty else { return }
        for x in [local.min.x, local.max.x] {
            for y in [local.min.y, local.max.y] {
                for z in [local.min.z, local.max.z] {
                    let p = simd_mul(transform, SIMD4<Float>(x, y, z, 1))
                    guard p.x.isFinite, p.y.isFinite, p.z.isFinite else {
                        throw ModelMeshLoaderError.nonFiniteGeometry
                    }
                    worldBounds.expand(SIMD3<Float>(p.x, p.y, p.z))
                }
            }
        }
    }

    // MARK: Meshes

    private func mesh(at index: Int) throws -> ParsedMesh {
        if let cached = meshCache[index] {
            return cached
        }
        var geometries: [SCNGeometry] = []
        var bounds = Bounds3()
        var triangles = 0
        var vertices = 0
        var indices = 0
        for primitive in GLTFJSON.objects(rawMeshes[index]["primitives"]) {
            guard let parsed = try buildPrimitive(primitive) else { continue }
            geometries.append(parsed.geometry)
            if !parsed.bounds.isEmpty {
                bounds.expand(parsed.bounds.min)
                bounds.expand(parsed.bounds.max)
            }
            triangles += parsed.triangles
            vertices += parsed.vertices
            indices += parsed.indices
        }
        let mesh = ParsedMesh(
            geometries: geometries,
            bounds: bounds,
            triangles: triangles,
            vertices: vertices,
            indices: indices
        )
        meshCache[index] = mesh
        return mesh
    }

    private func buildPrimitive(_ primitive: [String: Any]) throws -> ParsedPrimitive? {
        let mode = PrimitiveMode(rawValue: GLTFJSON.index(primitive["mode"]) ?? 4)
        guard mode != .pointsOrLines else {
            skippedPrimitives += 1
            return nil
        }
        guard let attributes = GLTFJSON.object(primitive["attributes"]),
              let positionIndex = GLTFJSON.index(attributes["POSITION"]) else {
            return nil
        }

        let positionAccessor = try document.accessor(positionIndex)
        if positionAccessor.bufferView == nil, positionAccessor.sparse == nil,
           GLTFJSON.object(primitive["extensions"])?["KHR_draco_mesh_compression"] != nil {
            // Draco-only data with no uncompressed fallback, even though the file did not mark it required.
            throw ModelMeshLoaderError.unsupportedRequiredExtension("KHR_draco_mesh_compression")
        }
        let vertexCount = positionAccessor.count
        guard vertexCount > 0 else { return nil }
        let indicesIndex = GLTFJSON.index(primitive["indices"])
        let sourceIndexCount = try indicesIndex.map { try document.accessor($0).count } ?? vertexCount
        // Charge the triangle list this primitive keeps: strips and fans expand to up to 3x their
        // source indices.
        try budget.reserve(
            vertices: vertexCount,
            indices: Self.triangleListLength(sourceIndexCount: sourceIndexCount, mode: mode)
        )

        var positions = try document.readFloats(positionIndex, allowed: [.vec3])
        let sourceIndices = try indicesIndex.map { try document.readIndices($0) } ?? Array(0..<UInt32(vertexCount))
        var triangles = Self.triangulate(sourceIndices, mode: mode, vertexCount: vertexCount)
        guard triangles.count >= 3 else { return nil }

        let materialIndex = GLTFJSON.index(primitive["material"])
        var normals = try optionalAttribute(attributes["NORMAL"], allowed: [.vec3], vertexCount: vertexCount)
        var colors = try optionalAttribute(attributes["COLOR_0"], allowed: [.vec3, .vec4], vertexCount: vertexCount)
        // COLOR_0 alpha feeds MASK cutoffs and BLEND transparency; opaque materials ignore it.
        if let rgba = colors, rgba.components == 4, materials.alphaMode(ofMaterial: materialIndex) == .opaque {
            colors = Self.dropAlpha(rgba)
        }
        var texcoords: [GLTFFloatAttribute] = []
        for set in 0..<2 {
            guard let uv = try optionalAttribute(attributes["TEXCOORD_\(set)"], allowed: [.vec2], vertexCount: vertexCount) else {
                break
            }
            texcoords.append(uv)
        }

        if normals == nil {
            // No normals: unweld so every triangle gets a crisp flat normal, as the spec asks.
            try budget.reserve(vertices: triangles.count, indices: 0)
            positions = Self.gather(positions, triangles)
            colors = colors.map { Self.gather($0, triangles) }
            texcoords = texcoords.map { Self.gather($0, triangles) }
            normals = Self.flatNormals(positions)
            triangles = Array(0..<UInt32(triangles.count))
        }

        var bounds = Bounds3()
        let allFinite = positions.values.withUnsafeBufferPointer { values -> Bool in
            for i in 0..<positions.count {
                let p = SIMD3<Float>(values[i * 3], values[i * 3 + 1], values[i * 3 + 2])
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return false }
                bounds.expand(p)
            }
            return true
        }
        guard allFinite else {
            throw ModelMeshLoaderError.nonFiniteGeometry
        }

        var sources = [Self.source(positions, semantic: .vertex)]
        if let normals {
            sources.append(Self.source(normals, semantic: .normal))
        }
        if let colors {
            sources.append(Self.source(colors, semantic: .color))
        }
        for uv in texcoords {
            sources.append(Self.source(uv, semantic: .texcoord))
        }

        let geometry = SCNGeometry(sources: sources, elements: [Self.element(triangles, vertexCount: positions.count)])
        geometry.materials = [materials.material(at: materialIndex)]
        return ParsedPrimitive(
            geometry: geometry,
            bounds: bounds,
            triangles: triangles.count / 3,
            vertices: positions.count,
            indices: triangles.count
        )
    }

    /// Reads an optional per-vertex attribute; one whose count disagrees with POSITION is ignored.
    private func optionalAttribute(_ value: Any?, allowed: Set<GLTFElementType>, vertexCount: Int) throws -> GLTFFloatAttribute? {
        guard let index = GLTFJSON.index(value), try document.accessor(index).count == vertexCount else {
            return nil
        }
        return try document.readFloats(index, allowed: allowed)
    }

    // MARK: Geometry helpers

    /// Upper bound on the triangle-list length `triangulate` produces for `sourceIndexCount` indices.
    private static func triangleListLength(sourceIndexCount: Int, mode: PrimitiveMode) -> Int {
        switch mode {
        case .triangles:
            return sourceIndexCount - sourceIndexCount % 3
        case .triangleStrip, .triangleFan:
            return sourceIndexCount >= 3 ? (sourceIndexCount - 2) * 3 : 0
        case .pointsOrLines:
            return 0
        }
    }

    /// Converts indices of any triangle mode to a triangle list, dropping triangles that reference
    /// vertices past `vertexCount` and degenerate strip/fan joins.
    private static func triangulate(_ indices: [UInt32], mode: PrimitiveMode, vertexCount: Int) -> [UInt32] {
        guard indices.count >= 3 else { return [] }
        let limit = UInt32(clamping: vertexCount)
        var out: [UInt32] = []
        out.reserveCapacity(mode == .triangles ? indices.count - indices.count % 3 : (indices.count - 2) * 3)

        func append(_ a: UInt32, _ b: UInt32, _ c: UInt32, skipDegenerate: Bool) {
            guard a < limit, b < limit, c < limit else { return }
            if skipDegenerate, a == b || b == c || a == c { return }
            out.append(a)
            out.append(b)
            out.append(c)
        }

        switch mode {
        case .triangles:
            for t in stride(from: 0, to: indices.count - 2, by: 3) {
                append(indices[t], indices[t + 1], indices[t + 2], skipDegenerate: false)
            }
        case .triangleStrip:
            for i in 0..<(indices.count - 2) {
                let odd = i % 2
                append(indices[i], indices[i + 1 + odd], indices[i + 2 - odd], skipDegenerate: true)
            }
        case .triangleFan:
            for i in 1..<(indices.count - 1) {
                append(indices[i], indices[i + 1], indices[0], skipDegenerate: true)
            }
        case .pointsOrLines:
            break
        }
        return out
    }

    private static func gather(_ attribute: GLTFFloatAttribute, _ indices: [UInt32]) -> GLTFFloatAttribute {
        let components = attribute.components
        var out = [Float](repeating: 0, count: indices.count * components)
        attribute.values.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for (i, index) in indices.enumerated() {
                    let from = Int(index) * components
                    let to = i * components
                    for c in 0..<components {
                        dst[to + c] = src[from + c]
                    }
                }
            }
        }
        return GLTFFloatAttribute(values: out, components: components)
    }

    private static func flatNormals(_ positions: GLTFFloatAttribute) -> GLTFFloatAttribute {
        var out = [Float](repeating: 0, count: positions.values.count)
        positions.values.withUnsafeBufferPointer { p in
            for t in 0..<(positions.count / 3) {
                let base = t * 9
                let v0 = SIMD3<Float>(p[base], p[base + 1], p[base + 2])
                let v1 = SIMD3<Float>(p[base + 3], p[base + 4], p[base + 5])
                let v2 = SIMD3<Float>(p[base + 6], p[base + 7], p[base + 8])
                let n = ModelMeshLoader.computeFlatNormal(v0, v1, v2)
                for v in 0..<3 {
                    out[base + v * 3] = n.x
                    out[base + v * 3 + 1] = n.y
                    out[base + v * 3 + 2] = n.z
                }
            }
        }
        return GLTFFloatAttribute(values: out, components: 3)
    }

    private static func dropAlpha(_ rgba: GLTFFloatAttribute) -> GLTFFloatAttribute {
        var out = [Float](repeating: 0, count: rgba.count * 3)
        for i in 0..<rgba.count {
            out[i * 3] = rgba.values[i * 4]
            out[i * 3 + 1] = rgba.values[i * 4 + 1]
            out[i * 3 + 2] = rgba.values[i * 4 + 2]
        }
        return GLTFFloatAttribute(values: out, components: 3)
    }

    private static func source(_ attribute: GLTFFloatAttribute, semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
        let data = attribute.values.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometrySource(
            data: data,
            semantic: semantic,
            vectorCount: attribute.count,
            usesFloatComponents: true,
            componentsPerVector: attribute.components,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * attribute.components
        )
    }

    /// 16-bit indices when every vertex fits, halving index memory for typical meshes.
    private static func element(_ triangles: [UInt32], vertexCount: Int) -> SCNGeometryElement {
        let data: Data
        let bytesPerIndex: Int
        if vertexCount <= Int(UInt16.max) {
            let narrow = triangles.map { UInt16(truncatingIfNeeded: $0) }
            data = narrow.withUnsafeBufferPointer { Data(buffer: $0) }
            bytesPerIndex = MemoryLayout<UInt16>.size
        } else {
            data = triangles.withUnsafeBufferPointer { Data(buffer: $0) }
            bytesPerIndex = MemoryLayout<UInt32>.size
        }
        return SCNGeometryElement(
            data: data,
            primitiveType: .triangles,
            primitiveCount: triangles.count / 3,
            bytesPerIndex: bytesPerIndex
        )
    }
}
