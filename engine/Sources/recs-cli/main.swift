import FastioRecs
import Foundation

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

@main
struct RecsCLI {
    static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            FileHandle.standardError.write(Data(("recs-cli: " + String(describing: error) + "\n").utf8))
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first, command != "--help" else {
            print("recs-cli ingest|enrich|recommend|backtest|metric-v2|tune|held-out [--root path] [--profile id] [--letterboxd user] [--date ISO8601]")
            return
        }
        var options = [String: String]()
        var remaining = arguments.dropFirst()
        while let key = remaining.popFirst() {
            guard key.hasPrefix("--"), let value = remaining.popFirst() else { throw CLIError("Expected --option value") }
            options[String(key.dropFirst(2))] = value
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let defaultRoot = cwd.lastPathComponent == "engine" ? cwd.deletingLastPathComponent() : cwd
        let root = options["root"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultRoot
        let engine = root.appending(path: "engine")
        let defaultState = engine.appending(path: "state")
        let state = options["state"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultState
        let cache = options["cache"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultState.appending(path: "cache")
        let store = try RecsStore(at: state.appending(path: "recs.sqlite"))
        let pipeline = DataPipeline(store: store, cache: cache,
                                    tmdbKey: root.appending(path: "secrets/tmdb.key"),
                                    nightlyBudget: options["budget"].flatMap(Int.init) ?? 300,
                                    tmdbCounter: defaultState.appending(path: "cache/tmdb/attempts"))
        let now: Date
        if let input = options["date"] {
            let source = input.count == 10 ? input + "T00:00:00Z" : input
            guard let parsed = try? Date(source, strategy: .iso8601) else { throw CLIError("Invalid ISO 8601 --date") }
            now = parsed
        } else { now = .now }
        switch command {
        case "ingest":
            let summary = try await pipeline.ingest(directory: root.appending(path: "data"),
                personalProfile: options["profile"], letterboxdUser: options["letterboxd"],
                letterboxdExport: options["letterboxd-export"].map { URL(fileURLWithPath: $0) })
            try emit(summary)
            try emit(await pipeline.usage())
        case "enrich":
            if options["embeddings-only"] == "true" {
                try emit(["embedded": await pipeline.enrichEmbeddings(limit: options["limit"].flatMap(Int.init) ?? 150)])
            } else {
                guard let profile = options["profile"] else { throw CLIError("enrich requires --profile") }
                try emit(await pipeline.enrich(profile: profile, letterboxdUser: options["letterboxd"], now: now,
                    includeCommunity: options["community"] != "false"))
                try emit(await pipeline.usage())
            }
        case "moctale-open":
            try await VisibleMoctaleImport().openOwnRatingsWithPresentUser(confirmed: options["present"] == "true")
        case "moctale-import":
            guard let profile = options["profile"], let filename = options["own-ratings"] else {
                throw CLIError("moctale-import requires --profile and --own-ratings for a user-provided export")
            }
            let file = URL(fileURLWithPath: filename)
            let source = VisibleMoctaleImport()
            let data = try Data(contentsOf: file)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let rows = file.pathExtension == "json" ? try decoder.decode([VisibleMoctaleImport.Rating].self, from: data)
                : source.ratings(in: String(decoding: data, as: UTF8.self))
            guard !rows.isEmpty else { throw CLIError("The supplied own-ratings export has no recognized entries") }
            try emit(["imported": await pipeline.ingestMoctale(rows, profile: profile, now: now)])
            try emit(await pipeline.usage())
        case "recommend":
            guard let profile = options["profile"] else { throw CLIError("recommend requires --profile") }
            let engine = RecommendationEngine(store: store, profile: profile)
            if let result = try await engine.run(now: now, weeklyTune: options["tune"] == "true",
                                                  limit: options["limit"].flatMap(Int.init) ?? 30) {
                try emit(result)
            }
        case "metric-v2":
            guard let profile = options["profile"] else { throw CLIError("Metric v2 requires --profile") }
            let snapshot = try await store.metricV2Snapshot(profile: profile, includeTimePool: false)
            let tuning = try await store.configuration(profile: profile) ?? Tuning()
            try emit(Recommender().metricV2(snapshot, tuning: tuning, now: now))
        case "tune", "held-out":
            guard let profile = options["profile"] else { throw CLIError("Rolling evaluation requires --profile") }
            let recommender = Recommender()
            if command == "tune" {
                let catalogue = try await store.metricV2Snapshot(profile: profile)
                let current = try await store.configuration(profile: profile) ?? Tuning()
                let result = recommender.metricV2Tuning(catalogue, from: current, now: now)
                guard !result.trials.isEmpty else { throw CLIError("At least four usable windows are required") }
                try await store.saveMetricV2Selection(result.chosen, asOf: now, profile: profile)
                try emit(result)
            } else {
                guard let selection = try await store.metricV2Selection(profile: profile) else {
                    throw CLIError("Run tune on the development folds first")
                }
                if options["date"] != nil && now != selection.asOf {
                    throw CLIError("The held-out cutoff follows the saved tuning run")
                }
                if let saved = try await store.metricV2HeldOutReceipt(profile: profile, asOf: selection.asOf, revision: 4) {
                    try emit(saved)
                } else {
                    let snapshot = try await store.rankingSnapshot(profile: profile, historicalCandidates: true)
                    guard let result = recommender.satisfactionHeldOut(snapshot, tuning: selection.tuning, now: selection.asOf)
                    else { throw CLIError("The reserved window has no usable outcome") }
                    try await store.saveMetricV2HeldOutReceipt(result, profile: profile, asOf: selection.asOf, revision: 4)
                    try emit(result)
                }
            }
        case "backtest":
            let profiles: [String]
            if let profile = options["profile"] { profiles = [profile] }
            else { profiles = try await store.profiles() }
            guard !profiles.isEmpty else { throw CLIError("No ingested profiles") }
            if options["legacy"] == "true" {
                var reports = [String: BacktestReport]()
                for profile in profiles {
                    let snapshot = try await store.rankingSnapshot(profile: profile, historicalCandidates: true)
                    let tuning = try await store.configuration(profile: profile) ?? Tuning()
                    reports[profile] = await Recommender().backtest(snapshot, tuning: tuning, now: now)
                }
                try emit(reports)
            } else {
                var reports = [String: [SatisfactionFold]]()
                for profile in profiles {
                    let snapshot = try await store.rankingSnapshot(profile: profile, historicalCandidates: true)
                    let tuning = try await store.configuration(profile: profile) ?? Tuning()
                    reports[profile] = Recommender().satisfactionDevelopment(snapshot, tuning: tuning, now: now)
                }
                try emit(reports)
            }
        default:
            throw CLIError("Unknown command: \(command)")
        }
    }

    static func emit(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }
}
