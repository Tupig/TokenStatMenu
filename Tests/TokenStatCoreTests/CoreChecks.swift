import Foundation
import TokenStatCore

@main struct CoreChecks {
    static var failures = 0
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        checks += 1
        if !condition() { failures += 1; print("FAIL: \(name)") }
    }
    static func json(_ string: String) -> Data { Data(string.utf8) }
    static func main() throws {
        var window = RateWindow()
        window.add(tokens: 10, at: 10); window.add(tokens: 15, at: 11)
        check(window.rate(at: 12) == 5, "5-second rate")
        check(window.rate(at: 15.1) == 3, "old bucket expires")
        check(window.rate(at: 16.1) == 0, "idle rate clears")
        var parser = StreamParser(format: .sse)
        let stream = json(": ping\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\r\n\r\ndata: [DONE]\r\n\r\n")
        var frames: [Data] = []
        for byte in stream { frames += try parser.feed(Data([byte])) }
        check(frames.count == 2, "SSE survives every UTF8/network split")
        let first = try UsageDecoder.decode(frames[0], streaming: true)
        check(first.output == "你好", "UTF8 preserved")
        check(tryDecode(frames[1]).terminal, "DONE terminal")
        var multiline = StreamParser(format: .sse)
        let parts = try multiline.feed(json("event: chunk\ndata: {\"a\":\ndata: 1}\n\n"))
        check(String(decoding: parts[0], as: UTF8.self) == "{\"a\":\n1}", "multi-line data joins")
        var ndjson = StreamParser(format: .ndjson)
        let native = try ndjson.feed(json("{\"message\":{\"content\":\"ok\"}}\n{\"done\":true,\"prompt_eval_count\":20,\"eval_count\":10,\"eval_duration\":2000000000}"), eof: true)
        check(native.count == 2, "NDJSON EOF flush")
        var oversized = StreamParser(format: .sse)
        let huge = Data(repeating: 0x61, count: 2_097_153)
        let batch = Data("data: {\"a\":1}\n\n".utf8) + Data("data: ".utf8) + huge + Data("\n\ndata: {\"b\":2}\n\n".utf8)
        let kept = try oversized.feed(batch)
        check(kept.count == 2 && String(decoding: kept[0], as: UTF8.self) == "{\"a\":1}"
            && String(decoding: kept[1], as: UTF8.self) == "{\"b\":2}",
            "an oversized SSE line drops only that event")
        let continued = try oversized.feed(Data("data: {\"c\":3}\n\n".utf8))
        check(continued.count == 1 && String(decoding: continued[0], as: UTF8.self) == "{\"c\":3}",
            "legal SSE input continues after an oversized line")
        var stuck = StreamParser(format: .sse)
        _ = try stuck.feed(Data(repeating: 0x62, count: 2_097_153))
        let noDelimiter = try stuck.feed(Data("data: {\"d\":4}".utf8))
        check(noDelimiter.isEmpty, "an oversized unfinished line cannot recover without a delimiter")
        let discardedEventEnd = try stuck.feed(Data("\n\n".utf8))
        check(discardedEventEnd.isEmpty, "a delimiter ends the discarded event without delivery")
        let recovered = try stuck.feed(Data("data: {\"d\":4}\n\n".utf8))
        check(recovered.count == 1 && String(decoding: recovered[0], as: UTF8.self) == "{\"d\":4}",
            "legal SSE input recovers only after the discarded event delimiter")
        var ndjsonOversized = StreamParser(format: .ndjson)
        let ndjsonBatch = Data("{\"a\":1}\n".utf8) + huge + Data("\n{\"b\":2}\n".utf8)
        let ndjsonKept = try ndjsonOversized.feed(ndjsonBatch)
        check(ndjsonKept.count == 2 && String(decoding: ndjsonKept[0], as: UTF8.self) == "{\"a\":1}"
            && String(decoding: ndjsonKept[1], as: UTF8.self) == "{\"b\":2}",
            "an oversized NDJSON line drops only that line")

        // Malformed/non-data SSE metadata must be ignored, while a truncated
        // data event is emitted only when EOF explicitly flushes it.
        var malformed = StreamParser(format: .sse)
        let ignored = try malformed.feed(json("event: message\nid: 7\nretry: nope\nnot-data\n\n"))
        check(ignored.isEmpty, "SSE metadata and unknown fields never become frames")
        let unfinishedFrames = try malformed.feed(json("data: {\"partial\":"))
        check(unfinishedFrames.isEmpty, "unfinished SSE data waits for a delimiter")
        let flushed = try malformed.feed(json("1}"), eof: true)
        check(flushed.count == 1 && String(decoding: flushed[0], as: UTF8.self) == "{\"partial\":1}",
            "EOF flushes a truncated final SSE event exactly once")
        let repeatedEOF = try malformed.feed(Data(), eof: true)
        check(repeatedEOF.isEmpty, "repeated EOF does not duplicate a frame")

        // STREAM-R2 contract: BOM is stripped only at absolute SSE byte zero;
        // every small split/bytewise feed must preserve UTF-8 and framing.
        let bomSource = Data("\u{FEFF}data: {\"split\":\"é\"}\r\n\r\n".utf8)
        for split in 0...bomSource.count {
            var bom = StreamParser(format: .sse)
            let a = try bom.feed(bomSource.prefix(split))
            let b = try bom.feed(bomSource.dropFirst(split))
            check((a + b).map { String(decoding: $0, as: UTF8.self) } == ["{\"split\":\"é\"}"], "SSE split BOM and CRLF split \(split)")
        }
        var bytewiseBOM = StreamParser(format: .sse); var bytewiseFrames: [Data] = []
        for byte in bomSource { bytewiseFrames += try bytewiseBOM.feed(Data([byte])) }
        check(bytewiseFrames == [Data("{\"split\":\"é\"}".utf8)], "SSE bytewise BOM UTF8 CRLF")
        for partialBOM in [Data([0xEF]), Data([0xEF, 0xBB])] {
            var incompleteBOM = StreamParser(format: .sse)
            let eofFrames = try incompleteBOM.feed(partialBOM, eof: true)
            check(eofFrames.isEmpty, "partial SSE BOM at EOF emits no frame")
            let repeatedBOMEOF = try incompleteBOM.feed(Data(), eof: true)
            check(repeatedBOMEOF.isEmpty, "repeated EOF after partial SSE BOM emits no frame")
        }
        for (label, input, expected) in [("lone CR", "data: a\r\rdata: b\r\r", ["a", "b"]), ("mixed", "data: a\r\ndata: b\ndata: c\r\n\r\n", ["a\nb\nc"])] {
            var framing = StreamParser(format: .sse)
            let got = try framing.feed(Data(input.utf8)).map { String(decoding: $0, as: UTF8.self) }
            check(got == expected, "SSE \(label) delimiters")
        }
        var repeatedBOM = StreamParser(format: .sse)
        let repeated = try repeatedBOM.feed(Data("\u{FEFF}\u{FEFF}data: x\n\n".utf8))
        check(repeated.isEmpty, "repeated leading BOM is not stripped twice")
        var midBOM = StreamParser(format: .sse)
        let mid = try midBOM.feed(Data("data: \u{FEFF}x\n\n".utf8))
        check(mid == [Data("\u{FEFF}x".utf8)], "mid-stream BOM is ordinary content")
        var ndjsonBOM = StreamParser(format: .ndjson)
        let ndjsonBOMFrames = try ndjsonBOM.feed(Data("\u{FEFF}{\"x\":1}\r\n".utf8))
        check(ndjsonBOMFrames == [Data("\u{FEFF}{\"x\":1}".utf8)], "NDJSON retains BOM and optional CR")

        // Inclusive physical-line and assembled-event caps. The event cap
        // includes inserted LF bytes, including an empty data line.
        let cap = 2_097_152
        var exactLine = StreamParser(format: .sse)
        let exactLineOut = try exactLine.feed(Data("data: ".utf8) + Data(repeating: 97, count: cap - 6) + Data("\n\n".utf8))
        check(exactLineOut.count == 1 && exactLineOut[0].count == cap - 6, "exact physical line cap accepted")
        var plusLine = StreamParser(format: .sse)
        let plusLineOut = try plusLine.feed(Data("data: ".utf8) + Data(repeating: 97, count: cap - 5) + Data("\n\n".utf8))
        check(plusLineOut.isEmpty, "physical line cap plus one rejected")
        var exactEvent = StreamParser(format: .sse)
        let firstPayload = Data(repeating: 98, count: cap - 8)
        let exactEventOut = try exactEvent.feed(Data("data: ".utf8) + firstPayload + Data("\ndata: \ndata: ".utf8) + Data(repeating: 100, count: 6) + Data("\n\n".utf8))
        check(exactEventOut.count == 1 && exactEventOut[0].count == cap, "exact assembled event cap with inserted LF accepted")
        var plusEvent = StreamParser(format: .sse)
        let plusEventOut = try plusEvent.feed(Data("data: ".utf8) + firstPayload + Data("\ndata: \ndata: ".utf8) + Data(repeating: 100, count: 7) + Data("\n\n".utf8))
        check(plusEventOut.isEmpty, "assembled event cap plus one rejected")
        var emptyRows = StreamParser(format: .sse)
        let emptyBatch = Data("data: x\ndata:\ndata:\ndata:\n\n".utf8)
        let emptyRowsOut = try emptyRows.feed(emptyBatch)
        check(emptyRowsOut == [Data("x\n\n\n".utf8)], "repeated empty data rows account for inserted LF bytes")
        var eventOverflow = StreamParser(format: .sse)
        _ = try eventOverflow.feed(Data("data: ".utf8) + Data(repeating: 101, count: cap - 6)
            + Data("\ndata: \ndata: 12345\ndata: xx\n".utf8))
        let sameEventSuffix = try eventOverflow.feed(Data("data: valid-looking\n\n".utf8))
        check(sameEventSuffix.isEmpty, "a same-event data suffix cannot recover an oversized event")
        let eventRecovered = try eventOverflow.feed(Data("data: event-recovered\n\n".utf8))
        check(eventRecovered == [Data("event-recovered".utf8)], "a real blank delimiter recovers after an oversized event")
        var discard = StreamParser(format: .sse)
        _ = try discard.feed(Data("data: ".utf8) + Data(repeating: 99, count: cap + 1))
        var eofDiscard = StreamParser(format: .sse)
        _ = try eofDiscard.feed(Data("data: ".utf8) + Data(repeating: 102, count: cap + 1))
        let unfinishedDiscardEOF = try eofDiscard.feed(Data(), eof: true)
        check(unfinishedDiscardEOF.isEmpty, "EOF cannot resurrect an unfinished discarded line")
        let unfinishedDiscardRepeatedEOF = try eofDiscard.feed(Data(), eof: true)
        check(unfinishedDiscardRepeatedEOF.isEmpty, "repeated EOF cannot resurrect an unfinished discarded line")
        let suffix = try discard.feed(Data("data: valid-looking\n\n".utf8))
        check(suffix.isEmpty, "data-looking suffix cannot recover discarded line")
        let discardEOF = try discard.feed(Data(), eof: true)
        check(discardEOF.isEmpty, "EOF cannot resurrect discarded line")
        let discardRepeatedEOF = try discard.feed(Data(), eof: true)
        check(discardRepeatedEOF.isEmpty, "repeated EOF cannot resurrect discarded line")
        let recoveredAfterSeparator = try discard.feed(Data("data: recovered\n\n".utf8))
        check(recoveredAfterSeparator.map { String(decoding: $0, as: UTF8.self) } == ["recovered"], "real blank delimiter recovers")

        var ndjsonExact = StreamParser(format: .ndjson)
        let ndjsonExactOut = try ndjsonExact.feed(Data(repeating: 120, count: cap) + Data("\n".utf8))
        check(ndjsonExactOut.count == 1 && ndjsonExactOut[0].count == cap, "NDJSON exact physical cap accepted")
        var ndjsonPlus = StreamParser(format: .ndjson)
        let ndjsonPlusOut = try ndjsonPlus.feed(Data(repeating: 120, count: cap + 1) + Data("\n".utf8))
        check(ndjsonPlusOut.isEmpty, "NDJSON physical cap plus one rejected")
        var ndjsonExactCRLF = StreamParser(format: .ndjson)
        _ = try ndjsonExactCRLF.feed(Data(repeating: 121, count: cap) + Data([13]))
        let ndjsonExactCRLFOut = try ndjsonExactCRLF.feed(Data([10]))
        check(ndjsonExactCRLFOut == [Data(repeating: 121, count: cap)],
              "NDJSON exact cap excludes a CRLF delimiter split across callbacks")
        var ndjsonEOFCR = StreamParser(format: .ndjson)
        let ndjsonEOFCRFrames = try ndjsonEOFCR.feed(Data("tail\r".utf8), eof: true)
        check(ndjsonEOFCRFrames == [Data("tail\r".utf8)], "NDJSON EOF preserves a literal trailing CR")
        var ndjsonPlusEOFCR = StreamParser(format: .ndjson)
        let ndjsonPlusEOFCRFrames = try ndjsonPlusEOFCR.feed(Data(repeating: 122, count: cap) + Data([13]), eof: true)
        check(ndjsonPlusEOFCRFrames.isEmpty, "NDJSON cap plus literal EOF CR is rejected")
        var ndjsonInternalCR = StreamParser(format: .ndjson)
        let ndjsonInternalCROut = try ndjsonInternalCR.feed(Data("left\rright\n".utf8))
        check(ndjsonInternalCROut == [Data("left\rright".utf8)], "NDJSON preserves an internal CR")
        var ndjsonOrdinaryCRLF = StreamParser(format: .ndjson)
        let ndjsonOrdinaryCRLFOut = try ndjsonOrdinaryCRLF.feed(Data("ordinary\r\n".utf8))
        check(ndjsonOrdinaryCRLFOut == [Data("ordinary".utf8)], "NDJSON CRLF removes only its delimiter CR")

        // Ollama terminal/count/TPS semantics require JSON Boolean true.
        for done in ["false", "0", "1", "\"true\"", "null", "missing"] {
            let field = done == "missing" ? "" : "\"done\":\(done),"
            let obs = try UsageDecoder.decode(json("{\(field)\"message\":{\"content\":\"kept\"},\"prompt_eval_count\":2,\"eval_count\":3,\"prompt_eval_duration\":1000000000,\"eval_duration\":1000000000}"), streaming: true)
            check(!obs.terminal && obs.output == "kept" && obs.usage == nil
                && obs.serverInputTPS == nil && obs.serverOutputTPS == nil,
                  "Ollama done \(done) preserves content without authority")
        }
        let doneTrue = try UsageDecoder.decode(json("{\"done\":true,\"prompt_eval_count\":2,\"eval_count\":3,\"prompt_eval_duration\":1000000000,\"eval_duration\":1000000000}"), streaming: true)
        check(doneTrue.terminal && doneTrue.usage == TokenUsage(input: 2, output: 3) && doneTrue.serverInputTPS == 2 && doneTrue.serverOutputTPS == 3, "Ollama Boolean true is authoritative")

        var ndjsonMalformed = StreamParser(format: .ndjson)
        let ndjsonTrailing = try ndjsonMalformed.feed(json("\nnot-json\n{\"ok\":true}"), eof: true)
        check(ndjsonTrailing.count == 2
            && String(decoding: ndjsonTrailing[0], as: UTF8.self) == "not-json"
            && String(decoding: ndjsonTrailing[1], as: UTF8.self) == "{\"ok\":true}",
            "NDJSON preserves nonempty synthetic lines and flushes the final line")
        let ollama = try UsageDecoder.decode(native[1], streaming: true)
        check(ollama.usage?.total == 30 && ollama.serverOutputTPS == 5, "Ollama final usage and server TPS")
        let responses = try UsageDecoder.decode(json("{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":9}}}"), streaming: true)
        check(responses.terminal && responses.usage?.total == 16, "Responses final nested usage")
        let usageBodies: (String, String) -> [(String, String)] = { input, output in [
            ("Chat", "{\"usage\":{\"prompt_tokens\":\(input),\"completion_tokens\":\(output)}}"),
            ("Responses", "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":\(input),\"output_tokens\":\(output)}}}"),
            ("Ollama", "{\"done\":true,\"prompt_eval_count\":\(input),\"eval_count\":\(output),\"prompt_eval_duration\":1000000000,\"eval_duration\":1000000000}"),
        ] }
        for literal in ["1.5", "999999999999.00001", "true", "-1", "1000000000000", "null", "\"2\"", "5e-324", "1e308"] {
            for (field, input, output) in [("input", literal, "2"), ("output", "2", literal)] {
                for (protocolName, body) in usageBodies(input, output) {
                    for streaming in [true, false] {
                        let decoded = try UsageDecoder.decode(json(body), streaming: streaming)
                        let label = "\(protocolName) \(field)=\(literal) streaming=\(streaming)"
                        check(decoded.usage == nil, "\(label) cannot become exact")
                        if protocolName == "Ollama" {
                            check(decoded.terminal, "\(label) preserves completion")
                            check(decoded.serverInputTPS == nil && decoded.serverOutputTPS == nil, "\(label) cannot produce either server speed")
                        }
                    }
                }
            }
        }
        for (literal, count) in [("0", 0), ("2.0", 2), ("2e0", 2), ("999999999999", 999_999_999_999)] {
            for (protocolName, body) in usageBodies(literal, literal) {
                for streaming in [true, false] {
                    let decoded = try UsageDecoder.decode(json(body), streaming: streaming)
                    check(decoded.usage == TokenUsage(input: count, output: count), "\(protocolName) exact integer \(literal) remains valid streaming=\(streaming)")
                    if protocolName == "Ollama" {
                        check(decoded.serverInputTPS == Double(count) && decoded.serverOutputTPS == Double(count), "Ollama exact integer \(literal) has both finite speeds")
                    }
                }
            }
        }
        check(Double.leastNonzeroMagnitude > 0 && Double.leastNonzeroMagnitude / 1e9 == 0, "5e-324 nanoseconds exercises seconds underflow")
        let tinySeconds = 1e-310 / 1e9
        check(tinySeconds > 0 && !(10 / tinySeconds).isFinite, "1e-310 nanoseconds exercises final division overflow, not seconds underflow")
        for field in ["prompt_eval_duration", "eval_duration"] {
            for duration in ["0", "-1", "true", "null", "\"100\"", "5e-324", "1e-310", "1e308"] {
                let inputDuration = field == "prompt_eval_duration" ? duration : "2000000000"
                let outputDuration = field == "eval_duration" ? duration : "2000000000"
                let value = try UsageDecoder.decode(json("{\"done\":true,\"prompt_eval_count\":20,\"eval_count\":10,\"prompt_eval_duration\":\(inputDuration),\"eval_duration\":\(outputDuration)}"), streaming: true)
                check(value.terminal && value.usage == TokenUsage(input: 20, output: 10), "\(field)=\(duration) preserves completion and exact counts")
                let speed = field == "prompt_eval_duration" ? value.serverInputTPS : value.serverOutputTPS
                let unaffectedSpeed = field == "prompt_eval_duration" ? value.serverOutputTPS : value.serverInputTPS
                check(unaffectedSpeed == (field == "prompt_eval_duration" ? 5 : 10), "\(field)=\(duration) does not discard the other valid speed")
                if duration == "1e308" {
                    let expected = Double(field == "prompt_eval_duration" ? 20 : 10) / (1e308 / 1e9)
                    check(speed == expected && expected.isFinite && expected > 0, "\(field) large finite duration yields the expected positive speed")
                } else {
                    check(speed == nil, "\(field)=\(duration) invalid, seconds underflow or division overflow stays unknown")
                }
            }
        }
        let tool = try UsageDecoder.decode(json("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{}\"}}]}}]}"), streaming: true)
        check(tool.output == "{}", "tool call deltas counted")
        let responsesDelta = try UsageDecoder.decode(json("{\"type\":\"response.output_text.delta\",\"delta\":\"stream delta\"}"), streaming: true)
        check(responsesDelta.output == "stream delta" && !responsesDelta.terminal && !responsesDelta.failed,
              "Responses streaming delta preserves output without completion")
        for status in ["failed", "incomplete"] {
            let nonStreamingResponse = try UsageDecoder.decode(json("{\"output\":[{\"content\":[{\"text\":\"text\"}],\"arguments\":\" args\"}],\"status\":\"\(status)\",\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":5}}"), streaming: false)
            check(nonStreamingResponse.output == "text args" && nonStreamingResponse.failed
                && !nonStreamingResponse.terminal && nonStreamingResponse.usage == TokenUsage(input: 4, output: 5),
                  "nonstreaming Responses \(status) preserves output and exact usage")
        }
        let nilError = try UsageDecoder.decode(json("{\"error\":null,\"choices\":[{\"message\":{\"content\":\"OK\"}}]}"), streaming: false)
        check(!nilError.failed, "null error field is not a failure")
        check(TokenEstimator.units("hello你好") == TokenEstimator.units("he") + TokenEstimator.units("llo你") + TokenEstimator.units("好"), "estimate independent of chunk boundaries")
        let supportedMessageUnits = TokenEstimator.input(["messages": [["content": "abcd", "unsupported": 7] as [String: Any]]])
        check(supportedMessageUnits == 1, "unsupported message scalars contribute zero estimate units")
        var config = AppConfiguration(); config.inputPrice = 1; config.outputPrice = 2
        let engine = MetricsEngine()
        let a = engine.begin(model: "m", input: 30, config: config, now: 10)
        let b = engine.begin(model: "m", input: 40, config: config, now: 10)
        engine.firstByte(a, now: 10.25)
        var delta = Observation(); delta.output = "hello你好"
        engine.observe(a, delta, now: 11)
        let before = engine.snapshot(now: 12).outputTPS
        var usage = Observation(); usage.usage = TokenUsage(input: 100, output: 50)
        engine.observe(a, usage, now: 12); engine.observe(a, usage, now: 12)
        let partial = engine.snapshot(now: 12)
        check(partial.input == 140 && partial.output == 50 && partial.active == 2, "authoritative usage replaces estimate; independent concurrent requests")
        check(partial.outputTPS == before, "usage reconciliation does not spike speed")
        engine.finish(a, success: true, now: 13)
        check(engine.finish(a, success: false, now: 14) == nil, "finish is idempotent")
        engine.finish(b, success: false, now: 14)
        let final = engine.snapshot(now: 15)
        check(final.requests == 2 && final.failures == 1 && final.active == 0, "failure and request accounting")
        check(final.outputTPS == 0 && final.input == 140, "idle and final totals")
        check(abs(final.costUSD - 0.00024) < 1e-10, "cost calculated from final usage")
        check(final.averageFirstByteMS == 250, "first-byte latency")
        let isolated = MetricsEngine()
        let old = isolated.begin(model: "old", input: 1, config: config, now: 10)
        var burst = Observation(); burst.output = String(repeating: "a", count: 80)
        isolated.observe(old, burst, now: 11)
        _ = isolated.begin(model: "waiting", input: 1, config: config, now: 12)
        isolated.finish(old, success: true, now: 12)
        check(isolated.snapshot(now: 12).outputTPS == 0, "completed request must not inflate another active request speed")
        let month = QuotaSnapshot.currentMonth()
        let quota = try QuotaSnapshot.parse(json("{\"data\":{\"used_tokens\":800,\"total_tokens\":1000,\"month\":\"\(month)\"}}"), config: config)
        check(quota.fraction == 0.8 && quota.remaining == 200, "quota mapping")
        do { _ = try QuotaSnapshot.parse(json("{}"), config: config); check(false, "missing quota should fail") } catch { check(true, "missing quota fails") }
        do { _ = try QuotaSnapshot.parse(json("{\"data\":{\"used_tokens\":1,\"month\":\"1999-01\"}}"), config: config); check(false, "stale month should fail") } catch { check(true, "stale month fails") }
        var http = HTTPDecoder()
        let raw = json("POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 7\r\n\r\n{\"a\":1}")
        var request: LocalRequest?
        for byte in raw { request = try http.feed(Data([byte])) ?? request }
        check(request?.body == json("{\"a\":1}"), "HTTP byte-split Content-Length")
        var chunks = HTTPDecoder()
        let c = try chunks.feed(json("POST /api/chat HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"))
        check(c?.body == json("abcde"), "HTTP chunked decoding")
        do { var h = HTTPDecoder(); _ = try h.feed(json("POST / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n")); check(false, "ambiguous framing should fail") } catch { check(true, "ambiguous framing rejected") }
        do { var h = HTTPDecoder(); _ = try h.feed(json("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n")); check(false, "negative body should fail") } catch { check(true, "negative body rejected") }
        do { var c = config; c.endpoint = "http://example.org/v1/chat/completions"; _ = try c.validated(); check(false, "remote plaintext should fail") } catch { check(true, "remote plaintext guard") }
        do {
            var c = config; c.endpoint = "https://example.org/v1/chat/completions"
            let validated = try c.validated()
            check(validated.endpoint == c.endpoint, "fixture HTTPS endpoint is accepted")
        } catch { check(false, "fixture HTTPS endpoint is accepted") }
        do {
            var c = config; c.endpoint = "http://example.org/v1/chat/completions"; c.allowInsecureHTTP = true
            let validated = try c.validated()
            check(validated.allowInsecureHTTP, "remote HTTP requires explicit opt-in")
        } catch { check(false, "remote HTTP explicit opt-in") }
        let baseURL = URLComponents(string: "http://example.org/v1/chat/completions")!
        var userInfoURL = baseURL
        userInfoURL.user = "synthetic-user"
        userInfoURL.password = "synthetic-password"
        var fragmentURL = baseURL
        fragmentURL.fragment = "synthetic-fragment"
        for (label, components) in [("userinfo", userInfoURL), ("fragment", fragmentURL)] {
            var c = config
            c.endpoint = components.string!
            c.allowInsecureHTTP = true
            do { _ = try c.validated(); check(false, "URL containing \(label) should be rejected") }
            catch { check(true, "URL containing \(label) was rejected") }
        }
        do { var c = config; c.port = 1023; _ = try c.validated(); check(false, "low proxy port rejected") }
        catch { check(true, "low proxy port rejected") }
        do { var c = config; c.endpoint = "http://127.0.0.1:18765/v1/chat/completions"; _ = try c.validated(); check(false, "self-referencing upstream rejected") }
        catch { check(true, "self-referencing upstream rejected") }
        let url = try config.upstreamURL(for: "/v1/responses")
        check(url.path == "/v1/responses", "upstream route mapping")
        let concurrent = MetricsEngine(), prices = config
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            let id = concurrent.begin(model: "worker", input: 1, config: prices, now: 100)
            var event = Observation(); event.usage = TokenUsage(input: 7, output: 3)
            concurrent.observe(id, event, now: 101)
            concurrent.finish(id, success: true, now: 102)
        }
        let totals = concurrent.snapshot(now: 103)
        check(totals.requests == 100 && totals.input == 700 && totals.output == 300, "100 concurrent completions never lose counts")
        check(totals.active == 0 && totals.failures == 0, "all concurrent requests finalized once")
        try gatewayChecks()
        try proxyChecks()
        try windowQuotaChecks()
        try localCodexUsageChecks()
        try hubChecks()
        try hubScannerChecks()
        try directQuotaChecks()
        resetVoucherChecks()
        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
    static func tryDecode(_ data: Data) -> Observation { (try? UsageDecoder.decode(data, streaming: true)) ?? Observation() }
}
