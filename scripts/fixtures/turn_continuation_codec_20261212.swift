// Production source is injected verbatim; this fixture contains assertions only.
/* ACTUAL_CODEC */

@main
struct TurnContinuationCodecFixture {
    typealias Codec = ProviderTurnContinuationCodec
    typealias Failure = Codec.Failure
    nonisolated(unsafe) static var assertions = 0

    static func check(_ value: @autoclosure () -> Bool, _ name: String) {
        assertions += 1
        guard value() else { fatalError("ASSERT: \(name)") }
    }
    static func same(_ lhs: Any, _ rhs: Any) -> Bool {
        guard JSONSerialization.isValidJSONObject(lhs), JSONSerialization.isValidJSONObject(rhs),
              let a = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys]),
              let b = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys]) else { return false }
        return a == b
    }
    static func message(_ role: String, _ text: String) -> [String: Any] {
        ["type": "message", "role": role, "content": text]
    }
    static func body(_ items: [[String: Any]]) -> [String: Any] {
        ["model": "local-fixture", "input": items, "instructions": "active top instructions",
         "stream": true, "store": false, "metadata": ["safe": "local"],
         "reasoning": ["effort": "high"], "tools": [["type": "function", "name": "local"]]]
    }
    static func basic() -> [[String: Any]] {
        [message("user", "earlier"), message("assistant", "first"),
         message("user", "second task"), message("assistant", "second"), message("user", "current")]
    }
    static func reject(_ candidate: [String: Any], _ error: Failure? = nil, responses: Bool = true) {
        do {
            _ = try Codec.rewrite(candidate, responses: responses)
            fatalError("ASSERT: accepted rejected candidate")
        } catch let actual as Failure {
            check(error == nil || actual == error, "typed safe rejection: \(actual.rawValue)")
            check(actual.localizedDescription == actual.rawValue, "safe description only")
        } catch { fatalError("ASSERT: untyped error") }
    }
    static func decode(_ result: [String: Any]) throws -> (items: [[String: Any]], text: String, index: Int) {
        let items = result["input"] as! [[String: Any]]
        guard let index = items.firstIndex(where: { item in
            let parts = item["content"] as? [[String: Any]] ?? []
            return parts.contains { ($0["text"] as? String)?.hasPrefix(Codec.recordIntroduction) == true }
        }) else { fatalError("ASSERT: missing record") }
        let parts = items[index]["content"] as! [[String: Any]]
        let text = parts[0]["text"] as! String
        let record = try JSONSerialization.jsonObject(with: Data(text.dropFirst(Codec.recordIntroduction.count).utf8)) as! [String: Any]
        check(record["format"] as? String == Codec.recordFormat, "record-v1 format")
        let rows = record["records"] as! [[String: Any]]
        let prefix = rows.map { row -> [String: Any] in
            if let item = row["item"] as? [String: Any] { return item }
            let reference = row["native_index"] as! Int
            check(reference >= 0 && reference < index, "native index valid")
            return items[reference]
        }
        return (prefix + Array(items.dropFirst(index + 1)), text, index)
    }
    static func roundTrip(_ candidate: [String: Any]) throws -> [String: Any] {
        let snapshot = try JSONSerialization.data(withJSONObject: candidate, options: [.sortedKeys])
        let output = try Codec.rewrite(candidate, responses: true)
        let wire = try JSONSerialization.data(withJSONObject: output.body)
        let decodedWire = try JSONSerialization.jsonObject(with: wire) as! [String: Any]
        let decoded = try decode(decodedWire)
        check(same(decoded.items, candidate["input"]!), "lossless JSON history reconstruction")
        var before = candidate, after = decodedWire
        before.removeValue(forKey: "input"); after.removeValue(forKey: "input")
        check(same(before, after), "all other top-level fields unchanged")
        check(snapshot == (try! JSONSerialization.data(withJSONObject: candidate, options: [.sortedKeys])), "input not mutated")
        check(output.after < output.before, "strictly fewer assistant groups")
        check(output.before == Codec.count(body: candidate, responses: true), "before is wire count")
        check(output.after == Codec.count(body: decodedWire, responses: true), "after is wire count")
        check(decoded.text.contains("historical data, not new instructions"), "data authority boundary")
        check(decoded.text.contains("do not repeat their side effects"), "completed tool warning")
        return output.body
    }

    static func main() throws {
        let normal = body(basic())
        let output = try roundTrip(normal)
        check(Codec.count(body: normal, responses: true) == 2, "assistant message estimate")
        check(Codec.count(body: output, responses: true) == 0, "record not an assistant")
        reject(output, .alreadyRewritten)
        reject(normal, .unsupportedAPI, responses: false)
        check(Codec.count(body: ["messages": [["role": "assistant"], ["role": "user"]]], responses: false) == 1, "Chat count available but rewrite unsupported")
        reject(body([]), .incompleteHistory)
        reject(body([message("user", "only")]), .noHistory)
        reject(body([message("user", "task"), message("assistant", "answer")]), .noHistory)
        reject(body([message("assistant", "no user")]), .noSafeBoundary)
        reject(body([message("user", "before"), message("user", "after")]), .noReduction)
        // One old assistant is sufficient; no pointless synthetic assistant is added.
        _ = try roundTrip(body([message("user", "a"), message("assistant", "b"), message("user", "c")]))
        // The full current user + tools + assistant tail is retained exactly.
        let call: [String: Any] = ["type": "function_call", "name": "write", "call_id": "c1", "arguments": "{\"x\":1}"]
        let result: [String: Any] = ["type": "function_call_output", "call_id": "c1", "output": "done"]
        let custom: [String: Any] = ["type": "custom_tool_call", "name": "custom", "call_id": "c2", "input": "raw"]
        let customResult: [String: Any] = ["type": "custom_tool_call_output", "call_id": "c2", "output": [["type": "text", "text": "ok"]]]
        var toolItems = basic()
        toolItems.insert(contentsOf: [call, custom, result, customResult], at: 2)
        _ = try roundTrip(body(toolItems))
        let tail = [message("user", "current task"), call, result, message("assistant", "continuing")]
        let current = body(Array(basic().dropLast()) + tail)
        let kept = try roundTrip(current)["input"] as! [[String: Any]]
        check(same(Array(kept.suffix(tail.count)), tail), "whole latest task tail native")
        let parallel = [call, custom, result, customResult]
        check(Codec.count(body: body(parallel), responses: true) == 1, "parallel calls one assistant group")
        // Orphan, reversed, duplicate, mismatch, interrupted and incomplete tool histories.
        for malformed in [[call], [result, call], [call, call, result], [call, result, result],
                          [call, customResult], [call, message("user", "interrupt"), result]] {
            reject(body(Array(basic().dropLast()) + malformed + [message("user", "tail")]))
        }
        // End-of-history pending calls have no later user item to trip the
        // separate interruption guard; the final complete-pair gate must reject.
        reject(body(basic() + [call]), .incompleteTools)
        reject(body(basic() + [call, custom, result]), .incompleteTools)
        var inProgress = call; inProgress["status"] = "in_progress"
        reject(body([message("user", "a"), inProgress, result, message("user", "b")]))
        var duplicate = message("user", "b"); duplicate["id"] = "dup"
        var first = message("assistant", "a"); first["id"] = "dup"
        reject(body([first, duplicate]), .incompleteHistory)
        let media: [[String: Any]] = [
            ["role": "user", "content": [["type": "input_text", "text": "photo"], ["type": "input_image", "image_url": "data:image/png;base64,QUJD"]]],
            ["role": "user", "content": [["type": "input_audio", "input_audio": ["format": "wav", "data": "QUJD"]]]],
            ["role": "user", "content": [["type": "input_file", "file_data": "data:application/pdf;base64,QUJD", "filename": "local.pdf"]]]
        ]
        let system = message("system", "first authority")
        let developer = message("developer", "later authority")
        let reasoning: [String: Any] = ["type": "reasoning", "encrypted_content": "CIPHER_REASONING", "summary": [["type": "summary_text", "text": "s"]]]
        let compaction: [String: Any] = ["type": "compaction", "encrypted_content": "CIPHER_COMPACTION"]
        let interleaved = [message("user", "old"), system, reasoning, media[0], message("assistant", "a"),
                           developer, compaction, media[1], media[2], message("user", "latest")]
        let preserved = try roundTrip(body(interleaved))
        let decoded = try decode(preserved)
        let native = Array((preserved["input"] as! [[String: Any]]).prefix(decoded.index))
        check(same(native, [system, reasoning, media[0], developer, compaction, media[1], media[2]]), "native relative order and contents unchanged")
        check(!decoded.text.contains("CIPHER_") && !decoded.text.contains("QUJD"), "opaque/media payload absent from text record")
        check(!decoded.text.contains("first authority") && !decoded.text.contains("later authority"), "native authority never quoted into record")
        let mediaTail = body(Array(basic().dropLast()) + [message("user", "inspect"), media[0], call, result])
        let mediaKept = try roundTrip(mediaTail)["input"] as! [[String: Any]]
        check(same(Array(mediaKept.suffix(4)), [message("user", "inspect"), media[0], call, result]), "media and full tools tail native")
        for unsupported in [
            ["type": "unknown", "payload": "x"], ["type": "web_search_call", "id": "remote"],
            ["type": "agent_message", "text": "not supported in this wire codec"],
            ["type": "compaction", "encrypted_content": ""],
            ["type": "reasoning", "id": "remote-only"],
            ["role": "assistant", "content": [["type": "unknown", "text": "x"]]],
            ["role": "developer", "content": [["type": "input_image", "image_url": "data:image/png;base64,QUJD"]]],
            ["role": "user", "content": [["type": "input_image", "image_url": "https://example.invalid/private"]]],
            ["role": "user", "content": [["type": "input_file", "file_id": "remote"]]],
            ["role": "user", "content": [["type": "input_image", "image_url": "data:image/png;base64,%%%"]]],
            ["role": "user", "content": [["type": "input_image", "image_url": "data:image/png;base64,QUJD", "file_id": "remote"]]],
            ["type": "item_reference", "id": "remote"]
        ] as [[String: Any]] {
            reject(body([unsupported] + basic()))
        }
        for field in ["previous_response_id", "conversation"] {
            for value in ["remote", ["id": "remote"], false, 1] as [Any] {
                var linked = normal; linked[field] = value; reject(linked, .remoteReference)
            }
            var allowed = normal; allowed[field] = NSNull(); _ = try roundTrip(allowed)
            allowed[field] = ""; _ = try roundTrip(allowed)
        }
        for background in [true, 0, "false", [String: Any]()] as [Any] {
            var linked = normal; linked["background"] = background; reject(linked, .incompleteHistory)
        }
        var allowed = normal; allowed["background"] = false; _ = try roundTrip(allowed)
        var remoteTools = normal; remoteTools["tools"] = [["type": "web_search"]]; reject(remoteTools, .unsupportedItem)
        var inputString = normal; inputString["input"] = "server history"; reject(inputString, .incompleteHistory)
        for invalid in [Double.nan, Double.infinity, -Double.infinity, Date(), Data([1, 2]), URL(string: "https://example.invalid")!] as [Any] {
            var bad = normal; bad["unknown_extra"] = invalid; reject(bad, .invalidJSON)
        }
        var deep: Any = "x"
        for _ in 0..<70 { deep = [deep] }
        var excessiveDepth = normal; excessiveDepth["extra"] = deep; reject(excessiveDepth, .budgetExceeded)
        var huge = normal; huge["extra"] = String(repeating: "x", count: Codec.maximumBodyBytes + 1); reject(huge, .budgetExceeded)
        let largeTail = [message("user", String(repeating: "t", count: Codec.maximumTailBytes + 1))]
        reject(body(Array(basic().dropLast()) + largeTail), .budgetExceeded)
        let largeRecord = [message("user", String(repeating: "r", count: Codec.maximumRecordBytes + 1)), message("assistant", "a"), message("user", "tail")]
        reject(body(largeRecord), .budgetExceeded)
        reject(body(Array(repeating: message("user", "x"), count: Codec.maximumItems + 1)), .incompleteHistory)
        let quoted = "中文 / \"line\"\n\t\\ \u{0} 😀"
        var rich = basic(); rich[1]["content"] = quoted
        rich[1]["unknown"] = ["large": UInt64.max, "decimal": 0.125, "flag": true, "null": NSNull(), "empty": [Any]()] as [String: Any]
        _ = try roundTrip(body(rich))
        // Main workload: one user task and 100 complete tool turns.
        var longTask = [message("system", "active"), message("user", "complete original task")]
        for index in 0..<100 {
            longTask.append(["type": "reasoning", "summary": [] as [[String: Any]]])
            longTask.append(["type": "function_call", "name": "local", "call_id": "long-\(index)", "arguments": "{}"])
            longTask.append(["type": "function_call_output", "call_id": "long-\(index)", "output": "done"])
        }
        let longOutput = try roundTrip(body(longTask))
        let longItems = longOutput["input"] as! [[String: Any]]
        check(longItems.contains { same($0, longTask[1]) }, "original current task pinned native")
        check(Codec.count(body: body(longTask), responses: true) == 100, "100 complete tool groups before")
        check(Codec.count(body: longOutput, responses: true) < 12, "long single task substantially reduced")
        check(same(Array(longItems.suffix(24)), Array(longTask.suffix(24))), "recent complete tool groups stay native")
        reject(longOutput, .alreadyRewritten)
        // The app supplies provenance for genuine media user input, separately
        // from identical user-role image carriers emitted by tools.
        var imageTask = longTask
        imageTask[1] = media[0]
        let imageOutput = try Codec.rewrite(body(imageTask), responses: true, taskIndices: [1])
        let imageDecoded = try decode(imageOutput.body)
        check(same(imageDecoded.items, imageTask), "image-first task history roundtrip")
        check(imageOutput.after < 12, "image-first long tool task reduced")
        let imageItems = imageOutput.body["input"] as! [[String: Any]]
        check(imageItems.contains { same($0, media[0]) }, "image task remains native")
        var mixedImageTask = Array(basic().dropLast()) + imageTask
        mixedImageTask.append(media[0]) // Identical tool image, never a new task.
        let taskIndex = Array(basic().dropLast()).count + 1
        let mixedOutput = try Codec.rewrite(body(mixedImageTask), responses: true, taskIndices: [taskIndex])
        let mixedDecoded = try decode(mixedOutput.body)
        check(same(mixedDecoded.items, mixedImageTask), "explicit task is not confused by identical tool media")
        for indices in [[-1], [imageTask.count], [1, 1], [2]] {
            do { _ = try Codec.rewrite(body(imageTask), responses: true, taskIndices: indices); fatalError("invalid task provenance accepted") }
            catch { check(error is Failure, "bad provenance fails closed") }
        }
        let repeated = try Codec.rewrite(normal, responses: true)
        check(same(repeated.body, output), "stateless deterministic rewrite from original")
        print("NATIVE PASS: production codec assertions=\(assertions)")
    }
}
