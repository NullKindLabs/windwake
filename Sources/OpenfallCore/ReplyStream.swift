import Foundation

/// Incrementally scans a streamed model reply and emits each step object—and each shape inside a
/// `draw` step—the moment its JSON object closes.
///
/// Mirrors `AgentPrompt.parsePlan` for single steps, `{"steps":[...]}`, code fences, escapes split
/// across chunks, and batch order rules. Whenever the stream cannot be sure that the output matches
/// `parsePlan`, it emits `.unsure` and emits nothing further.
public struct ReplyStream: Sendable {
  public enum Event: Equatable, Sendable {
    /// One shape inside a `draw` step closed and decoded cleanly before the step itself closed.
    case drawShape(stepIndex: Int, drawingID: String, shape: SketchShape)
    /// Step `index` (0-based) closed, decoded cleanly, and respects `parsePlan`'s order rules.
    case step(index: Int, item: AgentPlan.Item, note: String?)
    /// The stream saw something malformed, conflicting, or ambiguous; wait for the whole reply.
    case unsure
  }

  public let id: String
  public private(set) var isUnsure = false

  private enum Mode { case unknown, single, batch }
  private enum RootState { case leading, inFence, afterFence, inObject, done }
  private enum TokenKind { case key, string, other }

  private var mode: Mode = .unknown
  private var rootState: RootState = .leading
  private var fenceTicks = 0
  private var sawOpenFence = false
  private var sawRootDo = false
  private var sawRootSteps = false

  // Low-level JSON lexer state across chunk boundaries.
  private var inString = false
  private var isEscaped = false
  private var containerStack: [Character] = [] // '{' or '['
  private var currentString = ""
  private var expectKeyAtDepth: [Int: Bool] = [:]
  private var pendingKeyAtDepth: [Int: String] = [:]
  private var readingValueKeyAtDepth: [Int: String] = [:]
  private var primitiveBuffer = ""
  private var primitiveDepth = 0
  private var primitiveKey = ""
  private var inPrimitive = false

  // Buffers for exact slicing of closed step and shape objects.
  private var stepBuffer = ""
  private var capturingStep = false
  private var stepStartDepth = 0
  private var shapeBuffer = ""
  private var capturingShape = false
  private var shapeStartDepth = 0
  private var inStepsArray = false
  private var stepsArrayDepth = 0
  private var inShapesArray = false
  private var shapesArrayDepth = 0

  // Per-step draw streaming state.
  private var currentStepIndex = 0
  private var currentStepDo: String?
  private var currentStepShapes: [SketchShape] = []
  private var currentStepShapePoints = 0
  private var currentStepShapeUnsure = false
  private var bufferedDrawShapes: [SketchShape] = []

  // Batch order rules mirroring `AgentPrompt.parsePlan`.
  private var batchStopped = false
  private var emittedItems: [AgentPlan.Item] = []
  private var hasLeft = false
  private var batchLeads = true
  private var hasShow = false
  private var totalBatchSteps = 0
  private var pendingGoAway: (index: Int, item: AgentPlan.Item, note: String?)?

  public init(id: String = UUID().uuidString) {
    self.id = id
  }

  public mutating func drawingID(for stepIndex: Int) -> String {
    "\(id)-s\(stepIndex)"
  }

  /// Feeds the next streamed piece of text and returns any newly completed events in order.
  public mutating func feed(_ chunk: String) -> [Event] {
    guard !chunk.isEmpty, !isUnsure else { return [] }
    var events: [Event] = []
    for scalar in chunk.unicodeScalars {
      if isUnsure { break }
      process(scalar, events: &events)
    }
    return events
  }

  /// Finalizes the stream after EOF. Returns `.unsure` if an object was left unclosed.
  public mutating func finish() -> [Event] {
    guard !isUnsure else { return [] }
    if rootState != .done && rootState != .afterFence {
      isUnsure = true
      return [.unsure]
    }
    // A trailing go-away step without a following `.later` with `expect` is dropped by `parsePlan`.
    pendingGoAway = nil
    return []
  }

  private mutating func fail(_ events: inout [Event]) {
    guard !isUnsure else { return }
    isUnsure = true
    events.append(.unsure)
  }

  private mutating func process(_ scalar: Unicode.Scalar, events: inout [Event]) {
    switch rootState {
    case .leading:
      if scalar.properties.isWhitespace { return }
      if scalar == "`" {
        fenceTicks += 1
        if fenceTicks == 3 {
          sawOpenFence = true
          rootState = .inFence
        }
        return
      }
      if fenceTicks > 0 {
        fail(&events)
        return
      }
      guard scalar == "{" else {
        fail(&events)
        return
      }
      enterRootObject()
    case .inFence:
      if scalar == "\n" || scalar == "\r" {
        rootState = .afterFence
      }
    case .afterFence:
      if scalar.properties.isWhitespace { return }
      guard scalar == "{" else {
        fail(&events)
        return
      }
      enterRootObject()
    case .done:
      if scalar.properties.isWhitespace { return }
      if sawOpenFence && scalar == "`" { return }
      fail(&events)
    case .inObject:
      processJSON(scalar, events: &events)
    }
  }

  private mutating func enterRootObject() {
    rootState = .inObject
    containerStack = ["{"]
    expectKeyAtDepth[1] = true
    capturingStep = true
    stepStartDepth = 1
    stepBuffer = "{"
    resetCurrentStepDrawState()
  }

  private mutating func resetCurrentStepDrawState() {
    currentStepDo = nil
    currentStepShapes = []
    currentStepShapePoints = 0
    currentStepShapeUnsure = false
    bufferedDrawShapes = []
    inShapesArray = false
    shapesArrayDepth = 0
    capturingShape = false
    shapeBuffer = ""
  }

  private var depth: Int { containerStack.count }

  private var stepObjectDepth: Int? {
    if mode == .single { return 1 }
    if inStepsArray { return stepsArrayDepth + 1 }
    if capturingStep { return stepStartDepth }
    return nil
  }

  private mutating func processJSON(_ scalar: Unicode.Scalar, events: inout [Event]) {
    let ch = Character(scalar)
    if capturingStep { stepBuffer.unicodeScalars.append(scalar) }
    if capturingShape { shapeBuffer.unicodeScalars.append(scalar) }

    if inString {
      if isEscaped {
        isEscaped = false
        currentString.unicodeScalars.append(scalar)
        return
      }
      if scalar == "\\" {
        isEscaped = true
        currentString.unicodeScalars.append(scalar)
        return
      }
      if scalar == "\"" {
        inString = false
        handleStringClosed(currentString, events: &events)
        currentString = ""
        return
      }
      currentString.unicodeScalars.append(scalar)
      return
    }

    if inPrimitive {
      if scalar == "," || scalar == "}" || scalar == "]" || scalar.properties.isWhitespace {
        let token = primitiveBuffer
        let pDepth = primitiveDepth
        let pKey = primitiveKey
        inPrimitive = false
        primitiveBuffer = ""
        handlePrimitiveClosed(token, key: pKey, depth: pDepth, events: &events)
        if isUnsure { return }
      } else {
        primitiveBuffer.unicodeScalars.append(scalar)
        return
      }
    }

    if scalar.properties.isWhitespace { return }

    switch scalar {
    case "\"":
      inString = true
      isEscaped = false
      currentString = ""
    case "{":
      let parentDepth = depth
      let parentKey = readingValueKeyAtDepth[parentDepth]
      if inStepsArray && parentDepth == stepsArrayDepth {
        totalBatchSteps += 1
        if totalBatchSteps > AgentPrompt.maxBatch {
          fail(&events)
          return
        }
        capturingStep = true
        stepStartDepth = parentDepth + 1
        stepBuffer = "{"
        resetCurrentStepDrawState()
      } else if inShapesArray && parentDepth == shapesArrayDepth {
        capturingShape = true
        shapeStartDepth = parentDepth + 1
        shapeBuffer = "{"
      }
      containerStack.append("{")
      expectKeyAtDepth[depth] = true
      if parentKey == nil { /* no-op */ }
    case "}":
      guard containerStack.last == "{" else {
        fail(&events)
        return
      }
      let closingDepth = depth
      expectKeyAtDepth.removeValue(forKey: closingDepth)
      pendingKeyAtDepth.removeValue(forKey: closingDepth)
      readingValueKeyAtDepth.removeValue(forKey: closingDepth)

      if capturingShape && closingDepth == shapeStartDepth {
        let rawShape = shapeBuffer
        capturingShape = false
        shapeBuffer = ""
        handleShapeClosed(rawShape, events: &events)
      }

      if capturingStep && closingDepth == stepStartDepth {
        let rawStep = stepBuffer
        capturingStep = false
        stepBuffer = ""
        handleStepClosed(rawStep, events: &events)
      }

      containerStack.removeLast()
      if containerStack.isEmpty {
        rootState = .done
      } else {
        readingValueKeyAtDepth.removeValue(forKey: depth)
      }
    case "[":
      let parentDepth = depth
      let parentKey = readingValueKeyAtDepth[parentDepth]
      containerStack.append("[")
      if parentDepth == 1 && parentKey == "steps" {
        if sawRootDo {
          fail(&events)
          return
        }
        mode = .batch
        sawRootSteps = true
        inStepsArray = true
        stepsArrayDepth = depth
        // Root object was not a single step.
        capturingStep = false
        stepBuffer = ""
      } else if let sDepth = stepObjectDepth, parentDepth == sDepth && parentKey == "shapes" {
        inShapesArray = true
        shapesArrayDepth = depth
      }
    case "]":
      guard containerStack.last == "[" else {
        fail(&events)
        return
      }
      let closingDepth = depth
      if inStepsArray && closingDepth == stepsArrayDepth {
        inStepsArray = false
        stepsArrayDepth = 0
        pendingGoAway = nil
      }
      if inShapesArray && closingDepth == shapesArrayDepth {
        inShapesArray = false
        shapesArrayDepth = 0
      }
      containerStack.removeLast()
      readingValueKeyAtDepth.removeValue(forKey: depth)
    case ":":
      if let key = pendingKeyAtDepth.removeValue(forKey: depth) {
        readingValueKeyAtDepth[depth] = key
        expectKeyAtDepth[depth] = false
      }
    case ",":
      readingValueKeyAtDepth.removeValue(forKey: depth)
      if containerStack.last == "{" {
        expectKeyAtDepth[depth] = true
      }
    default:
      if containerStack.last == "{" && expectKeyAtDepth[depth] != true,
        let key = readingValueKeyAtDepth[depth]
      {
        inPrimitive = true
        primitiveBuffer = String(ch)
        primitiveDepth = depth
        primitiveKey = key
      }
    }
  }

  private mutating func handleStringClosed(_ rawInner: String, events: inout [Event]) {
    let decoded = decodeJSONStringContent(rawInner)
    if containerStack.last == "{" && expectKeyAtDepth[depth] == true {
      pendingKeyAtDepth[depth] = decoded
      if depth == 1 {
        if decoded == "do" {
          if sawRootSteps {
            fail(&events)
            return
          }
          sawRootDo = true
          if mode == .unknown { mode = .single }
        } else if decoded == "steps" {
          if sawRootDo {
            fail(&events)
            return
          }
          sawRootSteps = true
          mode = .batch
          capturingStep = false
          stepBuffer = ""
        }
      }
      return
    }
    if let key = readingValueKeyAtDepth[depth] {
      if let sDepth = stepObjectDepth, depth == sDepth && key == "do" {
        currentStepDo = decoded
        if decoded == "draw" {
          if !bufferedDrawShapes.isEmpty {
            let pending = bufferedDrawShapes
            bufferedDrawShapes = []
            for shape in pending {
              emitDrawShape(shape, events: &events)
              if isUnsure { return }
            }
          }
        } else {
          bufferedDrawShapes = []
        }
      }
    }
  }

  private mutating func handlePrimitiveClosed(
    _ token: String, key: String, depth pDepth: Int, events: inout [Event]
  ) {
  }

  private var canEmitCurrentStep: Bool {
    !isUnsure && !batchStopped && !currentStepShapeUnsure
  }

  private mutating func handleShapeClosed(_ rawJSON: String, events: inout [Event]) {
    guard !batchStopped else { return }
    if let stepDo = currentStepDo, stepDo != "draw" { return }
    guard currentStepShapes.count < AgentPrompt.maxShapes else {
      currentStepShapeUnsure = true
      fail(&events)
      return
    }
    guard let spec = try? JSONDecoder().decode(AgentPrompt.ShapeSpec.self, from: Data(rawJSON.utf8)),
      let (shape, pointCount) = try? AgentPrompt.decodeShape(spec)
    else {
      currentStepShapeUnsure = true
      fail(&events)
      return
    }
    currentStepShapePoints += pointCount
    guard currentStepShapePoints <= AgentPrompt.maxPoints else {
      currentStepShapeUnsure = true
      fail(&events)
      return
    }
    currentStepShapes.append(shape)
    guard canEmitCurrentStep else { return }
    if currentStepDo == "draw" {
      emitDrawShape(shape, events: &events)
    } else if currentStepDo == nil {
      bufferedDrawShapes.append(shape)
    }
  }

  private mutating func emitDrawShape(_ shape: SketchShape, events: inout [Event]) {
    guard canEmitCurrentStep else { return }
    events.append(.drawShape(stepIndex: currentStepIndex, drawingID: drawingID(for: currentStepIndex), shape: shape))
  }

  private mutating func handleStepClosed(_ rawJSON: String, events: inout [Event]) {
    let stepIndex = currentStepIndex
    defer {
      if mode == .batch { currentStepIndex += 1 }
    }
    if batchStopped { return }
    guard let reply = try? JSONDecoder().decode(AgentPrompt.Reply.self, from: Data(rawJSON.utf8)),
      let item = try? AgentPrompt.item(reply)
    else {
      fail(&events)
      return
    }
    let note = AgentPrompt.note(reply)
    if mode == .single {
      emittedItems.append(item)
      events.append(.step(index: 0, item: item, note: note))
      return
    }

    // Apply `AgentPrompt.parsePlan`'s exact batch order rules.
    if let held = pendingGoAway {
      pendingGoAway = nil
      if case .later(let after) = item, after.expect != nil, !hasShow {
        emittedItems.append(held.item)
        events.append(.step(index: held.index, item: held.item, note: held.note))
        emittedItems.append(item)
        events.append(.step(index: stepIndex, item: item, note: note))
        hasLeft = true
        return
      } else {
        batchStopped = true
        return
      }
    }

    if emittedItems.isEmpty {
      if case .now(let step) = item {
        hasLeft = step.goesAway
        batchLeads = step.canFollow || hasLeft
      } else {
        hasLeft = false
        batchLeads = true
      }
      if case .now(let step) = item, step.isShow { hasShow = true }
      if case .later(let later) = item, case .show = later.act { hasShow = true }
      emittedItems.append(item)
      events.append(.step(index: stepIndex, item: item, note: note))
      if !batchLeads { batchStopped = true }
      return
    }

    guard batchLeads else {
      batchStopped = true
      return
    }
    if case .now(.answer) = item, emittedItems.allSatisfy(\.pointsOut) {
      emittedItems.append(item)
      events.append(.step(index: stepIndex, item: item, note: note))
      batchStopped = true
      return
    }
    if case .now(let step) = item {
      if step.goesAway {
        guard !hasShow else {
          batchStopped = true
          return
        }
        pendingGoAway = (index: stepIndex, item: item, note: note)
        return
      }
      if !step.canFollow || (hasLeft && step.target != nil) {
        batchStopped = true
        return
      }
    }
    if hasShow && !item.isShow {
      batchStopped = true
      return
    }
    if item.isShow { hasShow = true }
    emittedItems.append(item)
    events.append(.step(index: stepIndex, item: item, note: note))
  }

  private func decodeJSONStringContent(_ rawInner: String) -> String {
    guard rawInner.contains("\\") else { return rawInner }
    let wrapped = "\"\(rawInner)\""
    return (try? JSONDecoder().decode(String.self, from: Data(wrapped.utf8))) ?? rawInner
  }
}
