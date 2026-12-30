@preconcurrency import AVFoundation
import XCTest
@testable import MediaToolSwift

/// A source may record more than it shows: an iPhone Live Photo clip is 1920×1440 with a clean
/// aperture of 1744×1308. A re-encode must hold the shown picture, not the whole recorded frame.
/// The fixture paints what the aperture hides red.
final class VideoCleanApertureTests: XCTestCase {
    private let encoded = CGSize(width: 640, height: 480)
    private let shown = CGRect(x: 48, y: 16, width: 576, height: 432) // top-left origin

    func testReencodeKeepsOnlyTheShownPictureAtEveryRotation() async throws {
        for degrees in [0.0, 90, 180, 270] {
            for processes in [false, true] {
                let edits: Set<VideoOperation> = processes
                    ? [.process(.imageComposition { image, _, _ in image })]
                    : []
                let source = try await makeClip(degrees: degrees)
                let (copy, info) = try await convert(source, edit: edits)

                let frame = try await shownFrame(copy)
                let turned = degrees == 90 || degrees == 270
                let expected = turned ? CGSize(width: 432, height: 576) : CGSize(width: 576, height: 432)
                XCTAssertEqual(CGSize(width: frame.width, height: frame.height), expected, "\(degrees)° \(processes)")
                XCTAssertLessThan(try redShare(frame), 0.005, "\(degrees)° \(processes)")
                XCTAssertEqual(info?.resolution, expected, "\(degrees)° \(processes)")
            }
        }
    }

    /// A caller's own crop is measured against the shown picture: its bottom-left quarter here.
    func testCropIsMeasuredAgainstTheShownPicture() async throws {
        let source = try await makeClip(degrees: 0)
        let (copy, _) = try await convert(source, edit: [.crop(Crop(origin: .zero, size: CGSize(width: 288, height: 216)))])

        let frame = try await shownFrame(copy)

        XCTAssertEqual(CGSize(width: frame.width, height: frame.height), CGSize(width: 288, height: 216))
        XCTAssertLessThan(try redShare(frame), 0.005)
        let center = try pixel(frame, x: 144, y: 108)
        XCTAssertGreaterThan(center.green, 150, "the bottom-left block is green, got \(center)")
        XCTAssertLessThan(center.blue, 130, "the bottom-left block is green, got \(center)")
    }

    /// Cutting off the hidden border is no reason to move an 8-bit source to a 10-bit profile.
    func testPlainReencodeStaysEightBit() async throws {
        let (copy, _) = try await convert(makeClip(degrees: 90), edit: [])

        let track = await AVURLAsset(url: copy).getFirstTrack(withMediaType: .video)
        let formats = await track?.getFormatDescriptions() ?? []
        let format = try XCTUnwrap(formats.first)
        let extensions = try XCTUnwrap(CMFormatDescriptionGetExtensions(format) as? [String: Any])
        let atoms = try XCTUnwrap(extensions["SampleDescriptionExtensionAtoms"] as? [String: Any])
        let configuration = try XCTUnwrap(atoms["hvcC"] as? Data)
        XCTAssertEqual(configuration[configuration.startIndex + 1] & 0x1F, 1, "HEVC profile: 1 is Main, 2 is Main10")
    }

    /// Nothing to change means nothing is re-encoded, a mirrored quarter turn included.
    func testMirroredQuarterTurnStillPassesThrough() async throws {
        let source = try await makeClip(degrees: 0, transform: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        let (_, failure) = try await run(source, settings: .init(bitrate: .value(1_000_000_000)))

        XCTAssertTrue(failure?.contains("redundant") == true, "expected passthrough, got \(failure ?? "a re-encode")")
    }

    /// A mirrored quarter turn swaps the axes like any other quarter turn. Without a clean
    /// aperture the output size comes from the track's orientation, so that has to say so.
    func testMirroredQuarterTurnWithoutApertureStaysUpright() async throws {
        let transforms = [
            CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0),
            CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: encoded.height, ty: encoded.width)
        ]
        for transform in transforms {
            for processes in [false, true] {
                let edits: Set<VideoOperation> = processes
                    ? [.process(.imageComposition { image, _, _ in image })]
                    : []
                let source = try await makeClip(degrees: 0, transform: transform, aperture: false)
                let (copy, info) = try await convert(source, edit: edits)

                let original = try await shownFrame(source)
                let frame = try await shownFrame(copy)
                let expected = CGSize(width: encoded.height, height: encoded.width)
                let label = "b=\(transform.b) processes=\(processes)"
                XCTAssertEqual(CGSize(width: frame.width, height: frame.height), expected, label)
                XCTAssertEqual(info?.resolution, expected, label)
                XCTAssertLessThan(try meanDifference(original, frame), 8, label)
            }
        }
    }

    private func convert(_ source: URL, edit: Set<VideoOperation>) async throws -> (URL, VideoInfo?) {
        let (copy, result) = try await run(source, settings: .init(codec: .hevc, bitrate: .value(2_000_000), edit: edit))
        XCTAssertNil(result)
        return (copy.url, copy.info)
    }

    private func run(_ source: URL, settings: CompressionVideoSettings) async throws -> ((url: URL, info: VideoInfo?), String?) {
        let destination = try makeDirectory().appendingPathComponent("copy.mov")
        let finished = expectation(description: "finished")
        let failure = LockedValue<String?>(nil)
        let info = LockedValue<VideoInfo?>(nil)
        _ = await VideoTool.convert(source: source, destination: destination, videoSettings: settings) { state in
            switch state {
            case .completed(let media): info.set(media as? VideoInfo); finished.fulfill()
            case .failed(let error): failure.set("\(error)"); finished.fulfill()
            case .cancelled: failure.set("cancelled"); finished.fulfill()
            case .started: break
            }
        }
        await fulfillment(of: [finished], timeout: 60)
        return ((destination, info.read()), failure.read())
    }

    private func shownFrame(_ url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.apertureMode = .cleanAperture
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try generator.copyCGImage(at: .zero, actualTime: nil)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> (red: Int, green: Int, blue: Int) {
        let bytes = try bytes(image)
        let index = (y * image.width + x) * 4
        return (Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2]))
    }

    private func redShare(_ image: CGImage) throws -> Double {
        let bytes = try bytes(image)
        var red = 0
        for index in stride(from: 0, to: bytes.count, by: 4)
        where bytes[index] > 180 && bytes[index + 1] < 80 && bytes[index + 2] < 80 {
            red += 1
        }
        return Double(red) / Double(image.width * image.height)
    }

    /// Mean channel difference, with `image` drawn at the size of `copy`.
    private func meanDifference(_ image: CGImage, _ copy: CGImage) throws -> Double {
        let a = try bytes(image, size: (copy.width, copy.height))
        let b = try bytes(copy)
        let total = a.indices.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }
        return Double(total) / Double(copy.width * copy.height * 3)
    }

    private func bytes(_ image: CGImage, size: (width: Int, height: Int)? = nil) throws -> [UInt8] {
        let (width, height) = size ?? (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaToolCleanAperture-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeClip(degrees: Double, transform: CGAffineTransform? = nil, aperture: Bool = true) async throws -> URL {
        let url = try makeDirectory().appendingPathComponent("source.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(encoded.width),
            AVVideoHeightKey: Int(encoded.height),
            // Tagged BT.709 as camera clips are; untagged, the composition shifts the colours.
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        if aperture {
            settings[AVVideoCleanApertureKey] = [
                AVVideoCleanApertureWidthKey: Int(shown.width),
                AVVideoCleanApertureHeightKey: Int(shown.height),
                AVVideoCleanApertureHorizontalOffsetKey: Int(shown.midX - encoded.width / 2),
                AVVideoCleanApertureVerticalOffsetKey: Int(shown.midY - encoded.height / 2)
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform ?? CGAffineTransform(rotationAngle: degrees * .pi / 180)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(encoded.width),
            kCVPixelBufferHeightKey as String: Int(encoded.height)
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for frame in 0..<8 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var created: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
            let pixels = try XCTUnwrap(created)
            try paint(pixels, shown: aperture ? shown : CGRect(origin: .zero, size: encoded))
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func paint(_ buffer: CVPixelBuffer, shown: CGRect) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(encoded.width), height: Int(encoded.height),
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.translateBy(x: 0, y: encoded.height) // top-left origin, like the aperture's offsets
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(origin: .zero, size: encoded))
        // Grey everywhere the aperture shows, with a green block in its bottom-left quarter.
        context.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(shown)
        context.setFillColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: shown.minX, y: shown.midY, width: shown.width / 2, height: shown.height / 2))
    }
}
