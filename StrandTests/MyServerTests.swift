import XCTest
import WhoopStore
import StrandAnalytics
@testable import Strand

/// The server's reply, through the real store and scoring engine. All readings are invented.
@MainActor
final class MyServerTests: XCTestCase {
    private let midnight = Calendar.current.startOfDay(for: Date())

    private func start(_ daysBack: Int) -> Int {
        Int(Calendar.current.date(byAdding: .day, value: -daysBack, to: midnight)!.timeIntervalSince1970)
    }
    private func key(_ daysBack: Int) -> String {
        Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(start(daysBack) + 43_200)))
    }

    /// `nights` complete days ending yesterday: a night, HRV, and a reading every 2 minutes with a hard hour.
    private func export(nights: Int) throws -> MyServer.Export {
        let back = Array((1...nights).reversed())
        let reply: [String: Any] = [
            "days": back.map { ["day": key($0), "restingHr": 52.0, "steps": 8000.0] as [String: Any] },
            "hrv": back.map { ["day": key($0), "ms": 45.0 + Double($0 % 3)] as [String: Any] },
            "sleeps": back.map { ["day": key($0), "start": start($0) - 3_600, "end": start($0) + 25_200,
                                  "asleepMin": 450.0, "deepMin": 90.0, "lightMin": 260.0, "remMin": 100.0,
                                  "awakeMin": 30.0] as [String: Any] },
            "workouts": [["start": start(1) + 36_000, "end": start(1) + 39_600, "sport": "strength_training",
                          "avgHr": 165.4] as [String: Any]],
            "weights": [["at": start(1) + 30_000, "kg": 12.04], ["at": start(1) + 20_000, "kg": 15.0]] as [[String: Any]],
            "heartRate": back.flatMap { day in
                (0..<720).map { [start(day) + $0 * 120, (300..<330).contains($0) ? 170 : 60] }
            },
        ]
        return try JSONDecoder().decode(MyServer.Export.self, from: JSONSerialization.data(withJSONObject: reply))
    }

    private func score(nights: Int) async throws -> (store: WhoopStore, repo: Repository, rows: [DailyMetric]) {
        let store = try await WhoopStore.inMemory()
        let export = try export(nights: nights)
        try await MyServer.save(export, into: store)
        try await MyServer.save(export, into: store)   // a repeat sync must not add anything
        let repo = Repository(deviceId: "my-whoop")
        repo.setStoreForTesting(store)
        await IntelligenceEngine(repo: repo, profile: ProfileStore(), deviceId: "my-whoop").analyzeRecent()
        let rows = try await store.dailyMetrics(deviceId: "my-whoop-noop", from: key(nights), to: key(1))
        return (store, repo, rows)
    }

    func testEffortAndRestAppearBeforeChargeHasEnoughNights() async throws {
        let (store, _, rows) = try await score(nights: 2)
        XCTAssertEqual(rows.map(\.day), [key(2), key(1)])
        for row in rows {
            XCTAssertNil(row.recovery, "two nights are not enough for Charge")
            XCTAssertGreaterThan(row.strain ?? 0, 0)
            XCTAssertEqual(row.avgHrv != nil, true)
        }
        let rest = try await store.metricSeries(deviceId: "my-whoop-noop", key: "sleep_performance",
                                                from: key(2), to: key(1))
        XCTAssertEqual(rest.count, 2)
    }

    func testChargeScoresOnceThereAreEnoughNights() async throws {
        let (_, repo, rows) = try await score(nights: 12)
        let latest = try XCTUnwrap(rows.last)
        XCTAssertEqual(latest.day, key(1))
        XCTAssertNotNil(latest.recovery)
        XCTAssertGreaterThan(latest.strain ?? 0, 0)
        XCTAssertEqual(latest.efficiency ?? 0, 450.0 / 480.0, accuracy: 0.001)

        let nights = await repo.allSleepSessions()
        XCTAssertEqual(nights.count, 12)
        XCTAssertEqual(SleepStageTotals.minutes(fromStagesJSON: nights.last?.stagesJSON)?.rem, 100)
        let heart = await repo.hrSamples(from: start(1), to: start(1) + 86_399)
        XCTAssertEqual(heart.count, 720)
    }

    func testWorkoutsAndWeightsReachTheAppsOwnLists() async throws {
        let (store, _, _) = try await score(nights: 1)
        let workouts = try await store.workouts(deviceId: MyServer.source, from: 0, to: Int(Int32.max), limit: 10)
        XCTAssertEqual(workouts.map(\.sport), ["Strength Training"])
        XCTAssertEqual(workouts.first?.avgHr, 165)
        let weights = try await store.metricSeries(deviceId: Repository.appleHealthSource, key: "weight",
                                                   from: key(1), to: key(1))
        XCTAssertEqual(weights.map(\.value), [12.04], "the day keeps its latest weigh-in")
    }

    func testOnlyHttpsAddressesAreAccepted() {
        XCTAssertNotNil(MyServer.serverURL(" https://noop.example.com "))
        for bad in ["http://noop.example.com", "noop.example.com", "https://", "https://me:pw@noop.example.com", ""] {
            XCTAssertNil(MyServer.serverURL(bad), bad)
        }
    }
}
