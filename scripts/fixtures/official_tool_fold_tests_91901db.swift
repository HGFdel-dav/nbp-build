// Adapted from OpenMinis 91901db ToolFoldPlannerTests.swift, NOT verbatim.
// Official generator (80-244) and 75 assertions (262-388) are preserved;
// actor-isolated entry, collection, counters and receipt are local adapters.
@MainActor
@main
enum OfficialToolFoldTests {
    static var _out: [String] = []
    static var probed = 0
    static var lines: Set<String> = []
    static var failures = 0
    static var checkCount = 0
    static var hasCount = 0
    static func print(_ items: Any...) { _out.append(items.map { "\($0)" }.joined(separator: " ")) }
    static func has(_ l: String) -> Bool { hasCount += 1; return lines.contains(l) }
    static func check(_ l: String, _ ok: Bool) {
        checkCount += 1
        if !ok { FileHandle.standardError.write(Data(("FAIL: \(l)\n").utf8)); failures += 1 }
    }
    // BEGIN upstream helper parse
    static func parse(_ s: String) -> [ToolFoldPlanner.Input] {
        s.map { c -> ToolFoldPlanner.Input in
            switch c {
            case "T": return .tool(.succeeded)
            case "F": return .tool(.failed)
            case "C": return .tool(.cancelled)
            case "R": return .tool(.unfinished)
            case "K": return .thinking
            case "t", "o": return .text(isEmpty: false)
            case "e": return .text(isEmpty: true)
            default: return .barrier
            }
        }
    }
    // END upstream helper parse
    // BEGIN upstream helper show
    static func show(_ s: String, enabled: Bool = true, ended: Bool = false) -> String {
        let chars = Array(s)
        let inputs = ToolFoldPlanner.markingNotes(parse(s)) { chars[$0] == "o" }
        let g = ToolFoldPlanner.plan(inputs, enabled: enabled, turnEnded: ended)
        if g.isEmpty { return "none" }
        return g.map { "\($0.range.lowerBound)-\($0.range.upperBound):\($0.toolCount)/\($0.failedCount)/\($0.cancelledCount)" }
            .joined(separator: ",")
    }
    // END upstream helper show
    // BEGIN upstream helper running
    static func running(_ s: String, _ horizon: Int) -> String {
        let chars = Array(s.prefix(horizon))
        let inputs = ToolFoldPlanner.markingNotes(parse(String(chars))) { chars[$0] == "o" }
        let g = ToolFoldPlanner.plan(inputs, enabled: true, turnEnded: false)
        if g.isEmpty { return "none" }
        return g.map { "\($0.range.lowerBound)-\($0.range.upperBound):\($0.toolCount)/\($0.failedCount)/\($0.cancelledCount)" }
            .joined(separator: ",")
    }
    // END upstream helper running
    // BEGIN upstream helper hb
    static func hb(_ b: Bool, _ f: Bool, _ r: Bool, _ shown: Bool) -> Bool {
        ToolFoldPlanner.holdsBack(browsing: b, alreadyFolded: f, inRunningMessage: r, shownAsRows: { probed += 1; return shown })
    }
    // END upstream helper hb
    static func main() {
        // BEGIN upstream generator
        // UPSTREAM_HELPER parse
        // `ended`: plan as a message whose turn is over [FEAT-261105-06]; the default
        // is a message the running turn is still writing into (today's live rules).
        // UPSTREAM_HELPER show
        let cases: [(String, String)] = [
            ("three", "TTTt"),
            ("two", "TTt"),
            ("one", "Tt"),
            ("oneThink", "TKKt"),
            ("leadText", "tTTTTt"),
            ("interleaved", "KTKTTt"),
            ("thinkOnly", "TKKTt"),
            ("thinkMid", "TKTKTt"),
            ("emptyMid", "TTeTt"),
            ("infoMid", "TTBTTt"),
            ("delegateSplit", "TTTBTTTt"),
            ("noReply", "tTTTT"),
            ("noReplyEmpty", "TTTe"),
            ("running", "TTTRt"),
            ("runningFirst", "RTTTt"),
            ("failCancel", "TFCTt"),
            // [FIX-261030-11 F4] cancelled calls are not members
            ("failFold", "TFTt"),
            ("cancelSplit", "TTCTTt"),
            ("crashReload", "TToTTCt"),
            ("twoRuns", "TTTtTTTTt"),
            ("trailingThink", "TTTKt"),
            ("allThinking", "KKKt"),
            // [T-fold-tool-notes]
            ("noteExample", "ToTo"),
            ("noteThenReply", "ToTt"),
            ("notesLong", "ToToTTt"),
            ("multiLineMid", "TTtTTt"),
            ("noteLive", "TToR"),
            ("noteNoReply", "TToTT"),
            ("noteOneTool", "ToR"),
            ("noteLead", "oTTt"),
            ("noteBeforeBarrier", "TToBt"),
            ("noteThink", "TKoTt"),
            ("noteAfterSoftEnd", "TToTTR"),
            // [T-fold-lead-thinking]
            ("leadThink", "KTTt"),
            ("leadThinks", "KKeTTt"),
            ("leadThinkAfterText", "tKTTt"),
            ("leadThinkSecondRun", "TTtKTTt"),
            ("leadThinkOneTool", "KTt"),
            ("leadThinkNote", "KoTTt"),
            ("leadThinkBarrier", "KBTTt"),
            ("leadThinkRunning", "KRTTt"),
            // [FEAT-261105-06] sub agent cards between runs (the owner's PPT turn)
            ("subagentTurn", "KTTTBTTBTTt"),
            ("barrierThenOne", "TTBT"),
            ("oneThenBarrier", "TBTB"),
            ("endTrailingThink", "TTK"),
        ]
        print("single1=\(ToolFoldPlanner.isSingleLine("  Now checking the logs.  \n"))")
        print("single2=\(ToolFoldPlanner.isSingleLine("line one\nline two"))")
        print("single3=\(ToolFoldPlanner.isSingleLine("\n\nOne line after blank lines\n\n"))")
        print("single4=\(ToolFoldPlanner.isSingleLine(""))")
        for (name, input) in cases { print("\(name)=\(show(input))") }
        for (name, input) in cases { print("end_\(name)=\(show(input, ended: true))") }
        // [T-fold-at-request-end] Timing. `running(s, h)` is what the list folds in a
        // message whose task is still running: only its first `h` blocks are planned
        // (notes marked within them), h = foldHorizon. `show(s)` is the task-end view.
        // UPSTREAM_HELPER running
        print("lines0=\(ToolFoldPlanner.nonEmptyLineCount(""))")
        print("lines1=\(ToolFoldPlanner.nonEmptyLineCount("Checking the logs now."))")
        print("lines1b=\(ToolFoldPlanner.nonEmptyLineCount("\n  \nOnly one line\n\n   \n"))")
        print("lines2=\(ToolFoldPlanner.nonEmptyLineCount("First line\nSecond line"))")
        print("lines2b=\(ToolFoldPlanner.nonEmptyLineCount("First\n\n\n   \nSecond\n"))")
        print("lines2crlf=\(ToolFoldPlanner.nonEmptyLineCount("First\r\nSecond"))")
        print("lines3=\(ToolFoldPlanner.nonEmptyLineCount("- a\n- b\n- c"))")
        print("sep0=\(ToolFoldPlanner.isFoldSeparator(requestText: ""))")
        print("sep1=\(ToolFoldPlanner.isFoldSeparator(requestText: "Now let me check the logs."))")
        print("sep1blank=\(ToolFoldPlanner.isFoldSeparator(requestText: "One line\n\n   \n"))")
        print("sep2=\(ToolFoldPlanner.isFoldSeparator(requestText: "Found it.\nThe config is wrong."))")
        print("sep2blocks=\(ToolFoldPlanner.isFoldSeparator(requestText: ["First block", "Second block"].joined(separator: "\n")))")
        print("minLines=\(ToolFoldPlanner.separatorMinimumLines)")
        let ids = ["a", "b", "c", "d", "e"]
        print("hNone=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: []))")
        print("hOne=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["c"]))")
        print("hLatest=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["b", "d"]))")
        print("hGone=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["x"]))")
        print("hGoneOne=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["b", "x"]))")
        // One task, step by step: T T, then a request whose reply streams ("t"), then
        // a call (R) that runs and finishes (T), then the final reply.
        print("stStreaming=\(running("TTt", 0))")        // reply streaming, no request end yet
        print("stShortEnd=\(running("TToR", 0))")        // that request ended on a 1-line remark: no separator
        print("stLongEnd=\(running("TTtR", 4))")         // ended on >=2 lines: separator = its last block (R)
        print("stToolRuns=\(running("TTtTT", 4))")       // the next calls finish: nothing new folds mid-task
        print("stNextStream=\(running("TTtTTt", 4))")    // next reply streams: still only the first run
        print("stTaskEnd=\(show("TTtTTt", ended: true))")             // task ends: whole message, no line limit
        // Retry / resume: the message's existing 6 blocks are a separator (floor), the
        // new request's call (R) is past it — the folds from the ended task stay as-is.
        print("stResume=\(running("TTtTToR", 6))|\(show("TTtTTo", ended: true))")
        // [FIX-261030-11] The resumed floor: the separator for a resumed message is
        // its last block's id, and a resume after a crash rebuilds the message with new
        // ids - the separator no longer matches. The floor (blocks in the store when
        // the loop resumed) holds the horizon anyway.
        print("hFloorOnly=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: [], resumedFloor: 3))")
        print("hFloorBelowSep=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["d"], resumedFloor: 2))")
        print("hFloorAboveSep=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: ["b"], resumedFloor: 4))")
        print("hFloorClamp=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: [], resumedFloor: 9))")
        print("hFloorNone=\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: [], resumedFloor: 0))|\(ToolFoldPlanner.foldHorizon(blockIds: ids, separators: [], resumedFloor: -2))")
        // Crash, then Resume: the stored message "TTtTTo" (6 blocks) reloaded with
        // fresh ids n0..n5, the resumed request adds R (n6). The pre-crash separator
        // (old id "o5") is gone. Without the floor: horizon 0, nothing folds; with it:
        // the same folds as before the crash.
        let crashIds = (0..<7).map { "n\($0)" }
        let hLost = ToolFoldPlanner.foldHorizon(blockIds: crashIds, separators: ["o5"], resumedFloor: 0)
        let hKept = ToolFoldPlanner.foldHorizon(blockIds: crashIds, separators: ["o5"], resumedFloor: 6)
        print("stCrashResume=h\(hLost):\(running("TTtTToR", hLost))|h\(hKept):\(running("TTtTToR", hKept))|\(show("TTtTTo", ended: true))")
        // [T-fold-browse-hold] holdsBack(browsing, alreadyFolded, running, shownAsRows)
        // UPSTREAM_STATE probed
        // UPSTREAM_HELPER hb
        print("hbAtBottom=\(hb(false, false, true, true))")
        print("hbFolded=\(hb(true, true, true, true))")
        print("hbRunning=\(hb(true, false, true, false))")
        print("hbShownRows=\(hb(true, false, false, true))")
        print("hbFreshSession=\(hb(true, false, false, false))")
        probed = 0; _ = hb(false, false, false, true); _ = hb(true, true, false, true); _ = hb(true, false, true, true)
        print("hbLazy=\(probed)")
        print("stShortOnly=\(running("TToTTo", 0)),\(show("TToTTo", ended: true))") // only short replies: open until the end
        print("off=\(show("TTTTt", enabled: false))")
        print("min=\(ToolFoldPlanner.minimumToolCount)")
        let hA = ToolFoldPlanner.normalizedInputHash("{\"command\":\"ls -la\",\"tool_title\":\"List\"}")
        let hB = ToolFoldPlanner.normalizedInputHash("{\"tool_title\":\"List\",  \"command\": \"ls -la\"}")
        let hC = ToolFoldPlanner.normalizedInputHash("{\"command\":\"ls -l\",\"tool_title\":\"List\"}")
        print("keySameOrder=\(hA == hB)")
        print("keyOtherInput=\(hA == hC)")
        print("keyNoInput=\(ToolFoldPlanner.normalizedInputHash(nil) == ToolFoldPlanner.normalizedInputHash(""))")
        print("key1=\(ToolFoldPlanner.foldKey(identity: "shell:abc", occurrence: 1))")
        print("key2=\(ToolFoldPlanner.foldKey(identity: "shell:abc", occurrence: 2))")
        print("key3=\(ToolFoldPlanner.foldKey(identity: "shell:abc", occurrence: 3))")
        print("hashLen=\(hA.count)")
        print("hashKnown=\(ToolFoldPlanner.normalizedInputHash("a"))")
        // END upstream generator
        let generatedCount = _out.count
        lines = Set(_out)
        let liveCount = cases.filter { name, _ in lines.contains { $0.hasPrefix("\(name)=") } }.count
        let endedCount = cases.filter { name, _ in lines.contains { $0.hasPrefix("end_\(name)=") } }.count
        let otherCount = lines.count - liveCount - endedCount
        precondition(cases.count == 45 && liveCount == 45 && endedCount == 45 && otherCount == 52)
        precondition(generatedCount == 142 && lines.count == 142, "Missing or duplicate generator output")
        // BEGIN upstream assertions
        print("▶️  threshold")
        check("3 tools + reply fold", has("three=0-2:3/0/0"))
        check("2 tools + reply fold ([T-fold-tools-min2])", has("two=0-1:2/0/0"))
        check("1 tool + reply stays unfolded", has("one=none"))
        check("threshold is 2", has("min=2"))
        check("text before the run is not part of it", has("leadText=1-4:4/0/0"))

        print("▶️  thinking and empty text")
        check("interleaved thinking folds along, counts only tools (K T K T T t -> 3 tools, leading K too)", has("interleaved=0-4:3/0/0"))
        check("thinking between tools does not break the run", has("thinkMid=0-4:3/0/0"))
        check("thinking between 2 tools folds along (T K K T t -> 2 tools)", has("thinkOnly=0-3:2/0/0"))
        check("thinking does not count toward the threshold (1 tool + thinking)", has("oneThink=none"))
        check("thinking alone never folds", has("allThinking=none"))
        check("an empty text block does not break the run", has("emptyMid=0-3:3/0/0"))
        check("thinking after the last tool stays outside the fold", has("trailingThink=0-2:3/0/0"))

        print("▶️  barriers")
        check("an info block breaks the run: the 2 before it have no reply, the 2 after it fold", has("infoMid=3-4:2/0/0"))
        check("a delegate block breaks the run; the run after it folds alone", has("delegateSplit=4-6:3/0/0"))

        print("▶️  needs a reply after it")
        check("tools at the end of the message do not fold", has("noReply=none"))
        check("an empty text after the tools is not a reply yet", has("noReplyEmpty=none"))

        print("▶️  status")
        check("an unfinished tool before the reply keeps the run open (no fold)", has("running=none"))
        check("an unfinished tool ends the run; the finished ones after it fold", has("runningFirst=1-3:3/0/0"))
        check("[FIX-261030-11 F4] a cancelled call ends the run and stays outside it (T F | C | T t: nothing folds)",
              has("failCancel=none"))
        check("failed tools still fold and are counted", has("failFold=0-2:3/1/0"))
        check("[FIX-261030-11 F4] the run after a cancelled call folds on its own", has("cancelSplit=3-4:2/0/0"))
        check("[FIX-261030-11 F4] crash reload (calls restored as cancelled): the finished prefix up to its note folds, the cancelled call does not",
              has("crashReload=0-2:2/0/0"))
        check("[FIX-261030-11 F4] same call, keys in any order: same identity; other input: another",
              has("keySameOrder=true") && has("keyOtherInput=false") && has("keyNoInput=true"))
        check("[FIX-261030-11 F4] first run keeps the bare identity, later runs of the same call are numbered",
              has("key1=shell:abc") && has("key2=shell:abc#2") && has("key3=shell:abc#3"))
        check("[FIX-261030-11 F4] the hash is 16 hex digits, the same on every launch (FNV-1a, not Hasher)",
              has("hashLen=16") && has("hashKnown=af63dc4c8601ec8c"))

        print("▶️  one-line remarks between tool calls [T-fold-tool-notes]")
        check("the user's example: T, 1-line, T, 1-line reply -> T..T fold, the final line stays as the reply", has("noteExample=0-2:2/0/0"))
        check("a remark between calls folds with them; a multi-line reply closes the run", has("noteThenReply=0-2:2/0/0"))
        check("several remarks keep one run going (4 tools)", has("notesLong=0-5:4/0/0"))
        check("a MULTI-line text between calls still ends the run (two runs)", has("multiLineMid=0-1:2/0/0,3-4:2/0/0"))
        check("live: a remark then a running call -> the part up to the remark stays folded", has("noteLive=0-2:2/0/0"))
        check("message ends on tools after a remark -> fold up to the remark only", has("noteNoReply=0-2:2/0/0"))
        check("soft end still needs the threshold (1 tool + remark)", has("noteOneTool=none"))
        check("a remark before the first call is not part of the run", has("noteLead=1-2:2/0/0"))
        check("a one-line text with no call after it is the reply, not a remark", has("noteBeforeBarrier=0-1:2/0/0"))
        check("thinking and a remark between calls both fold along", has("noteThink=0-3:2/0/0"))
        check("tools after the soft end, then a running call -> only up to the remark folds", has("noteAfterSoftEnd=0-2:2/0/0"))
        check("one line = no newline between first and last visible character",
              has("single1=true") && has("single2=false") && has("single3=true") && has("single4=true"))

        print("▶️  thinking right before the run [T-fold-lead-thinking]")
        check("thinking just before the first tool folds with the run", has("leadThink=0-2:2/0/0"))
        check("a stretch of thinking (and empty text) before it folds whole", has("leadThinks=0-4:2/0/0"))
        check("text before that thinking stays out", has("leadThinkAfterText=1-3:2/0/0"))
        check("the second run takes its own leading thinking", has("leadThinkSecondRun=0-1:2/0/0,3-5:2/0/0"))
        check("still needs the tool threshold", has("leadThinkOneTool=none"))
        check("a remark between the thinking and the first tool keeps the thinking out", has("leadThinkNote=2-3:2/0/0"))
        check("a barrier between them keeps the thinking out", has("leadThinkBarrier=2-3:2/0/0"))
        check("an unfinished tool between them keeps the thinking out", has("leadThinkRunning=2-3:2/0/0"))

        print("▶️  timing: fold at request end, not while streaming [T-fold-at-request-end]")
        check("line count = lines with a visible character (0 / 1 / blank lines ignored / 2 / CRLF / 3)",
              has("lines0=0") && has("lines1=1") && has("lines1b=1") && has("lines2=2")
              && has("lines2b=2") && has("lines2crlf=2") && has("lines3=3"))
        check("the threshold is a named constant, 2", has("minLines=2"))
        check("separator: empty and 1-line replies are not; 1 line plus blank lines is not; 2 lines are",
              has("sep0=false") && has("sep1=false") && has("sep1blank=false") && has("sep2=true"))
        check("separator: the whole request's text counts (two one-line blocks = 2 lines)", has("sep2blocks=true"))
        check("horizon: none before the first separator; through its block; the latest wins; rolled-back ids ignored",
              has("hNone=0") && has("hOne=3") && has("hLatest=4") && has("hGone=0") && has("hGoneOne=2"))
        check("streaming: a reply that is still streaming folds nothing (the task-end rule alone would)",
              has("stStreaming=none") && has("three=0-2:3/0/0"))
        check("a request ending on a 1-line remark folds nothing mid-task", has("stShortEnd=none"))
        check("a request ending on >=2 lines folds the run before it", has("stLongEnd=0-1:2/0/0"))
        check("tools finishing after the separator do not fold mid-task", has("stToolRuns=0-1:2/0/0"))
        check("the next reply streaming does not fold the next run yet", has("stNextStream=0-1:2/0/0"))
        check("task end folds the whole message, the run before a short reply included", has("stTaskEnd=0-1:2/0/0,3-4:2/0/0"))
        check("only short replies: nothing mid-task, all folded at task end",
              has("stShortOnly=none,0-4:4/0/0"))
        check("retry/resume on an ended message keeps its folds (floor separator = its last block)",
              has("stResume=0-1:2/0/0,3-4:2/0/0|0-1:2/0/0,3-4:2/0/0"))
        check("[FIX-261030-11] resumed floor: alone, below / above a separator (the larger wins), capped, 0 and negative",
              has("hFloorOnly=3") && has("hFloorBelowSep=4") && has("hFloorAboveSep=4") && has("hFloorClamp=5")
              && has("hFloorNone=0|0"))
        check("[FIX-261030-11] after a crash and Resume the pre-crash prefix still folds as before (without the floor: nothing)",
              has("stCrashResume=h0:none|h6:0-1:2/0/0,3-4:2/0/0|0-1:2/0/0,3-4:2/0/0"))
        check("browse hold: never at the bottom, never for an already-folded run",
              has("hbAtBottom=false") && has("hbFolded=false"))
        check("browse hold: the running message, or a run whose blocks are on the list as rows [T-fold-browse-hold]",
              has("hbRunning=true") && has("hbShownRows=true"))
        check("browse hold: a session just opened (rows never shown) folds at once", has("hbFreshSession=false"))
        check("browse hold: the row lookup runs only when the cheap conditions leave it open", has("hbLazy=0"))
        check("a folded run stays the same group as the task goes on (no flip-flop)",
              has("stLongEnd=0-1:2/0/0") && has("stToolRuns=0-1:2/0/0") && has("stNextStream=0-1:2/0/0"))

        print("▶️  after the turn: every run of 2+ finished tools folds, whatever ends it [FEAT-261105-06]")
        check("live: a sub agent card cuts the runs before it; only the run before the reply folds",
              has("subagentTurn=8-9:2/0/0"))
        check("ended: the runs before each sub agent card fold too (lead thinking included)",
              has("end_subagentTurn=0-3:3/0/0,5-6:2/0/0,8-9:2/0/0"))
        check("ended: an info / delegate barrier no longer leaves the run before it open",
              has("end_infoMid=0-1:2/0/0,3-4:2/0/0") && has("end_delegateSplit=0-2:3/0/0,4-6:3/0/0"))
        check("ended: a message that ends on tools folds them",
              has("end_noReply=1-4:4/0/0") && has("end_noReplyEmpty=0-2:3/0/0") && has("end_noteNoReply=0-4:4/0/0"))
        check("ended: the whole run folds, not just up to its latest note",
              has("end_noteAfterSoftEnd=0-4:4/0/0") && has("end_crashReload=0-4:4/0/0"))
        check("ended: an unfinished or cancelled call still stays outside, the finished run before it folds",
              has("end_running=0-2:3/0/0") && has("end_failCancel=0-1:2/1/0") && has("end_cancelSplit=0-1:2/0/0,3-4:2/0/0"))
        check("ended: still at least 2 tools; thinking after the last tool stays out",
              has("end_barrierThenOne=0-1:2/0/0") && has("end_oneThenBarrier=none") && has("end_noteOneTool=none")
              && has("end_endTrailingThink=0-1:2/0/0") && has("endTrailingThink=none"))
        check("ended: runs that end at a reply fold exactly as before",
              has("end_three=0-2:3/0/0") && has("end_twoRuns=0-2:3/0/0,4-7:4/0/0") && has("end_leadThinkBarrier=2-3:2/0/0")
              && has("end_noteBeforeBarrier=0-1:2/0/0") && has("end_one=none") && has("end_runningFirst=1-3:3/0/0"))

        print("▶️  several runs")
        check("two runs in one message give two groups", has("twoRuns=0-2:3/0/0,4-7:4/0/0"))

        print("▶️  setting off")
        check("with the setting off nothing folds", has("off=none"))

        // END upstream assertions
        precondition(failures == 0, "Official ToolFoldPlanner matrix failed: \(failures)")
        precondition(checkCount == 75 && hasCount == 120, "Official assertion coverage changed")
        #if swift(>=6.0)
        let swiftMode = "6"
        #elseif swift(>=5.0)
        let swiftMode = "5"
        #else
        #error("Swift 5 or 6 required")
        #endif
        for line in lines.sorted() { Swift.print(line) }
        Swift.print("OFFICIAL_TOOL_FOLD_PLANNER_PASS swift=\(swiftMode) cases=\(cases.count) live=\(liveCount) ended=\(endedCount) other=\(otherCount) generated=\(generatedCount) unique=\(lines.count) checks=\(checkCount) has=\(hasCount) failures=\(failures)")
    }
}
