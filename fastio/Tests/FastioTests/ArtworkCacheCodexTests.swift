import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import XCTest
import os
@testable import Fastio

/// Session-local protocol only. Every request terminates here, including
/// unexpected hosts. No URLProtocol registration or shared cache is changed.
private final class ArtworkFixtureProtocol: URLProtocol, @unchecked Sendable {
    private struct Record: Sendable {
        var requests: [URL] = []
        var onStart: (@Sendable () -> Void)?
        var pendingResponse: (@Sendable () -> Void)?
    }
    private static let records = OSAllocatedUnfairLock(initialState: [String: Record]())

    static func observe(_ file: String, onStart: @escaping @Sendable () -> Void = {}) {
        records.withLock { $0[file] = Record(onStart: onStart) }
    }

    static func requests(_ file: String) -> [URL] { records.withLock { $0[file]?.requests ?? [] } }
    static func forget(_ file: String) { records.withLock { $0[file] = nil } }
    static func finish(_ file: String) {
        let response = records.withLock { records in
            defer { records[file]?.pendingResponse = nil }
            return records[file]?.pendingResponse
        }
        response?()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let file = url.lastPathComponent
        let started = Self.records.withLock { records in
            records[file]?.requests.append(url)
            if file.hasPrefix("late") {
                records[file]?.pendingResponse = { [weak self] in self?.respond(to: url) }
            }
            return records[file]?.onStart
        }
        started?()
        guard !file.hasPrefix("pending"), !file.hasPrefix("late") else { return }
        respond(to: url)
    }

    private func respond(to url: URL) {
        let file = url.lastPathComponent
        if file.hasPrefix("offline") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let status = file.hasPrefix("denied") ? 403 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor final class ArtworkCacheCodexTests: XCTestCase {
    private let target = CGSize(width: 128, height: 64)

    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("artwork-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func session(privateHeaders: Bool = false) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArtworkFixtureProtocol.self]
        config.urlCache = nil
        if privateHeaders { config.httpAdditionalHeaders = ["X-Artwork-Fixture": "private"] }
        let session = URLSession(configuration: config)
        addTeardownBlock { session.invalidateAndCancel() }
        return session
    }

    private func asset(_ type: String, started: @escaping @Sendable () -> Void = {}) -> String {
        let file = "\(type)-\(UUID()).png"
        ArtworkFixtureProtocol.observe(file, onStart: started)
        addTeardownBlock { ArtworkFixtureProtocol.forget(file) }
        return file
    }

    private func url(_ file: String, _ size: String) -> URL {
        URL(string: "https://image.tmdb.org/t/p/\(size)/\(file)")!
    }

    private func location(_ url: URL, in directory: URL) -> URL {
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key)
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    func testAlternatesAreBoundedAndRequireACanonicalPublicFile() {
        let file = "fiXTure-01_A.jpg"
        let original = url(file, "w500")
        let variants = ImageURLSizer.localTMDBAlternates(for: original, pixelWidth: 330)
        XCTAssertEqual(variants.first, url(file, "w342"))
        XCTAssertEqual(variants.count, 9)
        XCTAssertEqual(Set(variants).count, variants.count)
        XCTAssertFalse(variants.contains(original))
        XCTAssertTrue(variants.allSatisfy { $0.lastPathComponent == file })
        XCTAssertTrue(variants.contains(url(file, "h632")))
        XCTAssertTrue(variants.contains(url(file, "original")))
        let excluded = [
            "https://image.tmdb.org.evil.invalid/t/p/w500/\(file)",
            "http://image.tmdb.org/t/p/w500/\(file)",
            "https://image.tmdb.org:443/t/p/w500/\(file)",
            "https://viewer@image.tmdb.org/t/p/w500/\(file)",
            "https://image.tmdb.org/t/p/w500/folder/\(file)",
            "https://image.tmdb.org/t/p/w500/folder%2F\(file)",
            "https://image.tmdb.org/t/p/unknown/\(file)",
            "https://image.tmdb.org/t/p/w500/\(file)?profile=one",
            "https://image.tmdb.org/t/p/w500/\(file)#crop",
            "https://image.tmdb.org/t/p/w500/manifest.json",
            "https://images.metahub.space/poster/large/tt1/img"
        ]
        for value in excluded {
            let candidate = URL(string: value)!
            XCTAssertTrue(ImageURLSizer.localTMDBAlternates(for: candidate, pixelWidth: 150).isEmpty)
            if candidate.host == "image.tmdb.org" {
                XCTAssertEqual(ImageURLSizer.rewrite(url: candidate, pixelWidth: 150), candidate)
            }
        }
    }

    func testDiskReusePrefersExactThenSufficientTierAndStaysInOneDirectory() async throws {
        let folder = try directory(), other = try directory()
        let file = asset("disk")
        let requested = url(file, "w1280")
        let pipeline = ImagePipeline(directory: folder, session: session())
        try png(width: 120, height: 60).write(to: location(url(file, "w154"), in: folder))
        try png(width: 50, height: 100).write(to: location(url(file, "w92"), in: folder))
        let fallback = await pipeline.diskArtwork(for: requested, targetSize: target, scale: 1)
        let landscape = try XCTUnwrap(fallback?.image)
        XCTAssertGreaterThan(landscape.width, landscape.height)
        try png(width: 64, height: 128).write(to: location(requested, in: folder))
        let preferred = await pipeline.diskArtwork(for: requested, targetSize: target, scale: 1)
        let portrait = try XCTUnwrap(preferred?.image)
        XCTAssertGreaterThan(portrait.height, portrait.width)
        let isolated = ImagePipeline(directory: other, session: session())
        let unrelated = await isolated.diskArtwork(for: requested, targetSize: target, scale: 1)
        XCTAssertNil(unrelated)
        let usage = await pipeline.decodedUsage
        XCTAssertEqual(usage.bytes, 0)
        XCTAssertTrue(ArtworkFixtureProtocol.requests(file).isEmpty)
    }

    func testCorruptOversizedAndLinkedAlternatesAreIgnored() async throws {
        let folder = try directory(), other = try directory()
        let file = asset("bounds")
        let pipeline = ImagePipeline(directory: folder, session: session())
        let requested = url(file, "original")
        try Data("invalid image".utf8).write(to: location(url(file, "w154"), in: folder))
        let linked = location(url(file, "w185"), in: folder)
        let outside = location(url(file, "w185"), in: other)
        try png(width: 80, height: 40).write(to: outside)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
        let huge = location(url(file, "w342"), in: folder)
        try png(width: 80, height: 40).write(to: huge)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try handle.close()
        let missing = await pipeline.diskArtwork(for: requested, targetSize: target, scale: 1)
        XCTAssertNil(missing)
        try png(width: 76, height: 38).write(to: location(url(file, "w500"), in: folder))
        let valid = await pipeline.diskArtwork(for: requested, targetSize: target, scale: 1)
        XCTAssertNotNil(valid)
        XCTAssertTrue(ArtworkFixtureProtocol.requests(file).isEmpty)
    }

    func testOfflineHarnessNeverStartsNetworkEvenForPrefetchOrAMiss() async throws {
        let folder = try directory(), file = asset("snapshot")
        let pipeline = ImagePipeline(directory: folder, session: session(), offlineOnly: true)
        let requested = url(file, "w500")
        await pipeline.prefetch(urls: [requested], targetSize: target, scale: 1)
        let missing = await pipeline.imageBox(for: requested, targetSize: target, scale: 1)
        XCTAssertNil(missing)
        try png(width: 256, height: 128).write(to: location(url(file, "w780"), in: folder))
        let found = await pipeline.imageBox(for: requested, targetSize: target, scale: 1)
        let decoded = try XCTUnwrap(found?.image)
        XCTAssertLessThanOrEqual(max(decoded.width, decoded.height), 128)
        await pipeline.clearDiskCache()
        XCTAssertTrue(FileManager.default.fileExists(atPath: location(url(file, "w780"), in: folder).path))
        XCTAssertTrue(ArtworkFixtureProtocol.requests(file).isEmpty)
    }

    func testUnavailableExactSizeUsesOneRequestWithoutPoisoningThatSize() async throws {
        let folder = try directory(), file = asset("offline")
        let requested = url(file, "original")
        let exact = url(file, "w154")
        let pipeline = ImagePipeline(directory: folder, session: session())
        try png(width: 80, height: 40).write(to: location(url(file, "w500"), in: folder))
        let fallback = await pipeline.imageBox(for: requested, targetSize: target, scale: 1)
        XCTAssertNotNil(fallback)
        XCTAssertEqual(ArtworkFixtureProtocol.requests(file), [exact])
        XCTAssertFalse(FileManager.default.fileExists(atPath: location(exact, in: folder).path))
        try png(width: 40, height: 80).write(to: location(exact, in: folder))
        let later = await pipeline.imageBox(for: requested, targetSize: target, scale: 1)
        let exactImage = try XCTUnwrap(later?.image)
        XCTAssertGreaterThan(exactImage.height, exactImage.width)
        XCTAssertEqual(ArtworkFixtureProtocol.requests(file), [exact])
    }

    func testDeniedAndHeaderBoundRequestsCannotReadPublicAlternates() async throws {
        let folder = try directory(), file = asset("denied")
        let original = url(file, "original")
        try png(width: 80, height: 40).write(to: location(url(file, "w500"), in: folder))
        let ordinary = ImagePipeline(directory: folder, session: session())
        let denied = await ordinary.imageBox(for: original, targetSize: target, scale: 1)
        XCTAssertNil(denied)
        let authenticated = ImagePipeline(directory: folder, session: session(privateHeaders: true))
        let headerBound = await authenticated.diskArtwork(for: url(file, "w500"), targetSize: target, scale: 1)
        XCTAssertNil(headerBound)
        let signed = await ordinary.diskArtwork(for: URL(string: original.absoluteString + "?profile=two")!,
                                               targetSize: target, scale: 1)
        XCTAssertNil(signed)
        XCTAssertEqual(ArtworkFixtureProtocol.requests(file), [url(file, "w154")])
    }

    func testPoolLimitsEvictionAndExpiryWithADeterministicClock() throws {
        let data = try png(width: 64, height: 32)
        let small = try XCTUnwrap(ImagePipeline.decodeArtwork(data: data, maxPixel: 64))
        let slide = CGImageBox(small.image, animation: nil, encodedBytes: small.cost)
        var pool = DecodedArtworkCache(posterLimit: 2 * small.cost, backdropLimit: slide.cost,
                                       posterThreshold: small.cost, posterCount: 2)
        let start = ContinuousClock.now
        pool.insert(small, for: "first", at: start)
        pool.insert(small, for: "second", at: start + .milliseconds(1))
        _ = pool.value(for: "first", at: start + .milliseconds(2))
        pool.insert(small, for: "third", at: start + .milliseconds(3))
        pool.insert(slide, for: "hero", at: start + .milliseconds(4))
        pool.insert(slide, for: "other-hero", at: start + .milliseconds(5))
        XCTAssertNil(pool.value(for: "second"))
        XCTAssertNil(pool.value(for: "hero"))
        let oversized = CGImageBox(small.image, animation: nil, encodedBytes: slide.cost)
        pool.insert(oversized, for: "oversized", at: start + .milliseconds(6))
        XCTAssertNil(pool.value(for: "oversized"))
        XCTAssertEqual(pool.usage.count, 3)
        XCTAssertEqual(pool.usage.bytes, 2 * small.cost + slide.cost)
        pool.expire(before: start + .milliseconds(4))
        XCTAssertEqual(pool.usage.count, 1)
        XCTAssertEqual(pool.usage.bytes, slide.cost)
        pool.removeAll()
        XCTAssertEqual(pool.usage.bytes, 0)
    }

    func testPrivateDataIsContentBoundAndSuspensionDropsOnlyDecodedStorage() async throws {
        let folder = try directory()
        let pipeline = ImagePipeline(directory: folder, session: session())
        let wide = try png(width: 120, height: 60), tall = try png(width: 60, height: 120)
        let original = await pipeline.imageBox(from: wide, cacheKey: "poster", targetSize: target, scale: 1)
        let second = await pipeline.imageBox(from: tall, cacheKey: "poster", targetSize: target, scale: 1)
        XCTAssertFalse(original === second)
        let portrait = try XCTUnwrap(second?.image)
        XCTAssertGreaterThan(portrait.height, portrait.width)
        let before = await pipeline.decodedUsage
        XCTAssertGreaterThan(before.bytes, 0)
        await pipeline.setBrowseSuspended(true)
        _ = await pipeline.imageBox(from: wide, cacheKey: "poster", targetSize: target, scale: 1)
        let hidden = await pipeline.decodedUsage
        XCTAssertEqual(hidden.bytes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        await pipeline.setBrowseSuspended(false)
        _ = await pipeline.imageBox(from: wide, cacheKey: "poster", targetSize: target, scale: 1)
        let restored = await pipeline.decodedUsage
        XCTAssertGreaterThan(restored.bytes, 0)
        print("ARTWORK-CACHE private decoded bytes active=\(before.bytes) hidden=\(hidden.bytes) restored=\(restored.bytes)")
    }

    func testProfileSwitchCancelsPendingWaiters() async throws {
        let started = expectation(description: "started an isolated image request")
        let file = asset("pending") { started.fulfill() }
        let pipeline = ImagePipeline(directory: try directory(), session: session())
        let requested = url(file, "w500")
        let task = Task { await pipeline.imageBox(for: requested, targetSize: target, scale: 1) }
        await fulfillment(of: [started], timeout: 2)
        await pipeline.profileChanged()
        let value = await task.value
        XCTAssertNil(value)
        let usage = await pipeline.decodedUsage
        XCTAssertEqual(usage.count, 0)
    }

    func testLateResultCannotRefillPurgedMemoryAndDiskRestoreDoesNotRefetch() async throws {
        let started = expectation(description: "started isolated slow image")
        let file = asset("late") { started.fulfill() }
        let folder = try directory(), http = session()
        let pipeline = ImagePipeline(directory: folder, session: http)
        let requested = url(file, "w500")
        let task = Task { await pipeline.imageBox(for: requested, targetSize: target, scale: 1) }
        await fulfillment(of: [started], timeout: 2)
        await pipeline.purgeDecoded()
        ArtworkFixtureProtocol.finish(file)
        let value = await task.value
        XCTAssertNotNil(value)
        let usage = await pipeline.decodedUsage
        XCTAssertEqual(usage.bytes, 0)
        let reloaded = await ImagePipeline(directory: folder, session: http).imageBox(for: requested, targetSize: target, scale: 1)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(ArtworkFixtureProtocol.requests(file).count, 1)
    }

    func testVisibilityDoesNotDependOnWindowFocusOrExposeAHiddenTab() {
        XCTAssertTrue(ArtworkRetention.permitsView(tab: true, screenActive: false, suspended: false, offscreenHost: false))
        XCTAssertFalse(ArtworkRetention.permitsView(tab: false, screenActive: true, suspended: false, offscreenHost: false))
        XCTAssertFalse(ArtworkRetention.permitsView(tab: true, screenActive: true, suspended: true, offscreenHost: false))
        XCTAssertFalse(ArtworkRetention.permitsView(tab: nil, screenActive: false, suspended: false, offscreenHost: false))
        XCTAssertTrue(ArtworkRetention.permitsView(tab: nil, screenActive: false, suspended: false, offscreenHost: true))
        XCTAssertFalse(ArtworkRetention.permitsView(tab: false, screenActive: true, suspended: false, offscreenHost: true))
    }
}
