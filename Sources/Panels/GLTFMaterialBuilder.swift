import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import SceneKit

// MARK: - GLTFLoadWarning

/// Non-fatal problems found while loading a glTF file. Each renders as one localized note.
enum GLTFLoadWarning: Hashable {
    case compressedTexturesSkipped
    case texturesUnavailable
    case textureBudgetExceeded
    case unsupportedPrimitivesSkipped(Int)

    var message: String {
        switch self {
        case .compressedTexturesSkipped:
            return String(
                localized: "model.warning.compressedTexturesSkipped",
                defaultValue: "Some textures use KTX2/Basis compression, which the viewer can't decode. They are shown untextured."
            )
        case .texturesUnavailable:
            return String(
                localized: "model.warning.texturesUnavailable",
                defaultValue: "Some textures could not be loaded and are shown untextured."
            )
        case .textureBudgetExceeded:
            return String(
                localized: "model.warning.textureBudgetExceeded",
                defaultValue: "The model's textures exceed the viewer's memory budget. Some are shown untextured."
            )
        case .unsupportedPrimitivesSkipped(let count):
            return String(
                localized: "model.warning.unsupportedPrimitivesSkipped",
                defaultValue: "\(count) point or line primitives are not shown."
            )
        }
    }
}

// MARK: - GLTFAlphaMode

enum GLTFAlphaMode: Equatable {
    case opaque
    case mask(cutoff: Float)
    case blend
}

// MARK: - GLTFMaterialBuilder

/// Turns glTF materials, textures, samplers and images into SceneKit physically based materials.
/// Images are decoded once (off-main, by the caller's queue) and shared between materials.
final class GLTFMaterialBuilder {
    private enum ImageSlot {
        case decoded(CGImage)
        case unavailable
    }

    private struct TextureBinding {
        let imageIndex: Int
        let image: CGImage
        let texCoord: Int
        let sampler: [String: Any]?
        let transform: [String: Any]?
    }

    private let document: GLTFDocument
    private let rawMaterials: [[String: Any]]
    private let rawTextures: [[String: Any]]
    private let rawImages: [[String: Any]]
    private let rawSamplers: [[String: Any]]
    /// A tinted or alpha-stripped copy of a decoded image, shared by materials that ask for the same one.
    private struct DerivedImageKey: Hashable {
        let imageIndex: Int
        let factor: SIMD4<Double>
        let opaque: Bool
    }

    private var imageSlots: [Int: ImageSlot] = [:]
    private var derivedImages: [DerivedImageKey: CGImage] = [:]
    private var materialCache: [Int: SCNMaterial] = [:]
    private var remainingTexels = GLTFLimits.maxTotalTexturePixels
    private lazy var defaultMaterial = ModelMeshLoader.makeFilamentMaterial()
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Warnings in first-seen order, without duplicates.
    private(set) var warnings: [GLTFLoadWarning] = []

    init(document: GLTFDocument) {
        self.document = document
        rawMaterials = GLTFJSON.objects(document.json["materials"])
        rawTextures = GLTFJSON.objects(document.json["textures"])
        rawImages = GLTFJSON.objects(document.json["images"])
        rawSamplers = GLTFJSON.objects(document.json["samplers"])
    }

    func note(_ warning: GLTFLoadWarning) {
        if !warnings.contains(warning) {
            warnings.append(warning)
        }
    }

    func alphaMode(ofMaterial index: Int?) -> GLTFAlphaMode {
        guard let index, index < rawMaterials.count else { return .opaque }
        return Self.alphaMode(of: rawMaterials[index])
    }

    func material(at index: Int?) -> SCNMaterial {
        guard let index, index < rawMaterials.count else { return defaultMaterial }
        if let cached = materialCache[index] {
            return cached
        }
        let material = buildMaterial(rawMaterials[index])
        materialCache[index] = material
        return material
    }

    // MARK: Materials

    private static func alphaMode(of dict: [String: Any]) -> GLTFAlphaMode {
        switch dict["alphaMode"] as? String {
        case "MASK":
            return .mask(cutoff: Float(GLTFJSON.double(dict["alphaCutoff"]) ?? 0.5))
        case "BLEND":
            return .blend
        default:
            return .opaque
        }
    }

    private func buildMaterial(_ dict: [String: Any]) -> SCNMaterial {
        let material = SCNMaterial()
        let extensions = GLTFJSON.object(dict["extensions"]) ?? [:]
        let isUnlit = extensions["KHR_materials_unlit"] != nil
        let alphaMode = Self.alphaMode(of: dict)
        let pbr = GLTFJSON.object(dict["pbrMetallicRoughness"]) ?? [:]

        material.lightingModel = isUnlit ? .constant : .physicallyBased
        material.isDoubleSided = (dict["doubleSided"] as? Bool) ?? false

        var baseFactor = Self.factor(pbr["baseColorFactor"], count: 4) ?? SIMD4<Double>(1, 1, 1, 1)
        if alphaMode == .opaque {
            baseFactor.w = 1
        }
        if let ref = GLTFJSON.object(pbr["baseColorTexture"]), let binding = textureBinding(ref) {
            let tinted = colorTexture(binding, factor: baseFactor, forceOpaque: alphaMode == .opaque)
            bind(binding, contents: tinted, to: material.diffuse)
        } else {
            material.diffuse.contents = Self.linearColor(baseFactor)
        }

        if !isUnlit {
            applyMetallicRoughness(pbr, to: material)
            applyNormalAndOcclusion(dict, to: material)
            applyEmission(dict, extensions: extensions, to: material)
        }

        switch alphaMode {
        case .opaque:
            break
        case .mask(let cutoff):
            material.shaderModifiers = [.surface: Self.alphaMaskModifier(cutoff: cutoff)]
        case .blend:
            material.blendMode = .alpha
            // Blended surfaces skip depth writes so overlapping transparent parts stay visible.
            material.writesToDepthBuffer = false
        }
        return material
    }

    private func applyMetallicRoughness(_ pbr: [String: Any], to material: SCNMaterial) {
        let metallic = Self.unit(GLTFJSON.double(pbr["metallicFactor"]) ?? 1)
        let roughness = Self.unit(GLTFJSON.double(pbr["roughnessFactor"]) ?? 1)
        if let ref = GLTFJSON.object(pbr["metallicRoughnessTexture"]), let binding = textureBinding(ref) {
            // glTF packs metalness in blue and roughness in green; SceneKit reads one channel each.
            let data = Self.linearData(binding.image)
            bind(binding, contents: data, to: material.metalness)
            material.metalness.textureComponents = .blue
            material.metalness.intensity = metallic
            bind(binding, contents: data, to: material.roughness)
            material.roughness.textureComponents = .green
            material.roughness.intensity = roughness
        } else {
            material.metalness.contents = NSNumber(value: Double(metallic))
            material.roughness.contents = NSNumber(value: Double(roughness))
        }
    }

    private func applyNormalAndOcclusion(_ dict: [String: Any], to material: SCNMaterial) {
        if let ref = GLTFJSON.object(dict["normalTexture"]), let binding = textureBinding(ref) {
            bind(binding, contents: Self.linearData(binding.image), to: material.normal)
            material.normal.intensity = CGFloat(GLTFJSON.double(ref["scale"]) ?? 1)
        }
        if let ref = GLTFJSON.object(dict["occlusionTexture"]), let binding = textureBinding(ref) {
            bind(binding, contents: Self.linearData(binding.image), to: material.ambientOcclusion)
            material.ambientOcclusion.textureComponents = .red
            material.ambientOcclusion.intensity = Self.unit(GLTFJSON.double(ref["strength"]) ?? 1)
        }
    }

    private func applyEmission(_ dict: [String: Any], extensions: [String: Any], to material: SCNMaterial) {
        let factor = Self.factor(dict["emissiveFactor"], count: 3) ?? SIMD4<Double>(0, 0, 0, 1)
        guard factor.x > 0 || factor.y > 0 || factor.z > 0 else { return }
        let strength = GLTFJSON.double(GLTFJSON.object(extensions["KHR_materials_emissive_strength"])?["emissiveStrength"]) ?? 1
        if let ref = GLTFJSON.object(dict["emissiveTexture"]), let binding = textureBinding(ref) {
            bind(binding, contents: colorTexture(binding, factor: factor, forceOpaque: true), to: material.emission)
        } else {
            material.emission.contents = Self.linearColor(factor)
        }
        material.emission.intensity = CGFloat(max(0, strength))
    }

    /// Discards fragments under the cutoff and renders the rest opaque (glTF `MASK`).
    private static func alphaMaskModifier(cutoff: Float) -> String {
        let value = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), cutoff)
        return """
        #pragma body
        if (_surface.diffuse.a < \(value)) {
            discard_fragment();
        }
        _surface.diffuse.a = 1.0;
        """
    }

    // MARK: Textures

    private func textureBinding(_ ref: [String: Any]) -> TextureBinding? {
        guard let textureIndex = GLTFJSON.index(ref["index"]), textureIndex < rawTextures.count else {
            return nil
        }
        let texture = rawTextures[textureIndex]
        let extensions = GLTFJSON.object(texture["extensions"])
        let webpSource = GLTFJSON.index(GLTFJSON.object(extensions?["EXT_texture_webp"])?["source"])
        let basisSource = GLTFJSON.index(GLTFJSON.object(extensions?["KHR_texture_basisu"])?["source"])
        guard let source = webpSource ?? GLTFJSON.index(texture["source"]) ?? basisSource,
              let image = image(at: source) else {
            return nil
        }
        let sampler = GLTFJSON.index(texture["sampler"]).flatMap { $0 < rawSamplers.count ? rawSamplers[$0] : nil }
        let transform = GLTFJSON.object(GLTFJSON.object(ref["extensions"])?["KHR_texture_transform"])
        let texCoord = GLTFJSON.index(transform?["texCoord"]) ?? GLTFJSON.index(ref["texCoord"]) ?? 0
        return TextureBinding(imageIndex: source, image: image, texCoord: texCoord, sampler: sampler, transform: transform)
    }

    private func bind(_ binding: TextureBinding, contents: CGImage, to property: SCNMaterialProperty) {
        property.contents = contents
        property.mappingChannel = binding.texCoord
        Self.applySampler(binding.sampler, to: property)
        if let transform = binding.transform {
            property.contentsTransform = Self.textureTransform(transform)
        }
    }

    private static func applySampler(_ sampler: [String: Any]?, to property: SCNMaterialProperty) {
        property.wrapS = wrapMode(GLTFJSON.index(sampler?["wrapS"]))
        property.wrapT = wrapMode(GLTFJSON.index(sampler?["wrapT"]))
        property.magnificationFilter = GLTFJSON.index(sampler?["magFilter"]) == 9728 ? .nearest : .linear
        switch GLTFJSON.index(sampler?["minFilter"]) {
        case 9728: // NEAREST
            property.minificationFilter = .nearest
            property.mipFilter = .none
        case 9729: // LINEAR
            property.minificationFilter = .linear
            property.mipFilter = .none
        case 9984: // NEAREST_MIPMAP_NEAREST
            property.minificationFilter = .nearest
            property.mipFilter = .nearest
        case 9985: // LINEAR_MIPMAP_NEAREST
            property.minificationFilter = .linear
            property.mipFilter = .nearest
        case 9986: // NEAREST_MIPMAP_LINEAR
            property.minificationFilter = .nearest
            property.mipFilter = .linear
        default: // LINEAR_MIPMAP_LINEAR or unspecified
            property.minificationFilter = .linear
            property.mipFilter = .linear
        }
    }

    private static func wrapMode(_ value: Int?) -> SCNWrapMode {
        switch value {
        case 33071: return .clamp
        case 33648: return .mirror
        default: return .repeat
        }
    }

    /// `KHR_texture_transform` as SceneKit's row-vector texture matrix: uv' = T * R * S * uv.
    private static func textureTransform(_ transform: [String: Any]) -> SCNMatrix4 {
        let offset = GLTFJSON.doubles(transform["offset"], count: 2) ?? [0, 0]
        let scale = GLTFJSON.doubles(transform["scale"], count: 2) ?? [1, 1]
        let rotation = GLTFJSON.double(transform["rotation"]) ?? 0
        let c = cos(rotation)
        let s = sin(rotation)
        var m = SCNMatrix4Identity
        m.m11 = CGFloat(c * scale[0])
        m.m12 = CGFloat(-s * scale[0])
        m.m21 = CGFloat(s * scale[1])
        m.m22 = CGFloat(c * scale[1])
        m.m41 = CGFloat(offset[0])
        m.m42 = CGFloat(offset[1])
        return m
    }

    // MARK: Images

    private func image(at index: Int) -> CGImage? {
        let slot: ImageSlot
        if let cached = imageSlots[index] {
            slot = cached
        } else {
            slot = decodeImage(at: index)
            imageSlots[index] = slot
        }
        switch slot {
        case .decoded(let image):
            return image
        case .unavailable:
            return nil
        }
    }

    private func decodeImage(at index: Int) -> ImageSlot {
        guard index < rawImages.count else {
            note(.texturesUnavailable)
            return .unavailable
        }
        let entry = rawImages[index]
        let bytes: Data
        do {
            if let uri = entry["uri"] as? String {
                bytes = try document.resolver.load(uri: uri)
            } else if let view = GLTFJSON.index(entry["bufferView"]) {
                bytes = try document.bufferViewBytes(view)
            } else {
                note(.texturesUnavailable)
                return .unavailable
            }
        } catch {
            note(.texturesUnavailable)
            return .unavailable
        }

        if (entry["mimeType"] as? String) == "image/ktx2" || Self.isKTX2(bytes) {
            note(.compressedTexturesSkipped)
            return .unavailable
        }

        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            note(.texturesUnavailable)
            return .unavailable
        }

        let longest = max(width, height)
        let limit = GLTFLimits.maxTextureDimension
        let scale = longest > limit ? Double(limit) / Double(longest) : 1
        let texels = Int((Double(width) * scale).rounded(.up)) * Int((Double(height) * scale).rounded(.up))
        guard texels <= remainingTexels else {
            note(.textureBudgetExceeded)
            return .unavailable
        }

        // Decode now, on the loader's background queue, rather than lazily at first render.
        let decoded: CGImage?
        if longest > limit {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            decoded = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        guard let decoded else {
            note(.texturesUnavailable)
            return .unavailable
        }
        remainingTexels -= decoded.width * decoded.height
        return .decoded(decoded)
    }

    private static func isKTX2(_ bytes: Data) -> Bool {
        let magic: [UInt8] = [0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
        return bytes.count >= magic.count && bytes.prefix(magic.count).elementsEqual(magic)
    }

    /// Bakes a linear RGBA factor into an sRGB color texture (base color, emissive), and drops alpha
    /// for opaque materials. CoreImage applies the matrix in its linear working space. Each distinct
    /// copy is made once and charged to the texel budget; past the budget the source image is used
    /// untinted.
    private func colorTexture(_ binding: TextureBinding, factor: SIMD4<Double>, forceOpaque: Bool) -> CGImage {
        let image = binding.image
        let needsTint = factor != SIMD4<Double>(1, 1, 1, 1)
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            hasAlpha = false
        default:
            hasAlpha = true
        }
        let needsOpaque = forceOpaque && hasAlpha
        guard needsTint || needsOpaque else { return image }

        let key = DerivedImageKey(imageIndex: binding.imageIndex, factor: factor, opaque: needsOpaque)
        if let cached = derivedImages[key] {
            return cached
        }
        let texels = image.width * image.height
        guard texels <= remainingTexels else {
            note(.textureBudgetExceeded)
            return image
        }

        var output = CIImage(cgImage: image)
        if needsTint {
            let filter = CIFilter.colorMatrix()
            filter.inputImage = output
            filter.rVector = CIVector(x: CGFloat(factor.x), y: 0, z: 0, w: 0)
            filter.gVector = CIVector(x: 0, y: CGFloat(factor.y), z: 0, w: 0)
            filter.bVector = CIVector(x: 0, y: 0, z: CGFloat(factor.z), w: 0)
            filter.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(factor.w))
            filter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            output = filter.outputImage ?? output
        }
        if needsOpaque {
            output = output.settingAlphaOne(in: output.extent)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let rendered = ciContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: space) else {
            return image
        }
        remainingTexels -= texels
        derivedImages[key] = rendered
        return rendered
    }

    /// Tags a data texture (metallic-roughness, normal, occlusion) as linear so SceneKit samples
    /// raw values instead of decoding them as sRGB color.
    private static func linearData(_ image: CGImage) -> CGImage {
        let name = image.colorSpace?.model == .monochrome ? CGColorSpace.linearGray : CGColorSpace.linearSRGB
        guard let space = CGColorSpace(name: name), let tagged = image.copy(colorSpace: space) else {
            return image
        }
        return tagged
    }

    // MARK: Colors

    private static let linearColorSpace: NSColorSpace = CGColorSpace(name: CGColorSpace.linearSRGB)
        .flatMap(NSColorSpace.init(cgColorSpace:)) ?? .extendedSRGB

    /// glTF color factors are linear; SceneKit converts the tagged color to its working space.
    private static func linearColor(_ factor: SIMD4<Double>) -> NSColor {
        var components = [CGFloat(factor.x), CGFloat(factor.y), CGFloat(factor.z), CGFloat(factor.w)]
        return NSColor(colorSpace: linearColorSpace, components: &components, count: 4)
    }

    /// Reads a 3- or 4-component factor, clamped to 0...1. Three components get alpha 1.
    private static func factor(_ value: Any?, count: Int) -> SIMD4<Double>? {
        guard let values = GLTFJSON.doubles(value, count: count) else { return nil }
        let clamped = values.map { min(max($0, 0), 1) }
        return SIMD4<Double>(clamped[0], clamped[1], clamped[2], count == 4 ? clamped[3] : 1)
    }

    private static func unit(_ value: Double) -> CGFloat {
        CGFloat(min(max(value, 0), 1))
    }
}
