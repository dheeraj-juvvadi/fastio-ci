import Foundation
import Testing
@testable import Fastio

struct DownloadStorageRequestTests {
    @Test func completedAndParallelFilesAreCountedOnlyOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ranges = ParallelFileTransfer.folder(folder.appendingPathComponent("current.part"))
        try FileManager.default.createDirectory(at: ranges, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(repeating: 1, count: 4).write(to: folder.appendingPathComponent("saved"))
        try Data(repeating: 1, count: 12).write(to: folder.appendingPathComponent("saved.part"))
        try Data(repeating: 1, count: 3).write(to: folder.appendingPathComponent("current.part"))
        for name in ["0", "2"] {
            try Data(repeating: 1, count: 5).write(to: ranges.appendingPathComponent(name))
        }
        var saved = DownloadItem(title: "A", fileName: "saved")
        saved.state = .completed
        let current = DownloadItem(title: "B", fileName: "current")
        let missing = DownloadItem(title: "C", fileName: "missing")
        let request = DownloadStorageRequest(folder: folder, files: [saved, current, missing].map(DownloadStorageRequest.File.init))
        let first = await request.measure()
        #expect(first == 14)
        try Data(repeating: 1, count: 18).write(to: folder.appendingPathComponent("current.part"))
        let second = await request.measure()
        #expect(second == 22)
    }

    @Test func progressIsCheapAndReplacementsAreDistinct() {
        let directory = FileManager.default.temporaryDirectory
        var item = DownloadItem(title: "A", fileName: "movie")
        func sample(_ root: URL) -> DownloadStorageRequest {
            DownloadStorageRequest(folder: root, files: [.init(item)])
        }
        let request = sample(directory)
        item.bytesReceived += 5
        #expect(sample(directory) == request)
        #expect(sample(directory.appendingPathComponent("other")) != request)
        item.state = .completed
        #expect(sample(directory) != request)
        item.state = .queued
        item.id = UUID()
        #expect(sample(directory) != request)
    }
}
