import Foundation
import SQLite3
import Testing

@testable import BattisticsCore

@Suite("History math")
struct HistoryMathTests {
    @Test func timeTotalsClassifyByLeadingSampleState() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let samples = [
            ChargeSample(date: base, percent: 90, externalConnected: false, isCharging: false),
            ChargeSample(date: base.addingTimeInterval(600), percent: 88, externalConnected: false, isCharging: false),
            ChargeSample(date: base.addingTimeInterval(1200), percent: 87, externalConnected: true, isCharging: true),
            ChargeSample(date: base.addingTimeInterval(1800), percent: 92, externalConnected: true, isCharging: true),
            ChargeSample(date: base.addingTimeInterval(2400), percent: 100, externalConnected: true, isCharging: false),
            ChargeSample(date: base.addingTimeInterval(3000), percent: 100, externalConnected: true, isCharging: false),
        ]
        let totals = HistoryMath.timeTotals(samples: samples)
        #expect(totals.onBattery == 1200)
        #expect(totals.charging == 1200)
        #expect(totals.fullyCharged == 600)
    }

    @Test func timeTotalsClampSleepGaps() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let samples = [
            ChargeSample(date: base, percent: 90, externalConnected: false, isCharging: false),
            // 8 hour gap (asleep): counts as at most maxGapSeconds.
            ChargeSample(date: base.addingTimeInterval(8 * 3600), percent: 85, externalConnected: false, isCharging: false),
        ]
        let totals = HistoryMath.timeTotals(samples: samples)
        #expect(totals.onBattery == HistoryMath.maxGapSeconds)
    }
}

@Suite("History store", .serialized)
struct HistoryStoreTests {
    private func makeStore() -> HistoryStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("battistics-tests-\(UUID().uuidString)")
        return HistoryStore(directory: directory)
    }

    @Test func unreadableFileIsMovedAsideAndHistoryKeepsWorking() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("battistics-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 4096).write(to: directory.appendingPathComponent("history.sqlite"))
        let store = HistoryStore(directory: directory)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(ChargeSample(date: date, percent: 50, externalConnected: false, isCharging: false))
        #expect(await store.chargeSamples(from: date.addingTimeInterval(-60), to: date.addingTimeInterval(60)).count == 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("history.sqlite.corrupt-") })
    }

    @Test func recordsAndQueriesChargeSeries() async {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<10 {
            await store.recordChargeSample(
                ChargeSample(
                    date: base.addingTimeInterval(Double(i) * 300),
                    percent: 90 - i,
                    externalConnected: false,
                    isCharging: false
                ))
        }
        let series = await store.chargeSeries(
            from: base, to: base.addingTimeInterval(3600), bucketSeconds: 600)
        #expect(!series.isEmpty)
        let totals = await store.timeTotals(from: base, to: base.addingTimeInterval(3600))
        #expect(totals.onBattery == 9 * 300)
    }

    @Test func healthSnapshotOncePerDayAndPreviousReturned() async {
        let store = makeStore()
        let day1 = Date(timeIntervalSince1970: 1_700_000_000)
        let day2 = day1.addingTimeInterval(24 * 3600)

        let first = await store.recordHealthSnapshot(
            date: day1, healthPercent: 95, rawMaxCapacity: 5800, nominalCapacity: nil,
            designCapacity: 6075, cycleCount: 100)
        #expect(first.isEmpty)
        #expect(await store.hasHealthSnapshot(forDay: day1))
        #expect(!(await store.hasHealthSnapshot(forDay: day2)))

        let baseline = await store.recordHealthSnapshot(
            date: day2, healthPercent: 94.5, rawMaxCapacity: 5770, nominalCapacity: nil,
            designCapacity: 6075, cycleCount: 101)
        #expect(baseline == [95])

        let series = await store.healthSeries()
        #expect(series.count == 2)
        #expect(series[0].healthPercent == 95)
    }

    @Test func lastUnplugDateFindsTransition() async {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(ChargeSample(date: base, percent: 100, externalConnected: true, isCharging: false))
        await store.recordChargeSample(
            ChargeSample(date: base.addingTimeInterval(600), percent: 99, externalConnected: false, isCharging: false))
        await store.recordChargeSample(
            ChargeSample(date: base.addingTimeInterval(1200), percent: 97, externalConnected: false, isCharging: false))

        let unplug = await store.lastUnplugDate()
        #expect(unplug == base.addingTimeInterval(600))
    }

    @Test func lastUnplugDateIgnoresAChargeNobodyRecorded() async {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(ChargeSample(date: base, percent: 100, externalConnected: true, isCharging: false))
        await store.recordChargeSample(
            ChargeSample(date: base.addingTimeInterval(600), percent: 40, externalConnected: false, isCharging: false))
        #expect(await store.lastUnplugDate(currentPercent: 40) == base.addingTimeInterval(600))
        #expect(await store.lastUnplugDate(currentPercent: 95) == nil)
    }

    @Test func lastUnplugDateNilWhilePlugged() async {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(ChargeSample(date: base, percent: 50, externalConnected: false, isCharging: false))
        await store.recordChargeSample(
            ChargeSample(date: base.addingTimeInterval(600), percent: 55, externalConnected: true, isCharging: true))
        let unplug = await store.lastUnplugDate()
        #expect(unplug == nil)
    }

    @Test func retentionCollapsesOldPowerSamples() async {
        let store = makeStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let old = now.addingTimeInterval(-40 * 24 * 3600)
        for i in 0..<5 {
            await store.recordPowerSample(
                date: old.addingTimeInterval(Double(i) * 60), watts: 8 + Double(i),
                volts: 12, amps: -0.6, temperatureC: 31)
        }
        await store.recordPowerSample(date: now, watts: 5, volts: 12, amps: -0.4, temperatureC: 30)
        await store.runRetention(now: now)

        // Old raw samples are gone but still queryable through hourly rollups.
        let series = await store.powerSeries(
            from: old.addingTimeInterval(-3600), to: now.addingTimeInterval(3600), bucketSeconds: 3600)
        #expect(series.contains { abs($0.value - 10) < 0.001 })
        #expect(series.contains { abs($0.value - 5) < 0.001 })
    }

    @Test func retentionPreservesImportedRawSamplesOverlappingAnExistingRollup() async throws {
        let store = makeStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let hour = Int64(now.timeIntervalSince1970 - 40 * 24 * 3600) / 3600 * 3600
        let csv = "hourly,\(hour),8,8,31\npower,\(hour + 60),12,12,-1,31\n"
        #expect(try await store.importCSV(csv) == 2)
        let before = await store.exportCSV()
        await store.runRetention(now: now)
        await store.runRetention(now: now)
        #expect(await store.exportCSV() == before)
    }

    @Test func csvRoundTripIncludesHourlyRollups() async throws {
        let store = makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(ChargeSample(date: base, percent: 88, externalConnected: false, isCharging: false))
        await store.recordPowerSample(date: base, watts: 7.5, volts: 12.07, amps: -0.62, temperatureC: 33.2)
        // A sample old enough for retention to compact it into power_hourly.
        await store.recordPowerSample(
            date: base.addingTimeInterval(-40 * 24 * 3600), watts: 9, volts: 12, amps: -0.7,
            temperatureC: 30)
        await store.runRetention(now: base)
        await store.recordHealthSnapshot(
            date: base, healthPercent: 97.8, rawMaxCapacity: 5941, nominalCapacity: 5900,
            designCapacity: 6075, cycleCount: 47)

        let csv = await store.exportCSV()
        #expect(csv.hasPrefix(CSVPort.header))
        #expect(csv.contains("\nhourly,"))

        let other = makeStore()
        let imported = try await other.importCSV(csv)
        #expect(imported == 4)

        let reExported = await other.exportCSV()
        #expect(reExported == csv)
    }

    @Test func csvCountsOnlyNewRows() async throws {
        let store = makeStore()
        let csv = "charge,1700000000,88,0,0\npower,1700000000,7.5,,,\n"
        #expect(try await store.importCSV(csv) == 2)
        #expect(try await store.importCSV(csv) == 0)
        #expect(try await store.importCSV(csv + "charge,1700000060,87,0,0\n") == 1)
    }

    @Test func csvRollsBackEarlierRowsWhenInsertFails() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("battistics-transaction-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory)
        let original = "charge,1699999999,90,0,0\n"
        try await store.importCSV(original)
        let before = await store.exportCSV()
        try executeSQLite(
            "CREATE TRIGGER fail_power BEFORE INSERT ON power_samples BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
            directory: directory)
        let csv = "charge,1700000000,88,0,0\npower,1700000000,7.5,,,\n"
        await #expect(throws: HistoryError.self) {
            try await store.importCSV(csv)
        }
        #expect(await store.exportCSV() == before)
        try executeSQLite("DROP TRIGGER fail_power", directory: directory)
        // A subsequent import proves the failed transaction released its lock.
        #expect(try await store.importCSV(csv) == 2)
    }

    @Test(arguments: ["power_hourly", "charge_samples"])
    func retentionRollsBackEveryMutationOnFailure(failingTable: String) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("battistics-retention-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        await store.recordChargeSample(
            ChargeSample(date: now.addingTimeInterval(-401 * 24 * 3600), percent: 90,
                         externalConnected: false, isCharging: false))
        await store.recordPowerSample(
            date: now.addingTimeInterval(-40 * 24 * 3600), watts: 8,
            volts: 12, amps: -0.6, temperatureC: 31)
        let before = await store.exportCSV()
        let operation = failingTable == "power_hourly" ? "INSERT" : "DELETE"
        try executeSQLite(
            "CREATE TRIGGER fail_retention BEFORE \(operation) ON \(failingTable) BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
            directory: directory)
        await store.runRetention(now: now)
        #expect(await store.exportCSV() == before)
        try executeSQLite("DROP TRIGGER fail_retention", directory: directory)
        await store.runRetention(now: now)
        let after = await store.exportCSV()
        #expect(after.contains("\nhourly,"))
        #expect(!after.contains("\npower,"))
        #expect(!after.contains("\ncharge,"))
    }

    @Test func deletingHistoryRemovesEverythingOrNothing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("battistics-delete-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory)
        try await store.importCSV("""
            charge,1700000000,88,0,0
            power,1700000000,7.5,,,
            hourly,1699999200,7,9,
            health,2023-11-14,1700000000,91,5500,,6075,120
            """)
        let before = await store.exportCSV()
        // The last table fails, after the others have been emptied.
        try executeSQLite(
            "CREATE TRIGGER fail_delete BEFORE DELETE ON health_snapshots BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
            directory: directory)
        await #expect(throws: HistoryError.self) { try await store.deleteAllHistory() }
        #expect(await store.exportCSV() == before)

        try executeSQLite("DROP TRIGGER fail_delete", directory: directory)
        try await store.deleteAllHistory()
        #expect(await store.exportCSV() == CSVPort.header + "\n")
    }

    private func executeSQLite(_ sql: String, directory: URL) throws {
        var database: OpaquePointer?
        let result = sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &database)
        defer { if let database { sqlite3_close_v2(database) } }
        guard result == SQLITE_OK, let database else {
            throw HistoryError.cannotOpen(directory.path)
        }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw HistoryError.statementFailed(String(cString: sqlite3_errmsg(database)))
        }
    }

    @Test func csvImportsCRLFLineEndings() async throws {
        let store = makeStore()
        let crlf = "# Battistics history export v1\r\ncharge,1700000000,88,0,0\r\n"
        let imported = try await store.importCSV(crlf)
        #expect(imported == 1)
    }

    @Test(arguments: [
        "charge,1700000000,101,0,0",
        "charge,1700000000,-1,0,0",
        "charge,1700000000,50,2,0",
        "charge,1700000000,50,0,-1",
        "power,1700000000,nan,,,",
        "power,1700000000,inf,,,",
        "power,1700000000,8,invalid,,",
        "power,1700000000,8,,nan,",
        "power,1700000000,8,,,inf",
        "hourly,1700000000,nan,10,",
        "hourly,1700000000,8,inf,",
        "hourly,1700000000,8,10,invalid",
        "health,2023-11-14,1700000000,nan,5900,,6075,10",
        "health,2023-11-14,1700000000,98,5900,invalid,6075,10",
        "health,yesterday,1700000000,98,5900,,6075,10",
        "health,2023-11-14,1700000000,980,5900,,6075,10",
        "health,2023-11-14,1700000000,98,0,,6075,10",
        "health,2023-11-14,1700000000,98,5900,,-1,10",
    ])
    func csvRejectsInvalidNumericValues(row: String) {
        #expect(throws: HistoryError.self) { try CSVPort.parse(row) }
    }

    @Test func csvRejectsGarbage() async {
        let store = makeStore()
        await #expect(throws: HistoryError.self) {
            try await store.importCSV("nonsense,1,2,3\n")
        }
    }

    @Test func csvRejectsOutOfRangeTimestamps() async {
        let store = makeStore()
        // Would otherwise trap in the Int64 -> Date -> Int64 round trip.
        await #expect(throws: HistoryError.self) {
            try await store.importCSV("charge,9223372036854775807,50,0,0\n")
        }
        await #expect(throws: HistoryError.self) {
            try await store.importCSV("charge,-5,50,0,0\n")
        }
    }
}
