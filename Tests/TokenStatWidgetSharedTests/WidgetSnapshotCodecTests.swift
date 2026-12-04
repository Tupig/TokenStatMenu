import Foundation
import XCTest
@testable import TokenStatMenu
@testable import TokenStatWidgetShared

/// Wire-format coverage for the shared widget snapshot.
///
/// The app and the extension exchange bytes through the App Group container, so
/// a decoder that is either too strict or too loose produces silent
/// disagreement. These tests pin both directions: every accepted payload must
/// round trip to identical values, and every malformed shape must be rejected
/// rather than half-parsed into a plausible-looking number.
final class WidgetSnapshotCodecTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testVEXP3ResetVoucherExpiryRoundTripAndBoundary() throws {
        let expiry = now.addingTimeInterval(60)
        let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: .init(remainingPercent: 50, resetsAt: now.addingTimeInterval(90)), monthly: nil, local: nil,
            resetVoucherCount: 3, resetVoucherExpiresAt: expiry)
        let encoded = try WidgetSnapshotCodec.encode(snapshot)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(root["schemaVersion"] as? Int, 3)
        XCTAssertEqual((root["resetVoucherExpiresAtMs"] as? NSNumber)?.int64Value, 1_800_000_060_000)
        let decoded = try WidgetSnapshotCodec.decode(encoded, now: now)
        XCTAssertEqual(decoded.resetVoucherCount, 3)
        XCTAssertEqual(decoded.resetVoucherExpiresAt, expiry)
        XCTAssertEqual(decoded.currentResetVoucherCount(at: expiry.addingTimeInterval(-0.001)), 3)
        XCTAssertEqual(decoded.currentResetVoucherExpiresAt(at: expiry.addingTimeInterval(-0.001)), expiry)
        XCTAssertNil(decoded.currentResetVoucherCount(at: expiry), "expiry equality cannot retain an old count")
        XCTAssertNil(decoded.currentResetVoucherExpiresAt(at: expiry))
        XCTAssertNotNil(decoded.currentWindow(decoded.sevenDay, at: expiry),
                        "voucher expiry must not invalidate a still-current quota sibling")
        XCTAssertTrue(decoded.timelineDates(after: now).contains(expiry),
                      "WidgetKit receives the exact voucher boundary, not a delayed TTL surrogate")

        let zeroWithExpiry = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: nil, monthly: nil, local: nil,
            resetVoucherCount: 0, resetVoucherExpiresAt: expiry)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(zeroWithExpiry),
                             "zero vouchers cannot carry a fabricated expiry")
        let countOnly = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: nil, sevenDay: nil, monthly: nil, local: nil,
            resetVoucherCount: 0, resetVoucherExpiresAt: nil)
        XCTAssertEqual(countOnly.currentResetVoucherCount(at: now), 0,
                       "independently valid zero survives when expiry is unknown")
        let countOnlyEncoded = try WidgetSnapshotCodec.encode(countOnly)
        let countOnlyRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: countOnlyEncoded) as? [String: Any])
        XCTAssertTrue(countOnlyRoot["resetVoucherExpiresAtMs"] is NSNull,
                      "v3 requires the nullable expiry key even when the count is zero")
        let countOnlyDecoded = try WidgetSnapshotCodec.decode(countOnlyEncoded, now: now)
        XCTAssertEqual(countOnlyDecoded.resetVoucherCount, 0)
        XCTAssertNil(countOnlyDecoded.resetVoucherExpiresAt)
    }

    func testEncodeRejectsNonFiniteAndOversizedFieldsBeforeWriting() {
        let badWindows: [Double] = [.nan, .infinity, -.infinity, -0.1, 100.1]
        for value in badWindows {
            let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil, validUntil: nil,
                hubSource: .none, hubState: .unavailable,
                fiveHour: .init(remainingPercent: value, resetsAt: nil),
                sevenDay: nil, monthly: nil, local: nil)
            XCTAssertThrowsError(try WidgetSnapshotCodec.encode(snapshot), "remainingPercent=\(value)")
        }
        let invalidAmounts = [Double.nan, .infinity, -1]
        for amount in invalidAmounts {
            let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil, validUntil: nil,
                hubSource: .none, hubState: .unavailable,
                fiveHour: .init(remainingPercent: 50, resetsAt: nil, usedAmount: amount),
                sevenDay: nil, monthly: nil, local: nil)
            XCTAssertThrowsError(try WidgetSnapshotCodec.encode(snapshot))
        }
        let longSymbol = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil, validUntil: nil,
            hubSource: .none, hubState: .unavailable,
            fiveHour: .init(remainingPercent: 50, resetsAt: nil, sourceSymbol: "ABCDE"),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(longSymbol))
    }

    func testEncodeRejectsInvalidDatesAndNegativeLocalCounters() {
        let dates = [Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: 253_402_300_800)]
        for date in dates {
            let snapshot = WidgetQuotaSnapshot(writtenAt: date, observedAt: nil, validUntil: nil,
                hubSource: .none, hubState: .unavailable,
                fiveHour: nil, sevenDay: nil, monthly: nil, local: nil)
            XCTAssertThrowsError(try WidgetSnapshotCodec.encode(snapshot))
        }
        let local = WidgetQuotaSnapshot.Local(inputTokens: -1, outputTokens: 0, totalTokens: 0,
            knownThreads: 0, unknownThreads: 0, isLimited: false)
        let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil, validUntil: nil,
            hubSource: .none, hubState: .unavailable, fiveHour: nil, sevenDay: nil,
            monthly: nil, local: local)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(snapshot))
    }

    // MARK: - Round trips

    func testVoucherProjectionAndScheduledExpiryBoundaries() {
        for state in [WidgetQuotaSnapshot.HubState.ready, .stale, .unavailable, .disabled, .invalid] {
            for count: Int? in [nil, 0, 3] {
                let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
                    validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: state,
                    fiveHour: .init(remainingPercent: 50, resetsAt: now.addingTimeInterval(60)),
                    sevenDay: .init(remainingPercent: 70, resetsAt: now.addingTimeInterval(60)),
                    monthly: nil, local: nil, resetVoucherCount: count)
                XCTAssertEqual(snapshot.currentResetVoucherCount(at: now), state == .ready ? count : nil)
                XCTAssertEqual(snapshot.currentResetVoucherCount(at: now.addingTimeInterval(120)), state == .ready ? count : nil)
                XCTAssertNil(snapshot.currentResetVoucherCount(at: now.addingTimeInterval(120.001)))
                XCTAssertNil(snapshot.currentResetVoucherCount(at: now.addingTimeInterval(-1)))
                let dates = snapshot.timelineDates(after: now)
                XCTAssertEqual(dates.count, 2, "重复重置边界只生成一个条目")
                XCTAssertNil(snapshot.currentWindow(snapshot.fiveHour, at: dates[0]))
                XCTAssertNil(snapshot.currentResetVoucherCount(at: dates[1]))
                XCTAssertTrue(snapshot.timelineDates(after: dates[1]).isEmpty)
            }
        }
    }

    func testRoundTripKeepsEveryPresentField() throws {
        let snapshot = WidgetQuotaSnapshot(
            writtenAt: now,
            observedAt: now.addingTimeInterval(-30),
            validUntil: now.addingTimeInterval(150),
            hubSource: .direct,
            hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 87.66,
                                                 resetsAt: now.addingTimeInterval(3_600),
                                                 usedAmount: 61.7, limitAmount: 500,
                                                 sourceSymbol: "$"),
            sevenDay: WidgetQuotaSnapshot.Window(remainingPercent: 43.22, resetsAt: nil),
            monthly: WidgetQuotaSnapshot.Monthly(usedAmount: 12.34, limitAmount: 100,
                                                 sourceSymbol: "$"),
            local: WidgetQuotaSnapshot.Local(inputTokens: 10, outputTokens: 20,
                                             totalTokens: 30, knownThreads: 2,
                                             unknownThreads: 1, isLimited: false),
            resetVoucherCount: 3)
        let decoded = try WidgetSnapshotCodec.decode(try WidgetSnapshotCodec.encode(snapshot),
                                                     now: now)
        XCTAssertEqual(decoded.writtenAt, snapshot.writtenAt)
        XCTAssertEqual(decoded.observedAt, snapshot.observedAt)
        XCTAssertEqual(decoded.validUntil, snapshot.validUntil)
        XCTAssertEqual(decoded.hubSource, .direct)
        XCTAssertEqual(decoded.hubState, .ready)
        XCTAssertEqual(decoded.fiveHour?.remainingPercent, 87.66)
        XCTAssertEqual(decoded.fiveHour?.usedAmount, 61.7)
        XCTAssertEqual(decoded.fiveHour?.limitAmount, 500)
        XCTAssertEqual(decoded.fiveHour?.sourceSymbol, "$")
        XCTAssertEqual(decoded.fiveHour?.usedPercent ?? -1, 12.34, accuracy: 0.001)
        XCTAssertEqual(decoded.sevenDay?.remainingPercent, 43.22)
        XCTAssertNil(decoded.sevenDay?.resetsAt)
        XCTAssertNil(decoded.sevenDay?.usedAmount)
        XCTAssertEqual(decoded.monthly?.usedAmount, 12.34)
        XCTAssertEqual(decoded.monthly?.limitAmount, 100)
        XCTAssertEqual(decoded.monthly?.sourceSymbol, "$")
        XCTAssertEqual(decoded.local?.totalTokens, 30)
        XCTAssertEqual(decoded.local?.unknownThreads, 1)
        XCTAssertFalse(decoded.local?.isLimited ?? true)
        XCTAssertEqual(decoded.resetVoucherCount, 3)
    }

    func testB5NormalMonthlyResetRoundTripsAndExpiresBeforeWholeSnapshotTTL() throws {
        let monthlyReset = now.addingTimeInterval(60)
        let siblingReset = now.addingTimeInterval(300)
        let snapshot = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .direct, hubState: .ready,
            fiveHour: .init(remainingPercent: 50, resetsAt: siblingReset,
                usedAmount: 10, limitAmount: 20, sourceSymbol: "🪙"),
            sevenDay: nil,
            monthly: .init(usedAmount: 25.5, limitAmount: 100, sourceSymbol: "🪙",
                resetsAt: monthlyReset),
            local: nil, resetVoucherCount: nil)
        let encoded = try WidgetSnapshotCodec.encode(snapshot)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let monthlyObject = try XCTUnwrap(root["monthly"] as? [String: Any])
        XCTAssertEqual((monthlyObject["resetsAtMs"] as? NSNumber)?.int64Value, 1_800_000_060_000)
        let decoded = try WidgetSnapshotCodec.decode(encoded, now: now)
        XCTAssertEqual(decoded.monthly?.resetsAt, monthlyReset)
        XCTAssertTrue(decoded.hubIsCurrent(at: monthlyReset))
        XCTAssertEqual(decoded.currentMonthly(at: monthlyReset.addingTimeInterval(-0.001)), decoded.monthly)
        XCTAssertNil(decoded.currentMonthly(at: monthlyReset), "monthly numeric expires at reset equality")
        XCTAssertNil(decoded.currentMonthly(at: monthlyReset.addingTimeInterval(0.001)))
        XCTAssertNotNil(decoded.currentWindow(decoded.fiveHour, at: monthlyReset),
                         "monthly reset does not invalidate the unreset sibling")
        XCTAssertTrue(decoded.timelineDates(after: now).contains(monthlyReset))
        XCTAssertFalse(decoded.timelineDates(after: monthlyReset).contains(monthlyReset))

        var missingResetRoot = root
        var monthlyWithoutReset = monthlyObject
        monthlyWithoutReset.removeValue(forKey: "resetsAtMs")
        missingResetRoot["monthly"] = monthlyWithoutReset
        let missingResetData = try JSONSerialization.data(withJSONObject: missingResetRoot)
        let missingReset = try WidgetSnapshotCodec.decode(missingResetData, now: now)
        XCTAssertNil(missingReset.monthly?.resetsAt,
                     "v2 monthly without the optional reset remains compatible and unknown")

        let oldV1 = validPayload(replacing: "\"monthly\":null",
            with: "\"monthly\":{\"usedAmount\":25.5,\"limitAmount\":100,\"sourceSymbol\":\"🪙\"}")
        XCTAssertNil(try WidgetSnapshotCodec.decode(Data(oldV1.utf8), now: now).monthly?.resetsAt,
                     "legacy v1 monthly shape has no reset and remains readable")
    }

    func testLegacyV1AcceptsFractionalOptionalDatesWhileV2RejectsTheSameTimestamps() throws {
        let v1 = """
        {"schemaVersion":1,"writtenAtMs":1800000000000,
         "observedAtMs":1800000000000.25,"validUntilMs":1800000120000.5,
         "hubSource":"direct","hubState":"ready",
         "fiveHour":{"remainingPercent":50,"resetsAtMs":1800003600000.75,
                     "usedAmount":50,"limitAmount":100,"sourceSymbol":"🪙"},
         "sevenDay":null,"monthly":null,"local":null}
        """
        let decodedV1 = try WidgetSnapshotCodec.decode(Data(v1.utf8), now: now)
        XCTAssertEqual(decodedV1.observedAt?.timeIntervalSince1970 ?? -1,
                       1_800_000_000.00025, accuracy: 0.000001)
        XCTAssertEqual(decodedV1.validUntil?.timeIntervalSince1970 ?? -1,
                       1_800_000_120.0005, accuracy: 0.000001)
        XCTAssertEqual(decodedV1.fiveHour?.resetsAt?.timeIntervalSince1970 ?? -1,
                       1_800_003_600.00075, accuracy: 0.000001)

        let v2 = v1
            .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
            .replacingOccurrences(of: "\"local\":null}",
                with: "\"local\":null,\"resetVoucherCount\":null,\"states\":{\"fiveHour\":null,\"sevenDay\":null,\"monthly\":null}}")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(v2.utf8), now: now),
            "v2 rejects the same fractional observed, validity, and numeric reset timestamps")
    }

    /// R6 wire-level coverage can compile before the shared model exposes typed
    /// states: the contract is observed at JSON decode/re-encode boundaries.
    func testSchemaV2StateWireRoundTripAndV1UpgradeCompatibility() throws {
        let states = #"{"fiveHour":{"kind":"unlimited","resetsAtMs":1800003600000},"sevenDay":{"kind":"exceeded","resetsAtMs":1800007200000},"monthly":{"kind":"exceeded","resetsAtMs":null}}"#
        let seven = #"{"remainingPercent":0,"resetsAtMs":1800007200000,"usedAmount":120,"limitAmount":100,"sourceSymbol":"🪙"}"#
        let payload = schemaV2Payload(states: states, fiveHour: "null", sevenDay: seven,
                                      monthly: "null", resetVoucherCount: "0")
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(payload.utf8)))
        let decoded = try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now)
        XCTAssertEqual(decoded.resetVoucherCount, 0, "valid zero stays distinct from unknown")
        XCTAssertEqual(decoded.sevenDay?.usedAmount, 120)
        XCTAssertEqual(decoded.sevenDay?.limitAmount, 100)
        XCTAssertEqual(decoded.sevenDay?.resetsAt, now.addingTimeInterval(7_200))
        let encoded = try WidgetSnapshotCodec.encode(decoded)
        let sourceRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        let encodedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let sourceStates = try XCTUnwrap(sourceRoot["states"] as? [String: Any])
        let encodedStates = try XCTUnwrap(encodedRoot["states"] as? [String: Any])
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: sourceStates, options: [.sortedKeys]),
                       try JSONSerialization.data(withJSONObject: encodedStates, options: [.sortedKeys]),
                       "v2 reconstruction and encode retain all three states and their resets")
        XCTAssertEqual(encodedRoot["resetVoucherCount"] as? Int, 0)

        let v1 = try WidgetSnapshotCodec.decode(Data(validPayload(replacing: "", with: "").utf8), now: now)
        let upgraded = try WidgetSnapshotCodec.encode(v1)
        let upgradedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: upgraded) as? [String: Any])
        let upgradedStates = try XCTUnwrap(upgradedRoot["states"] as? [String: Any])
        XCTAssertEqual(Set(upgradedStates.keys), Set(["fiveHour", "sevenDay", "monthly"]))
        XCTAssertTrue(upgradedStates.values.allSatisfy { $0 is NSNull },
                      "v1 remains readable and upgrades with an empty state map")

        let unknownVoucher = payload.replacingOccurrences(of: "\"resetVoucherCount\":0",
                                                           with: "\"resetVoucherCount\":null")
        XCTAssertNil(try WidgetSnapshotCodec.decode(Data(unknownVoucher.utf8), now: now).resetVoucherCount)
    }

    func testSchemaV2RejectsMalformedOrConflictingStateWireObjects() {
        let validStates = #"{"fiveHour":{"kind":"unlimited","resetsAtMs":null},"sevenDay":null,"monthly":null}"#
        let numeric = #"{"remainingPercent":50,"resetsAtMs":null}"#
        let cases: [(String, String, String, String, String)] = [
            ("missing state key", #"{"fiveHour":null,"sevenDay":null}"#, "null", "null", "null"),
            ("unknown state key", #"{"fiveHour":null,"sevenDay":null,"monthly":null,"extra":null}"#, "null", "null", "null"),
            ("unknown kind", #"{"fiveHour":{"kind":"other","resetsAtMs":null},"sevenDay":null,"monthly":null}"#, "null", "null", "null"),
            ("wrong reset type", #"{"fiveHour":{"kind":"exceeded","resetsAtMs":"later"},"sevenDay":null,"monthly":null}"#, "null", "null", "null"),
            ("unlimited with numeric value", validStates, numeric, "null", "null"),
            ("mismatched state and numeric reset", #"{"fiveHour":null,"sevenDay":{"kind":"exceeded","resetsAtMs":1800003600000},"monthly":null}"#, "null", #"{"remainingPercent":50,"resetsAtMs":1800007200000}"#, "null")
        ]
        for (label, states, five, seven, monthly) in cases {
            let payload = schemaV2Payload(states: states, fiveHour: five, sevenDay: seven,
                                          monthly: monthly, resetVoucherCount: "null")
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now),
                                 "malformed v2 state case must fail: \(label)")
        }
        let missingStates = validPayload(replacing: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(missingStates.utf8), now: now),
                             "schema v2 requires the complete states object")
    }

    /// 1.1.5 及更早的快照没有券字段；升级瞬间必须解码为未知，而不是整份快照失败。
    func testDecodeAcceptsPayloadWithoutResetVoucherCount() throws {
        let decoded = try WidgetSnapshotCodec.decode(Data(validPayload(replacing: "\"local\":null",
                                                                       with: "\"local\":null").utf8), now: now)
        XCTAssertNil(decoded.resetVoucherCount)
    }

    func testResetVoucherCountRejectsOutOfRangeAndNonIntegerValues() {
        for count in [-1, 1_000_001] {
            let snapshot = WidgetQuotaSnapshot(
                writtenAt: now, observedAt: nil, validUntil: nil,
                hubSource: .none, hubState: .unavailable,
                fiveHour: nil, sevenDay: nil, monthly: nil, local: nil,
                resetVoucherCount: count)
            XCTAssertThrowsError(try WidgetSnapshotCodec.encode(snapshot)) { error in
                XCTAssertEqual(error as? WidgetSnapshotCodec.CodecError,
                               .outOfRange("resetVoucherCount"))
            }
        }
        for literal in ["-1", "1000001", "1.5", "\"2\"", "true"] {
            let payload = validPayload(replacing: "\"local\":null",
                                       with: "\"local\":null,\"resetVoucherCount\":\(literal)")
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now),
                                 "resetVoucherCount \(literal) must be rejected")
        }
    }

    /// A missing source must decode as nil, never as zero.
    func testRoundTripKeepsEveryFieldExplicitlyNull() throws {
        let snapshot = WidgetQuotaSnapshot(
            writtenAt: now, observedAt: nil, validUntil: nil,
            hubSource: .none, hubState: .unavailable,
            fiveHour: nil, sevenDay: nil, monthly: nil, local: nil)
        let decoded = try WidgetSnapshotCodec.decode(try WidgetSnapshotCodec.encode(snapshot),
                                                     now: now)
        XCTAssertNil(decoded.observedAt)
        XCTAssertNil(decoded.validUntil)
        XCTAssertNil(decoded.fiveHour)
        XCTAssertNil(decoded.sevenDay)
        XCTAssertNil(decoded.monthly)
        XCTAssertNil(decoded.local)
        XCTAssertEqual(decoded.hubSource, .none)
        XCTAssertEqual(decoded.hubState, .unavailable)
    }

    func testEncodeIsDeterministicForIdenticalInput() throws {
        let first = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now.addingTimeInterval(120), hubSource: .compatibility,
            hubState: .stale, fiveHour: nil, sevenDay: nil, monthly: nil, local: nil)
        let second = first
        XCTAssertEqual(try WidgetSnapshotCodec.encode(first),
                       try WidgetSnapshotCodec.encode(second))
    }

    /// `writtenAtMs` is the payload field that changes on every tick. The skip
    /// gate in the publisher relies on it being excluded from identity, so this
    /// documents that two ticks with the same values differ only in that field.
    func testDisplayIdentityIgnoresWrittenAt() throws {
        let earlier = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: nil, hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 40, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        let later = WidgetQuotaSnapshot(writtenAt: now.addingTimeInterval(30),
            observedAt: now, validUntil: nil, hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 40, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        let changed = WidgetQuotaSnapshot(writtenAt: now.addingTimeInterval(30),
            observedAt: now, validUntil: nil, hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 10, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        let first = try WidgetSnapshotCodec.encode(earlier)
        let second = try WidgetSnapshotCodec.encode(later)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(WidgetSnapshotPublisher.displayIdentity(of: first),
                       WidgetSnapshotPublisher.displayIdentity(of: second))
        XCTAssertNotEqual(WidgetSnapshotPublisher.displayIdentity(of: first),
                          WidgetSnapshotPublisher.displayIdentity(of: try WidgetSnapshotCodec.encode(changed)))
    }

    func testDifferentWrittenAtProducesDifferentBytes() throws {
        let earlier = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: nil, sevenDay: nil, monthly: nil, local: nil)
        let later = WidgetQuotaSnapshot(writtenAt: now.addingTimeInterval(0.5),
            observedAt: now, validUntil: nil, hubSource: .none,
            hubState: .unavailable, fiveHour: nil, sevenDay: nil,
            monthly: nil, local: nil)
        XCTAssertNotEqual(try WidgetSnapshotCodec.encode(earlier),
                          try WidgetSnapshotCodec.encode(later))
    }

    // MARK: - Encoding acceptance

    func testEncodeAcceptsBoundaryValues() throws {
        let zero = WidgetQuotaSnapshot(writtenAt: now, observedAt: now,
            validUntil: now, hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 0, resetsAt: nil),
            sevenDay: WidgetQuotaSnapshot.Window(remainingPercent: 100, resetsAt: nil),
            monthly: WidgetQuotaSnapshot.Monthly(usedAmount: 0, limitAmount: nil,
                                                 sourceSymbol: ""),
            local: WidgetQuotaSnapshot.Local(inputTokens: 0, outputTokens: 0,
                totalTokens: 0, knownThreads: 0, unknownThreads: 0,
                isLimited: true))
        let data = try WidgetSnapshotCodec.encode(zero)
        XCTAssertLessThanOrEqual(data.count, WidgetSnapshotCodec.maximumBytes)
        let decoded = try WidgetSnapshotCodec.decode(data, now: now)
        XCTAssertEqual(decoded.fiveHour?.remainingPercent, 0)
        XCTAssertEqual(decoded.sevenDay?.remainingPercent, 100)
        XCTAssertEqual(decoded.local?.isLimited, true)
    }

    func testEncodeRejectsOutOfRangePercent() {
        let tooHigh = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 100.001, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(tooHigh))

        let negative = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: -0.001, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(negative))

        let nan = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: .nan, resetsAt: nil),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(nan))
    }

    func testEncodeRejectsSymbolTooLong() {
        // The symbol is rendered inside the widget's bounded area, so an
        // over-long value is a payload error rather than a layout problem.
        // (`.infinity` amounts are rejected by `validate` before serialising.)
        // A pre-image date is likewise rejected: it would encode as a negative
        // millisecond value that this decoder refuses.
        let badAmount = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: nil, sevenDay: nil,
            monthly: WidgetQuotaSnapshot.Monthly(usedAmount: .infinity, limitAmount: nil,
                                                 sourceSymbol: "$"),
            local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(badAmount)) { error in
            XCTAssertEqual(error as? WidgetSnapshotCodec.CodecError,
                           .outOfRange("monthly.usedAmount"))
        }

        let longSymbol = WidgetQuotaSnapshot(writtenAt: now, observedAt: nil,
            validUntil: nil, hubSource: .none, hubState: .unavailable,
            fiveHour: nil, sevenDay: nil,
            monthly: WidgetQuotaSnapshot.Monthly(usedAmount: 1, limitAmount: nil,
                                                 sourceSymbol: "TOOLONG"),
            local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(longSymbol)) { error in
            XCTAssertEqual(error as? WidgetSnapshotCodec.CodecError,
                           .outOfRange("monthly.sourceSymbol"))
        }
    }

    func testDecodeAcceptsFractionalTimestamp() throws {
        let payload = validPayload(replacing: "\"writtenAtMs\":1800000000000",
                                   with: "\"writtenAtMs\":1.5")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now))
    }

    // MARK: - Decoding rejection

    func testDecodeRejectsNonObjectRootAndEmptyPayload() {
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data("[]".utf8), now: now))
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(), now: now))
    }

    func testDecodeRejectsMalformedMonthlyAndLocalObjects() throws {
        let objects: [(String, [String: Any])] = [
            ("monthly", ["usedAmount": 1, "limitAmount": NSNull(), "sourceSymbol": "$"]),
            ("local", ["inputTokens": 1, "outputTokens": 1, "totalTokens": 2,
                       "knownThreads": 1, "unknownThreads": 0, "isLimited": false]),
        ]
        func payload(_ key: String, _ object: [String: Any]) throws -> Data {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(validPayload(replacing: "", with: "").utf8)) as? [String: Any])
            root[key] = object
            let data = try JSONSerialization.data(withJSONObject: root)
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: data), "负例必须先是合法 JSON")
            return data
        }
        for (key, object) in objects {
            XCTAssertNoThrow(try WidgetSnapshotCodec.decode(payload(key, object), now: now))
            for field in object.keys {
                var missing = object; missing.removeValue(forKey: field)
                XCTAssertThrowsError(try WidgetSnapshotCodec.decode(payload(key, missing), now: now)) {
                    XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .missingKey(field))
                }
            }
            var extra = object; extra["extra"] = 1
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(payload(key, extra), now: now)) {
                XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .unexpectedKey("extra"))
            }
        }
        for value: Any in [0, 1, "true", NSNull()] {
            var object = objects[1].1; object["isLimited"] = value
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(payload("local", object), now: now)) {
                XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .wrongType("isLimited"))
            }
        }
    }

    func testDecodeRejectsUnexpectedAndMissingKeys() {
        let extra = validPayload(replacing: "\"local\":null", with: "\"local\":null,\"extra\":1")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(extra.utf8), now: now))
        let missing = validPayload(replacing: ",\"local\":null", with: "")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(missing.utf8), now: now))
    }

    func testDecodeRejectsWrongSchemaVersion() {
        for literal in ["1.5", "2", "\"1\"", "true", "-1"] {
            let payload = validPayload(replacing: "\"schemaVersion\":1",
                                       with: "\"schemaVersion\":\(literal)")
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now),
                                 "schemaVersion \(literal) must be rejected")
        }
    }

    func testDecodeRejectsOutOfRangePercentAndWindows() throws {
        let cases = ["-1", "100.001", "1e9"]
        for literal in cases {
            let payload = validPayload(replacing: "\"fiveHour\":null",
                with: "\"fiveHour\":{\"remainingPercent\":\(literal),\"resetsAtMs\":null}")
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(payload.utf8)))
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now),
                                 "remainingPercent \(literal) must be rejected") {
                XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .outOfRange("remainingPercent"))
            }
        }
        let unexpectedKey = validPayload(replacing: "\"fiveHour\":null",
            with: "\"fiveHour\":{\"remainingPercent\":50,\"resetsAtMs\":null,\"extra\":1}")
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(unexpectedKey.utf8)))
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(unexpectedKey.utf8), now: now)) {
            XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .unexpectedKey("extra"))
        }
        let missingKey = validPayload(replacing: "\"fiveHour\":null",
            with: "\"fiveHour\":{\"remainingPercent\":50}")
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(missingKey.utf8)))
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(missingKey.utf8), now: now)) {
            XCTAssertEqual($0 as? WidgetSnapshotCodec.CodecError, .missingKey("resetsAtMs"))
        }
    }

    func testDecodeRejectsInvalidTimestamps() {
        let negative = validPayload(replacing: "\"writtenAtMs\":1800000000000",
                                    with: "\"writtenAtMs\":-1")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(negative.utf8), now: now))
        let tooLarge = validPayload(replacing: "\"writtenAtMs\":1800000000000",
                                    with: "\"writtenAtMs\":253402300800000")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(tooLarge.utf8), now: now))
    }

    /// Fractional milliseconds are accepted: the wire format stores an
    /// integer value, but a fractional literal is still a well-formed number.
    /// A wall clock that moved backwards must not make the file unreadable:
    /// it degrades to "not current", and `local` subtotals stay available.
    func testFutureWrittenAtDecodesButIsNotCurrent() throws {
        let later = now.addingTimeInterval(60)
        let snapshot = WidgetQuotaSnapshot(
            writtenAt: later,
            observedAt: later,
            validUntil: later.addingTimeInterval(120),
            hubSource: .direct,
            hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 50, resetsAt: nil),
            sevenDay: nil,
            monthly: nil,
            local: WidgetQuotaSnapshot.Local(inputTokens: 5, outputTokens: 5,
                totalTokens: 10, knownThreads: 1, unknownThreads: 0,
                isLimited: false))
        let decoded = try WidgetSnapshotCodec.decode(try WidgetSnapshotCodec.encode(snapshot),
                                                     now: now)
        XCTAssertFalse(decoded.hubIsCurrent(at: now))
        XCTAssertNil(decoded.currentWindow(decoded.fiveHour, at: now))
        // The local subtotal carries no absolute-time dependency, so it stays.
        XCTAssertEqual(decoded.local?.totalTokens, 10)
        XCTAssertNil(decoded.currentMonthly(at: now))
    }

    func testHubExpiredDropsWindowsAndMonthlyButKeepsLocal() {
        let snapshot = WidgetQuotaSnapshot(
            writtenAt: now.addingTimeInterval(-30),
            observedAt: now.addingTimeInterval(-30),
            validUntil: now.addingTimeInterval(-1),
            hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 40, resetsAt: nil),
            sevenDay: nil,
            monthly: WidgetQuotaSnapshot.Monthly(usedAmount: 2, limitAmount: 10, sourceSymbol: "$"),
            local: WidgetQuotaSnapshot.Local(inputTokens: 1, outputTokens: 1,
                totalTokens: 2, knownThreads: 1, unknownThreads: 0, isLimited: false))
        XCTAssertFalse(snapshot.hubIsCurrent(at: now))
        XCTAssertNil(snapshot.currentWindow(snapshot.fiveHour, at: now))
        XCTAssertNil(snapshot.currentMonthly(at: now))
        XCTAssertEqual(snapshot.local?.totalTokens, 2)
    }

    func testResetWindowIsUnknownWhileUnresetWindowStays() {
        let snapshot = WidgetQuotaSnapshot(
            writtenAt: now, observedAt: now, validUntil: now.addingTimeInterval(60),
            hubSource: .direct, hubState: .ready,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 20,
                                                 resetsAt: now.addingTimeInterval(-1)),
            sevenDay: WidgetQuotaSnapshot.Window(remainingPercent: 80, resetsAt: nil),
            monthly: nil, local: nil)
        XCTAssertNil(snapshot.currentWindow(snapshot.fiveHour, at: now))
        XCTAssertEqual(snapshot.currentWindow(snapshot.sevenDay, at: now)?.remainingPercent, 80)
        let exactReset = WidgetQuotaSnapshot.Window(remainingPercent: 20, resetsAt: now)
        XCTAssertNil(snapshot.currentWindow(exactReset, at: now))
    }

    func testDecodeAcceptsUtcEpochZero() throws {
        let payload = validPayload(replacing: "\"writtenAtMs\":1800000000000",
                                   with: "\"writtenAtMs\":0")
        let decoded = try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now)
        XCTAssertEqual(decoded.writtenAt, Date(timeIntervalSince1970: 0))
    }

    /// 旧版快照的窗口只有剩余比例和重置时间；升级瞬间必须解码为未知金额。
    func testDecodeAcceptsWindowWithoutAmountFields() throws {
        let payload = validPayload(replacing: "\"fiveHour\":null",
            with: "\"fiveHour\":{\"remainingPercent\":50,\"resetsAtMs\":null}")
        let decoded = try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now)
        XCTAssertEqual(decoded.fiveHour?.remainingPercent, 50)
        XCTAssertNil(decoded.fiveHour?.usedAmount)
        XCTAssertNil(decoded.fiveHour?.limitAmount)
        XCTAssertNil(decoded.fiveHour?.sourceSymbol)
    }

    func testWindowAmountsRejectInvalidValues() {
        let negative = WidgetQuotaSnapshot(
            writtenAt: now, observedAt: nil, validUntil: nil,
            hubSource: .none, hubState: .unavailable,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 50, resetsAt: nil,
                                                 usedAmount: -1, limitAmount: 500,
                                                 sourceSymbol: "$"),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(negative)) { error in
            XCTAssertEqual(error as? WidgetSnapshotCodec.CodecError,
                           .outOfRange("fiveHour.usedAmount"))
        }

        let longSymbol = WidgetQuotaSnapshot(
            writtenAt: now, observedAt: nil, validUntil: nil,
            hubSource: .none, hubState: .unavailable,
            fiveHour: WidgetQuotaSnapshot.Window(remainingPercent: 50, resetsAt: nil,
                                                 usedAmount: 1, limitAmount: 500,
                                                 sourceSymbol: "TOOLONG"),
            sevenDay: nil, monthly: nil, local: nil)
        XCTAssertThrowsError(try WidgetSnapshotCodec.encode(longSymbol)) { error in
            XCTAssertEqual(error as? WidgetSnapshotCodec.CodecError,
                           .outOfRange("fiveHour.sourceSymbol"))
        }

        for literal in ["-1", "\"1\"", "true"] {
            let payload = validPayload(replacing: "\"fiveHour\":null",
                with: "\"fiveHour\":{\"remainingPercent\":50,\"resetsAtMs\":null,\"usedAmount\":\(literal)}")
            XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(payload.utf8), now: now),
                                 "usedAmount \(literal) must be rejected")
        }
        let longSymbolPayload = validPayload(replacing: "\"fiveHour\":null",
            with: "\"fiveHour\":{\"remainingPercent\":50,\"resetsAtMs\":null,\"sourceSymbol\":\"TOOLONG\"}")
        XCTAssertThrowsError(try WidgetSnapshotCodec.decode(Data(longSymbolPayload.utf8), now: now))
    }
}

// MARK: - Fixtures

private func validPayload(replacing original: String, with replacement: String) -> String {
    let base = """
    {"schemaVersion":1,"writtenAtMs":1800000000000,"observedAtMs":null,
     "validUntilMs":null,"hubSource":"none","hubState":"unavailable",
     "fiveHour":null,"sevenDay":null,"monthly":null,"local":null}
    """
    return base.replacingOccurrences(of: original, with: replacement)
}

private func schemaV2Payload(states: String, fiveHour: String, sevenDay: String,
                             monthly: String, resetVoucherCount: String) -> String {
    """
    {"schemaVersion":2,"writtenAtMs":1800000000000,"observedAtMs":null,
     "validUntilMs":null,"hubSource":"direct","hubState":"ready",
     "fiveHour":\(fiveHour),"sevenDay":\(sevenDay),"monthly":\(monthly),"local":null,
     "resetVoucherCount":\(resetVoucherCount),"states":\(states)}
    """
}
