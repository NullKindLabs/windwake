import CoreGraphics
import Foundation

/// Where one window should stand.
public struct WindowPlacement: Equatable, Sendable {
  public enum Place: Equatable, Sendable {
    case left, right, top, bottom
    case topLeft, topRight, bottomLeft, bottomRight
    case leftThird, middleThird, rightThird
    /// The whole screen without the menu bar and the Dock. Not macOS's own full screen.
    case full
    case center
    /// Parts of that area, each from 0 to 1, from its top left.
    case part(CGRect)
  }
  /// Nil means the window in front.
  public var app: String?
  /// A piece of its title, for an app with several windows.
  public var window: String?
  public var place: Place

  public init(app: String?, window: String? = nil, place: Place) {
    self.app = app
    self.window = window
    self.place = place
  }
}

public enum WindowArrangement: Equatable, Sendable {
  case these([WindowPlacement])
  /// Every window that can be seen. Nobody has to be told their names for that.
  case all(Pattern)
  public enum Pattern: String, CaseIterable, Sendable { case columns, rows, grid }
}

/// One thing the pen draws. Places are in canvas units: the screen is 1000 wide and as high as its shape
/// makes it, so that a circle stays round.
public struct SketchShape: Equatable, Sendable {
  public enum Form: Equatable, Sendable {
    case line([CGPoint])
    /// Goes through its points in one soft movement.
    case curve([CGPoint])
    case box(CGRect)
    case oval(CGRect)
    case arrow(from: CGPoint, to: CGPoint)
    case text(String, at: CGPoint, height: CGFloat)
  }
  public var form: Form
  /// A plain color name or #RRGGBB. Nil lets the pen choose what is seen best.
  public var color: String?
  public var isFilled: Bool

  public init(_ form: Form, color: String? = nil, isFilled: Bool = false) {
    self.form = form
    self.color = color
    self.isFilled = isFilled
  }
}

/// What the Mac did, as it was seen afterwards.
public struct ScreenToolResult: Equatable, Sendable {
  public var isDone: Bool
  /// One short sentence, for the user and for the model alike.
  public var text: String
  public init(isDone: Bool, text: String) {
    self.isDone = isDone
    self.text = text
  }
}
