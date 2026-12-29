import Foundation

/// A storage measurement needs only the local filenames and transfer
/// state. Progress callbacks must not restart every filesystem lookup.
struct DownloadStorageRequest: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let name: String
        let state: DownloadState
        let id: UUID

        init(_ item: DownloadItem) {
            name = item.fileName
            state = item.state
            id = item.id
        }

        func bytes(in folder: URL) -> Int64 {
            let complete = state == .completed
            let url = folder.appendingPathComponent(complete ? name : name + ".part", isDirectory: false)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            return complete ? size : max(size, ParallelFileTransfer.retainedBytes(url))
        }
    }

    let folder: URL
    let files: [File]

    func measure() async -> Int64? {
        guard !Task.isCancelled else { return nil }
        guard !files.isEmpty else { return 0 }
        let scan = Task.detached(priority: .utility) { () -> Int64? in
            var total: Int64 = 0
            for file in files {
                guard !Task.isCancelled else { return nil }
                let (next, overflow) = total.addingReportingOverflow(file.bytes(in: folder))
                guard !overflow else { return nil }
                total = next
            }
            return total
        }
        return await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
    }

    static func capacity(of folder: URL) async -> (total: Int64, free: Int64) {
        await Task.detached(priority: .utility) {
            let values = try? folder.resourceValues(forKeys: [
                .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey
            ])
            return (Int64(values?.volumeTotalCapacity ?? 0), values?.volumeAvailableCapacityForImportantUsage ?? 0)
        }.value
    }
}
