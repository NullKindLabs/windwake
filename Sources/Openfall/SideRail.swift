import AppKit
import OpenfallCore
import SwiftUI

/// The strip at the edge of the screen and, only while there is something to read or say, a drawer
/// beside it.
struct SideRailView: View {
  let bar: QuickBar
  @Environment(\.accessibilityReduceMotion) private var isStill

  var body: some View {
    let place = bar.railPlace
    let isLeft = place.edge == .left
    let down = bar.railGrowsDown
    HStack(alignment: down ? .top : .bottom, spacing: 7) {
      if !isLeft { drawer }
      StripHost(bar: bar)
      if isLeft { drawer }
    }
    .fixedSize()
    .onGeometryChange(for: CGSize.self) { $0.size } action: { bar.fit($0) }
    .frame(
      maxWidth: .infinity, maxHeight: .infinity,
      alignment: Alignment(horizontal: isLeft ? .leading : .trailing, vertical: down ? .top : .bottom))
    .onHover { bar.lookAtRail($0) }
    .tint(Look.falls)
  }

  @ViewBuilder private var drawer: some View {
    let open = bar.drawer
    let offer = open != .question ? bar.visualPermissionOfferText : nil
    if open != .none || offer != nil {
      VStack(alignment: bar.railPlace.edge == .left ? .leading : .trailing, spacing: 6) {
        if open != .none {
          RailDrawerView(bar: bar, open: open)
            .transition(
              isStill
                ? .opacity
                : .opacity.combined(with: .offset(x: bar.railPlace.edge == .left ? -10 : 10)))
            .animation(isStill ? nil : .easeOut(duration: 0.16), value: open)
        }
        if let offer {
          PermissionOfferLine(bar: bar, text: offer)
        }
      }
    }
  }
}

/// By itself, so that the level of the voice redraws nothing else.
private struct StripHost: View {
  let bar: QuickBar
  var body: some View {
    let signal = bar.railSignal
    RailStrip(
      signal: signal, level: signal == .listening ? bar.mic.level : 0,
      steps: bar.finishedSteps, onClick: { bar.railClicked() },
      onDrag: { bar.dragRail(by: $0, isOver: $1) }
    )
    .frame(width: RailPlace.strip.width, height: RailPlace.strip.height)
    .accessibilityElement()
    .accessibilityLabel("Windwake")
    .accessibilityValue(bar.phase.badgeText)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { bar.railClicked() }
    .help("Windwake: \(bar.phase.badgeText). Drag it to where it suits you.")
  }
}

struct RailDrawerView: View {
  let bar: QuickBar
  let open: RailDrawer
  static let width: CGFloat = 312

  private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      switch open {
      case .none: EmptyView()
      case .heard: HeardWords(bar: bar)
      case .compose:
        ComposeLine(bar: bar, isMain: true)
        if let kept = bar.kept, !kept.watches.isEmpty { WatchLines(kept: kept) }
        if let tasks = bar.background, !tasks.items.isEmpty { BackgroundLines(tasks: tasks) }
        if let updater = bar.updater, let line = updater.quietLine { UpdateLine(updater: updater, text: line) }
      case .background:
        if let tasks = bar.background { BackgroundLines(tasks: tasks) }
        if bar.isPanelKey { ComposeLine(bar: bar, isMain: true) }
      case .question: RailQuestion(bar: bar)
      case .turn: RailTurn(bar: bar)
      case .lesson: if let recorder = bar.recorder { RailLesson(recorder: recorder) }
      case .details: RailDetails(bar: bar)
      case .answer: RailAnswer(bar: bar)
      case .stopped: RailStopped(bar: bar)
      }
      if open != .heard, !bar.pendingBusyInstructions.isEmpty || bar.activeRedirect != nil {
        PendingBusyInstructionsStrip(bar: bar)
      }
    }
    .padding(.horizontal, 15)
    .padding(.vertical, open == .heard ? 10 : 14)
    .frame(width: Self.width, alignment: .leading)
    .background(Look.ground.opacity(0.97), in: shape)
    .overlay { shape.strokeBorder(Look.surfaceStroke, lineWidth: 0.75) }
    .clipShape(shape)
  }
}

// MARK: Pieces

/// A quiet control: only its word, underlined by attention instead of a frame.
private struct PlainWord: ButtonStyle {
  var color = Look.quiet
  @State private var isHovered = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(Look.ours(12, .medium))
      .foregroundStyle(isHovered ? Look.ink : color)
      .opacity(configuration.isPressed ? 0.6 : 1)
      .lineLimit(1)
      .fixedSize()
      .contentShape(Rectangle())
      .onHover { isHovered = $0 }
  }
}

/// Text that scrolls only when it is really long.
private struct LongText: View {
  let text: String
  var font = Look.ours(14)
  var limit: CGFloat = 300
  @State private var height: CGFloat = 18
  var body: some View {
    ScrollView {
      Text(text)
        .font(font)
        .foregroundStyle(Look.ink)
        .lineSpacing(2.5)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
    .frame(height: min(max(height, 1), limit))
    .scrollBounceBehavior(.basedOnSize)
  }
}

/// Small non-blocking screen-sharing offer in the side rail's own strip, below any words.
/// Visible even during pure voice tasks with no drawer open; never takes keyboard focus or covers a question.
private struct PermissionOfferLine: View {
  let bar: QuickBar
  let text: String

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "viewfinder")
        .font(Look.ours(10.5, .semibold))
        .foregroundStyle(Look.falls)
      Text(text)
        .font(Look.ours(11.5, .medium))
        .foregroundStyle(Look.ink)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 4)
      Button("No") { bar.answerVisualPermission?(false) }
        .buttonStyle(PlainWord())
        .accessibilityLabel("Do not allow screen sharing")
      Button("Yes") { bar.answerVisualPermission?(true) }
        .buttonStyle(PlainWord(color: Look.falls))
        .accessibilityLabel("Allow screen sharing")
      Button {
        bar.dismissVisualPermissionOffer?()
      } label: {
        Image(systemName: "xmark")
          .font(Look.ours(9, .semibold))
          .foregroundStyle(Look.quiet)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Decide later")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .frame(maxWidth: RailDrawerView.width, alignment: .leading)
    .background(Look.ground.opacity(0.97), in: Capsule())
    .overlay { Capsule().strokeBorder(Look.surfaceStroke, lineWidth: 0.75) }
    .help("Never sends password fields, password managers, terminals, System Settings, or excluded apps.")
  }
}

/// Says so while a picture of the screen is, or would be, shared.
private struct SharingLine: View {
  let bar: QuickBar
  var body: some View {
    if let what = bar.pendingConsentSummary(), !what.isEmpty {
      Label(FailureDiagnostics.sanitize(what, maxLength: 90), systemImage: "hand.raised")
        .font(Look.ours(11.5))
        .foregroundStyle(Look.quiet)
        .fixedSize(horizontal: false, vertical: true)
        .help(what)
        .accessibilityLabel("Visual sharing: \(what)")
    }
  }
}

/// The tasks in the background: what each does, asks or found.
private struct BackgroundLines: View {
  let tasks: BackgroundTasks
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      ForEach(tasks.items) { BackgroundLine(tasks: tasks, item: $0) }
    }
  }
}

private struct BackgroundLine: View {
  let tasks: BackgroundTasks
  let item: BackgroundTasks.Item
  @State private var reply = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(item.goal)
        .font(Look.ours(11.5))
        .foregroundStyle(Look.quiet)
        .lineLimit(1)
        .help(item.goal)
      if item.isOver || item.needsUser {
        LongText(text: item.status, font: Look.ours(13.5), limit: 200)
      } else {
        Text(item.status).font(Look.ours(12)).foregroundStyle(Look.ink.opacity(0.8)).lineLimit(1)
      }
      if let message = item.loop?.approvalMessage, case .confirming = item.state {
        LongText(text: message, font: Look.yours(13, .regular), limit: 160)
      }
      if case .asking = item.state {
        TextField("Your answer", text: $reply, prompt: Text("Type your answer").foregroundStyle(Look.quiet), axis: .vertical)
          .textFieldStyle(.plain)
          .lineLimit(1...3)
          .font(Look.yours(13.5, .regular))
          .foregroundStyle(Look.ink)
          .onSubmit(answer)
      }
      HStack(spacing: 12) {
        switch item.state {
        case .confirming:
          Button("Allow") { item.loop?.respond(true) }.buttonStyle(WordButton(isMain: true))
          Button("Don’t") { item.loop?.respond(false) }.buttonStyle(WordButton())
        case .asking:
          Button("Answer", action: answer).buttonStyle(WordButton(isMain: true))
            .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        default: EmptyView()
        }
        if !item.isOver { Button("Show") { tasks.show(item) }.buttonStyle(PlainWord()) }
        if case .finished(let text) = item.state {
          Button("Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
          }
          .buttonStyle(PlainWord())
        }
        Spacer(minLength: 0)
        Button(item.isOver ? "Close" : "End") { tasks.end(item) }.buttonStyle(PlainWord())
          .accessibilityLabel(item.isOver ? "Close result" : "End background task")
      }
    }
  }

  private func answer() {
    let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, case .asking = item.state else { return }
    reply = ""
    item.loop?.answer(text)
  }
}

/// What is being watched, and a way to end it.
private struct WatchLines: View {
  let kept: KeptRequests
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      ForEach(kept.watches) { watch in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Label("\(watch.app): \(watch.sight)", systemImage: "eye")
            .font(Look.ours(11.5))
            .foregroundStyle(Look.quiet)
            .lineLimit(2)
          Spacer(minLength: 0)
          Button("End") { kept.endWatch(watch.id) }
            .buttonStyle(PlainWord())
            .accessibilityLabel("Stop watching \(watch.app)")
        }
      }
    }
  }
}

/// A new version, in one line that waits until it is wanted.
private struct UpdateLine: View {
  let updater: Updater
  let text: String
  var body: some View {
    let isOffer = if case .available = updater.phase { true } else { false }
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        Label(text, systemImage: "arrow.down.circle")
          .font(Look.ours(11.5))
          .foregroundStyle(Look.quiet)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if isOffer {
          Button("Later") { updater.putAway() }.buttonStyle(PlainWord()).accessibilityLabel("Hide this new version here")
          Button("Update") { updater.install() }.buttonStyle(PlainWord(color: Look.falls))
        }
      }
      // What went wrong needs the whole width.
      if updater.phase.mayStart, !isOffer {
        HStack(spacing: 12) {
          Spacer(minLength: 0)
          Button("Release page") { updater.openReleasePage() }.buttonStyle(PlainWord())
          Button("Try again") { updater.install() }.buttonStyle(PlainWord(color: Look.falls))
        }
      }
    }
  }
}

private struct HeardWords: View {
  let bar: QuickBar
  var body: some View {
    let words = bar.heardWords
    Text(words)
      .font(Look.yours(13.5, .regular))
      .foregroundStyle(Look.ink.opacity(0.86))
      .lineLimit(2)
      .truncationMode(.head)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityLabel("Heard: \(words)")
  }
}

/// Where a request is typed, or shown before it starts.
private struct ComposeLine: View {
  let bar: QuickBar
  var isMain = false
  @FocusState private var isFocused: Bool

  var body: some View {
    let interaction = bar.interaction
    let hasDraft = !bar.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    VStack(alignment: .leading, spacing: 9) {
      HStack(alignment: .firstTextBaseline, spacing: 9) {
        TextField(
          "", text: Binding(get: { bar.text }, set: { bar.typed($0) }),
          prompt: Text(prompt(interaction)).foregroundStyle(Look.quiet), axis: .vertical
        )
        .textFieldStyle(.plain)
        .lineLimit(1...5)
        .font(Look.yours(isMain ? 16 : 13.5, .regular))
        .foregroundStyle(Look.ink)
        .focused($isFocused)
        .onSubmit { bar.submit() }
        .onExitCommand { bar.escape() }
        .accessibilityLabel(bar.isTaskActive ? "Redirect or queue instruction" : "Request")
        Button {
          bar.isActivelyListening || bar.isStartingMicrophone ? bar.silence() : bar.listen()
        } label: {
          Image(systemName: bar.isActivelyListening ? "mic.fill" : bar.isVoiceReady ? "mic" : "mic.slash")
            .font(Look.ours(12.5, .medium))
            .foregroundStyle(bar.isActivelyListening ? Look.falls : Look.quiet)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(bar.isActivelyListening ? "Stop listening" : "Listen")
        .help(bar.isActivelyListening ? "Turn the microphone off" : bar.speechStatusSummary.micTooltip)
      }
      if let review = bar.pendingReview {
        if review.isChatter {
          Text(review.words)
            .font(Look.yours(13.5, .regular))
            .foregroundStyle(Look.quiet)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Heard: \(review.words)")
        } else {
          VStack(alignment: .leading, spacing: 7) {
            Text(review.words)
              .font(Look.yours(14, .medium))
              .foregroundStyle(Look.ink)
              .lineLimit(3)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Heard: \(review.words)")
            Text(review.note)
              .font(Look.ours(11.5))
              .foregroundStyle(Look.quiet)
              .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
              Button("Do it") { bar.confirmPendingReview() }
                .buttonStyle(WordButton(isMain: true))
                .accessibilityLabel("Do it")
              Button("Cancel") { bar.cancelPendingReview() }
                .buttonStyle(PlainWord())
                .accessibilityLabel("Cancel")
            }
          }
        }
      } else if bar.isStarting {
        HStack(spacing: 14) {
          Button("Start now") { bar.runNow() }.buttonStyle(PlainWord(color: Look.falls))
            .accessibilityLabel("Run now")
          Button("Cancel") { bar.stopListeningOrDraft() }.buttonStyle(PlainWord())
            .accessibilityLabel("Cancel start")
        }
      } else if isMain {
        footer(interaction, hasDraft: hasDraft)
      }
    }
    .task(id: bar.isPanelKey) {
      // Focus is asked for only while this window owns the keyboard.
      for _ in 0..<20 where bar.panel?.isKeyWindow == true && !(bar.panel?.firstResponder is NSText) {
        isFocused = false
        await Task.yield()
        isFocused = true
        try? await Task.sleep(for: .milliseconds(25))
      }
    }
  }

  private func prompt(_ interaction: InteractionPresentation) -> String {
    if let words = bar.partialTranscript?.text, !words.isEmpty { return words }
    if bar.isTaskActive { return "Change something" }
    return bar.isActivelyListening ? "Say it, or type it" : "What should I do?"
  }

  private func footer(_ interaction: InteractionPresentation, hasDraft: Bool) -> some View {
    let hint = bar.hintResolution
    let showsBarNotice = bar.barNotice != .none && !bar.message.isEmpty
    let isPlain = hint.suggestedAction == nil && !bar.showsNotice && !showsBarNotice && !hasDraft
    let isLong = hint.suggestedAction != nil
    let row = isLong
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
    return row {
      Group {
        if isPlain, let openAISettings = bar.openAISettings {
          Button(bar.aiSummary(), action: openAISettings).buttonStyle(.plain)
            .help("Open AI provider and model settings")
        } else {
          Text(showsBarNotice ? bar.message : (isPlain ? bar.aiSummary() : hint.text)).lineLimit(5)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .font(Look.ours(11.5))
      .foregroundStyle(Look.quiet)
      if !isLong { Spacer(minLength: 0) }
      if let action = hint.suggestedAction, let run = bar.recovery(for: action) {
        Button(action.title, action: run).buttonStyle(PlainWord(color: Look.falls))
      } else if hasDraft {
        Button(interaction.typedSubmitTitle) { bar.submit() }
          .buttonStyle(PlainWord(color: Look.falls))
          .help("\(interaction.typedSubmitTitle) (Return)")
      }
    }
  }
}

// MARK: Question

private struct RailQuestion: View {
  let bar: QuickBar
  @State private var reply = ""
  @State private var isArmed = false
  @FocusState private var isReplying: Bool

  var body: some View {
    if let loop = bar.task {
      Group {
        switch loop.state {
        case .confirming(let step, let reason): approval(loop, step, reason)
        case .asking(let text): question(loop, text)
        default: paused(loop)
        }
      }
      // Whoever was just clicking or typing does not allow something by accident.
      .task(id: loop.pendingConfirmationID) {
        isArmed = false
        try? await Task.sleep(for: .milliseconds(300))
        isArmed = !Task.isCancelled
      }
    }
  }

  @ViewBuilder private func approval(_ loop: AgentLoop, _ step: String, _ reason: String) -> some View {
    let app = loop.approvalOffer?.approval.app
    let why = (loop.isForeign && !step.contains(loop.foreignName) ? "\(loop.foreignName) asks. " : "") + (app.map { "In \($0). " } ?? "") + ApprovalDetails.parse(step: step, reason: reason).reason
    VStack(alignment: .leading, spacing: 5) {
      LongText(text: step + "?", font: Look.yours(15, .semibold), limit: 150)
      if let message = loop.approvalMessage, !step.contains(message) {
        LongText(text: message, font: Look.yours(13.5, .regular), limit: 220)
          .padding(.leading, 10)
          .overlay(alignment: .leading) { Capsule().fill(Look.falls.opacity(0.55)).frame(width: 2) }
          .padding(.vertical, 3)
          .accessibilityLabel("The message: \(message)")
      }
      Text(why)
        .font(Look.ours(12.5))
        .foregroundStyle(Look.quiet)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Approval needed. \(step). \(why)")
    HStack(spacing: 8) {
      Button("Allow") { decide(loop) { loop.respond(true) } }
        .buttonStyle(WordButton(isMain: true))
        .accessibilityHint(allows(loop))
        .help(allows(loop))
        .testButton("Agent Allow")
      Button("Don’t") { decide(loop) { loop.respond(false) } }
        .buttonStyle(WordButton())
        .accessibilityLabel("Don’t allow")
        .testButton("Agent Decline")
      Spacer(minLength: 0)
      Button("Stop") { bar.stopActiveTask(reason: "Stopped by user.") }
        .buttonStyle(PlainWord())
        .accessibilityLabel("Stop task")
    }
    if loop.approvalMessage != nil {
      TextField(
        "Change", text: $reply, prompt: Text("Or say what to change").foregroundStyle(Look.quiet), axis: .vertical
      )
      .textFieldStyle(.plain)
      .lineLimit(1...3)
      .font(Look.yours(13.5, .regular))
      .foregroundStyle(Look.ink)
      .onSubmit {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, case .confirming = loop.state else { return }
        if bar.steerAgent?(text) == nil { reply = "" }
      }
      .accessibilityLabel("What to change in the message")
    }
    if !loop.isForeign, let offer = loop.approvalOffer, offer.approval.kind != .paying {
      let what = offer.approval.kind.title
      Button(offer.canLast ? "Always allow \(what) in \(offer.approval.app)" : "Allow \(what) until this is done") {
        decide(loop) { loop.allow(offer.canLast ? .always : .task) }
      }
      .buttonStyle(PlainWord(color: Look.falls))
      .help(offer.canLast ? "Undo it in Settings → Permissions." : "Asks again in the next task.")
      .testButton("Agent Always Allow")
    }
  }

  private func allows(_ loop: AgentLoop) -> String {
    loop.approvalOffer?.approval.kind == .typing
      ? "Covers text of this kind on this site until the task is done." : "Performs only this step, once."
  }

  private func decide(_ loop: AgentLoop, _ act: () -> Void) {
    guard isArmed, case .confirming = loop.state else { return }
    act()
  }

  @ViewBuilder private func question(_ loop: AgentLoop, _ text: String) -> some View {
    LongText(text: text, font: Look.yours(14.5, .medium), limit: 180)
    TextField(
      "Your answer", text: $reply,
      prompt: Text(bar.isAnswering ? "Say or type your answer" : "Type your answer").foregroundStyle(Look.quiet),
      axis: .vertical
    )
    .textFieldStyle(.plain)
    .lineLimit(1...4)
    .font(Look.yours(14, .regular))
    .foregroundStyle(Look.ink)
    .focused($isReplying)
    .onSubmit { answer(loop) }
    .onExitCommand { bar.escape() }
    .padding(.horizontal, 11)
    .padding(.vertical, 8)
    .background(Look.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .accessibilityLabel("Answer to question")
    .task(id: bar.isPanelKey) { if bar.isPanelKey { isReplying = true } }
    HStack(spacing: 12) {
      Button("Answer") { answer(loop) }
        .buttonStyle(WordButton(isMain: true))
        .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .testButton("Agent Reply")
      Button("You decide") { loop.answer("Decide yourself what fits my request best, and go on.") }
        .buttonStyle(PlainWord())
        .help("Windwake chooses what fits your request and goes on")
      Spacer(minLength: 0)
      Button("Stop") { bar.stopActiveTask(reason: "Stopped by user.") }
        .buttonStyle(PlainWord())
        .accessibilityLabel("Stop task")
    }
  }

  private func answer(_ loop: AgentLoop) {
    let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, case .asking = loop.state else { return }
    reply = ""
    loop.answer(text)
  }

  @ViewBuilder private func paused(_ loop: AgentLoop) -> some View {
    Text(loop.asksToGoOn ? loop.pausedReason ?? "Paused" : "Paused")
      .font(Look.yours(15, .semibold))
      .foregroundStyle(Look.ink)
      .fixedSize(horizontal: false, vertical: true)
    Text(loop.goal)
      .font(Look.ours(12.5))
      .foregroundStyle(Look.quiet)
      .lineLimit(2)
    HStack(spacing: 12) {
      Button("Go on") { bar.resumeTask() }
        .buttonStyle(WordButton(isMain: true))
        .accessibilityLabel("Resume task")
        .testButton("Agent Resume")
      Button("Stop") { bar.stopActiveTask(reason: "Stopped by user.") }
        .buttonStyle(PlainWord())
        .accessibilityLabel("Stop task")
        .testButton("Agent Stop")
    }
  }
}

// MARK: The user's turn

/// The ring says what to do. Here is only how to go on without it.
private struct RailTurn: View {
  let bar: QuickBar
  var body: some View {
    if let loop = bar.task {
      let step: String = if case .running = loop.log.last?.outcome { loop.log.last?.text ?? "" } else { "" }
      Text(step.isEmpty ? "Your turn" : step.hasPrefix("You: ") ? String(step.dropFirst(5)) : step)
        .font(Look.yours(15, .semibold))
        .foregroundStyle(Look.ink)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("Your turn: \(step)")
      Text("I go on by myself once you did it.")
        .font(Look.ours(11.5))
        .foregroundStyle(Look.quiet)
      HStack(spacing: 12) {
        Button("Next") { loop.showNext() }
          .buttonStyle(WordButton(isMain: true))
          .help("Go on, also when you did it another way. Or say “next”.")
        Spacer(minLength: 0)
        Button("Stop") { bar.stopActiveTask(reason: "Stopped by user.") }
          .buttonStyle(PlainWord())
          .accessibilityLabel("Stop task")
      }
    }
  }
}

/// Stands there for as long as the user is watched.
private struct RailLesson: View {
  let recorder: Recorder
  var body: some View {
    let steps = recorder.lesson.steps
    HStack(spacing: 7) {
      Image(systemName: "eye.fill").font(Look.ours(11.5, .semibold)).foregroundStyle(Look.falls)
      Text("Watching: \(recorder.name)")
        .font(Look.yours(14.5, .semibold))
        .foregroundStyle(Look.ink)
        .lineLimit(2)
    }
    .accessibilityElement(children: .combine)
    if steps.isEmpty {
      Text("Do it once, as always. I keep what you click and what you write, but no passwords.")
        .font(Look.ours(12))
        .foregroundStyle(Look.quiet)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(Array(steps.enumerated().suffix(4)), id: \.offset) { index, step in
          Text("\(index + 1). \(step.title)")
            .font(Look.ours(12))
            .foregroundStyle(index == steps.count - 1 ? Look.ink : Look.quiet)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
    }
    HStack(spacing: 12) {
      Button("Done") { recorder.finish() }
        .buttonStyle(WordButton(isMain: true))
        .help("Keep it under this name. Or say “done”.")
      Spacer(minLength: 0)
      Button("Cancel") { recorder.cancel() }.buttonStyle(PlainWord()).accessibilityLabel("Stop watching and keep nothing")
    }
  }
}

// MARK: Work

private struct RailDetails: View {
  let bar: QuickBar

  var body: some View {
    if let loop = bar.task {
      if loop.isForeign {
        Label(loop.foreignName + " uses your Mac", systemImage: "terminal")
          .font(Look.ours(11.5)).foregroundStyle(Look.quiet).lineLimit(1)
      }
      Text(loop.goal)
        .font(Look.yours(14, .medium))
        .foregroundStyle(Look.ink)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
        .help(loop.goal)
      VStack(alignment: .leading, spacing: 5) {
        let jobs = bar.jobs()
        if jobs.isEmpty {
          ForEach(loop.log.suffix(4)) { StepLine(entry: $0) }
        } else {
          ForEach(jobs) { JobLine(job: $0) }
        }
        Text(now(loop))
          .font(Look.ours(12))
          .foregroundStyle(Look.quiet)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      SharingLine(bar: bar)
      if bar.takesRequest { ComposeLine(bar: bar) }
      HStack(spacing: 14) {
        Button("Stop") { bar.stopActiveTask(reason: "Stopped by user.") }
          .buttonStyle(WordButton())
          .accessibilityLabel("Stop task")
          .help("Stop (Esc)")
          .testButton("Agent Stop")
        if loop.isPaused {
          Button("Go on") { bar.resumeTask() }
            .buttonStyle(PlainWord(color: Look.falls))
            .accessibilityLabel("Resume task")
            .testButton("Agent Resume")
        }
        Spacer(minLength: 0)
        Text(bar.aiSummary())
          .font(Look.ours(10.5))
          .foregroundStyle(Look.quiet)
          .lineLimit(1)
          .truncationMode(.middle)
          .help("What answers this task. \(bar.speechSummary?() ?? bar.speechStatusSummary.footerLabel)")
      }
    }
  }

  private func now(_ loop: AgentLoop) -> String {
    if loop.isPaused {
      return loop.isUserInControl
        ? "You have the Mac. I go on when you are done." : loop.pausedReason ?? "Paused."
    }
    if case .running = loop.log.last?.outcome { return "Doing it now…" }
    let status = FailureDiagnostics.sanitize(bar.observationStatus, maxLength: 120)
    return status.isEmpty ? "Thinking about the next step…" : status + "…"
  }
}

/// One thing of several: what it is and how far it is.
private struct JobLine: View {
  let job: JobLedgerEntry
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 7) {
      Text(sign.mark).font(Look.ours(11, .semibold))
        .foregroundStyle(job.state == .running ? Look.falls : Look.quiet).frame(width: 11)
      Text(job.goal)
        .font(Look.ours(12.5))
        .foregroundStyle(job.state == .waiting || job.state.isFinished ? Look.quiet : Look.ink)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(sign.spoken): \(job.goal)")
    .help(help)
  }
  private var sign: (mark: String, spoken: String) {
    switch job.state {
    case .waiting: ("·", "Waiting")
    case .running: ("›", "Running")
    case .asking: ("?", "Needs an answer")
    case .done: ("✓", "Done")
    case .declined, .stopped, .skipped: ("–", "Not done")
    case .failed, .unsure: ("!", "Did not work")
    }
  }
  private var help: String {
    switch job.state {
    case .done(let text, _): text
    case .failed(let reason), .unsure(let reason), .skipped(let reason): reason
    case .asking(let question): question
    default: job.goal
    }
  }
}

private struct StepLine: View {
  let entry: AgentLoop.Entry
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 7) {
      Text(sign).font(Look.ours(11, .semibold)).foregroundStyle(Look.quiet).frame(width: 11)
      Text(entry.text)
        .font(Look.ours(12.5))
        .foregroundStyle(entry.outcome == .done || entry.outcome == .running ? Look.ink : Look.quiet)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(spoken): \(entry.text)")
    .help(help)
  }
  private var sign: String {
    switch entry.outcome {
    case .running: "›"
    case .done: "✓"
    case .failed: "!"
    case .declined: "–"
    }
  }
  private var spoken: String {
    switch entry.outcome {
    case .running: "Running"
    case .done: "Done"
    case .failed: "Failed"
    case .declined: "Declined"
    }
  }
  private var help: String {
    if case .failed(let reason) = entry.outcome { return reason }
    return entry.text
  }
}

// MARK: End

private struct RailAnswer: View {
  let bar: QuickBar
  @State private var isCopied = false

  var body: some View {
    let text = bar.resultText
    LongText(text: text)
    HStack(spacing: 14) {
      Button(isCopied ? "Copied" : "Copy") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        isCopied = true
      }
      .buttonStyle(PlainWord())
      .accessibilityLabel(isCopied ? "Answer copied" : "Copy answer")
      Spacer(minLength: 0)
      Button("Close") { bar.foldResult() }
        .buttonStyle(PlainWord())
        .accessibilityLabel("Dismiss")
        .testButton("Agent Clear")
    }
    .onChange(of: text) { isCopied = false }
    if bar.isPanelKey { ComposeLine(bar: bar) }
  }
}

private struct RailStopped: View {
  let bar: QuickBar

  var body: some View {
    if let loop = bar.task, case .stopped(let reason) = loop.state {
      let failure: FailureDiagnostics? = {
        guard case .failed(let why, let origin) = bar.phase else { return nil }
        return .classify(
          reason: why, origin: origin, stepCount: loop.log.count,
          speechStatusLabel: bar.speechSummary?() ?? bar.speechStatusSummary.footerLabel)
      }()
      let done = loop.log.count { $0.outcome == .done }
      LongText(
        text: failure?.safeSummary ?? FailureDiagnostics.sanitize(reason, maxLength: 260),
        font: Look.yours(14, .medium), limit: 150)
      Text(summary(done, hint: failure?.recoveryHint))
        .font(Look.ours(12))
        .foregroundStyle(Look.quiet)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 12) {
        if bar.canRetry {
          Button("Try again") { bar.retryLast() }
            .buttonStyle(WordButton(isMain: true))
            .accessibilityLabel("Retry task")
        }
        if failure?.primaryActions.contains(.openAISettings) == true, let open = bar.openAISettings {
          Button("AI settings", action: open).buttonStyle(PlainWord())
        } else if failure?.primaryActions.contains(.openAccessibilitySettings) == true,
          let open = bar.openAccessibilitySettings
        {
          Button("Accessibility settings", action: open).buttonStyle(PlainWord())
        }
        Spacer(minLength: 0)
        if let failure {
          Button("Copy details") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(failure.diagnosticText, forType: .string)
          }
          .buttonStyle(PlainWord())
          .help("Copies the error without prompts, keys or screen contents")
        }
        Button("Close") { bar.foldResult() }.buttonStyle(PlainWord()).accessibilityLabel("Dismiss")
      }
      if bar.isPanelKey { ComposeLine(bar: bar) }
    }
  }

  private func summary(_ done: Int, hint: String?) -> String {
    let steps = done == 0 ? "No step was finished." : done == 1 ? "One step was done before." : "\(done) steps were done before."
    return hint.map { "\(steps) \($0)" } ?? steps
  }
}
