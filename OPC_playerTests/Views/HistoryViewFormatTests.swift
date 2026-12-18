//
//  HistoryViewFormatTests.swift
//  OPC_playerTests
//
//  Recorded history CSV export (formula cells defused like the other
//  exports), the size labels of the history storage settings, and how the
//  history tables show values, timestamps and the aggregate summary.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class HistoryViewFormatTests: XCTestCase {

    func test_recordedHistoryCSV_defusesFormulasFromServerText() {
        let row = StoredDataChange(id: 1, timestamp: "2026-10-20T12:00:00.000Z", nodeId: "ns=2;s=Text",
                                   displayName: "=HYPERLINK(\"http://x\",\"click\")",
                                   value: "=cmd|' /C calc'!A0", dataType: "String", statusCode: 0,
                                   endpointUrl: "opc.tcp://plc:4840")
        let negative = StoredDataChange(id: 2, timestamp: "2026-10-20T12:00:01.000Z", nodeId: "ns=2;s=Level",
                                        displayName: "Level", value: "-5.5", dataType: "Double", statusCode: 0)
        let lines = RecordedNodeHistoryView.csvText([row, negative]).split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[1].contains("\"'=HYPERLINK(\"\"http://x\"\",\"\"click\"\")\""), lines[1])
        XCTAssertTrue(lines[1].contains(",'=cmd|' /C calc'!A0,"), lines[1])
        XCTAssertFalse(lines[1].contains(",=cmd"), "No cell may start with = after a separator")
        XCTAssertTrue(lines[2].contains(",-5.5,"), "Plain numbers stay numbers")
    }

    func test_sizeOptions_showRoundBinaryValues() {
        let gigabyte = HistoryRetentionSettingsView.sizeText(megabytes: 4096)
        XCTAssertTrue(gigabyte.hasPrefix("4"), gigabyte)
        XCTAssertFalse(gigabyte.contains("29"), "4096 MB is 4 GB, not 4.29 GB")
        XCTAssertEqual(HistoryRetentionSettingsView.sizeText(megabytes: 2048),
                       ByteCountFormatter.string(fromByteCount: 2 << 30, countStyle: .memory))
        XCTAssertFalse(HistoryRetentionSettingsView.sizeText(megabytes: 5120).contains("37"), "5 GB, not 5.37 GB")
    }

    // Values and timestamps in the tables

    private let german = Locale(identifier: "de_DE")
    private let utc = TimeZone(identifier: "UTC") ?? .gmt

    func test_valueText_formatsFloatingPointWithTheUserLocale() {
        XCTAssertEqual(HistoryValueText.display("23.017387922347865", dataType: "Double", locale: german), "23,01738792")
        XCTAssertEqual(HistoryValueText.display("23.017387922347865", dataType: "Double", locale: Locale(identifier: "en_US")),
                       "23.01738792")
        XCTAssertEqual(HistoryValueText.display("0.25", dataType: "Float", locale: german), "0,25")
        XCTAssertEqual(HistoryValueText.display("12345.5", dataType: "Double", locale: german), "12345,5",
                       "No grouping separator that reads like a decimal point")
        XCTAssertEqual(HistoryValueText.display("0", dataType: "Double", locale: german), "0")
    }

    func test_valueText_keepsWhatItCantShowBetter() {
        XCTAssertEqual(HistoryValueText.display("1234", dataType: "Int32", locale: german), "1234")
        XCTAssertEqual(HistoryValueText.display("nan", dataType: "Double", locale: german), "nan")
        XCTAssertEqual(HistoryValueText.display("1e300", dataType: "Double", locale: german), "1e300")
        XCTAssertEqual(HistoryValueText.display("[1.5, 2.5]", dataType: "Double", locale: german), "[1.5, 2.5]",
                       "Arrays stay as recorded")
        XCTAssertEqual(HistoryValueText.display("text", dataType: nil, locale: german), "text")
        XCTAssertEqual(HistoryValueText.display("not a date", dataType: "DateTime", locale: german), "not a date")
    }

    func test_valueText_showsDateTimeInLocalTime() {
        let berlin = TimeZone(identifier: "Europe/Berlin") ?? .current
        let text = HistoryValueText.display("2026-10-25T14:47:10.140Z", dataType: "DateTime", locale: german,
                                            timeZone: berlin)
        XCTAssertTrue(text.contains("15:47:10,140"), text)
        XCTAssertFalse(text.contains("T14"), text)
    }

    func test_valueText_ofServerValues() {
        XCTAssertEqual(HistoryValueText.display(.double(23.017387922347865), locale: german), "23,01738792")
        XCTAssertEqual(HistoryValueText.display(.float(23.017), locale: german), "23,017",
                       "No binary rounding digits of a Float")
        XCTAssertEqual(HistoryValueText.display(.int32(7), locale: german), "7")
    }

    func test_sessionTimelineValue_usesTheDataTypeOfDataChangesOnly() {
        let change = SessionEntry(kind: .dataChange, rowId: 1, timestamp: Date(), nodeId: "ns=2;s=A", title: "A",
                                  value: "1.5", status: "0", extra: "Double")
        XCTAssertEqual(SessionKindStyle.valueText(change), HistoryValueText.display("1.5", dataType: "Double"))
        let note = SessionEntry(kind: .note, rowId: 2, timestamp: Date(), nodeId: "", title: "",
                                value: "1.5", status: "", extra: "Double")
        XCTAssertEqual(SessionKindStyle.valueText(note), "1.5")
    }

    func test_compactTimestamp_showsTheDateOnlyWhenNeeded() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let now = try XCTUnwrap(HistoryTimestamp.date(from: "2026-10-25T18:00:00.000Z"))

        let today = DataHistoryView.compactTimestamp("2026-10-25T14:47:10.140Z", now: now, calendar: calendar, locale: german)
        XCTAssertTrue(today.hasPrefix("14:47:10"), today)
        XCTAssertFalse(today.contains("25"), today)

        let earlier = DataHistoryView.compactTimestamp("2026-10-20T14:47:10.140Z", now: now, calendar: calendar, locale: german)
        XCTAssertTrue(earlier.contains("20.10."), earlier)
        XCTAssertFalse(earlier.contains("2026"), earlier)

        let lastYear = DataHistoryView.compactTimestamp("2025-10-20T14:47:10.140Z", now: now, calendar: calendar, locale: german)
        XCTAssertTrue(lastYear.contains("2025"), lastYear)

        XCTAssertEqual(DataHistoryView.compactTimestamp("garbage", now: now, calendar: calendar), "garbage")
    }

    func test_aggregateSummary_endsWithOnePeriod() {
        XCTAssertEqual(DataHistoryView.singleFinalPeriod("Etwa 240 Werte, ein Durchschnitt pro 15 Sek.."),
                       "Etwa 240 Werte, ein Durchschnitt pro 15 Sek.")
        XCTAssertEqual(DataHistoryView.singleFinalPeriod("About 240 values, one Average per 15 sec."),
                       "About 240 values, one Average per 15 sec.")
        XCTAssertEqual(DataHistoryView.singleFinalPeriod("About 240 values, one Average per 15s."),
                       "About 240 values, one Average per 15s.")
    }

    // Live refresh of a searched session timeline

    private func entry(_ kind: SessionEntry.Kind, _ rowId: Int64, _ time: String) -> SessionEntry {
        SessionEntry(kind: kind, rowId: rowId, timestamp: HistoryTimestamp.date(from: time) ?? .distantPast,
                     nodeId: "ns=2;s=A", title: "A", value: "\(rowId)", status: "0", extra: "Int32", rawTimestamp: time)
    }

    func test_timelineMerge_addsNewRowsInTimelineOrderWithoutDuplicates() {
        let shown = [entry(.dataChange, 2, "2026-10-25T10:00:02.000Z"),
                     entry(.dataChange, 1, "2026-10-25T10:00:01.000Z")]
        // The lookback window brings back a row already shown; a late
        // event falls between two shown rows; equal times sort by kind.
        let fresh = [entry(.dataChange, 2, "2026-10-25T10:00:02.000Z"),
                     entry(.event, 7, "2026-10-25T10:00:01.500Z"),
                     entry(.dataChange, 3, "2026-10-25T10:00:03.000Z"),
                     entry(.note, 4, "2026-10-25T10:00:03.000Z")]

        let merged = SessionTimelineMerge.merge(fresh, into: shown, limit: 10)

        XCTAssertEqual(merged.entries.map(\.id), ["note-4", "data-3", "data-2", "event-7", "data-1"])
        XCTAssertFalse(merged.truncated)
    }

    func test_timelineMerge_keepsThePageLimit() {
        let shown = [entry(.dataChange, 2, "2026-10-25T10:00:02.000Z"),
                     entry(.dataChange, 1, "2026-10-25T10:00:01.000Z")]
        let merged = SessionTimelineMerge.merge([entry(.dataChange, 3, "2026-10-25T10:00:03.000Z")],
                                                into: shown, limit: 2)
        XCTAssertEqual(merged.entries.map(\.id), ["data-3", "data-2"])
        XCTAssertTrue(merged.truncated, "The oldest row moves to the next page")

        let unchanged = SessionTimelineMerge.merge([entry(.dataChange, 2, "2026-10-25T10:00:02.000Z")],
                                                   into: shown, limit: 2)
        XCTAssertEqual(unchanged.entries.map(\.id), ["data-2", "data-1"])
        XCTAssertFalse(unchanged.truncated)
    }
}
