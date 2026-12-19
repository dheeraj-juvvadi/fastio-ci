import Foundation
import Testing
@testable import Fastio

struct MusicExportFileTests {
    @Test(arguments: [
        "https://example.invalid/Library.xml", "smb://example.invalid/share/Library.xml",
        "file://example.invalid/Library.xml", "file://localhost/Library.xml",
        "file:////example.invalid/Library.xml", "file:///selection/Library.xml?query",
        "file:///selection/Library.xml#part", "file:///selection/library.musiclibrary",
        "file:///selection/Library.xml/", "file:///selection/bad%00name.xml", "file:///%2Fexample.invalid/test.xml"
    ])
    func rejectsURLShapesBeforeRequestingAccess(_ input: String) throws {
        let value = try #require(URL(string: input))
        #expect(!MusicExportFile.accepts(value))
    }

    @Test func acceptsOnlyTheSelectedLocalRegularXMLFile() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Library.XML", isDirectory: false)
        let bytes = MusicExportFixture.library(MusicExportFixture.song(1))
        try bytes.write(to: url)
        let expected = try MusicExportFixture.preview()
        let read = try await MusicExportFile.read(url)
        #expect(read == expected)
        #expect(try Data(contentsOf: url) == bytes)
        let link = folder.appendingPathComponent("link.xml", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        await #expect(throws: MusicExportIssue.unreadable) { try await MusicExportFile.read(link) }
        let fakeDirectory = folder.appendingPathComponent("directory.xml", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeDirectory, withIntermediateDirectories: false)
        await #expect(throws: MusicExportIssue.unreadable) { try await MusicExportFile.read(fakeDirectory) }
    }

    @Test func emptyAndOversizedFilesAreRejectedBeforeParsing() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Library.xml", isDirectory: false)
        try Data().write(to: url)
        await #expect(throws: MusicExportIssue.invalid) { try await MusicExportFile.read(url) }
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(MusicExportFile.byteLimit + 1))
        try file.close()
        await #expect(throws: MusicExportIssue.tooLarge) { try await MusicExportFile.read(url) }
    }

    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
