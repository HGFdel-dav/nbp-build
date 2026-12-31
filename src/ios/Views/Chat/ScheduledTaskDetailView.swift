//
//  ScheduledTaskDetailView.swift
//  MinisApp
//
//  [T-scheduled-task-detail] The page a scheduled-task card opens.
//
//  A scheduled fire lands in a chat as an orange card ("Scheduled task ·
//  <name> / Run 2 · 28 left · Next in 30 s · loop(60s×30)"). Tapping it used
//  to open the generic agent sheet: purple "Minis Computer" frame, the status
//  "Interrupted" (the envelope's `status="running"` read as a lost agent run),
//  and the raw envelope text as the "result". Nothing showed what the task
//  actually is or what it has done.
//
//  This page shows the task as structured information, in the card's amber:
//  what it is (name, trigger, delivery, preset command, id), where it stands
//  (a status derived from the task — never "Interrupted" — the run count, the
//  next run with a live countdown), its prompt without the machine prefixes,
//  and every run so far.
//
//  Run history has two sources, merged by run index:
//  - persisted: every envelope message of this job in any session
//    (`ChatStore.scheduledFireMessages`) — follow-up and new-session runs;
//  - in memory: the job's `fireLog` — rerun runs (no envelope) and failed
//    deliveries. Lost with the app process, like the job itself.
//
//  The design is shared by iOS and Android.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ScheduledCallbackTaskDetailView: View {
    @StateObject private var store: ScheduledTaskDetailStore
    @Environment(\.dismiss) private var dismiss
    @State private var promptExpanded = false
    @State private var confirmCancel = false
    @State private var copiedToast: String?
    @State private var now = Date()

    init(callback: AgentCallback, hostSessionId: String?) {
        _store = StateObject(wrappedValue: ScheduledTaskDetailStore(callback: callback, hostSessionId: hostSessionId))
    }

    var body: some View {
        VStack(spacing: 0) {
            // On the Mac the page is pushed in Settings, whose navigation bar
            // has the back button and the title.
            #if os(iOS)
            navBar
            #endif
            ScrollView {
                VStack(spacing: 14) {
                    headerCard
                    progressCard
                    parametersCard
                    promptCard
                    historyCard
                    actions
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        #if os(macOS)
        .navigationTitle(Text("Scheduled task", comment: "Scheduled task detail page title"))
        #endif
        .overlay(alignment: .bottom) {
            if let copiedToast {
                Text(copiedToast)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
        .task { await store.load() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { t in
            now = t
            store.rebuildHistory()
        }
        .alert(AppLocalized("Cancel this scheduled task?"), isPresented: $confirmCancel) {
            Button(AppLocalized("Cancel scheduled task"), role: .destructive) {
                AgentJobRegistry.shared.cancel(jobId: store.callback.jobId,
                                               reason: "user cancelled via detail page", silent: false)
            }
            Button(AppLocalized("Keep"), role: .cancel) {}
        } message: {
            Text("It won't run again.", comment: "Scheduled task detail: cancel confirmation message")
        }
    }

    // MARK: Sections

    private var navBar: some View {
        ZStack {
            Text("Scheduled task", comment: "Scheduled task detail page title")
                .font(.headline)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color(.tertiarySystemFill)))
                }
                .accessibilityLabel(Text("Close", comment: "Close button"))
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var headerCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: ScheduledAccent.icon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(ScheduledAccent.color)
                .frame(width: 44, height: 44)
                .background(Circle().fill(ScheduledAccent.color.opacity(0.15)))
                .overlay(Circle().strokeBorder(ScheduledAccent.color.opacity(0.25), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 4) {
                Text(store.name)
                    .font(.headline)
                    .lineLimit(2)
                Text(Self.triggerText(store.trigger))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            statusPill(store.status)
        }
        .padding(14)
        .background(cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ScheduledAccent.color.opacity(0.25), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var progressCard: some View {
        let fired = store.firedCount ?? 0
        let total: Int? = store.remaining.map { fired + $0 } ?? store.trigger.totalCount
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(String(format: AppLocalized("Run %d"), max(fired, store.callback.fireIndex ?? 0)))
                    .font(.title3.weight(.semibold))
                if let total {
                    Text(String(format: AppLocalized("of %d"), total))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let total, total > 0 {
                ProgressView(value: Double(min(fired, total)), total: Double(total))
                    .tint(ScheduledAccent.color)
            }
            Divider()
            row(AppLocalized("Next run"), value: nextRunText)
            row(AppLocalized("Remaining"), value: remainingText)
            if store.status == .stopped {
                Text("Scheduled tasks only run while the app is running and don't resume after a relaunch.",
                     comment: "Scheduled task detail: why a task shows as stopped")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    private var parametersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(AppLocalized("Parameters"), systemImage: "slider.horizontal.3")
            row(AppLocalized("Name"), value: store.name)
            row(AppLocalized("Trigger"), value: Self.triggerText(store.trigger))
            if let delivery = deliveryText { row(AppLocalized("Delivery"), value: delivery) }
            if case .shell(let command, _) = store.job?.presetToolCall?.kind {
                row(AppLocalized("Preset command"), value: command, monospaced: true, lineLimit: 3)
            }
            if let created = store.job?.createdAt {
                row(AppLocalized("Created"), value: Self.absoluteTime(created))
            }
            HStack(alignment: .firstTextBaseline) {
                Text(AppLocalized("Task ID"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 88, alignment: .leading)
                Button {
                    UIPasteboard.general.string = store.callback.jobId
                    flash(AppLocalized("Copied"))
                } label: {
                    HStack(spacing: 4) {
                        Text(String(store.callback.jobId.prefix(8)))
                            .font(.subheadline.monospaced())
                        Image(systemName: "doc.on.doc").font(.caption)
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    private var promptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(AppLocalized("Prompt"), systemImage: "text.alignleft")
                Spacer()
                Button {
                    UIPasteboard.general.string = store.prompt
                    flash(AppLocalized("Copied"))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text(AppLocalized("Copy prompt")))
            }
            Text(store.prompt)
                .font(.subheadline)
                .lineLimit(promptExpanded ? nil : 6)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.prompt.count > 220 || store.prompt.filter(\.isNewline).count >= 6 {
                Button(promptExpanded ? AppLocalized("Show less") : AppLocalized("Show more")) {
                    withAnimation(.easeInOut(duration: 0.2)) { promptExpanded.toggle() }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ScheduledAccent.color)
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(AppLocalized("Run history"), systemImage: "clock.arrow.circlepath")
                if !store.history.isEmpty {
                    Text("\(store.history.count)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(ScheduledAccent.color.opacity(0.15)))
                        .foregroundStyle(ScheduledAccent.color)
                }
                Spacer()
            }
            if !store.historyLoaded {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
            } else if store.history.isEmpty {
                Text("No runs yet", comment: "Scheduled task detail: empty run history")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.history.enumerated()), id: \.offset) { i, r in
                        historyRow(r)
                        if i < store.history.count - 1 { Divider().padding(.leading, 28) }
                    }
                }
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    private func historyRow(_ r: ScheduledFireRow) -> some View {
        let content = HStack(spacing: 10) {
            statusGlyph(r)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(r.index.map { String(format: AppLocalized("Run %d"), $0) } ?? AppLocalized("Run"))
                        .font(.subheadline.weight(.medium))
                    if r.isCurrent {
                        tag(AppLocalized("Current"))
                    }
                    if r.coalesced > 0 {
                        tag(String(format: AppLocalized("+%d merged"), r.coalesced))
                    }
                }
                Text(historySubtitle(r))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if r.isOtherSession, r.sessionId != nil {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())

        return Group {
            if r.isOtherSession, let sid = r.sessionId {
                Button { openSession(sid) } label: { content }
                    .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if AgentJobRegistry.shared.isLiveScheduled(jobId: store.callback.jobId) {
                Button(role: .destructive) { confirmCancel = true } label: {
                    Label(AppLocalized("Cancel scheduled task"), systemImage: "calendar.badge.minus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(cardBackground)
                }
            }
            Button {
                UIPasteboard.general.string = store.prompt
                flash(AppLocalized("Copied"))
            } label: {
                Label(AppLocalized("Copy prompt"), systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(cardBackground)
            }
            .foregroundStyle(.primary)
        }
    }

    // MARK: Pieces

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground))
    }

    private func sectionTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .labelStyle(.titleAndIcon)
    }

    private func row(_ label: String, value: String, monospaced: Bool = false, lineLimit: Int = 2) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(monospaced ? .subheadline.monospaced() : .subheadline)
                .lineLimit(lineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(ScheduledAccent.color.opacity(0.15)))
            .foregroundStyle(ScheduledAccent.color)
    }

    @ViewBuilder
    private func statusGlyph(_ r: ScheduledFireRow) -> some View {
        if r.isRunning {
            Circle().fill(ScheduledAccent.color).frame(width: 8, height: 8)
                .modifier(PulseModifier())
        } else if r.ok == false {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.subheadline)
        } else {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
        }
    }

    private func statusPill(_ s: ScheduledTaskStatus) -> some View {
        let (text, color) = Self.statusLabel(s)
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
                .modifier(PulseModifier(active: s == .running))
            Text(text).font(.caption.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.14)))
        .fixedSize()
    }

    // MARK: Text

    static func statusLabel(_ s: ScheduledTaskStatus) -> (String, Color) {
        switch s {
        case .waiting: return (AppLocalized("Waiting for next run"), ScheduledAccent.color)
        case .running: return (AppLocalized("Running now"), ScheduledAccent.color)
        case .disabled: return (AppLocalized("Paused"), .secondary)
        case .cancelled: return (AppLocalized("Cancelled"), .secondary)
        case .failed: return (AppLocalized("Failed"), .red)
        case .timedOut: return (AppLocalized("Timed out"), .red)
        case .completed: return (AppLocalized("Completed"), .green)
        case .stopped: return (AppLocalized("Stopped"), .secondary)
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = seconds >= 86_400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : seconds >= 60 ? [.minute, .second] : [.second]
        f.maximumUnitCount = 2
        return f.string(from: seconds) ?? "\(Int(seconds))s"
    }

    static func triggerText(_ t: ScheduledTriggerSpec) -> String {
        switch t {
        case .loop(let interval, let count):
            if let count {
                return String(format: AppLocalized("Every %@ · %d runs"), duration(interval), count)
            }
            return String(format: AppLocalized("Every %@ · no limit"), duration(interval))
        case .once(let after):
            return String(format: AppLocalized("Once, %@ after it was set"), duration(after))
        case .cron(let h, let m, let days):
            let time = String(format: "%02d:%02d", h, m)
            if days.isEmpty || days.count == 7 {
                return String(format: AppLocalized("Every day at %@"), time)
            }
            let symbols = Calendar.current.shortWeekdaySymbols
            let names = days.compactMap { (1...7).contains($0) ? symbols[$0 - 1] : nil }
            return String(format: AppLocalized("Every %@ at %@"), names.joined(separator: ", "), time)
        case .immediate:
            return AppLocalized("Run once, right away")
        case .onCompletion(let id):
            return String(format: AppLocalized("After task %@ finishes"), id)
        case .raw(let s):
            return s
        }
    }

    private var deliveryText: String? {
        guard let job = store.job else { return nil }
        switch job.target {
        case .new:
            return AppLocalized("A new chat for each run")
        case .followUp(let sid):
            if sid == store.hostSessionId { return AppLocalized("Added to this chat as a new message") }
            return String(format: AppLocalized("Added to the chat “%@”"),
                          store.otherSessionTitles[sid] ?? String(sid.prefix(8)))
        case .rerun:
            return AppLocalized("Regenerates a message in this chat")
        case .childOfCurrent:
            return AppLocalized("Runs as a sub-task; the result comes back to this chat")
        }
    }

    private var nextRunText: String {
        guard let next = store.nextFireAt else { return "—" }
        let rel = RelativeDateTimeFormatter()
        rel.unitsStyle = .short
        return "\(Self.absoluteTime(next)) · \(rel.localizedString(for: next, relativeTo: now))"
    }

    private var remainingText: String {
        if let r = store.remaining { return String(format: AppLocalized("%d left"), r) }
        if case .loop(_, nil) = store.trigger { return AppLocalized("Unlimited") }
        return "—"
    }

    private func historySubtitle(_ r: ScheduledFireRow) -> String {
        var parts = [Self.absoluteTime(r.at)]
        if r.isRunning {
            parts.append(AppLocalized("Running now"))
        } else if r.ok == false {
            parts.append(AppLocalized("Delivery failed"))
        }
        if r.isOtherSession, let sid = r.sessionId {
            let title = store.otherSessionTitles[sid] ?? ""
            parts.append(title.isEmpty ? String(sid.prefix(8)) : title)
        } else if r.sessionId != nil {
            parts.append(AppLocalized("This chat"))
        }
        return parts.joined(separator: " · ")
    }

    static func absoluteTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale.current
        if Calendar.current.isDateInToday(date) {
            f.setLocalizedDateFormatFromTemplate("HH:mm:ss")
        } else {
            f.setLocalizedDateFormatFromTemplate("MMMd HH:mm")
        }
        return f.string(from: date)
    }

    // MARK: Actions

    private func flash(_ text: String) {
        withAnimation { copiedToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation { copiedToast = nil }
        }
    }

    private func openSession(_ sessionId: String) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NotificationCenter.default.post(name: Notification.Name("openSessionFromIntent"), object: nil,
                                            userInfo: ["sessionId": sessionId])
        }
    }
}

/// Soft opacity pulse for the "running now" dot.
private struct PulseModifier: ViewModifier {
    var active: Bool = true
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(active && on ? 0.35 : 1)
            .onAppear {
                guard active, !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true }
            }
    }
}

// The chat's compact scheduled countdown pill is intentionally not copied into
// this slice. 438 keeps its existing callback card surface; this file owns the
// card's structured detail page and history/cancel actions.
