@preconcurrency import AVFoundation
import XCTest
@testable import MediaToolSwift

/// An encode must not depend on AVFoundation calling a `requestMediaDataWhenReady` block again.
/// Twice in about 60 runs of a host app's tests it did not: the writer's input was ready, the reader
/// had more frames, and the encode waited forever. These tests lose the calls on purpose; the
/// reader, the encoder and the writer are the real ones.
final class VideoLostWakeUpTests: XCTestCase {
    /// Eight frames is the size of one pump batch, and what both hangs seen were encoding.
    func testEncodeFinishesWhenTheInputNeverCallsBack() async throws {
        let source = try await makeClip(frameCount: 8)
        let conversion = try await start(source) { _, _, _ in }

        await fulfillment(of: [conversion.terminal], timeout: 30)

        XCTAssertNotNil(conversion.completedInfo, "ended as \(String(describing: conversion.state.read()))")
        let frames = try await frameCount(of: conversion.destination)
        XCTAssertEqual(frames, 8)
        XCTAssertGreaterThan(conversion.task.lostWakeUpCount, 0)
    }

    /// The call that starts a track arrives, and the ones that should continue it do not.
    func testEncodeFinishesWhenOnlyTheFirstCallArrives() async throws {
        let source = try await makeClip(frameCount: 40)
        let conversion = try await start(source) { input, queue, pump in
            let isFirst = LockedValue(true)
            input.requestMediaDataWhenReady(on: queue) {
                guard isFirst.read() else { return }
                isFirst.set(false)
                pump()
            }
        }

        await fulfillment(of: [conversion.terminal], timeout: 60)

        XCTAssertNotNil(conversion.completedInfo, "ended as \(String(describing: conversion.state.read()))")
        let frames = try await frameCount(of: conversion.destination)
        XCTAssertEqual(frames, 40)
    }

    /// The clip is large because the check first looks after a second and needs two looks to see a loss.
    func testOrdinaryEncodeReportsNoLostWakeUp() async throws {
        let source = try await makeClip(frameCount: 900, width: 1920, height: 1080)
        let began = Date()
        let conversion = try await start(source) { input, queue, pump in
            input.requestMediaDataWhenReady(on: queue, using: pump)
        }

        await fulfillment(of: [conversion.terminal], timeout: 120)

        XCTAssertNotNil(conversion.completedInfo, "ended as \(String(describing: conversion.state.read()))")
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 2.5, "over before the second look; make the clip longer")
        XCTAssertEqual(conversion.task.lostWakeUpCount, 0)
    }

    /// `.cancelled` is the promise that the destination is free again, for an encode that is only
    /// waiting to be called as much as for one that is busy.
    func testCancelEndsAWaitingEncodeAndFreesItsDestination() async throws {
        let source = try await makeClip(frameCount: 8)
        let conversion = try await start(source) { _, _, _ in }

        conversion.task.cancel()
        await fulfillment(of: [conversion.terminal], timeout: 10)

        guard case .cancelled = conversion.state.read() else {
            return XCTFail("ended as \(String(describing: conversion.state.read()))")
        }
        // AVFoundation removes a side file of its own a moment after the cancel.
        var leftovers = try FileManager.default.contentsOfDirectory(atPath: conversion.directory.path)
        for _ in 0..<100 where !leftovers.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
            leftovers = try FileManager.default.contentsOfDirectory(atPath: conversion.directory.path)
        }
        XCTAssertEqual(leftovers, [])

        let second = try await start(source, to: conversion.destination) { input, queue, pump in
            input.requestMediaDataWhenReady(on: queue, using: pump)
        }
        await fulfillment(of: [second.terminal], timeout: 30)
        XCTAssertNotNil(second.completedInfo, "ended as \(String(describing: second.state.read()))")
    }

    // MARK: - Helpers

    private struct Conversion {
        let task: CompressionTask
        let destination: URL
        let state: LockedValue<CompressionState?>
        let terminal: XCTestExpectation

        var directory: URL { destination.deletingLastPathComponent() }

        var completedInfo: MediaInfo? {
            guard case .completed(let info) = state.read() else { return nil }
            return info
        }
    }

    private func start(
        _ source: URL,
        to destination: URL? = nil,
        requestMediaData: @escaping VideoTool.MediaDataRequest
    ) async throws -> Conversion {
        let destination = try destination ?? makeDirectory().appendingPathComponent("encoded.mov")
        let started = expectation(description: "started")
        let terminal = expectation(description: "terminal state")
        let state = LockedValue<CompressionState?>(nil)
        let task = await VideoTool.convertImpl(
            source: source,
            destination: destination,
            videoSettings: .init(codec: .hevc, bitrate: .value(200_000)),
            progressQueue: .global(),
            requestMediaData: requestMediaData
        ) { value in
            switch value {
            case .started:
                started.fulfill()
            case .completed, .failed, .cancelled:
                state.set(value)
                terminal.fulfill()
            }
        }
        addTeardownBlock { task.cancel() }
        await fulfillment(of: [started], timeout: 30)
        return Conversion(task: task, destination: destination, state: state, terminal: terminal)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaToolLostWakeUp-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeClip(frameCount: Int, width: Int = 320, height: Int = 240) async throws -> URL {
        let url = try makeDirectory().appendingPathComponent("source.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(
                CVPixelBufferGetBaseAddress(pixels),
                Int32(frame * 2 % 255),
                CVPixelBufferGetDataSize(pixels)
            )
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func frameCount(of url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let firstTrack = await asset.getFirstTrack(withMediaType: .video)
        let track = try XCTUnwrap(firstTrack)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(sample)
        }
        return count
    }
}
