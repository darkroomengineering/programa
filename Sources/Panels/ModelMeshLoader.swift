import AppKit
import Compression
import Foundation
import ModelIO
import SceneKit
import SceneKit.ModelIO
import simd

// MARK: - LoadedModelScene

/// A parsed 3D model ready to be attached to a SceneKit viewport's `modelRoot` node.
/// Centered at X/Z = 0 and resting on Y = 0 on the build plate in real-world units.
struct LoadedModelScene: @unchecked Sendable {
    let rootNode: SCNNode
    let metrics: ModelMetrics
    let boundingRadius: CGFloat
    let centerY: CGFloat
}

// MARK: - ModelMeshLoaderError

enum ModelMeshLoaderError: LocalizedError {
    case emptyModel
    case invalidFormat(String)
    case unsupportedCompression
    case externalResourceMissing(String)

    var errorDescription: String? {
        switch self {
        case .emptyModel:
            return String(
                localized: "model.error.emptyModel",
                defaultValue: "The 3D model contains no geometry."
            )
        case .invalidFormat(let detail):
            return detail
        case .unsupportedCompression:
            return String(
                localized: "model.error.unsupportedCompression",
                defaultValue: "Unsupported compression method in 3MF archive."
            )
        case .externalResourceMissing(let name):
            return String(
                localized: "model.error.externalResourceMissing",
                defaultValue: "Missing external resource: \(name)"
            )
        }
    }
}

// MARK: - ModelMeshLoader

/// Pure-Swift, native-framework 3D mesh loader for `.stl`, `.obj`, `.3mf`, `.glb`, `.gltf`, and `.usdz`.
enum ModelMeshLoader {
    private struct PackedVec3 {
        var x: Float
        var y: Float
        var z: Float

        init(_ v: SIMD3<Float>) {
            self.x = v.x
            self.y = v.y
            self.z = v.z
        }
    }

    private struct Bounds3 {
        var min = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var max = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        var isEmpty: Bool {
            min.x > max.x || min.y > max.y || min.z > max.z
        }

        mutating func expand(_ p: SIMD3<Float>) {
            guard p.x.isFinite && p.y.isFinite && p.z.isFinite else { return }
            min = simd.min(min, p)
            max = simd.max(max, p)
        }

        var size: SIMD3<Float> {
            isEmpty ? .zero : (max - min)
        }
    }

    static func load(data: Data, fileURL: URL, format: ModelFileFormat) throws -> LoadedModelScene {
        switch format {
        case .stl:
            return try loadSTL(data: data)
        case .obj:
            return try loadOBJ(data: data)
        case .threemf:
            return try load3MF(data: data)
        case .glb:
            return try loadGLTF(data: data, fileURL: fileURL, isBinary: true)
        case .gltf:
            return try loadGLTF(data: data, fileURL: fileURL, isBinary: false)
        case .usdz:
            return try loadUSDZ(data: data, fileURL: fileURL)
        }
    }

    // MARK: - Shared Material & Geometry Helpers

    private static func makeFilamentMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = NSColor(srgbRed: 0.86, green: 0.89, blue: 0.93, alpha: 1.0)
        material.roughness.contents = 0.48
        material.metalness.contents = 0.06
        material.isDoubleSided = true
        return material
    }

    private static func makeTriangleSoupGeometry(
        positions: [PackedVec3],
        normals: [PackedVec3],
        material: SCNMaterial
    ) throws -> SCNGeometry {
        let vertexCount = positions.count
        let triCount = vertexCount / 3
        guard triCount > 0, normals.count == vertexCount else {
            throw ModelMeshLoaderError.emptyModel
        }

        let posData = positions.withUnsafeBytes { Data($0) }
        let normData = normals.withUnsafeBytes { Data($0) }

        let vertexSource = SCNGeometrySource(
            data: posData,
            semantic: .vertex,
            vectorCount: vertexCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<PackedVec3>.stride
        )

        let normalSource = SCNGeometrySource(
            data: normData,
            semantic: .normal,
            vectorCount: vertexCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<PackedVec3>.stride
        )

        var indices = [UInt32](repeating: 0, count: vertexCount)
        for i in 0..<vertexCount {
            indices[i] = UInt32(i)
        }
        let indexData = indices.withUnsafeBytes { Data($0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: triCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [vertexSource, normalSource], elements: [element])
        geometry.materials = [material]
        return geometry
    }

    private static func computeFlatNormal(_ v0: SIMD3<Float>, _ v1: SIMD3<Float>, _ v2: SIMD3<Float>) -> SIMD3<Float> {
        let n = simd_cross(v1 - v0, v2 - v0)
        let lenSq = simd_length_squared(n)
        guard lenSq > 1e-12 else { return SIMD3<Float>(0, 1, 0) }
        return n / sqrt(lenSq)
    }

    @inline(__always)
    private static func zUpToYUp(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(v.x, v.z, -v.y)
    }

    @inline(__always)
    private static func signedVolume6(_ v0: SIMD3<Float>, _ v1: SIMD3<Float>, _ v2: SIMD3<Float>) -> Double {
        let p0 = SIMD3<Double>(Double(v0.x), Double(v0.y), Double(v0.z))
        let p1 = SIMD3<Double>(Double(v1.x), Double(v1.y), Double(v1.z))
        let p2 = SIMD3<Double>(Double(v2.x), Double(v2.y), Double(v2.z))
        return simd_dot(p0, simd_cross(p1, p2))
    }

    private static func finalizeCenteredScene(
        contentNode: SCNNode,
        sceneBounds: Bounds3,
        format: String,
        sizeX: Double,
        sizeY: Double,
        sizeZ: Double,
        unit: String,
        triangles: Int,
        volumeCm3: Double?,
        fileSizeBytes: Int64
    ) throws -> LoadedModelScene {
        guard !sceneBounds.isEmpty, triangles > 0 else {
            throw ModelMeshLoaderError.emptyModel
        }

        let tx = -(sceneBounds.min.x + sceneBounds.max.x) * 0.5
        let ty = -sceneBounds.min.y
        let tz = -(sceneBounds.min.z + sceneBounds.max.z) * 0.5

        let rootNode = SCNNode()
        contentNode.position = SCNVector3(
            contentNode.position.x + CGFloat(tx),
            contentNode.position.y + CGFloat(ty),
            contentNode.position.z + CGFloat(tz)
        )
        rootNode.addChildNode(contentNode)

        let dims = sceneBounds.size
        let halfX = Double(dims.x) * 0.5
        let halfY = Double(dims.y) * 0.5
        let halfZ = Double(dims.z) * 0.5
        let radius = max(0.001, sqrt(halfX * halfX + halfY * halfY + halfZ * halfZ))

        let validVolume: Double? = {
            guard let volumeCm3, volumeCm3.isFinite, volumeCm3 > 1e-6 else { return nil }
            return volumeCm3
        }()

        let metrics = ModelMetrics(
            format: format,
            sizeX: max(0, sizeX),
            sizeY: max(0, sizeY),
            sizeZ: max(0, sizeZ),
            unit: unit,
            triangles: triangles,
            volumeCm3: validVolume,
            fileSizeBytes: fileSizeBytes
        )

        return LoadedModelScene(
            rootNode: rootNode,
            metrics: metrics,
            boundingRadius: CGFloat(radius),
            centerY: CGFloat(halfY)
        )
    }

    // MARK: - Little-Endian Binary Readers

    @inline(__always)
    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        data.withUnsafeBytes { raw in
            var value: UInt16 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 2)]))
            }
            return UInt16(littleEndian: value)
        }
    }

    @inline(__always)
    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            var value: UInt32 = 0
            withUnsafeMutableBytes(of: &value) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 4)]))
            }
            return UInt32(littleEndian: value)
        }
    }

    @inline(__always)
    private static func readFloat32LE(_ data: Data, at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(data, at: offset))
    }

    // MARK: - 1. STL Loader (Binary & ASCII)

    private static func isBinarySTL(_ data: Data) -> Bool {
        guard data.count >= 84 else { return false }
        let triCount = readUInt32LE(data, at: 80)
        guard triCount > 0 else { return false }
        let (triBytes, overflow) = Int(triCount).multipliedReportingOverflow(by: 50)
        guard !overflow else { return false }
        return 84 + triBytes == data.count
    }

    private static func loadSTL(data: Data) throws -> LoadedModelScene {
        if isBinarySTL(data) {
            return try loadBinarySTL(data: data)
        }
        return try loadASCIISTL(data: data)
    }

    private static func loadBinarySTL(data: Data) throws -> LoadedModelScene {
        let triCount = Int(readUInt32LE(data, at: 80))
        guard triCount > 0 else { throw ModelMeshLoaderError.emptyModel }

        var positions = [PackedVec3]()
        var normals = [PackedVec3]()
        positions.reserveCapacity(triCount * 3)
        normals.reserveCapacity(triCount * 3)

        var origBounds = Bounds3()
        var sceneBounds = Bounds3()
        var signedVol6: Double = 0

        data.withUnsafeBytes { raw in
            guard let basePtr = raw.baseAddress else { return }
            for i in 0..<triCount {
                let offset = 84 + i * 50
                func f32(_ rel: Int) -> Float {
                    var bits: UInt32 = 0
                    memcpy(&bits, basePtr.advanced(by: offset + rel), 4)
                    return Float(bitPattern: UInt32(littleEndian: bits))
                }

                let rawNormal = SIMD3<Float>(f32(0), f32(4), f32(8))
                let v0 = SIMD3<Float>(f32(12), f32(16), f32(20))
                let v1 = SIMD3<Float>(f32(24), f32(28), f32(32))
                let v2 = SIMD3<Float>(f32(36), f32(40), f32(44))

                origBounds.expand(v0)
                origBounds.expand(v1)
                origBounds.expand(v2)
                signedVol6 += signedVolume6(v0, v1, v2)

                let sv0 = zUpToYUp(v0)
                let sv1 = zUpToYUp(v1)
                let sv2 = zUpToYUp(v2)
                sceneBounds.expand(sv0)
                sceneBounds.expand(sv1)
                sceneBounds.expand(sv2)

                let sn: SIMD3<Float>
                let nLenSq = simd_length_squared(rawNormal)
                if nLenSq > 1e-12 && rawNormal.x.isFinite && rawNormal.y.isFinite && rawNormal.z.isFinite {
                    sn = zUpToYUp(rawNormal / sqrt(nLenSq))
                } else {
                    sn = computeFlatNormal(sv0, sv1, sv2)
                }

                let pn = PackedVec3(sn)
                positions.append(PackedVec3(sv0))
                positions.append(PackedVec3(sv1))
                positions.append(PackedVec3(sv2))
                normals.append(pn)
                normals.append(pn)
                normals.append(pn)
            }
        }

        let geometry = try makeTriangleSoupGeometry(
            positions: positions,
            normals: normals,
            material: makeFilamentMaterial()
        )
        let meshNode = SCNNode(geometry: geometry)
        let origSize = origBounds.size
        let volumeCm3 = abs(signedVol6) / 6.0 / 1000.0

        return try finalizeCenteredScene(
            contentNode: meshNode,
            sceneBounds: sceneBounds,
            format: ModelFileFormat.stl.rawValue,
            sizeX: Double(origSize.x),
            sizeY: Double(origSize.y),
            sizeZ: Double(origSize.z),
            unit: "mm",
            triangles: triCount,
            volumeCm3: volumeCm3,
            fileSizeBytes: Int64(data.count)
        )
    }

    private static func loadASCIISTL(data: Data) throws -> LoadedModelScene {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalidSTL", defaultValue: "Could not decode STL file.")
            )
        }

        var positions = [PackedVec3]()
        var normals = [PackedVec3]()
        var origBounds = Bounds3()
        var sceneBounds = Bounds3()
        var signedVol6: Double = 0

        var facetNormal: SIMD3<Float> = .zero
        var triVerts: [SIMD3<Float>] = []
        triVerts.reserveCapacity(3)

        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return }

            if trimmed.hasPrefix("facet normal") {
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 5,
                   let nx = Float(parts[2]),
                   let ny = Float(parts[3]),
                   let nz = Float(parts[4]) {
                    facetNormal = SIMD3<Float>(nx, ny, nz)
                } else {
                    facetNormal = .zero
                }
                triVerts.removeAll(keepingCapacity: true)
            } else if trimmed.hasPrefix("vertex") {
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 4,
                   let x = Float(parts[1]),
                   let y = Float(parts[2]),
                   let z = Float(parts[3]) {
                    triVerts.append(SIMD3<Float>(x, y, z))
                    if triVerts.count == 3 {
                        let v0 = triVerts[0]
                        let v1 = triVerts[1]
                        let v2 = triVerts[2]
                        triVerts.removeAll(keepingCapacity: true)

                        origBounds.expand(v0)
                        origBounds.expand(v1)
                        origBounds.expand(v2)
                        signedVol6 += signedVolume6(v0, v1, v2)

                        let sv0 = zUpToYUp(v0)
                        let sv1 = zUpToYUp(v1)
                        let sv2 = zUpToYUp(v2)
                        sceneBounds.expand(sv0)
                        sceneBounds.expand(sv1)
                        sceneBounds.expand(sv2)

                        let sn: SIMD3<Float>
                        let nLenSq = simd_length_squared(facetNormal)
                        if nLenSq > 1e-12 && facetNormal.x.isFinite && facetNormal.y.isFinite && facetNormal.z.isFinite {
                            sn = zUpToYUp(facetNormal / sqrt(nLenSq))
                        } else {
                            sn = computeFlatNormal(sv0, sv1, sv2)
                        }

                        let pn = PackedVec3(sn)
                        positions.append(PackedVec3(sv0))
                        positions.append(PackedVec3(sv1))
                        positions.append(PackedVec3(sv2))
                        normals.append(pn)
                        normals.append(pn)
                        normals.append(pn)
                    }
                }
            }
        }

        let triCount = positions.count / 3
        guard triCount > 0 else {
            throw ModelMeshLoaderError.emptyModel
        }

        let geometry = try makeTriangleSoupGeometry(
            positions: positions,
            normals: normals,
            material: makeFilamentMaterial()
        )
        let meshNode = SCNNode(geometry: geometry)
        let origSize = origBounds.size
        let volumeCm3 = abs(signedVol6) / 6.0 / 1000.0

        return try finalizeCenteredScene(
            contentNode: meshNode,
            sceneBounds: sceneBounds,
            format: ModelFileFormat.stl.rawValue,
            sizeX: Double(origSize.x),
            sizeY: Double(origSize.y),
            sizeZ: Double(origSize.z),
            unit: "mm",
            triangles: triCount,
            volumeCm3: volumeCm3,
            fileSizeBytes: Int64(data.count)
        )
    }

    // MARK: - 2. OBJ Loader

    private static func loadOBJ(data: Data) throws -> LoadedModelScene {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalidOBJ", defaultValue: "Could not decode OBJ file.")
            )
        }

        var rawVertices: [SIMD3<Float>] = []
        var positions: [PackedVec3] = []
        var normals: [PackedVec3] = []
        var bounds = Bounds3()
        var signedVol6: Double = 0

        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { return }

            if trimmed.hasPrefix("v ") || trimmed.hasPrefix("v\t") {
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 4,
                   let x = Float(parts[1]),
                   let y = Float(parts[2]),
                   let z = Float(parts[3]) {
                    rawVertices.append(SIMD3<Float>(x, y, z))
                }
            } else if trimmed.hasPrefix("f ") || trimmed.hasPrefix("f\t") {
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 4 else { return }

                var faceIndices: [Int] = []
                faceIndices.reserveCapacity(parts.count - 1)
                let vertexCount = rawVertices.count

                for token in parts.dropFirst() {
                    let indexToken = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? token
                    guard let rawIdx = Int(indexToken), rawIdx != 0 else { continue }
                    let resolved = rawIdx > 0 ? (rawIdx - 1) : (vertexCount + rawIdx)
                    if resolved >= 0 && resolved < vertexCount {
                        faceIndices.append(resolved)
                    }
                }

                guard faceIndices.count >= 3 else { return }
                let i0 = faceIndices[0]
                let v0 = rawVertices[i0]
                for i in 1..<(faceIndices.count - 1) {
                    let v1 = rawVertices[faceIndices[i]]
                    let v2 = rawVertices[faceIndices[i + 1]]

                    bounds.expand(v0)
                    bounds.expand(v1)
                    bounds.expand(v2)
                    signedVol6 += signedVolume6(v0, v1, v2)

                    let n = PackedVec3(computeFlatNormal(v0, v1, v2))
                    positions.append(PackedVec3(v0))
                    positions.append(PackedVec3(v1))
                    positions.append(PackedVec3(v2))
                    normals.append(n)
                    normals.append(n)
                    normals.append(n)
                }
            }
        }

        let triCount = positions.count / 3
        guard triCount > 0 else {
            throw ModelMeshLoaderError.emptyModel
        }

        let geometry = try makeTriangleSoupGeometry(
            positions: positions,
            normals: normals,
            material: makeFilamentMaterial()
        )
        let meshNode = SCNNode(geometry: geometry)
        let dims = bounds.size
        let volumeCm3 = abs(signedVol6) / 6.0 / 1000.0

        return try finalizeCenteredScene(
            contentNode: meshNode,
            sceneBounds: bounds,
            format: ModelFileFormat.obj.rawValue,
            sizeX: Double(dims.x),
            sizeY: Double(dims.y),
            sizeZ: Double(dims.z),
            unit: "mm",
            triangles: triCount,
            volumeCm3: volumeCm3,
            fileSizeBytes: Int64(data.count)
        )
    }

    // MARK: - 3. 3MF Loader (Pure-Swift ZIP + Apple Compression + XMLParser)

    private struct ZipEntry {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private static func extract3MFModelXML(from data: Data) throws -> Data {
        // Locate End of Central Directory (EOCD) signature 0x06054b50 from the end of the archive.
        guard data.count >= 22 else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalid3MF", defaultValue: "Invalid 3MF archive.")
            )
        }

        let maxSearch = min(data.count, 65_557)
        let minOffset = data.count - maxSearch
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= minOffset {
            if readUInt32LE(data, at: cursor) == 0x0605_4b50 {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalid3MF", defaultValue: "Invalid 3MF archive.")
            )
        }

        let entryCount = Int(readUInt16LE(data, at: eocd + 10))
        let cdOffset = Int(readUInt32LE(data, at: eocd + 16))
        guard cdOffset >= 0, cdOffset < data.count else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalid3MF", defaultValue: "Corrupt 3MF central directory.")
            )
        }

        var entries: [ZipEntry] = []
        entries.reserveCapacity(entryCount)
        var pos = cdOffset
        for _ in 0..<entryCount {
            guard pos + 46 <= data.count, readUInt32LE(data, at: pos) == 0x0201_4b50 else {
                break
            }
            let method = readUInt16LE(data, at: pos + 10)
            let compSize = Int(readUInt32LE(data, at: pos + 20))
            let uncompSize = Int(readUInt32LE(data, at: pos + 24))
            let nameLen = Int(readUInt16LE(data, at: pos + 28))
            let extraLen = Int(readUInt16LE(data, at: pos + 30))
            let commentLen = Int(readUInt16LE(data, at: pos + 32))
            let localOffset = Int(readUInt32LE(data, at: pos + 42))

            let nameStart = pos + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= data.count else { break }
            let name = String(data: data[nameStart..<nameEnd], encoding: .utf8) ?? ""

            entries.append(
                ZipEntry(
                    name: name,
                    compressionMethod: method,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset
                )
            )
            pos = nameEnd + extraLen + commentLen
        }

        let targetEntry = entries.first(where: { $0.name.lowercased() == "3d/3dmodel.model" })
            ?? entries.first(where: { $0.name.lowercased().hasSuffix(".model") })

        guard let entry = targetEntry else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.missing3MFModel", defaultValue: "3MF archive does not contain a .model file.")
            )
        }

        let lh = entry.localHeaderOffset
        guard lh >= 0, lh + 30 <= data.count, readUInt32LE(data, at: lh) == 0x0403_4b50 else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalid3MF", defaultValue: "Invalid 3MF local file header.")
            )
        }

        let localNameLen = Int(readUInt16LE(data, at: lh + 26))
        let localExtraLen = Int(readUInt16LE(data, at: lh + 28))
        let payloadStart = lh + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalid3MF", defaultValue: "Truncated 3MF model entry.")
            )
        }

        let payload = data[payloadStart..<payloadEnd]
        switch entry.compressionMethod {
        case 0:
            return Data(payload)
        case 8:
            return try inflateRawDeflate(Data(payload), expectedSize: entry.uncompressedSize)
        default:
            throw ModelMeshLoaderError.unsupportedCompression
        }
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        let maxOutputBytes = 256 * 1024 * 1024
        guard expectedSize <= maxOutputBytes else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.3mfTooLarge", defaultValue: "Decompressed 3MF model exceeds size limit.")
            )
        }

        if expectedSize > 0 {
            var output = Data(count: expectedSize)
            let decodedSize: Int = compressed.withUnsafeBytes { srcRaw in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        expectedSize,
                        srcBase,
                        compressed.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if decodedSize > 0 {
                output.count = decodedSize
                return output
            }
        }

        // Streaming fallback when uncompressedSize is 0 (data descriptor) or buffer needed growth.
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let dummyDst = stream.dst_ptr
        defer { dummyDst.deallocate() }

        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ModelMeshLoaderError.unsupportedCompression
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var result = Data()
        try compressed.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                throw ModelMeshLoaderError.unsupportedCompression
            }
            stream.src_ptr = srcBase
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if result.count + produced > maxOutputBytes {
                        throw ModelMeshLoaderError.invalidFormat(
                            String(localized: "model.error.3mfTooLarge", defaultValue: "Decompressed 3MF model exceeds size limit.")
                        )
                    }
                    result.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    break
                } else if status != COMPRESSION_STATUS_OK {
                    throw ModelMeshLoaderError.unsupportedCompression
                }
            }
        }

        return result
    }

    private final class ThreeMFXMLDelegate: NSObject, XMLParserDelegate {
        var unitScaleToMM: Float = 1.0
        var positions: [PackedVec3] = []
        var normals: [PackedVec3] = []
        var origBounds = Bounds3()
        var sceneBounds = Bounds3()
        var signedVol6: Double = 0

        private var currentVertices: [SIMD3<Float>] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            switch local {
            case "model":
                if let unit = attributeDict["unit"]?.lowercased() {
                    switch unit {
                    case "micron": unitScaleToMM = 0.001
                    case "millimeter": unitScaleToMM = 1.0
                    case "centimeter": unitScaleToMM = 10.0
                    case "inch": unitScaleToMM = 25.4
                    case "foot": unitScaleToMM = 304.8
                    case "meter": unitScaleToMM = 1000.0
                    default: unitScaleToMM = 1.0
                    }
                }
            case "mesh":
                currentVertices.removeAll(keepingCapacity: true)
            case "vertex":
                if let xs = attributeDict["x"], let x = Float(xs),
                   let ys = attributeDict["y"], let y = Float(ys),
                   let zs = attributeDict["z"], let z = Float(zs) {
                    currentVertices.append(SIMD3<Float>(x, y, z) * unitScaleToMM)
                }
            case "triangle":
                if let s1 = attributeDict["v1"], let i1 = Int(s1),
                   let s2 = attributeDict["v2"], let i2 = Int(s2),
                   let s3 = attributeDict["v3"], let i3 = Int(s3),
                   i1 >= 0, i1 < currentVertices.count,
                   i2 >= 0, i2 < currentVertices.count,
                   i3 >= 0, i3 < currentVertices.count {
                    let v0 = currentVertices[i1]
                    let v1 = currentVertices[i2]
                    let v2 = currentVertices[i3]

                    origBounds.expand(v0)
                    origBounds.expand(v1)
                    origBounds.expand(v2)
                    signedVol6 += ModelMeshLoader.signedVolume6(v0, v1, v2)

                    let sv0 = ModelMeshLoader.zUpToYUp(v0)
                    let sv1 = ModelMeshLoader.zUpToYUp(v1)
                    let sv2 = ModelMeshLoader.zUpToYUp(v2)
                    sceneBounds.expand(sv0)
                    sceneBounds.expand(sv1)
                    sceneBounds.expand(sv2)

                    let n = PackedVec3(ModelMeshLoader.computeFlatNormal(sv0, sv1, sv2))
                    positions.append(PackedVec3(sv0))
                    positions.append(PackedVec3(sv1))
                    positions.append(PackedVec3(sv2))
                    normals.append(n)
                    normals.append(n)
                    normals.append(n)
                }
            default:
                break
            }
        }
    }

    private static func load3MF(data: Data) throws -> LoadedModelScene {
        let xmlData = try extract3MFModelXML(from: data)
        let delegate = ThreeMFXMLDelegate()
        let parser = XMLParser(data: xmlData)
        parser.delegate = delegate
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription
                ?? String(localized: "model.error.invalid3MFXML", defaultValue: "Could not parse 3MF model XML.")
            throw ModelMeshLoaderError.invalidFormat(reason)
        }

        let triCount = delegate.positions.count / 3
        guard triCount > 0 else {
            throw ModelMeshLoaderError.emptyModel
        }

        let geometry = try makeTriangleSoupGeometry(
            positions: delegate.positions,
            normals: delegate.normals,
            material: makeFilamentMaterial()
        )
        let meshNode = SCNNode(geometry: geometry)
        let origSize = delegate.origBounds.size
        let volumeCm3 = abs(delegate.signedVol6) / 6.0 / 1000.0

        return try finalizeCenteredScene(
            contentNode: meshNode,
            sceneBounds: delegate.sceneBounds,
            format: ModelFileFormat.threemf.rawValue,
            sizeX: Double(origSize.x),
            sizeY: Double(origSize.y),
            sizeZ: Double(origSize.z),
            unit: "mm",
            triangles: triCount,
            volumeCm3: volumeCm3,
            fileSizeBytes: Int64(data.count)
        )
    }

    // MARK: - 4. glTF 2.0 / GLB Loader (Pure Swift)

    private struct GLTFBufferView {
        let bufferIndex: Int
        let byteOffset: Int
        let byteLength: Int
        let byteStride: Int?
    }

    private struct GLTFAccessor {
        let bufferViewIndex: Int?
        let byteOffset: Int
        let componentType: Int
        let count: Int
        let type: String
    }

    private struct ParsedGLTFMesh {
        let geometries: [SCNGeometry]
        let localBounds: Bounds3
        let triangleCount: Int
    }

    private static func loadGLTF(data: Data, fileURL: URL, isBinary: Bool) throws -> LoadedModelScene {
        let jsonData: Data
        var binChunkData: Data?

        if isBinary {
            guard data.count >= 12 else {
                throw ModelMeshLoaderError.invalidFormat(
                    String(localized: "model.error.invalidGLB", defaultValue: "Invalid GLB header.")
                )
            }
            let magic = readUInt32LE(data, at: 0)
            let version = readUInt32LE(data, at: 4)
            guard magic == 0x4654_6C67, version == 2 else {
                throw ModelMeshLoaderError.invalidFormat(
                    String(localized: "model.error.invalidGLB", defaultValue: "Unsupported or invalid GLB file.")
                )
            }

            var extractedJSON: Data?
            var offset = 12
            while offset + 8 <= data.count {
                let chunkLength = Int(readUInt32LE(data, at: offset))
                let chunkType = readUInt32LE(data, at: offset + 4)
                let chunkStart = offset + 8
                let chunkEnd = chunkStart + chunkLength
                guard chunkEnd <= data.count else { break }

                if chunkType == 0x4E4F_534A { // "JSON"
                    extractedJSON = Data(data[chunkStart..<chunkEnd])
                } else if chunkType == 0x004E_4942 { // "BIN\0"
                    binChunkData = Data(data[chunkStart..<chunkEnd])
                }
                offset = chunkEnd
            }

            guard let extractedJSON else {
                throw ModelMeshLoaderError.invalidFormat(
                    String(localized: "model.error.invalidGLB", defaultValue: "GLB file is missing its JSON chunk.")
                )
            }
            jsonData = extractedJSON
        } else {
            jsonData = data
        }

        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw ModelMeshLoaderError.invalidFormat(
                String(localized: "model.error.invalidGLTF", defaultValue: "Could not parse glTF JSON.")
            )
        }

        // Resolve buffers
        let rawBuffers = root["buffers"] as? [[String: Any]] ?? []
        var buffers: [Data] = []
        buffers.reserveCapacity(rawBuffers.count)
        let baseDir = fileURL.deletingLastPathComponent()

        for (index, bufDict) in rawBuffers.enumerated() {
            if let uri = bufDict["uri"] as? String {
                if uri.hasPrefix("data:") {
                    guard let comma = uri.firstIndex(of: ",") else {
                        throw ModelMeshLoaderError.invalidFormat(
                            String(localized: "model.error.invalidGLTF", defaultValue: "Invalid embedded buffer URI in glTF.")
                        )
                    }
                    let encoded = String(uri[uri.index(after: comma)...])
                    guard let decoded = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                        throw ModelMeshLoaderError.invalidFormat(
                            String(localized: "model.error.invalidGLTF", defaultValue: "Could not decode base64 buffer in glTF.")
                        )
                    }
                    buffers.append(decoded)
                } else {
                    let decodedPath = uri.removingPercentEncoding ?? uri
                    let siblingURL = baseDir.appendingPathComponent(decodedPath).standardizedFileURL
                    guard let siblingData = try? Data(contentsOf: siblingURL) else {
                        throw ModelMeshLoaderError.externalResourceMissing(decodedPath)
                    }
                    buffers.append(siblingData)
                }
            } else if index == 0, let binChunkData {
                buffers.append(binChunkData)
            } else {
                buffers.append(Data())
            }
        }

        // Parse bufferViews
        let rawBufferViews = root["bufferViews"] as? [[String: Any]] ?? []
        let bufferViews: [GLTFBufferView] = rawBufferViews.map { bv in
            GLTFBufferView(
                bufferIndex: (bv["buffer"] as? NSNumber)?.intValue ?? 0,
                byteOffset: (bv["byteOffset"] as? NSNumber)?.intValue ?? 0,
                byteLength: (bv["byteLength"] as? NSNumber)?.intValue ?? 0,
                byteStride: (bv["byteStride"] as? NSNumber)?.intValue
            )
        }

        // Parse accessors
        let rawAccessors = root["accessors"] as? [[String: Any]] ?? []
        let accessors: [GLTFAccessor] = rawAccessors.map { acc in
            GLTFAccessor(
                bufferViewIndex: (acc["bufferView"] as? NSNumber)?.intValue,
                byteOffset: (acc["byteOffset"] as? NSNumber)?.intValue ?? 0,
                componentType: (acc["componentType"] as? NSNumber)?.intValue ?? 0,
                count: (acc["count"] as? NSNumber)?.intValue ?? 0,
                type: (acc["type"] as? String) ?? ""
            )
        }

        // Parse materials
        let rawMaterials = root["materials"] as? [[String: Any]] ?? []
        let materials: [SCNMaterial] = rawMaterials.map { matDict in
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            if let pbr = matDict["pbrMetallicRoughness"] as? [String: Any] {
                if let factor = pbr["baseColorFactor"] as? [NSNumber], factor.count >= 4 {
                    mat.diffuse.contents = NSColor(
                        srgbRed: CGFloat(factor[0].doubleValue),
                        green: CGFloat(factor[1].doubleValue),
                        blue: CGFloat(factor[2].doubleValue),
                        alpha: CGFloat(factor[3].doubleValue)
                    )
                } else {
                    mat.diffuse.contents = NSColor(srgbRed: 0.86, green: 0.89, blue: 0.93, alpha: 1.0)
                }
                let metallic = (pbr["metallicFactor"] as? NSNumber)?.doubleValue ?? 1.0
                let roughness = (pbr["roughnessFactor"] as? NSNumber)?.doubleValue ?? 1.0
                mat.metalness.contents = metallic
                mat.roughness.contents = roughness
            } else {
                mat.diffuse.contents = NSColor(srgbRed: 0.86, green: 0.89, blue: 0.93, alpha: 1.0)
                mat.metalness.contents = 0.06
                mat.roughness.contents = 0.48
            }
            mat.isDoubleSided = (matDict["doubleSided"] as? Bool) ?? false
            return mat
        }

        func readVec3Float(accessorIndex: Int) -> [SIMD3<Float>]? {
            guard accessorIndex >= 0, accessorIndex < accessors.count else { return nil }
            let acc = accessors[accessorIndex]
            guard acc.componentType == 5126, acc.type == "VEC3",
                  let bvIdx = acc.bufferViewIndex, bvIdx >= 0, bvIdx < bufferViews.count else {
                return nil
            }
            let bv = bufferViews[bvIdx]
            guard bv.bufferIndex >= 0, bv.bufferIndex < buffers.count else { return nil }
            let buf = buffers[bv.bufferIndex]
            let stride = max(bv.byteStride ?? 12, 12)
            let base = bv.byteOffset + acc.byteOffset
            guard acc.count > 0, base >= 0, base + (acc.count - 1) * stride + 12 <= buf.count else {
                return nil
            }

            var out: [SIMD3<Float>] = []
            out.reserveCapacity(acc.count)
            buf.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                for i in 0..<acc.count {
                    let off = base + i * stride
                    var bx: UInt32 = 0, by: UInt32 = 0, bz: UInt32 = 0
                    memcpy(&bx, ptr.advanced(by: off), 4)
                    memcpy(&by, ptr.advanced(by: off + 4), 4)
                    memcpy(&bz, ptr.advanced(by: off + 8), 4)
                    out.append(SIMD3<Float>(
                        Float(bitPattern: UInt32(littleEndian: bx)),
                        Float(bitPattern: UInt32(littleEndian: by)),
                        Float(bitPattern: UInt32(littleEndian: bz))
                    ))
                }
            }
            return out
        }

        func readIndices(accessorIndex: Int) -> [UInt32]? {
            guard accessorIndex >= 0, accessorIndex < accessors.count else { return nil }
            let acc = accessors[accessorIndex]
            guard let bvIdx = acc.bufferViewIndex, bvIdx >= 0, bvIdx < bufferViews.count else {
                return nil
            }
            let bv = bufferViews[bvIdx]
            guard bv.bufferIndex >= 0, bv.bufferIndex < buffers.count else { return nil }
            let buf = buffers[bv.bufferIndex]
            let elemSize: Int
            switch acc.componentType {
            case 5121: elemSize = 1 // UNSIGNED_BYTE
            case 5123: elemSize = 2 // UNSIGNED_SHORT
            case 5125: elemSize = 4 // UNSIGNED_INT
            default: return nil
            }
            let stride = max(bv.byteStride ?? elemSize, elemSize)
            let base = bv.byteOffset + acc.byteOffset
            guard acc.count > 0, base >= 0, base + (acc.count - 1) * stride + elemSize <= buf.count else {
                return nil
            }

            var out: [UInt32] = []
            out.reserveCapacity(acc.count)
            buf.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                for i in 0..<acc.count {
                    let off = base + i * stride
                    switch acc.componentType {
                    case 5121:
                        out.append(UInt32(ptr.load(fromByteOffset: off, as: UInt8.self)))
                    case 5123:
                        var v: UInt16 = 0
                        memcpy(&v, ptr.advanced(by: off), 2)
                        out.append(UInt32(UInt16(littleEndian: v)))
                    case 5125:
                        var v: UInt32 = 0
                        memcpy(&v, ptr.advanced(by: off), 4)
                        out.append(UInt32(littleEndian: v))
                    default:
                        break
                    }
                }
            }
            return out
        }

        // Parse meshes
        let rawMeshes = root["meshes"] as? [[String: Any]] ?? []
        var parsedMeshes: [ParsedGLTFMesh] = []
        parsedMeshes.reserveCapacity(rawMeshes.count)

        for meshDict in rawMeshes {
            let primitives = meshDict["primitives"] as? [[String: Any]] ?? []
            var geometries: [SCNGeometry] = []
            var meshBounds = Bounds3()
            var meshTriangles = 0

            for prim in primitives {
                let mode = (prim["mode"] as? NSNumber)?.intValue ?? 4
                guard mode == 4 else { continue } // TRIANGLES only

                guard let attrs = prim["attributes"] as? [String: Any],
                      let posIdx = (attrs["POSITION"] as? NSNumber)?.intValue,
                      let positions = readVec3Float(accessorIndex: posIdx),
                      !positions.isEmpty else {
                    continue
                }

                for p in positions {
                    meshBounds.expand(p)
                }

                let material: SCNMaterial
                if let matIdx = (prim["material"] as? NSNumber)?.intValue,
                   matIdx >= 0, matIdx < materials.count {
                    material = materials[matIdx]
                } else {
                    material = makeFilamentMaterial()
                }

                let indices: [UInt32]?
                if let idxAccessor = (prim["indices"] as? NSNumber)?.intValue {
                    indices = readIndices(accessorIndex: idxAccessor)
                } else {
                    indices = nil
                }

                let normals: [SIMD3<Float>]?
                if let normAccessor = (attrs["NORMAL"] as? NSNumber)?.intValue,
                   let parsedNormals = readVec3Float(accessorIndex: normAccessor),
                   parsedNormals.count == positions.count {
                    normals = parsedNormals
                } else {
                    normals = nil
                }

                if let normals {
                    let packedPos = positions.map(PackedVec3.init)
                    let packedNorm = normals.map(PackedVec3.init)
                    let posData = packedPos.withUnsafeBytes { Data($0) }
                    let normData = packedNorm.withUnsafeBytes { Data($0) }

                    let vertexSource = SCNGeometrySource(
                        data: posData,
                        semantic: .vertex,
                        vectorCount: packedPos.count,
                        usesFloatComponents: true,
                        componentsPerVector: 3,
                        bytesPerComponent: MemoryLayout<Float>.size,
                        dataOffset: 0,
                        dataStride: MemoryLayout<PackedVec3>.stride
                    )
                    let normalSource = SCNGeometrySource(
                        data: normData,
                        semantic: .normal,
                        vectorCount: packedNorm.count,
                        usesFloatComponents: true,
                        componentsPerVector: 3,
                        bytesPerComponent: MemoryLayout<Float>.size,
                        dataOffset: 0,
                        dataStride: MemoryLayout<PackedVec3>.stride
                    )

                    let triIndices: [UInt32]
                    if let indices {
                        triIndices = indices
                    } else {
                        triIndices = (0..<UInt32(positions.count)).map { $0 }
                    }
                    let triCount = triIndices.count / 3
                    guard triCount > 0 else { continue }
                    let indexData = triIndices.prefix(triCount * 3).withUnsafeBytes { Data($0) }
                    let element = SCNGeometryElement(
                        data: indexData,
                        primitiveType: .triangles,
                        primitiveCount: triCount,
                        bytesPerIndex: MemoryLayout<UInt32>.size
                    )
                    let geom = SCNGeometry(sources: [vertexSource, normalSource], elements: [element])
                    geom.materials = [material]
                    geometries.append(geom)
                    meshTriangles += triCount
                } else {
                    // No normals provided: expand triangles and compute crisp flat normals.
                    let triIndices: [UInt32] = indices ?? (0..<UInt32(positions.count)).map { $0 }
                    let triCount = triIndices.count / 3
                    guard triCount > 0 else { continue }

                    var expandedPos: [PackedVec3] = []
                    var expandedNorm: [PackedVec3] = []
                    expandedPos.reserveCapacity(triCount * 3)
                    expandedNorm.reserveCapacity(triCount * 3)

                    for t in 0..<triCount {
                        let i0 = Int(triIndices[t * 3])
                        let i1 = Int(triIndices[t * 3 + 1])
                        let i2 = Int(triIndices[t * 3 + 2])
                        guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
                        let v0 = positions[i0]
                        let v1 = positions[i1]
                        let v2 = positions[i2]
                        let n = PackedVec3(computeFlatNormal(v0, v1, v2))
                        expandedPos.append(PackedVec3(v0))
                        expandedPos.append(PackedVec3(v1))
                        expandedPos.append(PackedVec3(v2))
                        expandedNorm.append(n)
                        expandedNorm.append(n)
                        expandedNorm.append(n)
                    }

                    if !expandedPos.isEmpty,
                       let geom = try? makeTriangleSoupGeometry(
                           positions: expandedPos,
                           normals: expandedNorm,
                           material: material
                       ) {
                        geometries.append(geom)
                        meshTriangles += expandedPos.count / 3
                    }
                }
            }

            parsedMeshes.append(
                ParsedGLTFMesh(geometries: geometries, localBounds: meshBounds, triangleCount: meshTriangles)
            )
        }

        // Build scene graph respecting node transforms
        let containerNode = SCNNode()
        var worldBounds = Bounds3()
        var totalTriangles = 0

        let rawNodes = root["nodes"] as? [[String: Any]] ?? []
        let rawScenes = root["scenes"] as? [[String: Any]] ?? []
        let defaultSceneIdx = (root["scene"] as? NSNumber)?.intValue ?? 0

        func nodeLocalTransform(_ nodeDict: [String: Any]) -> simd_float4x4 {
            if let mat = nodeDict["matrix"] as? [NSNumber], mat.count == 16 {
                let m = mat.map { $0.floatValue }
                return simd_float4x4(columns: (
                    SIMD4<Float>(m[0], m[1], m[2], m[3]),
                    SIMD4<Float>(m[4], m[5], m[6], m[7]),
                    SIMD4<Float>(m[8], m[9], m[10], m[11]),
                    SIMD4<Float>(m[12], m[13], m[14], m[15])
                ))
            }

            var t = matrix_identity_float4x4
            if let trans = nodeDict["translation"] as? [NSNumber], trans.count == 3 {
                t.columns.3 = SIMD4<Float>(trans[0].floatValue, trans[1].floatValue, trans[2].floatValue, 1)
            }

            var r = matrix_identity_float4x4
            if let rot = nodeDict["rotation"] as? [NSNumber], rot.count == 4 {
                let q = simd_quatf(ix: rot[0].floatValue, iy: rot[1].floatValue, iz: rot[2].floatValue, r: rot[3].floatValue)
                r = simd_float4x4(q)
            }

            var s = matrix_identity_float4x4
            if let scale = nodeDict["scale"] as? [NSNumber], scale.count == 3 {
                s.columns.0.x = scale[0].floatValue
                s.columns.1.y = scale[1].floatValue
                s.columns.2.z = scale[2].floatValue
            }

            return simd_mul(t, simd_mul(r, s))
        }

        func expandBounds(_ local: Bounds3, by transform: simd_float4x4) {
            guard !local.isEmpty else { return }
            let xs = [local.min.x, local.max.x]
            let ys = [local.min.y, local.max.y]
            let zs = [local.min.z, local.max.z]
            for x in xs {
                for y in ys {
                    for z in zs {
                        let p = simd_mul(transform, SIMD4<Float>(x, y, z, 1))
                        worldBounds.expand(SIMD3<Float>(p.x, p.y, p.z))
                    }
                }
            }
        }

        func buildNode(index: Int, parentTransform: simd_float4x4, visited: Set<Int>) -> SCNNode? {
            guard index >= 0, index < rawNodes.count, !visited.contains(index) else { return nil }
            var nextVisited = visited
            nextVisited.insert(index)

            let nodeDict = rawNodes[index]
            let localTransform = nodeLocalTransform(nodeDict)
            let worldTransform = simd_mul(parentTransform, localTransform)

            let scnNode = SCNNode()
            scnNode.simdTransform = localTransform

            if let meshIdx = (nodeDict["mesh"] as? NSNumber)?.intValue,
               meshIdx >= 0, meshIdx < parsedMeshes.count {
                let mesh = parsedMeshes[meshIdx]
                for geom in mesh.geometries {
                    scnNode.addChildNode(SCNNode(geometry: geom))
                }
                expandBounds(mesh.localBounds, by: worldTransform)
                totalTriangles += mesh.triangleCount
            }

            if let children = nodeDict["children"] as? [NSNumber] {
                for childNum in children {
                    if let childNode = buildNode(
                        index: childNum.intValue,
                        parentTransform: worldTransform,
                        visited: nextVisited
                    ) {
                        scnNode.addChildNode(childNode)
                    }
                }
            }

            return scnNode
        }

        if !rawNodes.isEmpty {
            let rootNodeIndices: [Int]
            if defaultSceneIdx >= 0, defaultSceneIdx < rawScenes.count,
               let sceneNodes = rawScenes[defaultSceneIdx]["nodes"] as? [NSNumber],
               !sceneNodes.isEmpty {
                rootNodeIndices = sceneNodes.map(\.intValue)
            } else {
                var childSet = Set<Int>()
                for nodeDict in rawNodes {
                    if let children = nodeDict["children"] as? [NSNumber] {
                        for c in children { childSet.insert(c.intValue) }
                    }
                }
                rootNodeIndices = (0..<rawNodes.count).filter { !childSet.contains($0) }
            }

            for idx in rootNodeIndices {
                if let node = buildNode(index: idx, parentTransform: matrix_identity_float4x4, visited: []) {
                    containerNode.addChildNode(node)
                }
            }
        } else {
            for mesh in parsedMeshes {
                for geom in mesh.geometries {
                    containerNode.addChildNode(SCNNode(geometry: geom))
                }
                expandBounds(mesh.localBounds, by: matrix_identity_float4x4)
                totalTriangles += mesh.triangleCount
            }
        }

        let dims = worldBounds.size
        let formatName = isBinary ? ModelFileFormat.glb.rawValue : ModelFileFormat.gltf.rawValue

        return try finalizeCenteredScene(
            contentNode: containerNode,
            sceneBounds: worldBounds,
            format: formatName,
            sizeX: Double(dims.x),
            sizeY: Double(dims.y),
            sizeZ: Double(dims.z),
            unit: "m",
            triangles: totalTriangles,
            volumeCm3: nil,
            fileSizeBytes: Int64(data.count)
        )
    }

    // MARK: - 5. USDZ Loader (Native ModelIO)

    private static func loadUSDZ(data: Data, fileURL: URL) throws -> LoadedModelScene {
        let asset = MDLAsset(url: fileURL)
        asset.loadTextures()
        let mdlScene = SCNScene(mdlAsset: asset)

        let containerNode = SCNNode()
        for child in mdlScene.rootNode.childNodes {
            child.removeFromParentNode()
            containerNode.addChildNode(child)
        }

        var worldBounds = Bounds3()
        var totalTriangles = 0

        containerNode.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            for element in geometry.elements {
                switch element.primitiveType {
                case .triangles, .triangleStrip:
                    totalTriangles += element.primitiveCount
                default:
                    break
                }
            }

            let (bMin, bMax) = geometry.boundingBox
            let xs = [Float(bMin.x), Float(bMax.x)]
            let ys = [Float(bMin.y), Float(bMax.y)]
            let zs = [Float(bMin.z), Float(bMax.z)]
            let transform = node.simdWorldTransform
            for x in xs {
                for y in ys {
                    for z in zs {
                        let p = simd_mul(transform, SIMD4<Float>(x, y, z, 1))
                        worldBounds.expand(SIMD3<Float>(p.x, p.y, p.z))
                    }
                }
            }
        }

        let dims = worldBounds.size

        return try finalizeCenteredScene(
            contentNode: containerNode,
            sceneBounds: worldBounds,
            format: ModelFileFormat.usdz.rawValue,
            sizeX: Double(dims.x),
            sizeY: Double(dims.y),
            sizeZ: Double(dims.z),
            unit: "m",
            triangles: totalTriangles,
            volumeCm3: nil,
            fileSizeBytes: Int64(data.count)
        )
    }
}
