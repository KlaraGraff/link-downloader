import CryptoKit
import Foundation
import XCTest
@testable import CoreKit

final class BackgroundChunkWriterTests: XCTestCase {
    // MARK: - BackgroundChunkSlicer Tests

    func testSliceRangesUses64MBMacroChunksWhenMaxChunkBytesIsZeroOrNegative() {
        let macro = BackgroundChunkSlicer.defaultMacroChunkBytes
        XCTAssertEqual(macro, 64 * 1024 * 1024)

        // ~2.75 GiB / 2.95 GB (2,950,000,000 bytes) -> 44 macro-chunks (43 x 64 MiB + 1 remainder).
        let approx276GB: Int64 = 2_950_000_000
        let slicesZero = BackgroundChunkSlicer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: approx276GB)],
            maxChunkBytes: 0
        )
        XCTAssertEqual(slicesZero.count, 44)
        XCTAssertTrue(slicesZero.allSatisfy { $0.length > 0 && $0.length <= macro })
        XCTAssertEqual(slicesZero.first?.startOffset, 0)
        XCTAssertEqual(slicesZero.last?.endOffset, approx276GB)
        XCTAssertEqual(slicesZero.reduce(Int64(0)) { $0 + $1.length }, approx276GB)
        for i in 1..<slicesZero.count {
            XCTAssertEqual(slicesZero[i].startOffset, slicesZero[i - 1].endOffset)
        }

        // Exact 2.76 GiB (2,963,527,434 bytes) -> 44 full 64 MiB chunks + 1 remainder = 45 chunks.
        let exact276GiB: Int64 = Int64(2.76 * 1024 * 1024 * 1024)
        let slicesNegative = BackgroundChunkSlicer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 1, startOffset: 0, endOffset: exact276GiB)],
            maxChunkBytes: -1
        )
        let expectedCount = Int((exact276GiB + macro - 1) / macro)
        XCTAssertEqual(slicesNegative.count, expectedCount)
        XCTAssertTrue(slicesNegative.allSatisfy { $0.length > 0 && $0.length <= macro && $0.streamIndex == 1 })
        XCTAssertEqual(slicesNegative.reduce(Int64(0)) { $0 + $1.length }, exact276GiB)
    }

    func testSliceRangesRespects10MBWithout8MBCap() {
        let tenMB: Int64 = 10 * 1024 * 1024
        let twentyFiveMB: Int64 = 25 * 1024 * 1024
        let slices = BackgroundChunkSlicer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: twentyFiveMB)],
            maxChunkBytes: tenMB
        )

        XCTAssertEqual(slices, [
            BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: tenMB),
            BackgroundChunkRange(streamIndex: 0, startOffset: tenMB, endOffset: tenMB * 2),
            BackgroundChunkRange(streamIndex: 0, startOffset: tenMB * 2, endOffset: twentyFiveMB)
        ])

        // Smaller explicit chunk size with non-zero start offset.
        let quarterMB: Int64 = 256 * 1024
        let small = BackgroundChunkSlicer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 2, startOffset: 100, endOffset: 100 + quarterMB * 2 + 17)],
            maxChunkBytes: quarterMB
        )
        XCTAssertEqual(small.count, 3)
        XCTAssertEqual(small[0].length, quarterMB)
        XCTAssertEqual(small[1].length, quarterMB)
        XCTAssertEqual(small[2].length, 17)
    }

    func testSliceRangesPreservesWholeFileSentinelAndSkipsInvalidRanges() {
        let wholeFile = BackgroundChunkRange(streamIndex: 1, startOffset: 0, endOffset: -1)
        let normal = BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: 200)
        let empty = BackgroundChunkRange(streamIndex: 0, startOffset: 50, endOffset: 50)
        let reversed = BackgroundChunkRange(streamIndex: 0, startOffset: 100, endOffset: 50)
        let negativeStart = BackgroundChunkRange(streamIndex: 0, startOffset: -10, endOffset: 50)

        let slices = BackgroundChunkSlicer.sliceRanges(
            [normal, empty, reversed, negativeStart, wholeFile],
            maxChunkBytes: 120
        )

        XCTAssertEqual(slices, [
            BackgroundChunkRange(streamIndex: 0, startOffset: 0, endOffset: 120),
            BackgroundChunkRange(streamIndex: 0, startOffset: 120, endOffset: 200),
            wholeFile
        ])
    }

    // MARK: - BackgroundHandoffPlanStore Tests

    func testHandoffPlanStoreSaveLoadBackupExclusionAndRemove() throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-HandoffPlan")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = StoragePaths.temporary(root: tempRoot)
        let taskID = "task-plan-1"

        let expectedURL = paths.backgroundChunksDirectory(forTaskID: taskID)
            .appendingPathComponent("handoff_plan.json", isDirectory: false)
        XCTAssertEqual(BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID), expectedURL)
        XCTAssertNil(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))

        let plan = BackgroundHandoffPlan(
            version: 1,
            taskID: taskID,
            totalBytes: 2_950_000_000,
            preHandoffDownloadedBytes: 128_000_000,
            streams: [
                BackgroundHandoffStreamMeta(
                    streamIndex: 0,
                    urlCandidates: ["https://cdn1.example.test/v.m4s", "https://cdn2.example.test/v.m4s"],
                    headers: ["Referer": "https://www.bilibili.com/", "Cookie": "SESSDATA=test"],
                    partFilePath: "/tmp/video.m4s.part",
                    stateFilePath: "/tmp/video.m4s.part.vdstate",
                    totalBytes: 2_800_000_000,
                    preHandoffDownloadedBytes: 128_000_000
                ),
                BackgroundHandoffStreamMeta(
                    streamIndex: 1,
                    urlCandidates: ["https://cdn1.example.test/a.m4s"],
                    headers: ["Referer": "https://www.bilibili.com/"],
                    partFilePath: "/tmp/audio.m4s.part",
                    stateFilePath: "/tmp/audio.m4s.part.vdstate",
                    totalBytes: 150_000_000,
                    preHandoffDownloadedBytes: 0
                )
            ]
        )

        try BackgroundHandoffPlanStore.save(plan, paths: paths)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedURL.path))
        XCTAssertEqual(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths), plan)

        // Verify isExcludedFromBackup = true on work dir, bg dir, and plan file using fresh URLs.
        for path in [
            paths.workDirectory(forTaskID: taskID).path,
            paths.backgroundChunksDirectory(forTaskID: taskID).path,
            expectedURL.path
        ] {
            let freshURL = URL(fileURLWithPath: path)
            let values = try freshURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "Expected isExcludedFromBackup=true for \(path)")
        }

        // Atomic overwrite replaces cleanly and preserves backup exclusion.
        let updatedPlan = BackgroundHandoffPlan(
            version: 1,
            taskID: taskID,
            totalBytes: 2_950_000_000,
            preHandoffDownloadedBytes: 256_000_000,
            streams: [plan.streams[0]]
        )
        try BackgroundHandoffPlanStore.save(updatedPlan, paths: paths)
        XCTAssertEqual(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths), updatedPlan)
        let overwrittenValues = try URL(fileURLWithPath: expectedURL.path)
            .resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(overwrittenValues.isExcludedFromBackup, true)

        // Remove deletes file and is idempotent.
        BackgroundHandoffPlanStore.remove(taskID: taskID, paths: paths)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedURL.path))
        XCTAssertNil(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))
        BackgroundHandoffPlanStore.remove(taskID: taskID, paths: paths)
    }

    func testHandoffPlanStoreToleratesCorruptAndEmptyFiles() throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-HandoffPlanCorrupt")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = StoragePaths.temporary(root: tempRoot)
        let taskID = "task-corrupt"

        let planURL = BackgroundHandoffPlanStore.planURL(paths: paths, taskID: taskID)
        try FileManager.default.createDirectory(
            at: planURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Truncated invalid JSON -> nil, no crash.
        try Data("{ \"version\": 1, \"taskID\":".utf8).write(to: planURL)
        XCTAssertNil(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))

        // Empty file -> nil, no crash.
        try Data().write(to: planURL)
        XCTAssertNil(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))

        // Valid JSON missing required fields -> nil, no crash.
        try Data("{\"unexpected\":true}".utf8).write(to: planURL)
        XCTAssertNil(BackgroundHandoffPlanStore.load(taskID: taskID, paths: paths))
    }

    // MARK: - BackgroundChunkStreamWriter Tests

    func testConcurrentWritesReassembleBitExactSHA256AndDeleteTempsImmediately() async throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-ChunkWriterSHA")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = StoragePaths.temporary(root: tempRoot)

        let taskID = "task-concurrent"
        let workDir = paths.workDirectory(forTaskID: taskID)
        let bgDir = paths.backgroundChunksDirectory(forTaskID: taskID)
        try FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)

        // 1.5 MB deterministic payload split into 10 chunks (including non-aligned remainder).
        let totalSize = 1_500_000
        let originalData = Self.deterministicData(length: totalSize)
        let expectedSHA256 = Self.sha256Hex(of: originalData)

        // Pre-populate first 200 KB in `.part` to verify existing bytes outside chunk ranges stay untouched.
        let partURL = workDir.appendingPathComponent("video.m4s.part", isDirectory: false)
        var partial = Data(count: totalSize)
        partial.replaceSubrange(0..<200_000, with: originalData.subdata(in: 0..<200_000))
        try partial.write(to: partURL)

        let ranges = BackgroundChunkSlicer.sliceRanges(
            [BackgroundChunkRange(streamIndex: 0, startOffset: 200_000, endOffset: Int64(totalSize))],
            maxChunkBytes: 150_000
        )
        XCTAssertEqual(ranges.count, 9)

        // Create all `.bin` files on disk, then submit them concurrently in reversed/shuffled order.
        var jobs: [(url: URL, start: Int64, end: Int64)] = []
        for (idx, range) in ranges.enumerated() {
            let binURL = bgDir.appendingPathComponent("chunk_\(idx).bin", isDirectory: false)
            let slice = originalData.subdata(in: Int(range.startOffset)..<Int(range.endOffset))
            try slice.write(to: binURL)
            jobs.append((binURL, range.startOffset, range.endOffset))
        }

        // Use a small 16 KB buffer to force multi-iteration streaming per chunk.
        let writer = BackgroundChunkStreamWriter(bufferSize: 16 * 1024)
        try await withThrowingTaskGroup(of: URL.self) { group in
            for job in jobs.reversed() {
                group.addTask {
                    try await writer.writeChunkAndDeleteTemp(
                        localFileURL: job.url,
                        toPartPath: partURL.path,
                        startOffset: job.start,
                        endOffset: job.end
                    )
                    // Temp `.bin` must be deleted immediately upon return.
                    XCTAssertFalse(
                        FileManager.default.fileExists(atPath: job.url.path),
                        "Temp file \(job.url.lastPathComponent) must be deleted immediately after flush"
                    )
                    return job.url
                }
            }
            var completedCount = 0
            for try await _ in group {
                completedCount += 1
            }
            XCTAssertEqual(completedCount, jobs.count)
        }

        let reassembled = try Data(contentsOf: partURL)
        XCTAssertEqual(reassembled.count, originalData.count)
        XCTAssertEqual(Self.sha256Hex(of: reassembled), expectedSHA256)
    }

    func testOutOfOrderWritesCreateNewPartFileAndMatchSHA256() async throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-ChunkWriterNewPart")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let totalSize = 600_000
        let originalData = Self.deterministicData(length: totalSize)
        let partURL = tempRoot.appendingPathComponent("nested/new_stream.part", isDirectory: false)
        let writer = BackgroundChunkStreamWriter() // default 256 KB buffer

        // Write second half BEFORE first half to verify sparse seek + fill on a brand-new `.part` file.
        let secondBin = tempRoot.appendingPathComponent("second.bin", isDirectory: false)
        let firstBin = tempRoot.appendingPathComponent("first.bin", isDirectory: false)
        try originalData.subdata(in: 300_000..<totalSize).write(to: secondBin)
        try originalData.subdata(in: 0..<300_000).write(to: firstBin)

        try await writer.writeChunkAndDeleteTemp(
            localFileURL: secondBin,
            toPartPath: partURL.path,
            startOffset: 300_000,
            endOffset: Int64(totalSize)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondBin.path))

        try await writer.writeChunkAndDeleteTemp(
            localFileURL: firstBin,
            toPartPath: partURL.path,
            startOffset: 0,
            endOffset: 300_000
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstBin.path))

        let reassembled = try Data(contentsOf: partURL)
        XCTAssertEqual(Self.sha256Hex(of: reassembled), Self.sha256Hex(of: originalData))
    }

    func testByteLengthMismatchRejectsWriteAndPreservesTempFile() async throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-ChunkWriterMismatch")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let writer = BackgroundChunkStreamWriter()
        let partURL = tempRoot.appendingPathComponent("video.part", isDirectory: false)

        // Short temp file: expected 1000 bytes, actual 500 bytes.
        let shortBin = tempRoot.appendingPathComponent("short.bin", isDirectory: false)
        try Data(repeating: 0xAA, count: 500).write(to: shortBin)
        do {
            try await writer.writeChunkAndDeleteTemp(
                localFileURL: shortBin,
                toPartPath: partURL.path,
                startOffset: 0,
                endOffset: 1000
            )
            XCTFail("Expected byteLengthMismatch for short temp file")
        } catch let error as BackgroundChunkWriterError {
            XCTAssertEqual(error, .byteLengthMismatch(expected: 1000, actual: 500))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: shortBin.path), "Temp .bin must be preserved on mismatch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path), ".part must not be written on mismatch")

        // Oversized temp file: expected 1000 bytes, actual 1200 bytes.
        let longBin = tempRoot.appendingPathComponent("long.bin", isDirectory: false)
        try Data(repeating: 0xBB, count: 1200).write(to: longBin)
        do {
            try await writer.writeChunkAndDeleteTemp(
                localFileURL: longBin,
                toPartPath: partURL.path,
                startOffset: 0,
                endOffset: 1000
            )
            XCTFail("Expected byteLengthMismatch for oversized temp file")
        } catch let error as BackgroundChunkWriterError {
            XCTAssertEqual(error, .byteLengthMismatch(expected: 1000, actual: 1200))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: longBin.path), "Temp .bin must be preserved on mismatch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path))

        // Invalid range preserves temp file.
        do {
            try await writer.writeChunkAndDeleteTemp(
                localFileURL: shortBin,
                toPartPath: partURL.path,
                startOffset: 100,
                endOffset: 100
            )
            XCTFail("Expected invalidRange")
        } catch let error as BackgroundChunkWriterError {
            XCTAssertEqual(error, .invalidRange(startOffset: 100, endOffset: 100))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: shortBin.path))

        // Missing source file throws sourceFileMissing.
        let missingBin = tempRoot.appendingPathComponent("missing.bin", isDirectory: false)
        do {
            try await writer.writeChunkAndDeleteTemp(
                localFileURL: missingBin,
                toPartPath: partURL.path,
                startOffset: 0,
                endOffset: 100
            )
            XCTFail("Expected sourceFileMissing")
        } catch let error as BackgroundChunkWriterError {
            XCTAssertEqual(error, .sourceFileMissing(path: missingBin.path))
        }
    }

    func testEnsureFlushedToPartCrashRecoveryPaths() async throws {
        let tempRoot = try makeTempRoot(prefix: "CoreKit-ChunkWriterRecovery")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let writer = BackgroundChunkStreamWriter(bufferSize: 4096)
        let partURL = tempRoot.appendingPathComponent("recover.part", isDirectory: false)
        let payload = Self.deterministicData(length: 20_000)

        // 1. Crash BEFORE flush: localFilePath != nil and `.bin` still on disk -> flushes & deletes `.bin`.
        let binURL = tempRoot.appendingPathComponent("chunk_1.bin", isDirectory: false)
        try payload.write(to: binURL)
        let unFlushedRecord = BackgroundChunkRecord(
            id: 1,
            taskID: "t1",
            streamIndex: 0,
            partFilePath: partURL.path,
            startOffset: 0,
            endOffset: 20_000,
            state: .completed,
            localFilePath: binURL.path
        )
        let flushedFromBin = try await writer.ensureFlushedToPart(chunk: unFlushedRecord)
        XCTAssertTrue(flushedFromBin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))
        XCTAssertEqual(try Data(contentsOf: partURL), payload)

        // 2. Crash AFTER flush (`localFilePath == nil`): `.part` exists with length >= endOffset -> true.
        let alreadyFlushedOK = BackgroundChunkRecord(
            id: 2,
            taskID: "t1",
            streamIndex: 0,
            partFilePath: partURL.path,
            startOffset: 0,
            endOffset: 20_000,
            state: .completed,
            localFilePath: nil
        )
        let okAlreadyFlushed = try await writer.ensureFlushedToPart(chunk: alreadyFlushedOK)
        XCTAssertTrue(okAlreadyFlushed)

        // 3. `localFilePath == nil` when `.part` is shorter than `endOffset` -> false.
        let truncatedRecord = BackgroundChunkRecord(
            id: 3,
            taskID: "t1",
            streamIndex: 0,
            partFilePath: partURL.path,
            startOffset: 10_000,
            endOffset: 30_000,
            state: .completed,
            localFilePath: nil
        )
        let okTruncated = try await writer.ensureFlushedToPart(chunk: truncatedRecord)
        XCTAssertFalse(okTruncated)

        // 4. `localFilePath == nil` when `.part` does not exist -> false.
        let missingPartRecord = BackgroundChunkRecord(
            id: 4,
            taskID: "t1",
            streamIndex: 0,
            partFilePath: tempRoot.appendingPathComponent("nonexistent.part").path,
            startOffset: 0,
            endOffset: 1000,
            state: .completed,
            localFilePath: nil
        )
        let okMissingPart = try await writer.ensureFlushedToPart(chunk: missingPartRecord)
        XCTAssertFalse(okMissingPart)

        // 5. `localFilePath != nil` when `.bin` is missing -> false.
        let missingBinRecord = BackgroundChunkRecord(
            id: 5,
            taskID: "t1",
            streamIndex: 0,
            partFilePath: partURL.path,
            startOffset: 0,
            endOffset: 1000,
            state: .completed,
            localFilePath: tempRoot.appendingPathComponent("gone.bin").path
        )
        let okMissingBin = try await writer.ensureFlushedToPart(chunk: missingBinRecord)
        XCTAssertFalse(okMissingBin)

        // 6. Whole-file sentinel (`endOffset == -1`) -> false (handled separately by PR 4).
        let wholeFileRecord = BackgroundChunkRecord(
            id: 6,
            taskID: "t1",
            streamIndex: 1,
            partFilePath: partURL.path,
            startOffset: 0,
            endOffset: -1,
            state: .completed,
            localFilePath: nil
        )
        let okWholeFile = try await writer.ensureFlushedToPart(chunk: wholeFileRecord)
        XCTAssertFalse(okWholeFile)
    }

    @MainActor
    func testStreamWriterExecutesOffMainThreadWhenInvokedFromMainActor() async throws {
        XCTAssertTrue(Thread.isMainThread)
        let tempRoot = try makeTempRoot(prefix: "CoreKit-ChunkWriterMainActor")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let binURL = tempRoot.appendingPathComponent("main.bin", isDirectory: false)
        let partURL = tempRoot.appendingPathComponent("main.part", isDirectory: false)
        let data = Self.deterministicData(length: 8192)
        try data.write(to: binURL)

        let writer = BackgroundChunkStreamWriter()
        // `dispatchPrecondition(condition: .notOnQueue(.main))` inside the actor verifies off-main execution.
        try await writer.writeChunkAndDeleteTemp(
            localFileURL: binURL,
            toPartPath: partURL.path,
            startOffset: 0,
            endOffset: Int64(data.count)
        )
        XCTAssertEqual(try Data(contentsOf: partURL), data)
    }

    // MARK: - Helpers

    private func makeTempRoot(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func deterministicData(length: Int) -> Data {
        var bytes = Data(count: length)
        bytes.withUnsafeMutableBytes { rawBuffer in
            let ptr = rawBuffer.bindMemory(to: UInt8.self)
            var state: UInt64 = 0x5EED_CAFE_1234_5678
            for i in 0..<length {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                ptr[i] = UInt8((state >> 56) & 0xFF)
            }
        }
        return bytes
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
