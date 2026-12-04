import Foundation
import TokenStatCore

extension CoreChecks {
    static func resetVoucherChecks() {
        check(TokenHubResetVoucherDecoder.decode(
            json(#"{"code":0,"message":"ok","data":{"items":[],"total":2,"page":1,"page_size":20}}"#)) == 2,
              "reset voucher total decodes")
        check(TokenHubResetVoucherDecoder.decode(json(#"{"data":{"total":0}}"#)) == 0,
              "reset voucher zero is preserved")

        // VEXP-01 RED contract. The decoder does not receive a wall clock:
        // legal past values must reach the single App/Widget projection, which
        // decides whether the count remains current at its own observation time.
        func summary(_ payload: String) -> TokenHubResetVoucherSummary? {
            TokenHubResetVoucherDecoder.decodeSummary(json(payload))
        }
        let earliest = summary(#"{"data":{"total":2,"items":[{"expires_at":"2099-01-02T00:00:00.250Z"},{"expires_at":"2099-01-01T08:00:00+08:00"}]}}"#)
        check(earliest?.count == 2, "complete voucher summary preserves independent count")
        check(earliest?.resetVoucherExpiresAt == Date(timeIntervalSince1970: 4_070_908_800),
              "complete unordered RFC3339 items select the local earliest expiry")
        let past = summary(#"{"data":{"total":1,"items":[{"expires_at":"2020-01-01T00:00:00Z"}]}}"#)
        check(past?.count == 1 && past?.resetVoucherExpiresAt != nil,
              "legal past expiry remains raw evidence for the current projection")
        let zero = summary(#"{"data":{"total":0,"items":[]}}"#)
        check(zero?.count == 0 && zero?.resetVoucherExpiresAt == nil,
              "valid zero never constructs an expiry")
        let oneHundredItems = "{\"data\":{\"total\":100,\"items\":[" +
            Array(repeating: "{\"expires_at\":\"2099-01-01T00:00:00Z\"}", count: 100).joined(separator: ",") + "]}}"
        let oneHundred = summary(oneHundredItems)
        check(oneHundred?.count == 100 && oneHundred?.resetVoucherExpiresAt == Date(timeIntervalSince1970: 4_070_908_800),
              "the existing 100-item request limit is a complete local expiry shape")

        let oversizedFractionalExpiry = "2099-01-01T00:00:00." + String(repeating: "1", count: 110) + "Z"
        let countOnlyCases = [
            #"{"data":{"total":2}}"#,
            #"{"data":{"total":2,"items":null}}"#,
            #"{"data":{"total":2,"items":{}}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":null},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":3},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"2099-01-01"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"prefix 2099-01-01T00:00:00Z"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"2099-02-30T00:00:00Z"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"1969-12-31T23:59:59Z"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"10000-01-01T00:00:00Z"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"2099-01-01T00:00:00Z\n"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"items":[{"expires_at":"２０９９-01-01T00:00:00Z"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            "{\"data\":{\"total\":2,\"items\":[{\"expires_at\":\"\(oversizedFractionalExpiry)\"},{\"expires_at\":\"2099-01-01T00:00:00Z\"}]}}",
            #"{"data":{"total":2,"items":[{"expires_at":"2099-01-01T00:00:00+99:99"},{"expires_at":"2099-01-01T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"page":2,"page_size":100,"items":[{"expires_at":"2099-01-01T00:00:00Z"},{"expires_at":"2099-01-02T00:00:00Z"}]}}"#,
            #"{"data":{"total":2,"page":1,"page_size":"100","items":[{"expires_at":"2099-01-01T00:00:00Z"},{"expires_at":"2099-01-02T00:00:00Z"}]}}"#,
        ]
        for payload in countOnlyCases {
            let value = summary(payload)
            check(value?.count == 2 && value?.resetVoucherExpiresAt == nil,
                  "incomplete or malformed expiry keeps the independently valid count")
        }
        let overOnePage = "{\"data\":{\"total\":101,\"items\":[" +
            Array(repeating: "{\"expires_at\":\"2099-01-01T00:00:00Z\"}", count: 101).joined(separator: ",") + "]}}"
        let overOnePageSummary = summary(overOnePage)
        check(overOnePageSummary?.count == 101 && overOnePageSummary?.resetVoucherExpiresAt == nil,
              "local completeness guard never calls more than the existing 100-item first page complete")

        let malformed = [
            #"{"data":{}}"#,
            #"{"data":{"total":null}}"#,
            #"{"data":{"total":-1}}"#,
            #"{"data":{"total":1.5}}"#,
            #"{"data":{"total":"2"}}"#,
            #"{"data":{"total":true}}"#,
            #"{"data":{"total":1000001}}"#,
            #"{"data":[]}"#,
            #"[]"#,
            #"{}"#,
            "",
        ]
        for payload in malformed {
            check(TokenHubResetVoucherDecoder.decode(json(payload)) == nil,
                  "reset voucher malformed payload rejected: \(payload)")
            check(summary(payload) == nil,
                  "summary rejects the same malformed count shape instead of silently weakening total validation")
        }

        let padding = String(repeating: " ", count: 1_048_576)
        check(TokenHubResetVoucherDecoder.decode(json(#"{"data":{"total":1}}"# + padding)) == nil,
              "reset voucher oversized response rejected")
        check(summary(#"{"data":{"total":1}}"# + padding) == nil,
              "summary preserves the shared one-mebibyte response bound")
    }
}
