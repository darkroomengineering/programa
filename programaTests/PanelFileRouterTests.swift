import XCTest
import ImageIO
import UniformTypeIdentifiers

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class PanelFileRouterTests: XCTestCase {
    func testClassifiesMarkdownImageAndModelExtensionsCaseInsensitively() {
        XCTAssertEqual(PanelFileKind(path: "/tmp/README.md"), .markdown)
        XCTAssertEqual(PanelFileKind(path: "/tmp/notes.MARKDOWN"), .markdown)
        for ext in ["png", "JPG", "jpeg", "heic", "heif", "gif", "webp", "AVIF", "jxl", "tiff", "tif", "bmp", "ico", "svg"] {
            XCTAssertEqual(PanelFileKind(path: "/tmp/shot.\(ext)"), .image, ext)
        }
        for ext in ["glb", "gltf", "STL", "obj", "3mf", "usdz"] {
            XCTAssertEqual(PanelFileKind(path: "/tmp/part.\(ext)"), .model, ext)
        }
    }

    func testLeavesOtherFilesToOtherApps() {
        for path in ["/tmp/logo.ai", "/tmp/spec.pdf", "/tmp/main.swift", "/tmp/archive.png.zip", "/tmp/Makefile", "/tmp/png"] {
            XCTAssertNil(PanelFileKind(path: path), path)
        }
    }

    func testAssetFormatCoversImagesAndModelsButNotMarkdown() {
        XCTAssertEqual(AssetFileFormat(filePath: "/tmp/a.PNG"), .image("png"))
        XCTAssertEqual(AssetFileFormat(filePath: "/tmp/a.3mf"), .model(.threemf))
        XCTAssertNil(AssetFileFormat(filePath: "/tmp/a.md"))
        XCTAssertNil(AssetFileFormat(filePath: "/tmp/a.txt"))
    }

    func testTerminalRoutesToPanelsOnlyWhileTheSettingIsOn() {
        let image = URL(fileURLWithPath: "/tmp/shot.png")
        let model = URL(fileURLWithPath: "/tmp/part.stl")
        let markdown = URL(fileURLWithPath: "/tmp/README.md")
        XCTAssertEqual(PanelFileRouter.destination(for: image, origin: .terminal, panelsEnabled: true), .image)
        XCTAssertEqual(PanelFileRouter.destination(for: model, origin: .terminal, panelsEnabled: true), .model)
        XCTAssertEqual(PanelFileRouter.destination(for: markdown, origin: .terminal, panelsEnabled: true), .markdown)
        for url in [image, model, markdown] {
            XCTAssertNil(PanelFileRouter.destination(for: url, origin: .terminal, panelsEnabled: false), url.path)
        }
    }

    func testMarkdownLinksKeepOpeningMarkdownInAPanelWithTheSettingOff() {
        let markdown = URL(fileURLWithPath: "/tmp/docs/guide.md")
        let image = URL(fileURLWithPath: "/tmp/docs/diagram.png")
        XCTAssertEqual(PanelFileRouter.destination(for: markdown, origin: .markdownLink, panelsEnabled: false), .markdown)
        XCTAssertNil(PanelFileRouter.destination(for: image, origin: .markdownLink, panelsEnabled: false))
        XCTAssertEqual(PanelFileRouter.destination(for: image, origin: .markdownLink, panelsEnabled: true), .image)
    }

    func testNonFileURLsNeverRouteToPanels() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/picture.png"))
        XCTAssertNil(PanelFileRouter.destination(for: web, origin: .terminal, panelsEnabled: true))
        XCTAssertNil(PanelFileRouter.destination(for: web, origin: .markdownLink, panelsEnabled: true))
    }

    func testSettingDefaultsToOpeningInPanels() throws {
        let suite = "PanelFileRouterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(FilePanelRoutingSettings.isEnabled(defaults: defaults))
        defaults.set(false, forKey: FilePanelRoutingSettings.key)
        XCTAssertFalse(FilePanelRoutingSettings.isEnabled(defaults: defaults))
    }

    func testDecodesImageUprightWithPixelSizeAndFormat() throws {
        let png = try makeImageData(width: 40, height: 20, type: .png)
        let decoded = try XCTUnwrap(AssetPanel.decodeImage(data: png, fileExtension: "png"))
        XCTAssertEqual(decoded.pixelWidth, 40)
        XCTAssertEqual(decoded.pixelHeight, 20)
        XCTAssertEqual(decoded.typeName, "PNG")
        XCTAssertEqual(decoded.frameCount, 1)
        XCTAssertFalse(decoded.isDownsampled)

        // EXIF orientation 6 (rotated 90 degrees) shows the image upright, so the sides swap.
        let rotated = try makeImageData(width: 40, height: 20, type: .jpeg, orientation: 6)
        let upright = try XCTUnwrap(AssetPanel.decodeImage(data: rotated, fileExtension: "jpg"))
        XCTAssertEqual(upright.pixelWidth, 20)
        XCTAssertEqual(upright.pixelHeight, 40)
        XCTAssertEqual(upright.cgImage.width, 20)
        XCTAssertEqual(upright.cgImage.height, 40)
    }

    func testUndecodableImageDataIsRejected() {
        XCTAssertNil(AssetPanel.decodeImage(data: Data("not an image".utf8), fileExtension: "png"))
    }

    private func makeImageData(width: Int, height: Int, type: UTType, orientation: Int? = nil) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [:]
        if let orientation {
            properties[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
