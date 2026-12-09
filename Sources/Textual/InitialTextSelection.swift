import SwiftUI

/// A selection that ``StructuredText`` and ``InlineText`` apply once, when selection becomes active.
///
/// Use it to start selection from your own UI, for example a "Select Text" menu item, so the
/// person sees something selected straight away instead of an unchanged view.
///
/// Applied on iOS-family platforms only; other platforms ignore it.
public enum InitialTextSelection: Equatable, Sendable {
  /// Selects all of the view's text.
  case all
  /// Selects the sentence under `point`, given in the window's coordinate space, for example
  /// where a long press landed. Falls back to the whole text when no sentence is found there.
  /// A view whose frame doesn't contain the point selects nothing, so several views can share
  /// the request and only the one under the point responds.
  case sentence(atWindowPoint: CGPoint)
}

extension EnvironmentValues {
  @Entry var initialTextSelection: InitialTextSelection? = nil
  @Entry var textSelectionIsActive: Bool = true
}
