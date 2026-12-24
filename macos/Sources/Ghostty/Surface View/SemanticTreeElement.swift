import AppKit

/// One control in a program's OSC 508 tree. It stays the same object for as
/// long as the program keeps the node, so that assistive technology doesn't
/// lose its place.
class SemanticTreeElement: NSAccessibilityElement {
    private weak var presenter: SemanticTreePresenter?
    var node: Ghostty.SemanticTree.Node
    var parentID: UInt32?

    init(presenter: SemanticTreePresenter, node: Ghostty.SemanticTree.Node) {
        self.presenter = presenter
        self.node = node
        super.init()
    }

    private func accepts(_ name: String) -> Bool {
        presenter?.accepts(name, node) ?? false
    }

    private func perform(_ name: String, _ data: [String: Any] = [:]) -> Bool {
        accepts(name) && presenter?.perform(name, data, on: node) == true
    }

    private var elements: [SemanticTreeElement] {
        presenter?.children(of: node) ?? []
    }

    var hasRows: Bool {
        ["listbox", "tree", "table", "grid"].contains(node.role)
    }

    private var isRoot: Bool {
        presenter?.root === self
    }

    // MARK: Structure

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { node.platformRole.0 }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { node.platformRole.1 }
    override func accessibilityChildren() -> [Any]? { elements }
    override func accessibilityVisibleChildren() -> [Any]? { elements }
    override func accessibilityWindow() -> Any? { presenter?.view?.window }
    override func accessibilityTopLevelUIElement() -> Any? { presenter?.view?.window }
    override func accessibilityFrame() -> NSRect { presenter?.frame(of: node) ?? .zero }

    override func accessibilityRoleDescription() -> String? {
        let (role, subrole) = node.platformRole
        return role.description(with: subrole)
    }

    override func accessibilityParent() -> Any? {
        if isRoot { return presenter?.view }
        return parentID.flatMap { presenter?.element($0) }
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        presenter?.hitTest(point) ?? self
    }

    // MARK: Contents

    override func accessibilityLabel() -> String? {
        guard isRoot, let name = presenter?.snapshot?.tree.name else { return node.platformLabel }
        // Says whose interface this is, so a program can't pass its own
        // controls off as the terminal's.
        guard let label = node.label, label != name else { return name }
        return "\(name), \(label)"
    }

    override func accessibilityValue() -> Any? { node.platformValue }
    override func accessibilityHelp() -> String? { node.help }
    override func accessibilityPlaceholderValue() -> String? { node.placeholder }
    override func isAccessibilityEnabled() -> Bool { !node.disabled }
    override func isAccessibilityRequired() -> Bool { node.required }
    override func accessibilityMinValue() -> Any? { node.min.map(NSNumber.init(value:)) }
    override func accessibilityMaxValue() -> Any? { node.max.map(NSNumber.init(value:)) }

    /// How a number should be read out, such as "3 of 10 files".
    override func accessibilityValueDescription() -> String? {
        node.num == nil ? nil : node.value
    }

    override func isAccessibilityProtectedContent() -> Bool { node.protected }

    // MARK: State

    override func isAccessibilitySelected() -> Bool { node.selected ?? false }

    override func accessibilitySelectedChildren() -> [Any]? {
        if let item = presenter?.activeItem(of: node) { return [item] }
        return elements.filter { $0.node.selected == true }
    }

    /// The list that a search field filters, for example.
    override func accessibilityLinkedUIElements() -> [Any]? {
        node.controls.compactMap { presenter?.element($0) }
    }

    override func isAccessibilityExpanded() -> Bool { node.expanded ?? false }

    override func setAccessibilityExpanded(_ expanded: Bool) {
        guard expanded != node.expanded else { return }
        _ = perform(expanded ? "expand" : "collapse")
    }

    override func isAccessibilityDisclosed() -> Bool { node.expanded ?? false }
    override func setAccessibilityDisclosed(_ disclosed: Bool) { setAccessibilityExpanded(disclosed) }

    /// Programs count from 1 and the platform counts from 0.
    override func accessibilityDisclosureLevel() -> Int { max((node.level ?? 1) - 1, 0) }

    override func isAccessibilityFocused() -> Bool {
        guard let presenter else { return false }
        return presenter.surfaceIsFocused && presenter.focused === self
    }

    /// VoiceOver does this as its cursor moves, which mustn't change anything
    /// in the program. All it means is that the user is in this surface.
    override func setAccessibilityFocused(_ focused: Bool) {
        guard focused, let view = presenter?.view, view.window?.firstResponder !== view else { return }
        view.window?.makeFirstResponder(view)
    }

    // MARK: Tables and lists

    override func accessibilityRows() -> [Any]? {
        guard hasRows else { return nil }
        return rows
    }

    private var rows: [SemanticTreeElement] {
        // Rows may be grouped, and an outline's rows include its branches'.
        elements.flatMap { child -> [SemanticTreeElement] in
            switch child.node.role {
            case "rowgroup", "group": return child.rows
            case "treeitem": return [child] + child.rows
            case "row", "option": return [child]
            default: return []
            }
        }
    }

    override func accessibilityVisibleRows() -> [Any]? { accessibilityRows() }

    override func accessibilitySelectedRows() -> [Any]? {
        hasRows ? rows.filter { $0.node.selected == true } : nil
    }

    override func accessibilityRowCount() -> Int { node.rows ?? (hasRows ? rows.count : 0) }
    override func accessibilityColumnCount() -> Int { node.cols ?? 0 }

    override func accessibilityIndex() -> Int {
        if let row = node.row { return row }
        if let pos = node.pos, pos > 0 { return pos - 1 }
        return (accessibilityParent() as? SemanticTreeElement)?.elements.firstIndex { $0 === self } ?? 0
    }

    override func accessibilityRowIndexRange() -> NSRange { NSRange(location: node.row ?? 0, length: 1) }
    override func accessibilityColumnIndexRange() -> NSRange { NSRange(location: node.col ?? 0, length: 1) }

    // MARK: Text

    private var text: String { node.platformText ?? "" }

    override func accessibilityNumberOfCharacters() -> Int { text.utf16.count }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: text.utf16.count)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        guard let sel = node.sel else { return NSRange(location: text.utf16.count, length: 0) }
        let start = SemanticText.utf16Offset(min(sel.anchor, sel.focus), in: text)
        let end = SemanticText.utf16Offset(max(sel.anchor, sel.focus), in: text)
        return NSRange(location: start, length: end - start)
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        _ = perform("set_selection", [
            "anchor": SemanticText.scalarOffset(range.location, in: text),
            "focus": SemanticText.scalarOffset(NSMaxRange(range), in: text),
        ])
    }

    override func accessibilitySelectedText() -> String? {
        guard node.hasCaret else { return nil }
        return accessibilityString(for: accessibilitySelectedTextRange())
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        SemanticText.line(at: accessibilitySelectedTextRange().location, in: text)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        Range(range, in: text).map { String(text[$0]) }
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        accessibilityString(for: range).map { NSAttributedString(string: $0) }
    }

    override func accessibilityLine(for index: Int) -> Int {
        SemanticText.line(at: index, in: text)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        let lines = SemanticText.lines(text)
        return lines.indices.contains(line) ? lines[line] : NSRange(location: NSNotFound, length: 0)
    }

    /// Programs only say where the whole control is.
    override func accessibilityFrame(for range: NSRange) -> NSRect { accessibilityFrame() }

    override func setAccessibilityValue(_ value: Any?) {
        if let value = value as? String {
            _ = perform("set_value", ["value": value])
        } else if let value = value as? NSNumber {
            _ = perform("set_value", ["num": value.doubleValue])
        }
    }

    // MARK: Actions

    override func accessibilityPerformPress() -> Bool { perform("click") }
    override func accessibilityPerformPick() -> Bool { perform("click") }
    override func accessibilityPerformIncrement() -> Bool { perform("increment") }
    override func accessibilityPerformDecrement() -> Bool { perform("decrement") }
    override func accessibilityPerformShowMenu() -> Bool { perform("show_context_menu") }
    override func accessibilityPerformCancel() -> Bool { perform("dismiss") }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard presenter?.snapshot?.accepts.numeric == true, !node.disabled else { return nil }
        var actions = node.customActions.map { action in
            NSAccessibilityCustomAction(name: action.label) { [weak self] in
                guard let self else { return false }
                return self.presenter?.perform("custom", ["id": Int(action.id)], on: self.node) ?? false
            }
        }
        for (name, label) in [("scroll_up", "Scroll Up"), ("scroll_down", "Scroll Down")] where accepts(name) {
            actions.append(NSAccessibilityCustomAction(name: label) { [weak self] in
                self?.perform(name) ?? false
            })
        }
        return actions.isEmpty ? nil : actions
    }

    /// The old way to ask, which is the one that assistive technology's
    /// questions go through. It says yes to everything otherwise, and VoiceOver
    /// then calls a text that can only be read "edit text".
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        switch attribute {
        case .value: return accepts("set_value")
        case .selectedTextRange: return accepts("set_selection")
        default: return super.accessibilityIsAttributeSettable(attribute)
        }
    }

    /// Only offer what the program would act on.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(accessibilityPerformPress): return accepts("click")
        case #selector(accessibilityPerformPick): return accepts("click") && node.platformRole.0 == .menuItem
        case #selector(accessibilityPerformIncrement): return accepts("increment")
        case #selector(accessibilityPerformDecrement): return accepts("decrement")
        case #selector(accessibilityPerformShowMenu): return accepts("show_context_menu")
        case #selector(accessibilityPerformCancel): return accepts("dismiss")
        case #selector(accessibilityPerformConfirm),
             #selector(accessibilityPerformDelete),
             #selector(accessibilityPerformRaise),
             #selector(accessibilityPerformShowAlternateUI),
             #selector(accessibilityPerformShowDefaultUI):
            return false
        case #selector(setAccessibilityValue(_:)): return accepts("set_value")
        case #selector(setAccessibilitySelectedTextRange(_:)): return accepts("set_selection")
        case #selector(setAccessibilityExpanded(_:)), #selector(setAccessibilityDisclosed(_:)):
            return accepts("expand") || accepts("collapse")
        case #selector(isAccessibilityExpanded), #selector(isAccessibilityDisclosed):
            return node.expanded != nil
        case #selector(isAccessibilitySelected): return node.selected != nil
        case #selector(setAccessibilitySelected(_:)): return false
        case #selector(accessibilityDisclosureLevel): return node.level != nil
        case #selector(accessibilityRows), #selector(accessibilityVisibleRows),
             #selector(accessibilitySelectedRows), #selector(accessibilityRowCount):
            return hasRows
        case #selector(accessibilityColumnCount): return node.cols != nil
        case #selector(accessibilityRowIndexRange), #selector(accessibilityColumnIndexRange):
            return node.platformRole.0 == .cell
        case #selector(accessibilitySelectedTextRange), #selector(accessibilitySelectedText),
             #selector(accessibilityInsertionPointLineNumber), #selector(accessibilityNumberOfCharacters),
             #selector(accessibilityVisibleCharacterRange), #selector(accessibilityString(for:)),
             #selector(accessibilityAttributedString(for:)), #selector(accessibilityLine(for:)),
             #selector(accessibilityRange(forLine:)), #selector(accessibilityFrame(for:)):
            return node.hasCaret && !node.protected
        default: return super.isAccessibilitySelectorAllowed(selector)
        }
    }
}
