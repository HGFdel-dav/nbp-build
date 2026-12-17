#!/bin/sh
# Static audit always runs. If a Swift compiler is available, this is the
# native Swift gate for the official pure-Foundation blocks (UserAskCore.swift
# + UserAskSettings.swift) — it typechecks them exactly as shipped and runs a
# small Foundation harness over defaults / timeout clamp / legacy purge and the
# core request -> timeout -> confirm/other/delegated mappings.
#
# NOT RUN here (no Swift toolchain in iSH): full Xcode app build, the official
# standalone test files' /usr/bin/xcrun path (macOS), and device acceptance.
set -u
REQUIRE_NATIVE=0
for arg in "$@"; do [ "$arg" = "--require-native" ] && REQUIRE_NATIVE=1; done
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

echo "== static audit =="
python3 scripts/audit_userask.py || exit 1

SWIFTC="$(command -v swiftc 2>/dev/null || true)"
XCrun=""
if [ -z "$SWIFTC" ] && [ -x /usr/bin/xcrun ]; then
  XCrun=/usr/bin/xcrun
  SWIFTC="/usr/bin/xcrun --find swiftc" # not executed directly below
fi

if [ -z "$SWIFTC" ] && [ -z "$XCrun" ]; then
  echo "NOTRUN: swiftc/xcrun not installed in this environment (official core/settings native gate pending)."
  [ "$REQUIRE_NATIVE" -eq 1 ] && exit 1
  exit 0
fi

run_swiftc() {
  if [ -n "${XCrun:-}" ]; then
    /usr/bin/xcrun swiftc "$@"
  else
    "$SWIFTC" "$@"
  fi
}

echo "== official core/settings native gate =="
run_swiftc -typecheck src/ios/Agent/Chat/UserAskCore.swift src/ios/Agent/Chat/UserAskSettings.swift || exit 1
echo "typecheck OK"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
python3 - "$ROOT" "$TMP" <<'PY'
import sys
root, tmp = sys.argv[1], sys.argv[2]
def block(rel, a, b):
    s = open(root + "/src/ios/" + rel, encoding="utf-8").read()
    i = s.index(a) + len(a); j = s.index(b, i)
    return "import Foundation\n" + s[i:j]
open(tmp + "/core.swift", "w").write(block("Agent/Chat/UserAskCore.swift", "// BEGIN UserAskCore", "// END UserAskCore"))
open(tmp + "/settings.swift", "w").write(block("Agent/Chat/UserAskSettings.swift", "// BEGIN UserAskSettings", "// END UserAskSettings"))
PY
cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
func expect(_ ok: Bool, _ label: String) { if !ok { print("FAIL \(label)"); exit(1) } }
let d = UserDefaults(suiteName: "userask-gate-\(UUID().uuidString)")!
let s = UserAskSettings.load(d)
expect(s.enabled && s.timeoutMinutes == 5 && s.notifyInBackground && !s.textAskNudge, "settings defaults")
d.set(99999, forKey: UserAskSettings.timeoutMinutesKey)
expect(UserAskSettings.load(d).timeoutMinutes == 1440, "clamp high")
d.set(-3, forKey: UserAskSettings.timeoutMinutesKey)
expect(UserAskSettings.load(d).timeoutMinutes == 0, "clamp low / 0 = indefinitely")
d.set(["a"], forKey: "agent.tools.userAsk.alwaysAllowRules")
d.set("x", forKey: "agent.tools.userAsk.autoDefaultMode")
expect(UserAskSettings.purgeLegacyKeys(d).sorted() == ["agent.tools.userAsk.alwaysAllowRules", "agent.tools.userAsk.autoDefaultMode"], "purge legacy")
expect(d.object(forKey: "agent.tools.userAsk.alwaysAllowRules") == nil, "legacy removed")
let args: [String: Any] = ["questions": [["type": "confirm", "question": "Delete?"], ["type": "options", "question": "Pick", "options": [["label": "A"], ["label": "B"]]]]]
guard case .success(let req) = UserAskParser.parse(args) else { print("FAIL parse"); exit(1) }
let entries = UserAskResolver.resolveOnTimeout(req.questions, answers: [UserAskAnswer(), UserAskAnswer()], submitted: [], timeoutMinutes: 5)
expect(entries.allSatisfy { $0.status == .timeout }, "timeout never approved/answered")
expect(entries[0].suggestion == nil && entries[1].suggestion == "A", "timeout suggestion only, options default")
var ask = PendingAsk(requestId: "r", sessionId: "s", toolCallId: "t", questions: req.questions, createdAt: Date(), timeoutMinutes: 0)
expect(ask.expiresAt == nil, "0 waits indefinitely")
var a0 = UserAskAnswer(); a0.confirmChoice = .approve
ask.setAnswer(a0, at: 0)
var a1 = UserAskAnswer(); a1.delegated = true
ask.setAnswer(a1, at: 1)
_ = ask.submit(0, now: Date())
let outcome = ask.submit(1, now: Date())
expect(outcome == .complete, "wizard completes")
expect(ask.resolveAnswered(source: .app), "resolve")
expect(ask.state == .answered && !ask.resolveTimedOut() && ask.consume() != nil && ask.consume() == nil, "one-shot resolve/consume")
print("Native core/settings gate OK")
SWIFT
run_swiftc "$TMP/core.swift" "$TMP/settings.swift" "$TMP/main.swift" -o "$TMP/gate" || exit 1
"$TMP/gate" || exit 1

if [ -x /usr/bin/xcrun ] && command -v swift >/dev/null 2>&1; then
  echo "== official UserAskCoreTests.swift (macOS xcrun) =="
  # Pure core + card/center wiring checks; expected to pass on this port.
  swift src/ios/MinisTests/Standalone/UserAskCoreTests.swift || exit 1
  echo "NOTE: official UserAskSettingsTests.swift section [2] pins the official 1.16 source layout (ConfigRegistry, SystemPrompt split, etc.) which this host 432 does not have; section [1] is covered above. Copied verbatim as reference."
fi
echo "SWIFT GATE OK"
