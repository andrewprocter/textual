#if TEXTUAL_ENABLE_TEXT_SELECTION && canImport(UIKit)
  import SwiftUI
  import os
  import UniformTypeIdentifiers

  // MARK: - Overview
  //
  // `UITextInteractionView` implements selection and link interaction on iOS-family platforms.
  //
  // The view sits in an overlay above one or more rendered `Text` fragments. It uses
  // `TextSelectionModel` to translate touch locations into URLs and selection ranges, and it
  // respects `exclusionRects` so embedded scrollable regions can continue to handle gestures.
  // Selection UI is provided by `UITextInteraction` configured for non-editable content.

  final class UITextInteractionView: UIView {
    override var canBecomeFirstResponder: Bool {
      true
    }

    var model: TextSelectionModel
    var exclusionRects: [CGRect]
    var openURL: OpenURLAction

    weak var inputDelegate: (any UITextInputDelegate)?

    let logger = Logger(category: .textInteraction)

    private(set) lazy var _tokenizer = UITextInputStringTokenizer(textInput: self)
    private let selectionInteraction: UITextInteraction
    private var isActive: Bool?
    private var initialSelection: InitialTextSelection?
    private var appliedInitialRange: TextRange?
    private lazy var editMenuInteraction = UIEditMenuInteraction(delegate: self)
    private var isEditMenuVisible = false
    /// UIKit closes the edit menu when a touch lands, before the tap that closed it is recognized.
    private var editMenuDismissedAt: Date?

    init(
      model: TextSelectionModel,
      exclusionRects: [CGRect],
      openURL: OpenURLAction
    ) {
      self.model = model
      self.exclusionRects = exclusionRects
      self.openURL = openURL
      self.selectionInteraction = UITextInteraction(for: .nonEditable)

      super.init(frame: .zero)
      self.backgroundColor = .clear

      setUp()
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      for exclusionRect in exclusionRects {
        if exclusionRect.contains(point) {
          return false
        }
      }
      return super.point(inside: point, with: event)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
      switch action {
      case #selector(copy(_:)), #selector(share(_:)):
        return !(model.selectedRange?.isCollapsed ?? true)
      default:
        return false
      }
    }

    override func copy(_ sender: Any?) {
      guard let selectedRange = model.selectedRange else {
        return
      }

      let attributedText = model.attributedText(in: selectedRange)
      let formatter = Formatter(attributedText)

      UIPasteboard.general.setItems(
        [
          [
            UTType.plainText.identifier: formatter.plainText(),
            UTType.html.identifier: formatter.html(),
          ]
        ]
      )
    }

    private func setUp() {
      model.selectionWillChange = { [weak self] in
        guard let self else { return }
        self.inputDelegate?.selectionWillChange(self)
      }
      model.selectionDidChange = { [weak self] in
        guard let self else { return }
        self.inputDelegate?.selectionDidChange(self)
      }
      model.layoutDidChange = { [weak self] in
        self?.scheduleInitialSelection()
      }

      let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
      addGestureRecognizer(tapGesture)

      selectionInteraction.textInput = self
      selectionInteraction.delegate = self

      for gesture in selectionInteraction.gesturesForFailureRequirements {
        tapGesture.require(toFail: gesture)
      }

      addInteraction(selectionInteraction)
      addInteraction(editMenuInteraction)
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      scheduleInitialSelection()
    }

    /// Inactive text ignores touches, so they reach the views behind it, and holds no
    /// selection. Becoming active applies `initialSelection`, if any.
    func setActive(_ active: Bool, initialSelection selection: InitialTextSelection?) {
      guard active != isActive else {
        return
      }
      isActive = active
      isUserInteractionEnabled = active
      appliedInitialRange = nil
      if active {
        initialSelection = selection
        scheduleInitialSelection()
      } else {
        initialSelection = nil
        if model.selectedRange != nil {
          model.selectedRange = nil
        }
        if isFirstResponder {
          _ = resignFirstResponder()
        }
      }
    }

    /// Defers to the next run-loop turn: SwiftUI delivers several layouts while text first
    /// appears, and a range built from an early layout goes stale before UIKit's edit menu
    /// reads it.
    private func scheduleInitialSelection() {
      guard initialSelection != nil else {
        return
      }
      DispatchQueue.main.async { [weak self] in
        self?.applyInitialSelectionIfReady()
      }
    }

    /// Selects the requested range, and selects it again after each layout change until the
    /// person moves the selection themselves. Needs a window and laid-out text: both are needed
    /// to map a window point to text and to become first responder, which is what makes
    /// `UITextInteraction` draw the handles.
    private func applyInitialSelectionIfReady() {
      guard let selection = initialSelection, window != nil, model.hasText else {
        return
      }
      if let appliedInitialRange, let selectedRange = model.selectedRange,
        selectedRange != appliedInitialRange
      {
        finishInitialSelection()
        return
      }
      guard let range = initialRange(for: selection) else {
        finishInitialSelection()
        return
      }
      guard model.selectedRange != range else {
        return
      }
      let isFirstApplication = appliedInitialRange == nil
      _ = becomeFirstResponder()
      appliedInitialRange = range
      model.selectedRange = range
      showSelectionUI()
      if isFirstApplication {
        presentEditMenu()
      } else if isEditMenuVisible {
        editMenuInteraction.updateVisibleMenuPosition(animated: false)
      }
      logger.debug("initial selection applied: \(range)")
    }

    /// `UITextInteraction` only draws selection UI for selections its own gestures made; a
    /// programmatic one needs its display interaction activated and refreshed.
    private func showSelectionUI() {
      let display =
        interactions.lazy.compactMap { $0 as? UITextSelectionDisplayInteraction }.first
        ?? {
          let display = UITextSelectionDisplayInteraction(textInput: self, delegate: self)
          addInteraction(display)
          return display
        }()
      display.isActivated = true
      display.setNeedsSelectionUpdate()
    }

    /// The person has taken over the selection (or the request doesn't apply to this text):
    /// stop re-applying it after layout changes.
    private func finishInitialSelection() {
      initialSelection = nil
      appliedInitialRange = nil
    }

    private func initialRange(for selection: InitialTextSelection) -> TextRange? {
      let wholeText = TextRange(from: model.startPosition, to: model.endPosition)
      switch selection {
      case .all:
        return wholeText
      case .sentence(let windowPoint):
        let point = convert(windowPoint, from: nil)
        guard bounds.contains(point) else {
          return nil
        }
        return sentenceRange(at: point) ?? wholeText
      }
    }

    private func sentenceRange(at point: CGPoint) -> TextRange? {
      guard
        let position = model.closestPosition(to: point),
        let range = rangeEnclosingPosition(
          TextPositionBox(position),
          with: .sentence,
          inDirection: .storage(.forward)
        ) as? TextRangeBox,
        !range.wrappedValue.isCollapsed
      else {
        return nil
      }
      return range.wrappedValue
    }

    /// A tap inside the selection toggles its edit menu, as in other iOS text; anywhere else it
    /// opens the link there or clears the selection.
    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
      finishInitialSelection()
      let location = gesture.location(in: self)
      if let url = model.url(for: location) {
        openURL(url)
        return
      }
      guard selectionBounds().contains(location) else {
        model.selectedRange = nil
        return
      }
      if isEditMenuVisible {
        editMenuInteraction.dismissMenu()
      } else if !editMenuWasJustDismissed() {
        presentEditMenu()
      }
    }

    private func presentEditMenu() {
      let bounds = selectionBounds()
      guard !bounds.isNull else {
        return
      }
      _ = becomeFirstResponder()
      editMenuInteraction.presentEditMenu(
        with: UIEditMenuConfiguration(
          identifier: nil,
          sourcePoint: CGPoint(x: bounds.midX, y: bounds.minY)
        )
      )
    }

    /// True when the menu closed while this tap was landing, so the tap was the one closing it.
    private func editMenuWasJustDismissed() -> Bool {
      guard let editMenuDismissedAt else {
        return false
      }
      return Date().timeIntervalSince(editMenuDismissedAt) < 0.5
    }

    /// The smallest rect around the selected text, or `.null` with nothing selected.
    private func selectionBounds() -> CGRect {
      guard let selectedRange = model.selectedRange, !selectedRange.isCollapsed else {
        return .null
      }
      return model.selectionRects(for: selectedRange)
        .reduce(CGRect.null) { $0.union($1.rect) }
    }

    @objc private func share(_ sender: Any?) {
      guard let selectedRange = model.selectedRange else {
        return
      }

      let attributedText = model.attributedText(in: selectedRange)
      let itemSource = TextActivityItemSource(attributedString: attributedText)

      let activityViewController = UIActivityViewController(
        activityItems: [itemSource],
        applicationActivities: nil
      )

      if let popover = activityViewController.popoverPresentationController {
        let rect =
          model.selectionRects(for: selectedRange)
          .last?.rect.integral ?? .zero
        popover.sourceView = self
        popover.sourceRect = rect
      }

      if let windowScene = window?.windowScene,
        let viewController = windowScene.windows.first?.rootViewController
      {
        viewController.present(activityViewController, animated: true)
      }
    }
  }

  extension UITextInteractionView: UITextSelectionDisplayInteractionDelegate {}

  extension UITextInteractionView: @preconcurrency UIEditMenuInteractionDelegate {
    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      targetRectFor configuration: UIEditMenuConfiguration
    ) -> CGRect {
      selectionBounds()
    }

    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      willPresentMenuFor configuration: UIEditMenuConfiguration,
      animator: any UIEditMenuInteractionAnimating
    ) {
      isEditMenuVisible = true
    }

    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      willDismissMenuFor configuration: UIEditMenuConfiguration,
      animator: any UIEditMenuInteractionAnimating
    ) {
      isEditMenuVisible = false
      editMenuDismissedAt = Date()
    }
  }

  extension UITextInteractionView: UITextInteractionDelegate {
    func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint) -> Bool {
      logger.debug("interactionShouldBegin(at: \(point.logDescription)) -> true")
      return true
    }

    func interactionWillBegin(_ interaction: UITextInteraction) {
      logger.debug("interactionWillBegin")
      finishInitialSelection()
      editMenuInteraction.dismissMenu()
      _ = self.becomeFirstResponder()
    }

    func interactionDidEnd(_ interaction: UITextInteraction) {
      logger.debug("interactionDidEnd")
    }
  }

  extension Logger.Textual.Category {
    fileprivate static let textInteraction = Self(rawValue: "textInteraction")
  }
#endif
