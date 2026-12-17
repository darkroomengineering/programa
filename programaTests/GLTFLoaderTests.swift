import CoreGraphics
import Foundation
import ImageIO
import SceneKit
import UniformTypeIdentifiers
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Feeds small glTF/GLB files, built in memory, through `ModelMeshLoader` and checks the scene
/// or error that comes out.
final class GLTFLoaderTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gltf-loader-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    // MARK: - Textures and materials

    func testTexturedTriangleProducesMaterialWithDiffuseImage() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        let uvs = bin.append(floats: [0, 0, 1, 0, 0, 1])
        let png = bin.append(bytes: try Self.makePNG(width: 2, height: 2))
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view, uvs.view, png.view],
            "accessors": [
                ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
                ["bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"],
            ],
            "images": [["bufferView": 2, "mimeType": "image/png"]],
            "textures": [["source": 0]],
            "materials": [["pbrMetallicRoughness": ["baseColorTexture": ["index": 0]]]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0, "TEXCOORD_0": 1], "material": 0]]]],
            "nodes": [["mesh": 0]],
            "scenes": [["nodes": [0]]],
            "scene": 0,
        ]

        let scene = try loadGLB(json: json, bin: bin.data)

        XCTAssertEqual(scene.metrics.triangles, 1)
        XCTAssertTrue(scene.warnings.isEmpty, "unexpected warnings: \(scene.warnings)")
        let geometry = try XCTUnwrap(Self.geometries(in: scene).first)
        XCTAssertEqual(geometry.sources(for: .texcoord).count, 1)
        let material = try XCTUnwrap(geometry.firstMaterial)
        XCTAssertEqual(material.lightingModel, .physicallyBased)
        let contents = try XCTUnwrap(material.diffuse.contents)
        XCTAssertEqual(CFGetTypeID(contents as CFTypeRef), CGImage.typeID, "diffuse should hold the decoded texture")
        XCTAssertEqual(material.diffuse.wrapS, .repeat, "glTF samplers default to REPEAT")
    }

    func testMaskMaterialInstallsAlphaCutoffAndUnlitUsesConstantLighting() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"]],
            "materials": [[
                "alphaMode": "MASK",
                "alphaCutoff": 0.25,
                "extensions": ["KHR_materials_unlit": [String: Any]()],
            ]],
            "extensionsUsed": ["KHR_materials_unlit"],
            "extensionsRequired": ["KHR_materials_unlit"],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "material": 0]]]],
        ]

        let scene = try loadGLB(json: json, bin: bin.data)

        let material = try XCTUnwrap(Self.geometries(in: scene).first?.firstMaterial)
        XCTAssertEqual(material.lightingModel, .constant)
        let modifier = try XCTUnwrap(material.shaderModifiers?[.surface])
        XCTAssertTrue(modifier.contains("0.2500"), "cutoff should reach the shader: \(modifier)")
    }

    // MARK: - Extensions

    func testRequiredDracoExtensionFailsWithNamedError() throws {
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "extensionsUsed": ["KHR_draco_mesh_compression"],
            "extensionsRequired": ["KHR_draco_mesh_compression"],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
            "accessors": [["componentType": 5126, "count": 3, "type": "VEC3"]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: Data())) { error in
            guard case ModelMeshLoaderError.unsupportedRequiredExtension(let name) = error else {
                return XCTFail("expected unsupportedRequiredExtension, got \(error)")
            }
            XCTAssertEqual(name, "KHR_draco_mesh_compression")
            XCTAssertTrue(error.localizedDescription.contains("KHR_draco_mesh_compression"))
        }
    }

    func testQuantizedTriangleStripLoadsAsTwoTriangles() throws {
        var bin = GLBBuilder()
        // Normalized int16 positions (KHR_mesh_quantization) for a unit quad as a 4-vertex strip.
        let positions = bin.append(int16s: [0, 0, 0, 32767, 0, 0, 0, 32767, 0, 32767, 32767, 0])
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "extensionsUsed": ["KHR_mesh_quantization"],
            "extensionsRequired": ["KHR_mesh_quantization"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view],
            "accessors": [[
                "bufferView": 0, "componentType": 5122, "normalized": true, "count": 4, "type": "VEC3",
            ]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "mode": 5]]]],
        ]

        let scene = try loadGLB(json: json, bin: bin.data)

        XCTAssertEqual(scene.metrics.triangles, 2)
        XCTAssertEqual(scene.metrics.sizeX, 1, accuracy: 1e-4)
        XCTAssertEqual(scene.metrics.sizeY, 1, accuracy: 1e-4)
    }

    func testSparseAccessorWithoutBufferViewSuppliesPositions() throws {
        var bin = GLBBuilder()
        let sparseIndices = bin.append(uint16s: [0, 1, 2])
        let sparseValues = bin.append(floats: [0, 0, 0, 2, 0, 0, 0, 3, 0])
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [sparseIndices.view, sparseValues.view],
            "accessors": [[
                "componentType": 5126, "count": 3, "type": "VEC3",
                "sparse": [
                    "count": 3,
                    "indices": ["bufferView": 0, "componentType": 5123],
                    "values": ["bufferView": 1],
                ],
            ]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]

        let scene = try loadGLB(json: json, bin: bin.data)

        XCTAssertEqual(scene.metrics.triangles, 1)
        XCTAssertEqual(scene.metrics.sizeX, 2, accuracy: 1e-5)
        XCTAssertEqual(scene.metrics.sizeY, 3, accuracy: 1e-5)
    }

    func testLineOnlyModelReportsUnsupportedPrimitives() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0])
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": 2, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "mode": 1]]]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.onlyUnsupportedPrimitives = error else {
                return XCTFail("expected onlyUnsupportedPrimitives, got \(error)")
            }
        }
    }

    // MARK: - Hardening

    func testParentDirectoryBufferURIIsRejected() throws {
        let modelDirectory = tempDirectory.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        try Data(count: 36).write(to: tempDirectory.appendingPathComponent("outside.bin"))

        XCTAssertThrowsError(try loadGLTF(bufferURI: "../outside.bin", in: modelDirectory)) { error in
            guard case ModelMeshLoaderError.unsafeExternalResource = error else {
                return XCTFail("expected unsafeExternalResource, got \(error)")
            }
        }
        XCTAssertThrowsError(try loadGLTF(bufferURI: "/etc/hosts", in: modelDirectory)) { error in
            guard case ModelMeshLoaderError.unsafeExternalResource = error else {
                return XCTFail("expected unsafeExternalResource for an absolute path, got \(error)")
            }
        }
    }

    func testSymlinkEscapingModelDirectoryIsRejected() throws {
        let modelDirectory = tempDirectory.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        let outside = tempDirectory.appendingPathComponent("outside.bin")
        try Data(count: 36).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: modelDirectory.appendingPathComponent("link.bin"),
            withDestinationURL: outside
        )

        XCTAssertThrowsError(try loadGLTF(bufferURI: "link.bin", in: modelDirectory)) { error in
            guard case ModelMeshLoaderError.unsafeExternalResource = error else {
                return XCTFail("expected unsafeExternalResource, got \(error)")
            }
        }
    }

    func testSiblingBufferInsideModelDirectoryLoads() throws {
        let modelDirectory = tempDirectory.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory.appendingPathComponent("data"), withIntermediateDirectories: true)
        var bin = GLBBuilder()
        _ = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        try bin.data.write(to: modelDirectory.appendingPathComponent("data/mesh bin.bin"))

        let scene = try loadGLTF(bufferURI: "data/mesh%20bin.bin", in: modelDirectory)

        XCTAssertEqual(scene.metrics.triangles, 1)
    }

    func testOversizedAccessorCountIsRejected() throws {
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "accessors": [["componentType": 5126, "count": 100_000_000, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: Data())) { error in
            guard case ModelMeshLoaderError.geometryOverBudget = error else {
                return XCTFail("expected geometryOverBudget, got \(error)")
            }
        }
    }

    func testVertexBudgetIsCheckedBeforeAllocatingZeroFilledAccessor() throws {
        // 30M vertices with no buffer view: small on disk, past the 20M vertex ceiling in memory.
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "accessors": [["componentType": 5126, "count": 30_000_000, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: Data())) { error in
            guard case ModelMeshLoaderError.geometryOverBudget = error else {
                return XCTFail("expected geometryOverBudget, got \(error)")
            }
        }
    }

    func testAccessorPastBufferViewEndIsRejected() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view],
            "accessors": [["bufferView": 0, "byteOffset": 4, "componentType": 5126, "count": 3, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.invalidFormat = error else {
                return XCTFail("expected invalidFormat, got \(error)")
            }
        }
    }

    func testNonFinitePositionIsRejected() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, .nan, 0, 0, 0, 1, 0])
        let json = Self.singleAccessorJSON(view: positions.view, count: 3)

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.nonFiniteGeometry = error else {
                return XCTFail("expected nonFiniteGeometry, got \(error)")
            }
        }
    }

    func testNodeTransformOverflowingToInfinityIsRejected() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 10, 0, 0, 0, 10, 0])
        var json = Self.singleAccessorJSON(view: positions.view, count: 3)
        // 10 * 1e38 overflows Float to infinity once the node scale is applied.
        json["nodes"] = [["mesh": 0, "scale": [1e38, 1e38, 1e38]]]
        json["scenes"] = [["nodes": [0]]]

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.nonFiniteGeometry = error else {
                return XCTFail("expected nonFiniteGeometry, got \(error)")
            }
        }
    }

    func testFiniteCoordinatesWithOverflowingExtentAreRejected() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [-3e38, 0, 0, 3e38, 0, 0, 0, 1, 0])
        let json = Self.singleAccessorJSON(view: positions.view, count: 3)

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.nonFiniteGeometry = error else {
                return XCTFail("expected nonFiniteGeometry, got \(error)")
            }
        }
    }

    func testInstancedPlacementsAreCapped() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        var json = Self.singleAccessorJSON(view: positions.view, count: 3)
        // One cached triangle placed by one node more than the 100k placement cap.
        let nodeCount = 100_001
        json["nodes"] = Array(repeating: ["mesh": 0], count: nodeCount)
        json["scenes"] = [["nodes": Array(0..<nodeCount)]]

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.sceneOverBudget = error else {
                return XCTFail("expected sceneOverBudget, got \(error)")
            }
        }
    }

    func testTriangleStripExpansionIsChargedToIndexBudget() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        // 25M strip indices (zero-filled, no buffer view) expand to about 75M list indices, past
        // the 60M index ceiling, even though the source accessor is under it.
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.data.count]],
            "bufferViews": [positions.view],
            "accessors": [
                ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
                ["componentType": 5125, "count": 25_000_000, "type": "SCALAR"],
            ],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "indices": 1, "mode": 5]]]],
        ]

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.geometryOverBudget = error else {
                return XCTFail("expected geometryOverBudget, got \(error)")
            }
        }
    }

    // MARK: - Scenes

    func testDeclaredSceneWithoutNodesIsEmpty() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        var json = Self.singleAccessorJSON(view: positions.view, count: 3)
        json["nodes"] = [["mesh": 0]]
        json["scenes"] = [["nodes": [Int]()]]
        json["scene"] = 0

        XCTAssertThrowsError(try loadGLB(json: json, bin: bin.data)) { error in
            guard case ModelMeshLoaderError.emptyModel = error else {
                return XCTFail("expected emptyModel, got \(error)")
            }
        }
    }

    func testRootsAreInferredWhenDocumentHasNoScenes() throws {
        var bin = GLBBuilder()
        let positions = bin.append(floats: [0, 0, 0, 1, 0, 0, 0, 1, 0])
        var json = Self.singleAccessorJSON(view: positions.view, count: 3)
        json["nodes"] = [["children": [1]], ["mesh": 0]]

        let scene = try loadGLB(json: json, bin: bin.data)

        XCTAssertEqual(scene.metrics.triangles, 1)
    }

    // MARK: - Helpers

    private func loadGLB(json: [String: Any], bin: Data) throws -> LoadedModelScene {
        let data = try GLBBuilder.container(json: json, bin: bin)
        let url = tempDirectory.appendingPathComponent("model.glb")
        return try ModelMeshLoader.load(data: data, fileURL: url, format: .glb)
    }

    /// A one-triangle `.gltf` whose only buffer lives at `bufferURI`, relative to `directory`.
    private func loadGLTF(bufferURI: String, in directory: URL) throws -> LoadedModelScene {
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["uri": bufferURI, "byteLength": 36]],
            "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": 36]],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let url = directory.appendingPathComponent("model.gltf")
        try data.write(to: url)
        return try ModelMeshLoader.load(data: data, fileURL: url, format: .gltf)
    }

    /// One mesh with one primitive whose POSITION is a float VEC3 accessor over `view`.
    private static func singleAccessorJSON(view: [String: Any], count: Int) -> [String: Any] {
        [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": (view["byteOffset"] as? Int ?? 0) + (view["byteLength"] as? Int ?? 0)]],
            "bufferViews": [view],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": count, "type": "VEC3"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0]]]]],
        ]
    }

    private static func geometries(in scene: LoadedModelScene) -> [SCNGeometry] {
        var found: [SCNGeometry] = []
        scene.rootNode.enumerateHierarchy { node, _ in
            if let geometry = node.geometry {
                found.append(geometry)
            }
        }
        return found
    }

    private static func makePNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}

// MARK: - GLBBuilder

/// Packs typed arrays into one 4-byte-aligned binary buffer and wraps JSON + BIN into a GLB.
private struct GLBBuilder {
    struct Slice {
        let view: [String: Any]
    }

    private(set) var data = Data()

    mutating func append(floats: [Float]) -> Slice {
        append(bytes: floats.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    mutating func append(int16s: [Int16]) -> Slice {
        append(bytes: int16s.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    mutating func append(uint16s: [UInt16]) -> Slice {
        append(bytes: uint16s.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    mutating func append(bytes: Data) -> Slice {
        while data.count % 4 != 0 {
            data.append(0)
        }
        let offset = data.count
        data.append(bytes)
        return Slice(view: ["buffer": 0, "byteOffset": offset, "byteLength": bytes.count])
    }

    static func container(json: [String: Any], bin: Data) throws -> Data {
        var jsonChunk = try JSONSerialization.data(withJSONObject: json)
        while jsonChunk.count % 4 != 0 {
            jsonChunk.append(0x20)
        }
        var binChunk = bin
        while binChunk.count % 4 != 0 {
            binChunk.append(0)
        }

        var out = Data()
        func u32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        let total = 12 + 8 + jsonChunk.count + (binChunk.isEmpty ? 0 : 8 + binChunk.count)
        u32(0x4654_6C67) // "glTF"
        u32(2)
        u32(UInt32(total))
        u32(UInt32(jsonChunk.count))
        u32(0x4E4F_534A) // "JSON"
        out.append(jsonChunk)
        if !binChunk.isEmpty {
            u32(UInt32(binChunk.count))
            u32(0x004E_4942) // "BIN\0"
            out.append(binChunk)
        }
        return out
    }
}
