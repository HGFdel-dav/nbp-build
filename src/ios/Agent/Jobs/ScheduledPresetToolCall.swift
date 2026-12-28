import Foundation
import CoreFoundation

/// A fixed first-step shell tool call attached to a scheduled job.
struct ScheduledPresetToolCall: Codable, Equatable, Sendable {
    enum Kind: Codable, Equatable, Sendable {
        case shell(command: String, timeoutSeconds: Int?)
    }

    var kind: Kind

    static let shellToolName = "shell_execute"
    static let maxCommandLength = 16_000
    static let timeoutRange: ClosedRange<Int> = 1...3_600

    var toolName: String {
        switch kind {
        case .shell: return Self.shellToolName
        }
    }

    func toolArguments(title: String) -> [String: Any] {
        switch kind {
        case .shell(let command, let timeout):
            var args: [String: Any] = ["tool_title": title, "command": command]
            if let timeout { args["timeout"] = timeout }
            return args
        }
    }

    var summary: [String: Any] {
        switch kind {
        case .shell(let command, let timeout):
            var result: [String: Any] = ["tool": toolName, "command": command]
            if let timeout { result["timeout"] = timeout }
            return result
        }
    }

    /// Informs the scheduled prompt that the fixed first step is already being
    /// executed and its ordinary tool call/result will follow in this turn.
    var envelopeNote: String {
        "[This task's first step already ran for you: \(toolName) — its call and output follow. Work from that output; re-run only if it failed.]\n"
    }

    /// Used when restoring records, so hand-edited/corrupt persisted values
    /// cannot bypass the same input constraints enforced by the CLI.
    var isValid: Bool {
        switch kind {
        case .shell(let command, let timeout):
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && command.count <= Self.maxCommandLength
                && (timeout.map { Self.timeoutRange.contains($0) } ?? true)
        }
    }

    /// Build a preset from `minis-scheduled create` flags. `--command` is the
    /// shell shorthand; `--tool/--tool-args` is the typed generic form. At
    /// present both resolve to the one supported tool, shell_execute.
    static func fromCLI(command: String?, timeoutSeconds: Double?, tool: String? = nil,
                        toolArgs: String? = nil) -> Result<ScheduledPresetToolCall?, PresetError> {
        guard command != nil || timeoutSeconds != nil || tool != nil || toolArgs != nil else {
            return .success(nil)
        }
        if command != nil, toolArgs != nil {
            return .failure(.invalid("use either --command or --tool/--tool-args, not both"))
        }
        let resolvedTool = tool.map(normalizeToolName) ?? shellToolName
        guard resolvedTool == shellToolName else {
            return .failure(.invalid("--tool \(tool ?? "") is not supported as a preset tool yet; only shell_execute (alias: shell) is"))
        }

        var cmd = command
        var timeout: Int?
        if let seconds = timeoutSeconds {
            // Validate the Double before conversion: NaN/Infinity/out-of-range
            // values can trap when converted to Int inside the app process.
            guard seconds.isFinite,
                  seconds >= Double(timeoutRange.lowerBound) - 0.5,
                  seconds <= Double(timeoutRange.upperBound) + 0.5 else {
                return .failure(.invalid("--command-timeout must be between 1s and 1h"))
            }
            timeout = Int(seconds.rounded())
        }
        if let toolArgs {
            guard let data = toolArgs.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .failure(.invalid("--tool-args must be a JSON object, e.g. '{\\"command\\":\\"date\\"}'"))
            }
            let unknown = Set(object.keys).subtracting(["command", "timeout", "tool_title"])
            guard unknown.isEmpty else {
                return .failure(.invalid("--tool-args: unsupported key(s) \(unknown.sorted().joined(separator: ", ")) for shell_execute (allowed: command, timeout)"))
            }
            guard let parsedCommand = object["command"] as? String else {
                return .failure(.invalid("--tool-args needs a \\"command\\" string"))
            }
            cmd = parsedCommand
            if let rawTimeout = object["timeout"] {
                guard let number = rawTimeout as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    return .failure(.invalid("--tool-args \\"timeout\\" must be a number of seconds"))
                }
                if timeout == nil {
                    let seconds = number.doubleValue
                    guard seconds.isFinite,
                          seconds >= Double(timeoutRange.lowerBound) - 0.5,
                          seconds <= Double(timeoutRange.upperBound) + 0.5 else {
                        return .failure(.invalid("--command-timeout must be between 1s and 1h"))
                    }
                    timeout = Int(seconds.rounded())
                }
            }
        }
        guard let cmd, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalid("--command needs a shell command"))
        }
        guard cmd.count <= maxCommandLength else {
            return .failure(.invalid("--command is longer than \(maxCommandLength) characters; put the script in a file and run that file"))
        }
        if let timeout, !timeoutRange.contains(timeout) {
            return .failure(.invalid("--command-timeout must be between 1s and 1h"))
        }
        return .success(ScheduledPresetToolCall(kind: .shell(command: cmd, timeoutSeconds: timeout)))
    }

    static func normalizeToolName(_ raw: String) -> String {
        let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return (["shell", "sh", "bash"].contains(name)) ? shellToolName : name
    }

    /// Anthropic requires `^[a-zA-Z0-9_-]+$`; other providers accept this too.
    static func makeToolUseId() -> String {
        "toolu_sched_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))
    }

    /// Match only this preset job's scheduled envelope in the trailing user
    /// turn about to be sent. This prevents a cancelled/old fire from leaking
    /// its shell command into the user's next manually typed turn.
    static func jobIdsToRun(trailingUserTexts: [String], pending: Set<String>,
                            scheduledJobId: (String) -> String?) -> [String] {
        guard !pending.isEmpty else { return [] }
        var out: [String] = []
        for text in trailingUserTexts {
            guard let id = scheduledJobId(text), pending.contains(id), !out.contains(id) else { continue }
            out.append(id)
        }
        return out
    }

    enum PresetError: Error, Equatable {
        case invalid(String)
        var message: String {
            if case .invalid(let message) = self { return message }
            return ""
        }
    }
}

/// One fire's preset, handed from ScheduledJobRunner to the session VM.
struct ScheduledPresetToolCallRequest: Equatable, Sendable {
    let jobId: String
    let call: ScheduledPresetToolCall
    let title: String
}