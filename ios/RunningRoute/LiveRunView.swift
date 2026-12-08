import SwiftUI

struct LiveRunView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tracker: RunTracker
    @State private var showingSummary = false

    init(route: Route) {
        _tracker = State(initialValue: RunTracker(route: route))
    }

    // The run itself is recorded in Strava; this screen only guides you around the route.
    var body: some View {
        ZStack {
            if showingSummary {
                RunSummaryView(tracker: tracker) { dismiss() }
            } else {
                running
            }
        }
        .tint(.primary)
        .task { tracker.start() }
        // Keep the screen on during a run so directions stay visible; normal sleep resumes after.
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        // At the end of the route: success buzz, then the summary.
        .sensoryFeedback(.success, trigger: tracker.isFinished) { _, finished in finished }
        .onChange(of: tracker.isFinished) { _, finished in
            if finished { showingSummary = true }
        }
    }

    // On the way to the start, arriving there isn't the finish.
    private func instruction(_ step: Step) -> String {
        tracker.isHeadingToStart && step.turn == .arrive ? "Head to" : step.turn.instruction
    }

    private var running: some View {
        VStack(spacing: 0) {
            ScreenTitle(tracker.route.name.isEmpty ? "Your route" : tracker.route.name)
                .padding(.horizontal, 24)

            Spacer()
            if let step = tracker.currentStep {
                Image(systemName: step.turn.symbol)
                    .font(.system(size: 150, weight: .regular))
                Text(tracker.feetToNextStep.map(feet) ?? "–")
                    .font(.system(size: 64))
                    .monospacedDigit()
                    .padding(.top, 8)
                Text(instruction(step)).font(.title2.weight(.medium))
                Text(step.turn == .arrive ? step.road : "onto \(step.road)").foregroundStyle(.secondary)
            } else if tracker.isHeadingToStart {
                ProgressView().controlSize(.large)
                Text("Getting directions to the start").font(.title2.weight(.medium)).padding(.top, 8)
            } else {
                Image(systemName: "flag.checkered")
                    .font(.system(size: 150, weight: .regular))
                Text("Route complete").font(.title2.weight(.medium)).padding(.top, 8)
            }
            Spacer()

            if !tracker.upcomingSteps.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("UP NEXT").font(.caption2).foregroundStyle(.secondary)
                    ForEach(Array(tracker.upcomingSteps.enumerated()), id: \.offset) { i, step in
                        if i > 0 { Divider() }
                        HStack(spacing: 16) {
                            Image(systemName: step.turn.symbol).frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.road).font(.body.weight(.medium))
                                Text(instruction(step)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(feet(step.distanceFt)).monospacedDigit()
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surface)
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                StatsRow(stats: [
                    Stat(label: "Pace", value: clock(tracker.currentPace), unit: "min / mi"),
                    Stat(label: "Elapsed", value: clock(tracker.elapsed(at: context.date)), unit: "min"),
                ], fillsWidth: true)
            }
            .padding(24)

            HoldToEndButton {
                tracker.stop()
                showingSummary = true
            }
            .padding(.horizontal, 24)
        }
    }
}

/// Ending a run takes a 1-second hold, so a pocket tap or a stray touch can't end it.
/// While held, a lighter fill sweeps across the button; let go early and it drains back.
private struct HoldToEndButton: View {
    var duration = 1.0
    var action: () -> Void
    @State private var holding = false
    @State private var progress: CGFloat = 0
    @State private var completions = 0

    var body: some View {
        ZStack {
            Color.ink
            Color.paper.opacity(0.3)
                .scaleEffect(x: progress, anchor: .leading)  // the fill, 0 → 1 over the hold
            Label("End run", systemImage: "flag.checkered")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color.paper)
        }
        .frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60)
        .clipShape(.rect(cornerRadius: 10))
        .scaleEffect(holding ? 0.97 : 1)  // a slight press-in while held
        .animation(.spring(duration: 0.2), value: holding)
        .onLongPressGesture(minimumDuration: duration, maximumDistance: 40) {
            completions += 1
            action()
        } onPressingChanged: { pressing in
            holding = pressing
            withAnimation(pressing ? .linear(duration: duration) : .easeOut(duration: 0.25)) {
                progress = pressing ? 1 : 0
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: holding) { _, pressing in pressing }  // hold started
        .sensoryFeedback(.impact(weight: .heavy), trigger: completions)  // hold completed, run ended
        // VoiceOver users can't easily hold; give them a normal action instead.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("End run")
        .accessibilityAction { action() }
    }
}
