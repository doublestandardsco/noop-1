import Foundation
import Security
import WhoopProtocol
import WhoopStore

/// Fork-only: pulls the owner's Garmin readings and scale weights from their own server.
/// Nothing is contacted until an address and token are saved in Data Sources.
@MainActor
final class MyServer: ObservableObject {
    static let shared = MyServer()
    /// Its own source, so replacing or removing it never touches a Garmin file import or Apple Health.
    nonisolated static let source = "garmin-server"

    struct Login: Codable { let url: URL; let token: String }

    /// The reply of `GET <server>/api/v1/app`. Times are unix seconds, days are yyyy-MM-dd.
    struct Export: Decodable {
        struct Day: Decodable { let day: String; let restingHr, steps, activeKcal: Double? }
        struct Hrv: Decodable { let day: String; let ms: Double? }
        struct Sleep: Decodable {
            let day: String; let start, end: Int
            let asleepMin, deepMin, lightMin, remMin, awakeMin, respRate, spo2: Double?
        }
        struct Workout: Decodable {
            let start, end: Int; let sport: String?
            let durationS, energyKcal, avgHr, maxHr, distanceM: Double?
        }
        struct Weight: Decodable { let at: Int; let kg: Double }
        let days: [Day], hrv: [Hrv], sleeps: [Sleep], workouts: [Workout], weights: [Weight]
        let heartRate: [[Int]]
        /// Every day the server knows. The reply is the whole history, so a day missing here was removed.
        var dayKeys: Set<String> { Set(days.map(\.day) + hrv.map(\.day) + sleeps.map(\.day)) }
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    @Published private(set) var busy = false
    @Published private(set) var isConnected = MyServer.login() != nil
    @Published var status: String?
    private var lastSync = Date.distantPast

    // MARK: Sync

    /// Reject anything but a plain https address, so the token can never travel unencrypted.
    nonisolated static func serverURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    func connect(address: String, token: String, model: AppModel) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy else { return }
        guard let url = Self.serverURL(address), !token.isEmpty else {
            status = String(localized: "Enter the https address and the token."); return
        }
        await sync(Login(url: url, token: token), model: model, saving: true)
    }

    /// Runs on every app open, at most once per 15 minutes: the server itself updates hourly.
    func syncIfDue(model: AppModel) async {
        guard Date().timeIntervalSince(lastSync) > 900 else { return }
        await syncNow(model: model)
    }

    func syncNow(model: AppModel) async {
        guard !busy, let login = Self.login() else { return }
        await sync(login, model: model, saving: false)
    }

    private func sync(_ login: Login, model: AppModel, saving: Bool) async {
        busy = true
        defer { busy = false }
        status = String(localized: "Syncing…")
        do {
            let export = try await Self.fetch(login)
            guard let store = await model.repo.storeHandle() else {
                throw Failure(errorDescription: String(localized: "No local store."))
            }
            if saving {   // before any data, so imported data always has a Disconnect button
                guard Self.store(login) else {
                    throw Failure(errorDescription: String(localized: "Could not save the token."))
                }
                isConnected = true
            }
            try await Self.save(export, into: store)
            lastSync = Date()
            await model.repo.refresh()
            // The first sync scores all of the history, later ones the engine's usual recent window.
            let span = export.dayKeys.min().map { Self.daysSince($0) } ?? 0
            // A request made during another pass is queued as a 21-day one, which would lose the history.
            while saving, model.intelligence.computing { try await Task.sleep(nanoseconds: 500_000_000) }
            await model.intelligence.analyzeRecent(maxDays: saving ? min(4_000, max(21, span)) : 21,
                                                   preserveUnscoredHistory: saving)
            let nights = export.sleeps.count, workouts = export.workouts.count, weights = export.weights.count
            status = String(localized: "Synced \(nights) nights, \(workouts) workouts and \(weights) weights.")
        } catch {
            status = error.localizedDescription
        }
    }

    func disconnect(model: AppModel) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            guard let store = await model.repo.storeHandle() else {
                throw Failure(errorDescription: String(localized: "No local store."))
            }
            try await Self.remove(from: store)
        } catch {
            status = error.localizedDescription; return   // still connected, so it can be tried again
        }
        let deleted = SecItemDelete(Self.keychain as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            status = String(localized: "Could not remove the saved token. Try again."); return
        }
        isConnected = false
        status = String(localized: "Disconnected.")
        await model.repo.refresh()
        await model.intelligence.analyzeRecent()
    }

    nonisolated private static func fetch(_ login: Login) async throws -> Export {
        var request = URLRequest(url: login.url.appendingPathComponent("api/v1/app"),
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.setValue("Bearer \(login.token)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)   // keeps health data out of the on-disk cache
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw Failure(errorDescription: code == 401 || code == 403
                ? String(localized: "The server did not accept this token.")
                : String(localized: "The server answered with error \(code)."))
        }
        return try JSONDecoder().decode(Export.self, from: data)
    }

    /// The token goes to the saved address and nowhere else.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: Save

    /// Replaces the last copy with the server's full history, so its corrections and removals arrive too.
    /// shortcut: not one transaction, so an interrupted sync shows gaps until the next app open repeats it.
    /// Writes raw readings only. Charge, Effort and Rest are NOOP's own work, done afterwards.
    ///
    /// The source is deliberately NOT registered as a device. A registered device with heart rate can own a
    /// day in the strap scoring loop, which would drop Garmin's overnight HRV and leave Charge empty.
    nonisolated static func save(_ export: Export, into store: WhoopStore) async throws {
        guard !export.days.isEmpty else {   // an emptied server must not empty the phone
            throw Failure(errorDescription: String(localized: "The server has no Garmin days yet. Nothing was changed."))
        }
        try await removeScores(from: store, keeping: export.dayKeys)
        try await store.deleteAllData(deviceId: source, keepingScoreSources: true)
        let days = Dictionary(export.days.map { ($0.day, $0) }, uniquingKeysWith: { $1 })
        let hrv = Dictionary(export.hrv.map { ($0.day, $0.ms) }, uniquingKeysWith: { $1 })
        let nights = Dictionary(export.sleeps.map { ($0.day, $0) }, uniquingKeysWith: { $1 })
        _ = try await store.upsertDailyMetrics(export.dayKeys.sorted().map { day in
            let d = days[day], s = nights[day]
            return DailyMetric(day: day, totalSleepMin: s?.asleepMin, efficiency: s.flatMap(efficiency),
                               deepMin: s?.deepMin, remMin: s?.remMin, lightMin: s?.lightMin, disturbances: nil,
                               restingHr: whole(d?.restingHr), avgHrv: hrv[day] ?? nil, recovery: nil, strain: nil,
                               exerciseCount: nil, spo2Pct: s?.spo2, respRateBpm: s?.respRate,
                               steps: whole(d?.steps), activeKcalEst: d?.activeKcal)
        }, deviceId: source)

        // Garmin gives minutes per stage but no timeline, so store the minutes form the Sleep tab also reads.
        _ = try await store.upsertSleepSessions(export.sleeps.filter { $0.end > $0.start }.map { s in
            let stages = ["awake": s.awakeMin, "light": s.lightMin, "deep": s.deepMin, "rem": s.remMin]
                .compactMapValues { $0 }
            let json = stages.isEmpty ? nil : try String(data: JSONEncoder().encode(stages), encoding: .utf8)
            return CachedSleepSession(startTs: s.start, endTs: s.end, efficiency: efficiency(s),
                                      restingHr: whole(days[s.day]?.restingHr), avgHrv: hrv[s.day] ?? nil,
                                      stagesJSON: json)
        }, deviceId: source)

        let heart = export.heartRate.filter { $0.count == 2 && (25...250).contains($0[1]) }
        _ = try await store.insert(Streams(hr: heart.map { HRSample(ts: $0[0], bpm: $0[1]) }), deviceId: source)

        // "activity-file" is the app's existing label for a workout recorded by another device.
        _ = try await store.upsertWorkouts(export.workouts.filter { $0.end > $0.start }.map { w in
            WorkoutRow(startTs: w.start, endTs: w.end,
                       sport: (w.sport ?? "activity").replacingOccurrences(of: "_", with: " ").capitalized,
                       source: Repository.activityFileSource, durationS: w.durationS, energyKcal: w.energyKcal,
                       avgHr: whole(w.avgHr), maxHr: whole(w.maxHr), strain: nil, distanceM: w.distanceM,
                       zonesJSON: nil, notes: nil, steps: nil)
        }, deviceId: source)

        // Oldest first, so a day keeps its latest weigh-in.
        _ = try await store.upsertMetricSeries(export.weights.filter { (2...400).contains($0.kg) }
            .sorted { $0.at < $1.at }.map {
            MetricPoint(day: Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval($0.at))),
                        key: "weight", value: $0.kg)
        }, deviceId: source)
    }

    /// Removes the server's readings and the scores made from them, but no score another source supplied.
    nonisolated static func remove(from store: WhoopStore) async throws {
        try await removeScores(from: store, keeping: [])
        try await store.deleteAllData(deviceId: source)
    }

    nonisolated private static func removeScores(from store: WhoopStore, keeping days: Set<String>) async throws {
        let scores = "my-whoop-noop"   // where the engine keeps every computed score
        for day in try await store.daysScored(onlyFrom: source, deviceId: scores) where !days.contains(day) {
            _ = try await store.deleteDailyMetrics(deviceId: scores, from: day, to: day)
            _ = try await store.deleteMetricSeriesPoint(deviceId: scores, day: day, key: "sleep_performance")
        }
    }

    nonisolated private static func daysSince(_ day: String) -> Int {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyy-MM-dd"
        return format.date(from: day).map { Int(Date().timeIntervalSince($0) / 86_400) + 1 } ?? 0
    }

    /// Asleep share of time in bed, 0 to 1, the scale the Rest score expects.
    nonisolated private static func efficiency(_ s: Export.Sleep) -> Double? {
        guard let asleep = s.asleepMin, asleep > 0 else { return nil }
        return asleep / (asleep + (s.awakeMin ?? 0))
    }

    nonisolated private static func whole(_ value: Double?) -> Int? { value.flatMap { Int(exactly: $0.rounded()) } }

    // MARK: Login, kept in the Keychain

    nonisolated private static var keychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.noop.my-server", kSecAttrAccount as String: "login"]
    }

    nonisolated private static func store(_ login: Login) -> Bool {
        guard let data = try? JSONEncoder().encode(login) else { return false }
        SecItemDelete(keychain as CFDictionary)
        let item = keychain.merging([kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly],
                                    uniquingKeysWith: { $1 })
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    nonisolated private static func login() -> Login? {
        var item: CFTypeRef?
        let query = keychain.merging([kSecReturnData as String: true], uniquingKeysWith: { $1 })
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Login.self, from: data)
    }
}
