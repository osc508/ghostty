import Accessibility
import AppKit

/// One control in a program's OSC 508 tree. It stays the same object for as
/// long as the program keeps the node, so that assistive technology doesn't
/// lose its place.
class SemanticTreeElement: NSAccessibilityElement, AXCustomContentProvider {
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

    var elements: [SemanticTreeElement] {
        presenter?.children(of: node) ?? []
    }

    var hasRows: Bool {
        ["listbox", "tree", "table", "grid"].contains(node.role)
    }

    /// Whether this is a table with rows that have names, so that the user goes from
    /// row to row and not from cell to cell.
    var hasNamedRows: Bool {
        node.isTable && rows.contains { $0.node.role == "row" && !($0.node.label ?? "").isEmpty }
    }

    private var isEditableComboBox: Bool { node.role == "combobox" && node.isTextField }

    private var isRoot: Bool {
        presenter?.root === self
    }

    // MARK: Structure

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? {
        // VoiceOver takes the items of a combo box for completions of what's in
        // it, and cuts off the one that was chosen: "Bl" for "Blueberry". It
        // doesn't if this is a text field while the user is in the list. While
        // they type it has to be a combo box, or VoiceOver misses letters.
        if isEditableComboBox, presenter?.focused?.node.isItem == true { return .textField }
        // In a table, VoiceOver outlines the cell whose column has the number of the
        // focused row, or the whole table. In an outline it's the row, which it
        // still calls a table row.
        if hasNamedRows { return .outline }
        return node.platformRole.0
    }

    override func accessibilitySubrole() -> NSAccessibility.Subrole? { node.platformRole.1 }
    override func accessibilityChildren() -> [Any]? { contents }
    override func accessibilityVisibleChildren() -> [Any]? { contents }

    /// What's inside, with every row of an outline directly in the outline, as in
    /// the platform's own outlines and in a tree that's sent as a flat list.
    /// VoiceOver doesn't say that a row opens or closes if it's inside another row.
    private var contents: [SemanticTreeElement] {
        if isInBranch { return elements.filter { $0.node.role != "treeitem" && !$0.isOnlyBranch } }
        return elements.flatMap { $0.node.role == "treeitem" ? [$0] + $0.branch : [$0] }
    }

    /// The rows inside an outline's row, at any depth. They may be in a group.
    private var branch: [SemanticTreeElement] {
        elements.flatMap { child -> [SemanticTreeElement] in
            if child.node.role == "treeitem" { return [child] + child.branch }
            return child.isGroup ? child.branch : []
        }
    }

    private var isGroup: Bool { ["group", "rowgroup"].contains(node.role) }

    /// A group that's only there to hold an outline's rows has nothing left in it.
    private var isOnlyBranch: Bool {
        isGroup && !elements.isEmpty && elements.allSatisfy { $0.node.role == "treeitem" || $0.isOnlyBranch }
    }

    /// Whether this is an outline's row, or a group in one.
    private var isInBranch: Bool {
        node.role == "treeitem" || isGroup && !isRoot && (sentParent?.isInBranch ?? false)
    }

    /// The parent in the tree that the program sent.
    private var sentParent: SemanticTreeElement? { isRoot ? nil : parentID.flatMap { presenter?.element($0) } }

    /// The outline's rows that this one is inside of, innermost first.
    private var rowsOutside: [SemanticTreeElement] {
        guard node.role == "treeitem" else { return [] }
        return sequence(first: self) { $0.sentParent.flatMap { $0.isInBranch ? $0 : nil } }.dropFirst().filter { $0.node.role == "treeitem" }
    }
    override func accessibilityWindow() -> Any? { presenter?.view?.window }
    override func accessibilityTopLevelUIElement() -> Any? { presenter?.view?.window }
    override func accessibilityFrame() -> NSRect { presenter?.frame(of: node) ?? .zero }

    override func accessibilityRoleDescription() -> String? {
        // The platform only knows a window by this name, and calls this a group.
        if node.isDialog, let name = NSAccessibility.Role.window.description(with: .dialog) { return name }
        if isEditableComboBox { return NSAccessibility.Role.comboBox.description(with: nil) }
        if node.isSettable { return (node.role == "scrollbar" ? NSAccessibility.Role.scrollBar : .splitter).description(with: nil) }
        let (role, subrole) = node.platformRole
        return role.description(with: subrole)
    }

    override func accessibilityParent() -> Any? {
        if isRoot { return presenter?.view }
        return (rowsOutside.last ?? self).sentParent
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        presenter?.hitTest(point) ?? self
    }

    // MARK: Contents

    override func accessibilityLabel() -> String? {
        let names = presenter?.nameFromOthers(of: node)
        guard isRoot, let name = presenter?.snapshot?.tree.name else { return node.withText(names ?? node.ownLabel) }
        // Says whose interface this is, so a program can't pass its own
        // controls off as the terminal's.
        let own = node.label ?? names
        guard let label = node.withText(own == name ? nil : own), label != name else { return name }
        return "\(name), \(label)"
    }

    override func accessibilityValue() -> Any? { node.showsCells ? text : node.platformValue }
    /// VoiceOver reads what's important here right after the name. It reads an
    /// element's help seconds later, or never if the user goes on before that. In
    /// menus it reads neither at once, so there it's in the label.
    var accessibilityCustomContent: [AXCustomContent]! {
        get {
            guard !node.isMenuItem else { return [] }
            let description = node.description ?? presenter?.descriptionFromOthers(of: node)
            return ([presenter?.newHeaders(of: self), SemanticWords.checked(node)] + SemanticWords.problems(of: node) + [node.valueBesideState, description, placeInBranch]).compactMap { $0 }.filter { !$0.isEmpty }.map {
                let content = AXCustomContent(label: "", value: $0)
                content.importance = .high
                return content
            }
        }
        set {}
    }

    /// Browsers say this way which item it is of a list that's only partly there.
    /// Otherwise VoiceOver counts the ones that are.
    private var position: [NSAccessibility.Attribute: Int] {
        guard let pos = node.pos, let size = node.size else { return [:] }
        return [.init(rawValue: "AXARIAPosInSet"): pos, .init(rawValue: "AXARIASetSize"): size]
    }

    /// VoiceOver says which item it is of a list, but not which row of an outline,
    /// not even if it's told with the attributes above.
    private var placeInBranch: String? {
        guard node.role == "treeitem", let (rows, index) = rowsAround else { return nil }
        if let pos = node.pos, let size = node.size { return "\(pos) of \(size)" }
        // The rows next to it, up to the ones that are less deep.
        let before = rows[..<index].reversed().prefix { $0.level >= level }.filter { $0.level == level }.count
        let after = rows[(index + 1)...].prefix { $0.level >= level }.filter { $0.level == level }.count
        return "\(before + 1) of \(before + 1 + after)"
    }

    /// Whether a menu item is checked, the way that ordinary menus and browsers say it.
    private var mark: [NSAccessibility.Attribute: String] {
        node.menuItemMark.map { [.init(rawValue: kAXMenuItemMarkCharAttribute): $0] } ?? [:]
    }

    /// States that AppKit has no methods for, by the names that browsers use. There's
    /// none for `readonly`: a field is read-only if its value can't be set.
    private var states: [NSAccessibility.Attribute: Any] {
        var states: [NSAccessibility.Attribute: Any] = [
            .init(rawValue: "AXInvalid"): node.invalid ? "true" : "false",
            .init(rawValue: "AXElementBusy"): node.busy,
        ]
        if hasRows { states[.init(rawValue: "AXIsMultiSelectable")] = node.multiselectable }
        if let popup = node.hasPopup {
            states[.init(rawValue: "AXHasPopup")] = true
            states[.init(rawValue: "AXPopupValue")] = popup
        }
        return states
    }

    /// Browsers offer this on everything that can be scrolled to. AppKit only knows it by
    /// the old way to list actions, which NSAccessibilityElement doesn't have. An element
    /// that has that loses all its other actions, so it's only for those without any, such
    /// as text. VoiceOver's cursor scrolls to the others too.
    private static let scrollToVisible = NSAccessibility.Action(rawValue: "AXScrollToVisible")

    override func responds(to selector: Selector!) -> Bool {
        switch selector {
        case #selector(accessibilityActionNames), #selector(accessibilityPerformAction(_:)), #selector(accessibilityActionDescription(_:)):
            return accepts("scroll_into_view") && node.actions.allSatisfy { $0 == "scroll_into_view" } && node.customActions.isEmpty
        default: return super.responds(to: selector)
        }
    }

    override func accessibilityActionNames() -> [NSAccessibility.Action] { [Self.scrollToVisible] }
    override func accessibilityActionDescription(_ action: NSAccessibility.Action) -> String? { "scroll to visible" }

    override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
        guard action == Self.scrollToVisible else { return }
        _ = perform("scroll_into_view")
    }

    override func accessibilityAttributeNames() -> [NSAccessibility.Attribute] {
        super.accessibilityAttributeNames() + position.keys + mark.keys + states.keys
    }

    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        position[attribute] ?? mark[attribute] ?? states[attribute] ?? super.accessibilityAttributeValue(attribute)
    }
    /// VoiceOver reads this beside the text, although it's only there to see in an
    /// empty field.
    override func accessibilityPlaceholderValue() -> String? { (node.value ?? "").isEmpty ? node.placeholder : nil }
    override func isAccessibilityEnabled() -> Bool { !node.disabled }
    override func isAccessibilityRequired() -> Bool { node.required }
    override func accessibilityMinValue() -> Any? { node.min.map(NSNumber.init(value:)) }
    override func accessibilityMaxValue() -> Any? { node.max.map(NSNumber.init(value:)) }

    override func accessibilityOrientation() -> NSAccessibilityOrientation { node.platformOrientation }

    /// How a number should be read out, such as "3 of 10 files". Without this,
    /// VoiceOver turns a number with a minimum and a maximum into a percentage:
    /// 7 out of 0 to 23 is "30.4 %". That's right for progress, but whoever sets
    /// a number has to hear the number.
    override func accessibilityValueDescription() -> String? {
        guard let num = node.num else { return nil }
        if let value = node.value { return value }
        guard node.role == "spinbutton" || node.role == "slider" || node.isSettable else { return nil }
        // 7 rather than 7.0, and 0.3 rather than 0.30000000000000004.
        return num.formatted(.number.precision(.significantDigits(1...15)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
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
    override func accessibilityDisclosureLevel() -> Int { max(level - 1, 0) }

    override func isAccessibilityFocused() -> Bool {
        guard let presenter else { return false }
        return presenter.surfaceIsFocused && presenter.focused === self
    }

    /// VoiceOver does this as its cursor moves, which mustn't click anything in the
    /// program or move its focus. All it means is that the user is in this surface, and
    /// that what they're reading should be on the screen.
    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { presenter?.cursorReached(self) }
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

    func contains(_ row: SemanticTreeElement) -> Bool { rows.contains { $0 === row } }

    override func accessibilityVisibleRows() -> [Any]? { accessibilityRows() }

    /// The row's place among the others of its tree. Programs may nest rows, or
    /// list them all and say how deep each one is.
    private var rowsAround: (rows: [SemanticTreeElement], index: Int)? {
        guard node.level != nil || node.role == "treeitem" else { return nil }
        var next = accessibilityParent() as? SemanticTreeElement
        while let element = next, !element.hasRows { next = element.accessibilityParent() as? SemanticTreeElement }
        guard let rows = next?.rows, let index = rows.firstIndex(where: { $0 === self }) else { return nil }
        return (rows, index)
    }

    /// A program that nests its rows doesn't have to say how deep they are.
    private var level: Int { node.level ?? rowsOutside.count + 1 }

    /// Without these, VoiceOver says that an open folder has 0 items.
    override func accessibilityDisclosedRows() -> Any? {
        guard let (rows, index) = rowsAround else { return nil }
        return rows[(index + 1)...].prefix { $0.level > level }.filter { $0.level == level + 1 }
    }

    override func accessibilityDisclosedByRow() -> Any? {
        guard let (rows, index) = rowsAround else { return nil }
        return rows[..<index].last { $0.level < level }
    }

    override func accessibilitySelectedRows() -> [Any]? {
        hasRows ? rows.filter { $0.node.selected == true } : nil
    }

    override func accessibilityRowCount() -> Int { node.rows ?? (hasRows ? rows.count : 0) }
    override func accessibilityColumnCount() -> Int { node.cols ?? 0 }

    override func accessibilityIndex() -> Int {
        if let row = node.row { return row }
        // VoiceOver says this number when a row opens or closes. The position is
        // only among the rows of the same folder.
        if node.role == "treeitem", let index = rowsAround?.index { return index }
        if let pos = node.pos, pos > 0 { return pos - 1 }
        return (accessibilityParent() as? SemanticTreeElement)?.elements.firstIndex { $0 === self } ?? 0
    }

    private var table: SemanticTable? { presenter?.table(around: self) }

    override func accessibilityRowIndexRange() -> NSRange {
        NSRange(location: table?.cell(self)?.row ?? node.row ?? 0, length: 1)
    }

    override func accessibilityColumnIndexRange() -> NSRange {
        NSRange(location: table?.cell(self)?.col ?? node.col ?? 0, length: 1)
    }

    /// Browsers give these to a table and to each of its cells, and VoiceOver
    /// says a cell's when its own cursor gets to another column or row. It doesn't
    /// when the focus does, so then they're in the custom content.
    override func accessibilityColumnHeaderUIElements() -> [Any]? {
        node.isTable ? table?.columnHeaders : table?.columnHeaders(of: self)
    }

    override func accessibilityRowHeaderUIElements() -> [Any]? {
        node.isTable ? table?.rowHeaders : table?.rowHeaders(of: self)
    }

    override func accessibilityCell(forColumn column: Int, row: Int) -> Any? {
        node.isTable ? table?.cell(row: row, col: column) : nil
    }

    // MARK: Text

    /// What's on the screen, if this stands for a part of it.
    private var cells: SemanticCells? { presenter?.cells(of: node) }

    private var text: String { (node.showsCells ? cells?.text : node.platformText) ?? "" }

    override func accessibilityNumberOfCharacters() -> Int { text.utf16.count }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: text.utf16.count)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        if let cells, let caret = cells.caret {
            return NSRange(location: SemanticText.utf16Offset(caret, in: cells.text), length: 0)
        }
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

    /// Programs only say where the whole control is, but the cells of the screen
    /// have their own places.
    override func accessibilityFrame(for range: NSRange) -> NSRect {
        cells.flatMap { presenter?.frame(of: range, in: $0) } ?? accessibilityFrame()
    }

    override func setAccessibilityValue(_ value: Any?) {
        if let value = value as? String {
            _ = perform("set_value", ["value": value])
        } else if let value = value as? NSNumber {
            _ = perform("set_value", ["num": value.doubleValue])
        }
    }

    // MARK: Actions

    /// A press is also how to get into something that can only take the focus,
    /// such as a text field. Browsers do the same. VoiceOver's cursor alone
    /// doesn't move the program's focus.
    private var press: String { !accepts("click") && accepts("focus") ? "focus" : "click" }

    override func accessibilityPerformPress() -> Bool { perform(press) }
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
    /// The user can type in a text field even if the program doesn't let assistive
    /// technology change its text or its caret. As in browsers, both count as
    /// settable then, or VoiceOver says nothing when the caret moves.
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        switch attribute {
        case .value: return accepts("set_value") || node.isEditable
        case .selectedTextRange: return accepts("set_selection") || node.isEditable
        case .focused: return true
        case .expanded, .disclosing: return accepts("expand") || accepts("collapse")
        // NSAccessibilityElement has no such method to call, in spite of its header.
        default: return false
        }
    }

    /// Only offer what the program would act on.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        switch selector {
        // AppKit's own buttons still offer it while they're disabled. Without it, VoiceOver
        // says "no action available" instead of "dimmed". Pressing it does nothing.
        case #selector(accessibilityPerformPress): return accepts(press) || node.disabled && node.isPressable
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
        case #selector(accessibilityOrientation): return node.platformOrientation != .unknown
        case #selector(setAccessibilityValue(_:)): return accepts("set_value")
        case #selector(setAccessibilitySelectedTextRange(_:)): return accepts("set_selection")
        case #selector(setAccessibilityExpanded(_:)), #selector(setAccessibilityDisclosed(_:)):
            return accepts("expand") || accepts("collapse")
        case #selector(isAccessibilityExpanded), #selector(isAccessibilityDisclosed):
            return node.expanded != nil
        case #selector(isAccessibilitySelected): return node.selected != nil
        case #selector(setAccessibilitySelected(_:)): return false
        case #selector(accessibilityDisclosureLevel), #selector(accessibilityDisclosedRows),
             #selector(accessibilityDisclosedByRow):
            return node.level != nil || node.role == "treeitem"
        case #selector(accessibilityRows), #selector(accessibilityVisibleRows),
             #selector(accessibilitySelectedRows), #selector(accessibilityRowCount):
            return hasRows
        case #selector(accessibilityColumnCount): return node.cols != nil
        case #selector(accessibilityRowIndexRange), #selector(accessibilityColumnIndexRange):
            return node.platformRole.0 == .cell
        case #selector(accessibilityColumnHeaderUIElements): return accessibilityColumnHeaderUIElements()?.isEmpty == false
        case #selector(accessibilityRowHeaderUIElements): return accessibilityRowHeaderUIElements()?.isEmpty == false
        case #selector(accessibilityCell(forColumn:row:)): return node.isTable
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
