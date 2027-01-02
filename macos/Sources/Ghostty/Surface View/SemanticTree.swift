import AppKit
import GhosttyKit

extension Ghostty {
    /// The interface of the program in a surface, as it describes it with OSC
    /// 508, and what's needed to present it.
    ///
    /// Sync with: `Surface.SemanticTreeSnapshot` in Surface.zig
    struct SemanticTree: Decodable {
        struct Program: Decodable {
            let name: String
            let root: UInt32
            let focus: UInt32
            let presentation: String
            let region: Region?
            let nodes: [Node]
        }

        /// The program only draws some rows of the screen, around the
        /// cursor, and bounds are relative to them.
        struct Region: Decodable {
            let rows: Int
            /// The row of the region the cursor is on. The last one if nil.
            let cursor: Int?

            /// How many rows above the cursor's the region starts.
            var above: Int { cursor ?? max(rows - 1, 0) }
        }

        /// Which kinds of action the program can be sent.
        struct Accepts: Decodable {
            let numeric: Bool
            let text: Bool
        }

        /// Where the cells are, in pixels from the top left of the surface.
        struct Grid: Decodable {
            let x: Double
            let y: Double
            let cellWidth: Double
            let cellHeight: Double
            let cursorRow: Int
        }

        struct CustomAction: Decodable {
            let id: UInt16
            let label: String
        }

        /// A range in code points. Either end may come first.
        struct Selection: Decodable, Equatable {
            let anchor: Int
            let focus: Int
        }

        enum Checked: Decodable {
            case off, on, mixed

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let value = try? container.decode(Bool.self) {
                    self = value ? .on : .off
                } else {
                    self = .mixed
                }
            }
        }

        struct Node: Decodable {
            let id: UInt32
            let role: String
            let label: String?
            let value: String?
            let description: String?
            let placeholder: String?
            let children: [UInt32]
            let actions: [String]
            let customActions: [CustomAction]
            let selected: Bool?
            let checked: Checked?
            let expanded: Bool?
            let pressed: Bool?
            /// What it opens: a menu, listbox, tree, grid or dialog.
            let hasPopup: String?
            /// Which way it goes, if the program says so: horizontal or vertical.
            let orientation: String?
            let busy: Bool
            let disabled: Bool
            let required: Bool
            let invalid: Bool
            let protected: Bool
            let multiline: Bool
            let multiselectable: Bool
            let readonly: Bool
            let num: Double?
            let min: Double?
            let max: Double?
            let pos: Int?
            let size: Int?
            let level: Int?
            let rows: Int?
            let cols: Int?
            let row: Int?
            let col: Int?
            let live: String?
            let labelledBy: [UInt32]
            let describedBy: [UInt32]
            let controls: [UInt32]
            let active: UInt32?
            let sel: Selection?
            let bounds: [Int]?
        }

        let tree: Program
        let accepts: Accepts
        let grid: Grid

        static func decode(_ data: Data) throws -> SemanticTree {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(SemanticTree.self, from: data)
        }
    }

    /// Something a program asked to have announced.
    struct SemanticAnnouncement: Decodable {
        let text: String
        let assertive: Bool
    }
}

extension Ghostty.SemanticTree.Node {
    enum Live {
        case off, polite, assertive
    }

    var isTextField: Bool {
        role == "textbox" || role == "searchbox" || (role == "combobox" && (value != nil || sel != nil) && !readonly)
    }

    /// Whether it's a field to type in, and nothing else. In a combo box, VoiceOver
    /// says the name of the field instead of the item that the user gets to if its
    /// text can be set. The user types in an embedded terminal too.
    var isEditable: Bool { (isTextField && role != "combobox" || role == "terminal") && !readonly && !disabled }

    var hasSelection: Bool { sel.map { $0.anchor != $0.focus } ?? false }

    /// The line that the caret is on, without its end.
    var caretLine: String {
        let text = platformText ?? ""
        let line = SemanticText.line(at: SemanticText.utf16Offset(sel?.focus ?? 0, in: text), in: text)
        return (text as NSString).substring(with: SemanticText.lines(text)[line]).trimmingCharacters(in: .newlines)
    }

    /// Whether there's text with a caret to follow. Programs that show a text to
    /// read or edit, rather than a field, say where the caret is in it.
    var hasCaret: Bool {
        isTextField || role == "terminal" || (sel != nil && ["document", "code", "log"].contains(role))
    }

    /// Whether its text is what's in its cells on the screen, such as a shell in
    /// a part of the program. Some multiplexers send the text themselves, and they
    /// know better than the screen what belongs to a pane.
    var showsCells: Bool { role == "terminal" && value == nil && !protected }

    var isTable: Bool { role == "table" || role == "grid" }

    var isCell: Bool {
        ["cell", "gridcell", "columnheader", "rowheader"].contains(role)
    }

    var isDialog: Bool {
        role == "dialog" || role == "alertdialog"
    }

    /// Whether users think of it as a part of the interface that they can be in,
    /// so that its name helps when they get there.
    var isPlace: Bool {
        ["region", "group", "listbox", "list", "tree", "table", "grid", "menu", "toolbar", "radiogroup", "figure", "tabpanel"].contains(role)
    }

    var isRow: Bool { platformRole.0 == .row }

    /// Whether it's one of a list, which the focus goes through with the arrow keys.
    var isItem: Bool {
        ["option", "treeitem", "row", "menuitem", "menuitemcheckbox", "menuitemradio"].contains(role)
    }

    var liveness: Live {
        switch (live, role) {
        case ("off", _): return .off
        case ("assertive", _), (nil, "alert"): return .assertive
        case ("polite", _), (nil, "status"): return .polite
        default: return .off
        }
    }

    /// The platform's role and subrole. Those without a constant are the ones
    /// that WebKit and Chromium use, which VoiceOver knows.
    var platformRole: (NSAccessibility.Role, NSAccessibility.Subrole?) {
        // Groups have no caret on this platform.
        if hasCaret, !isTextField { return (.textArea, nil) }
        switch role {
        case "region": return (.group, .init(rawValue: "AXLandmarkRegion"))
        case "heading": return (.init(rawValue: "AXHeading"), nil)
        case "text": return (.staticText, nil)
        case "separator": return (isSettable ? .slider : .splitter, nil)
        case "toolbar": return (.toolbar, nil)
        case "document": return (.group, .init(rawValue: "AXDocument"))
        case "log": return (.group, .init(rawValue: "AXApplicationLog"))
        case "status": return (.group, .init(rawValue: "AXApplicationStatus"))
        case "alert": return (.group, .init(rawValue: "AXApplicationAlert"))
        case "timer": return (.group, .init(rawValue: "AXApplicationTimer"))
        case "note": return (.group, .init(rawValue: "AXDocumentNote"))
        case "code": return (.group, .init(rawValue: "AXCodeStyleGroup"))
        case "image": return (.image, nil)
        case "terminal": return (.textArea, nil)
        case "button":
            if pressed != nil { return (.checkBox, .toggle) }
            return (hasPopup == nil ? .button : .popUpButton, nil)
        case "link": return (.link, nil)
        case "checkbox": return (.checkBox, nil)
        case "switch": return (.checkBox, .switch)
        case "radio": return (.radioButton, nil)
        case "radiogroup": return (.radioGroup, nil)
        case "textbox", "searchbox":
            if protected { return (.textField, .secureTextField) }
            if role == "searchbox" { return (.textField, .searchField) }
            return (multiline ? .textArea : .textField, nil)
        case "combobox": return (isTextField ? .comboBox : .popUpButton, nil)
        case "slider": return (.slider, nil)
        case "spinbutton": return (.incrementor, nil)
        case "progressbar": return (.progressIndicator, nil)
        case "meter": return (.levelIndicator, nil)
        case "scrollbar": return (isSettable ? .slider : .scrollBar, nil)
        case "list", "listbox": return (.list, nil)
        // A static text says its value, which can't be both the name and
        // whether it's checked.
        case "option": return (checked == nil ? .staticText : .checkBox, nil)
        case "menu": return (.menu, nil)
        case "menubar": return (.menuBar, nil)
        case "menuitem", "menuitemcheckbox", "menuitemradio": return (.menuItem, nil)
        case "tablist": return (.tabGroup, nil)
        case "tab": return (.radioButton, .tabButtonSubrole)
        case "tree": return (.outline, nil)
        case "treeitem": return (.row, .outlineRow)
        case "table", "grid": return (.table, nil)
        case "row": return (.row, .tableRow)
        case "cell", "gridcell", "columnheader", "rowheader": return (.cell, nil)
        case "dialog": return (.group, .init(rawValue: "AXApplicationDialog"))
        case "alertdialog": return (.group, .init(rawValue: "AXApplicationAlertDialog"))
        case "tooltip": return (.group, .init(rawValue: "AXUserInterfaceTooltip"))
        default: return (.group, nil)
        }
    }

    /// Whether the platform reads this from its value rather than its label.
    private var readsValue: Bool {
        checked == nil && (role == "text" || role == "option" || liveness != .off)
    }

    var platformLabel: String? { withText(ownLabel) }

    /// The label without the text that may come after it. Only this counts as another
    /// title, because live regions are announced.
    var ownLabel: String? {
        if isMenuItem, let label { return [label, value == label ? nil : value, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") }
        return value == nil && readsValue ? nil : label
    }

    /// A piece of code, a note, a log or a timer. They're groups here, and
    /// VoiceOver reads the name of a group rather than its text.
    var isTextGroup: Bool { ["code", "note", "log", "timer"].contains(role) }

    /// Whether it's a status, an alert or another live region that is a group. VoiceOver's
    /// cursor passes over a group with a value and no name, so these need both.
    private var isLiveGroup: Bool { isLiveElement && platformRole.0 == .group }
    private var isLiveElement: Bool { readsValue && role != "text" && role != "option" }

    /// A name with what a text group or a live region says after it. With a caret, VoiceOver reads
    /// the line that the caret is on.
    func withText(_ name: String?) -> String? {
        guard isTextGroup || isLiveGroup, sel == nil,
              let text = platformText, !text.isEmpty else { return name ?? (isLiveElement ? label : nil) }
        guard let name, !name.isEmpty, name != text else { return text }
        return "\(name), \(text)"
    }

    /// The value as text, for roles that have one.
    var platformText: String? {
        protected ? nil : value ?? (readsValue ? label : nil)
    }

    var platformValue: Any? {
        if let checked {
            switch checked {
            case .off: return NSNumber(value: 0)
            case .on: return NSNumber(value: 1)
            case .mixed: return NSNumber(value: 2)
            }
        }
        if let pressed { return NSNumber(value: pressed ? 1 : 0) }
        // Tabs are radio buttons on this platform, so being selected is
        // their value.
        if role == "tab" { return NSNumber(value: selected == true ? 1 : 0) }
        if role == "heading", let level { return NSNumber(value: level) }
        if let num { return NSNumber(value: num) }
        return platformText ?? (isTextField ? "" : nil)
    }

    var isMenuItem: Bool { platformRole.0 == .menuItem }

    /// Whether it's a splitter or a scroll bar with a number. VoiceOver says neither the
    /// name nor the number of the platform's own splitters, and not the number of
    /// its scroll bars. It does for a slider, which these are but for what they're called.
    var isSettable: Bool { (role == "separator" || role == "scrollbar") && num != nil }

    /// Which way it goes. If the program doesn't say, the shape does for some. Cells are
    /// about twice as tall as they're wide.
    var platformOrientation: NSAccessibilityOrientation {
        if let orientation { return orientation == "vertical" ? .vertical : .horizontal }
        guard ["separator", "scrollbar", "slider"].contains(role), let bounds, bounds.count == 4 else { return .unknown }
        return bounds[3] * 2 > bounds[2] ? .vertical : .horizontal
    }

    /// The value, where the platform's own value is a state or a level and so
    /// can't say it.
    var valueBesideState: String? {
        guard checked != nil || pressed != nil || role == "tab" || (role == "heading" && level != nil) else { return nil }
        return protected || value == label ? nil : value
    }

    /// The character that a menu shows beside an item that can be checked. It's
    /// empty beside one that isn't. VoiceOver doesn't read a menu item's value.
    var menuItemMark: String? {
        guard isMenuItem, let checked else { return nil }
        switch checked {
        case .off: return ""
        case .on: return "✓"
        case .mixed: return "-"
        }
    }

    /// Whether it's a kind of control that's there to be pressed, whatever the program accepts.
    var isPressable: Bool { [.button, .checkBox, .radioButton, .popUpButton, .menuItem, .link].contains(platformRole.0) }

    /// Whether the parts that VoiceOver says by itself when they change are the same.
    func hasSameState(as other: Self) -> Bool {
        checked == other.checked && pressed == other.pressed && expanded == other.expanded && selected == other.selected
    }

    /// The position in words, for announcements.
    var position: String? {
        guard let pos, let size else { return nil }
        return "\(pos) of \(size)"
    }
}

/// Offsets in programs' text count code points, and the platform's count
/// UTF-16 code units.
enum SemanticText {
    static func utf16Offset(_ scalars: Int, in text: String) -> Int {
        text.unicodeScalars.prefix(max(scalars, 0)).reduce(0) { $0 + UTF16.width($1) }
    }

    static func scalarOffset(_ utf16: Int, in text: String) -> Int {
        var left = utf16
        var count = 0
        for scalar in text.unicodeScalars {
            left -= UTF16.width(scalar)
            if left < 0 { break }
            count += 1
        }
        return count
    }

    /// The lines of the text, each with the newline that ends it.
    static func lines(_ text: String) -> [NSRange] {
        let ns = text as NSString
        var lines: [NSRange] = []
        var start = 0
        while true {
            let newline = ns.range(of: "\n", range: NSRange(location: start, length: ns.length - start))
            guard newline.location != NSNotFound else { break }
            lines.append(NSRange(location: start, length: NSMaxRange(newline) - start))
            start = NSMaxRange(newline)
        }
        lines.append(NSRange(location: start, length: ns.length - start))
        return lines
    }

    static func line(at offset: Int, in text: String) -> Int {
        let lines = lines(text)
        return lines.firstIndex { offset < NSMaxRange($0) } ?? lines.count - 1
    }
}

/// How the caret got from one place in a text to another. VoiceOver can only
/// guess that from the offsets, and guesses wrong when it's further than a line.
struct SemanticCaretMove: Equatable {
    /// How many lines down, or up if it's negative.
    var lines = 0
    /// How many characters forward in the same line, or back if it's negative.
    var characters = 0
    /// Whether the program sent another part of a longer text, such as the lines
    /// that are visible now. Nobody edited anything then.
    var isOtherPart = false

    var isMove: Bool { lines != 0 || characters != 0 }

    /// Nil if the text was edited.
    init?(from old: Ghostty.SemanticTree.Node, to new: Ghostty.SemanticTree.Node) {
        guard new.hasCaret, !new.protected, let from = old.sel?.focus, let to = new.sel?.focus else { return nil }
        let before = old.platformText ?? "", after = new.platformText ?? ""
        var shift = 0
        if before != after {
            guard new.multiline || !new.isTextField, let shifted = Self.shift(from: before, to: after) else { return nil }
            shift = shifted
            isOtherPart = true
        }
        let start = SemanticText.utf16Offset(from, in: before), end = SemanticText.utf16Offset(to, in: after)
        let line = SemanticText.line(at: end, in: after)
        lines = line - SemanticText.line(at: start, in: before) - shift
        guard lines == 0 else { return }
        // It's the same line, so count from where it starts, wherever that is now.
        let column = start - SemanticText.lines(before)[line - shift].location
        let whole = SemanticText.lines(after)[line]
        let position = end - whole.location
        let passed = NSRange(location: whole.location + min(column, position), length: abs(position - column))
        guard NSMaxRange(passed) <= NSMaxRange(whole) else { return }
        characters = (after as NSString).substring(with: passed).count * (position < column ? -1 : 1)
    }

    /// How many lines further down the lines of one part are in another, if both
    /// are parts of the same text. A part that only grew or shrank was edited.
    private static func shift(from old: String, to new: String) -> Int? {
        let old = parts(old), new = parts(new)
        func overlap(_ first: [Substring], _ second: [Substring]) -> Int? {
            (1..<max(first.count, 1)).first { skip in
                let common = first.count - skip
                return common < second.count && first[skip...].elementsEqual(second[..<common])
                    && second[..<common].contains { !$0.allSatisfy(\.isWhitespace) }
            }
        }
        if let down = overlap(old, new) { return -down }
        if let up = overlap(new, old) { return up }
        // Far enough away to have no line in common, so there's no telling which
        // way. In a short text, it's more likely that all of it was replaced.
        guard min(old.count, new.count) > 3, Set(old).isDisjoint(with: Set(new)) else { return nil }
        return -old.count
    }

    private static func parts(_ text: String) -> [Substring] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.last == "" ? lines.dropLast() : lines
    }

    /// What WebKit says about a move, in the values of its AXObjectCacheMac.mm.
    var info: [NSAccessibility.NotificationUserInfoKey: Any] {
        let isBack = lines < 0 || characters < 0
        return [
            .init(rawValue: "AXTextStateChangeType"): 2, // the selection moved
            .init(rawValue: "AXTextSelectionDirection"): isBack ? 3 : 4, // previous or next
            .init(rawValue: "AXTextSelectionGranularity"): lines != 0 ? 3 : abs(characters) == 1 ? 1 : 2, // line, character or word
        ]
    }
}

/// What's in the cells of a node that stands for a part of the screen.
///
/// Sync with: `Surface.SemanticTreeText` in Surface.zig
struct SemanticCells: Decodable, Equatable {
    /// One line per row, without the spaces at the end.
    let text: String
    /// How many columns each code point of the text covers, as digits.
    let widths: String
    /// The code point that the cursor is on, or nil if it's elsewhere.
    let caret: Int?
    /// The cell of the screen that the text starts in.
    let col: Int
    let row: Int

    /// The text of the line that the cursor is on.
    var caretLine: String? {
        caret.map {
            let line = SemanticText.lines(text)[SemanticText.line(at: SemanticText.utf16Offset($0, in: text), in: text)]
            return (text as NSString).substring(with: line)
        }
    }

    /// The lines that a program has printed since the text was `old`, or nil if
    /// that's not what happened. It's empty if the cursor only went on to a new
    /// line. What's on the cursor's line is left to the screen reader, since
    /// that's mostly what the user types.
    func output(since old: SemanticCells) -> [String]? {
        guard let caret, let oldCaret = old.caret, text != old.text else { return nil }
        let before = old.text.components(separatedBy: "\n"), after = text.components(separatedBy: "\n")
        let from = old.row(of: oldCaret), to = row(of: caret)
        // Output ends at the cursor. Programs that fill the screen have more below.
        guard before.indices.contains(from), after.indices.contains(to),
              before[(from + 1)...].allSatisfy(\.isBlank), after[(to + 1)...].allSatisfy(\.isBlank) else { return nil }
        // Nothing but the cursor's line is another one, so that's typing.
        guard from != to || before[..<from] != after[..<to] else { return nil }
        let line = before[from]
        for scrolled in 0...from {
            let start = from - scrolled
            guard start < after.count, before[scrolled..<from].elementsEqual(after[..<start]) else { continue }
            let continues = !line.isBlank && after[start].hasPrefix(line)
            guard continues || !before[scrolled..<from].allSatisfy(\.isBlank) else { continue }
            guard start < to else { return nil }
            // A line that was drawn over, such as a percentage, is news.
            return printed(after[(start + (after[start].hasPrefix(line) && !line.isBlank ? 1 : 0))...to], after: line)
        }
        // Nothing is left of what was there. Either a lot was printed or the
        // program draws the same screen again with other numbers.
        if caret == oldCaret || (from == to && column(of: caret) == old.column(of: oldCaret)), isMostly(old) { return nil }
        return printed(after[...to], after: line)
    }

    /// Without blank lines, and without a prompt that's the same as before.
    private func printed(_ lines: ArraySlice<String>, after old: String) -> [String] {
        guard let last = lines.last else { return [] }
        // A typed letter that starts a new line isn't output either.
        let prompt = last.trimmingCharacters(in: .whitespaces)
        let isKnown = prompt.count < 2 || (old.hasPrefix(last) && !last.isBlank)
        return (isKnown ? lines.dropLast() : lines).filter { !$0.isBlank }
    }

    private func isMostly(_ old: SemanticCells) -> Bool {
        var same = 0, all = 0
        for (a, b) in zip(old.text.components(separatedBy: "\n"), text.components(separatedBy: "\n")) {
            for (x, y) in zip(a, b) where x != " " || y != " " {
                all += 1
                if x == y { same += 1 }
            }
        }
        return all > 0 && same * 2 >= all
    }

    private func row(of caret: Int) -> Int {
        text.unicodeScalars.prefix(caret).reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
    }

    private func column(of caret: Int) -> Int {
        text.unicodeScalars.prefix(caret).reversed().prefix { $0 != "\n" }.count
    }

    /// The cells of the screen around a range of the text. There's always at
    /// least one, so that an empty range has a place too.
    func area(of range: NSRange) -> (col: Int, row: Int, cols: Int, rows: Int) {
        var offset = 0, line = 0, next = 0
        // The columns of the last code point that has any. Those after it that
        // have none, such as accents, are in the same cell.
        var cell = 0..<0
        var place: (col: Int, line: Int)?
        var found: (cols: Range<Int>, lines: ClosedRange<Int>)?
        for (scalar, digit) in zip(text.unicodeScalars, widths.utf8) {
            let isNewline = scalar == "\n"
            let width = Int(digit) - 48
            if isNewline { cell = next..<next } else if width > 0 { cell = next..<(next + width) }
            let end = offset + UTF16.width(scalar)
            if end > range.location {
                if place == nil { place = (cell.lowerBound, line) }
                if offset >= NSMaxRange(range) { break }
                if !isNewline {
                    found = found.map {
                        (min($0.cols.lowerBound, cell.lowerBound)..<max($0.cols.upperBound, cell.upperBound), $0.lines.lowerBound...line)
                    } ?? (cell, line...line)
                }
            }
            offset = end
            next = isNewline ? 0 : next + width
            if isNewline {
                line += 1
                cell = 0..<0
            }
        }
        if let found { return (col + found.cols.lowerBound, row + found.lines.lowerBound, found.cols.count, found.lines.count) }
        let at = place ?? (next, line)
        return (col + at.col, row + at.line, 1, 1)
    }
}

private extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}

/// Decides when to say what a program has printed. Programs can print far faster
/// than anyone can listen, so lines are gathered until there's a pause, and only
/// the last of them are said.
struct SemanticOutput {
    /// How long nothing has to come before it's said.
    static let pause: TimeInterval = 0.2
    /// How long to gather if it doesn't stop.
    static let most: TimeInterval = 1
    /// About a screenful.
    static let longest = 1000
    /// How many characters a screen reader says in a second, more or less.
    static let pace = 15.0

    private(set) var lines: [String] = []
    private var since: TimeInterval = 0
    private(set) var addedAt = -TimeInterval.infinity
    private var busyUntil = -TimeInterval.infinity
    /// Changes with everything that's added, so that a timer knows if it's the last one.
    private(set) var version = 0

    mutating func add(_ new: [String], now: TimeInterval) {
        if lines.isEmpty { since = now }
        addedAt = now
        lines += new
        while lines.count > 1, lines.reduce(0, { $0 + $1.count + 1 }) > Self.longest { lines.removeFirst() }
        version += 1
    }

    /// How long to wait for the end. A key stops what's being said.
    func delay(now: TimeInterval, sinceKey: TimeInterval) -> TimeInterval {
        max(Self.pause, now - sinceKey > saidAt ? 0 : busyUntil - now)
    }

    /// Whether it has been long enough, although there's more to come.
    func isDue(now: TimeInterval, sinceKey: TimeInterval) -> Bool {
        !lines.isEmpty && now - since >= Self.most && (now >= busyUntil || now - sinceKey > saidAt)
    }

    private(set) var saidAt = -TimeInterval.infinity

    /// Whether it's still being said, more or less. A key stops it.
    func isBeingSaid(now: TimeInterval, sinceKey: TimeInterval) -> Bool {
        now < busyUntil && now - sinceKey <= saidAt
    }

    mutating func take(now: TimeInterval) -> String {
        let text = String(lines.joined(separator: "\n").suffix(Self.longest))
        if !lines.isEmpty {
            saidAt = now
            busyUntil = now + Double(text.count) / Self.pace
        }
        drop()
        return text
    }

    mutating func drop() {
        lines = []
        version += 1
    }
}

/// Decides when to say that a node the user is at has a new name. Such a node
/// keeps its element, so nothing makes the platform read it again.
struct SemanticRenames {
    /// What a screen reader says about a node, apart from its state.
    struct Text: Equatable {
        let role: String
        let name: String
        let value: String?
        let description: String?
        /// The description and position.
        let help: String?

        /// The name, and what else is new along with it.
        func news(since old: Text) -> String {
            [name, value == old.value ? nil : value, help == old.help ? nil : help]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    /// Lets VoiceOver begin on a focused element first, as with dialogs, and
    /// lets an update that comes in parts arrive.
    static let delay: TimeInterval = 0.15
    /// The least time between two, after a key press and without one. Names that
    /// change by themselves, such as a percentage, would never stop talking.
    static let gapAfterKey: TimeInterval = 0.5
    static let gap: TimeInterval = 5
    /// How long typing has to stop before a suggestion is said, or the echo of
    /// the next letter cuts it off.
    static let pause: TimeInterval = 0.25
    /// Roughly how long a character takes to say. Nothing tells when VoiceOver
    /// is done.
    static let timePerCharacter: TimeInterval = 0.05

    private var known: [UInt32: Text] = [:]
    private var saidAt = -TimeInterval.infinity
    /// When the next one is said.
    private(set) var due: TimeInterval?
    /// The suggestion that was said last, and when VoiceOver may be done with it.
    private var suggestion: (name: String, until: TimeInterval)?

    /// Takes the nodes the user is at now, and returns how long to wait before
    /// calling `say`, if there's something new to wait for.
    mutating func update(_ nodes: [UInt32: Text], now: TimeInterval, keyAt: TimeInterval, waitsForPause: Bool = false) -> TimeInterval? {
        // The user went elsewhere, so what was said before is over.
        if known.keys.allSatisfy({ nodes[$0] == nil }) { saidAt = -.infinity }
        // The platform reads a node when the user gets to it.
        known = nodes.reduce(into: [:]) { result, node in
            let old = known[node.key]
            result[node.key] = old?.role == node.value.role ? old : node.value
        }
        guard nodes.contains(where: { known[$0.key]?.name != $0.value.name }) else { return nil }
        let next = max(now + Self.delay, saidAt + (keyAt <= saidAt ? Self.gap : waitsForPause ? 0 : Self.gapAfterKey))
        // A key press can bring it forward, and then the later call does nothing.
        if let due, due <= next { return nil }
        due = next
        return next - now
    }

    /// The user typed, and another item is current. It's said like the same item
    /// with a new name, as long as anything about it is new.
    mutating func replace(_ old: UInt32?, with id: UInt32, saying text: Text) {
        let before = old.flatMap { known[$0] }
        let isSame = before?.name == text.name && before?.value == text.value && before?.description == text.description
        known[id] = isSame ? text : Text(role: text.role, name: "", value: nil, description: nil, help: nil)
    }

    /// Say a suggestion again if it was still being said when the user typed.
    mutating func typed(_ id: UInt32, _ text: Text, now: TimeInterval) -> Bool {
        guard let suggestion, suggestion.name == text.name, now < suggestion.until else { return false }
        known[id] = Text(role: text.role, name: "", value: nil, description: nil, help: nil)
        return true
    }

    /// A suggestion is being said now.
    mutating func saying(_ id: UInt32, _ text: Text, now: TimeInterval) {
        known[id] = text
        let length = [text.name, text.value, text.help].compactMap { $0?.count }.reduce(0, +)
        suggestion = (text.name, now + Double(length) * Self.timePerCharacter)
    }

    /// Don't say a suggestion after all, unless the user types on.
    mutating func cancel(_ id: UInt32, _ text: Text) {
        known[id] = text
        suggestion = (text.name, .infinity)
    }

    /// Whether what's waiting is a node with something new to say, and its turn
    /// has come.
    func isDue(_ id: UInt32, _ text: Text, now: TimeInterval) -> Bool {
        guard let due, now >= due - 0.01 else { return false }
        return known[id].map { $0.role == text.role && $0.name != text.name } ?? false
    }

    /// Whether a new name waits for its time.
    var isWaiting: Bool { due != nil }

    mutating func postpone(until time: TimeInterval) {
        due = time
    }

    /// What to say, given what the nodes say by now.
    mutating func say(_ nodes: [UInt32: Text], now: TimeInterval) -> [String] {
        // Timers may be a little early.
        guard let due, now >= due - 0.01 else { return [] }
        self.due = nil
        var said: [String] = []
        for (id, text) in nodes.sorted(by: { $0.key < $1.key }) {
            guard let old = known[id], old.role == text.role, old.name != text.name else { continue }
            known[id] = text
            let news = text.news(since: old)
            if !news.isEmpty { said.append(news) }
        }
        if !said.isEmpty { saidAt = now }
        return said
    }
}

/// Where the cells of a table are, and which headers belong to them.
///
/// Programs say where a cell is with `row` and `col`, which count from 0. Where
/// they don't, a cell comes after the one before it. A column header heads every
/// cell in its column, and a row header every cell in its row. The protocol has
/// no cells that span several rows or columns.
struct SemanticTable {
    struct Cell {
        let element: SemanticTreeElement
        let row: Int
        let col: Int

        var isColumnHeader: Bool { element.node.role == "columnheader" }
        var isRowHeader: Bool { element.node.role == "rowheader" }
    }

    private(set) var cells: [Cell] = []
    private var nextRow = 0

    let id: UInt32

    init(_ table: SemanticTreeElement) {
        id = table.node.id
        addRows(in: table)
    }

    var columnHeaders: [SemanticTreeElement] { cells.filter(\.isColumnHeader).map(\.element) }
    var rowHeaders: [SemanticTreeElement] { cells.filter(\.isRowHeader).map(\.element) }

    func cell(_ element: SemanticTreeElement) -> Cell? {
        cells.first { $0.element === element }
    }

    func cell(row: Int, col: Int) -> SemanticTreeElement? {
        cells.first { $0.row == row && $0.col == col }?.element
    }

    func columnHeaders(at col: Int) -> [SemanticTreeElement] {
        cells.filter { $0.isColumnHeader && $0.col == col }.map(\.element)
    }

    func rowHeaders(at row: Int) -> [SemanticTreeElement] {
        cells.filter { $0.isRowHeader && $0.row == row }.map(\.element)
    }

    /// A header isn't its own, so column headers have no column headers.
    func columnHeaders(of element: SemanticTreeElement) -> [SemanticTreeElement] {
        guard let cell = cell(element), !cell.isColumnHeader else { return [] }
        return columnHeaders(at: cell.col)
    }

    func rowHeaders(of element: SemanticTreeElement) -> [SemanticTreeElement] {
        guard let cell = cell(element), !cell.isRowHeader else { return [] }
        return rowHeaders(at: cell.row)
    }

    /// Rows may be grouped. What's inside a cell, such as another table, isn't
    /// part of this one.
    private mutating func addRows(in element: SemanticTreeElement) {
        for child in element.elements {
            switch child.node.role {
            case "row": addRow(child)
            case "rowgroup", "group", "generic": addRows(in: child)
            default: break
            }
        }
    }

    private mutating func addRow(_ element: SemanticTreeElement) {
        let found = Self.cells(in: element)
        let row = element.node.row ?? found.lazy.compactMap(\.node.row).first ?? nextRow
        nextRow = row + 1
        var nextCol = 0
        for cell in found {
            let col = cell.node.col ?? nextCol
            nextCol = col + 1
            cells.append(Cell(element: cell, row: cell.node.row ?? row, col: col))
        }
    }

    private static func cells(in element: SemanticTreeElement) -> [SemanticTreeElement] {
        element.elements.flatMap { child -> [SemanticTreeElement] in
            if child.node.isCell { return [child] }
            return ["group", "generic"].contains(child.node.role) ? cells(in: child) : []
        }
    }
}

/// Presents a program's OSC 508 tree to assistive technology, in place of or
/// beside the text of the surface it runs in.
class SemanticTreePresenter {
    /// Where trees come from and actions go to.
    struct Source {
        var tree: () -> Data?
        /// The text in the cells of a node.
        var cells: (UInt32) -> Data?
        /// Which part of the text the user has scrolled to.
        var scrollbar: () -> Ghostty.Action.Scrollbar?
        var announcements: () -> Data?
        var setWanted: (Bool) -> Void
        var perform: (UInt32, Data) -> Bool
        /// Whether what the user types goes to the surface.
        var isFocused: () -> Bool
    }

    private(set) weak var view: NSView?
    private let source: Source
    private(set) var snapshot: Ghostty.SemanticTree?
    private var elements: [UInt32: SemanticTreeElement] = [:]
    /// The element that VoiceOver's cursor got to last, and whether the program was
    /// asked to show it.
    private weak var reached: SemanticTreeElement?
    private var scrolledToReached = false
    private var reachedAt = -TimeInterval.infinity
    /// What `placesOutOfView` found in this tree.
    private var knownPlacesOutOfView: [UInt32: PlaceOutOfView]?
    /// Those that something asked about since the last update.
    private var tables: [UInt32: SemanticTable] = [:]
    /// The cell that has the focus, or had it last.
    private var cellPlace: CellPlace?
    /// What to say about it besides what's in it.
    private var newHeaders: (id: UInt32, text: String)?
    private var headerMoves = 0
    /// The nodes that are shown: all that the root leads to.
    private var shown: Set<UInt32> = []
    /// What was read from the screen, and when.
    private var cells: [UInt32: (cells: SemanticCells?, at: TimeInterval)] = [:]
    /// What the platform was told about last.
    private var toldCells: [UInt32: (element: SemanticTreeElement, cells: SemanticCells)] = [:]
    private var checkingCells = false
    /// What was printed in the focused node and hasn't been said.
    private var output = SemanticOutput()
    private weak var outputElement: SemanticTreeElement?
    /// Whether the platform still has to be told that the cursor went on to a new line.
    private var isHeld = false
    /// What the program itself had announced lately.
    private var announced: [(text: String, at: TimeInterval)] = []
    private var refreshing = false
    private var queried = false
    private var voiceOverObserver: NSKeyValueObservation?

    /// Where notifications go. Tests replace it.
    var post: (Any, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]?) -> Void = {
        NSAccessibility.post(element: $0, notification: $1, userInfo: $2)
    }

    /// Runs something after some seconds. Tests replace it, and the clocks.
    var later: (TimeInterval, @escaping () -> Void) -> Void = {
        DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
    }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// How long ago a key was pressed. VoiceOver's own keys count too.
    var sinceKey: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }

    private var renames = SemanticRenames()
    /// When something was last announced, or VoiceOver was given something to
    /// say about the state of the focused element.
    private var spokeAt = -TimeInterval.infinity
    /// When the text of the field that has the focus last changed.
    private var typedAt = -TimeInterval.infinity
    /// The item that the latest update made current because of what was typed.
    private weak var suggestion: SemanticTreeElement?
    /// Whether the current suggestion waits for the user to stop typing, and
    /// when it last became another one.
    private var waitsForPause = false
    private var suggestedAt = -TimeInterval.infinity
    /// What the last item that had the focus says.
    private var lastItem: String?
    /// How often the focus has moved, and what live regions said as it did, until
    /// VoiceOver has begun on the focused element.
    private var focusMoves = 0
    private var held: [UInt32: String] = [:]
    /// What else waits to be said: what the focused control did, the message
    /// about what's wrong with it, and what the program asked for.
    private var opening: [String] = []
    private var problem: String?
    /// What the focused control says now that VoiceOver doesn't say by itself. Only
    /// the latest counts, such as the last of the lines that a held key scrolls by.
    private var answer: String?
    /// When the focus last moved.
    private var arrivedAt = -TimeInterval.infinity
    private var requests: [Ghostty.SemanticAnnouncement] = []
    /// How often it was decided when to say them. Only the latest counts.
    private var plans = 0
    /// Whether they go along with the suggestion that waits for a pause.
    private var joinsSuggestion = false
    /// VoiceOver is about to say something, which an announcement would cut off,
    /// or which would cut off the announcement. After a focus move that goes for
    /// alerts too.
    private var quiet = (until: -TimeInterval.infinity, holdsAlerts: false)
    /// The field with the focus as VoiceOver was last told about it, if the caret
    /// has moved on since.
    private var toldCaret: (element: SemanticTreeElement, node: Ghostty.SemanticTree.Node)?
    private var caretMovedAt = -TimeInterval.infinity
    /// How often the caret has moved or the text has changed. Only the latest counts.
    private var caretMoves = 0
    private var lastKey = Key.other
    private enum Key { case moves, edits, other }
    /// When live regions were announced in the last second.
    private var liveAt: [TimeInterval] = []

    init(view: NSView, source: Source) {
        self.view = view
        self.source = source
    }

    /// Ask for trees for as long as VoiceOver is on.
    func start() {
        voiceOverObserver = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.initial]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateWanted() }
        }
    }

    /// Something other than VoiceOver may want trees too, and the only sign of
    /// it is that it asks what's in the surface. Nothing says when it's done.
    func noteQuery() {
        guard !queried else { return }
        queried = true
        updateWanted()
    }

    private func updateWanted() {
        source.setWanted(queried || NSWorkspace.shared.isVoiceOverEnabled)
    }

    // MARK: Contents

    var root: SemanticTreeElement? {
        snapshot.flatMap { elements[$0.tree.root] }
    }

    /// Whether the tree stands in for the surface's text.
    var replacesText: Bool {
        snapshot.map { $0.tree.presentation != "supplement" } ?? false
    }

    /// The node the user is at.
    var focused: SemanticTreeElement? {
        guard let snapshot, let element = elements[snapshot.tree.focus] else { return nil }
        // A list that keeps the focus itself says which item is current. With
        // a text field it's the field that the user is typing in.
        if !element.node.isTextField, let active = element.node.active, shown.contains(active), let item = elements[active] {
            return item
        }
        return element
    }

    func element(_ id: UInt32) -> SemanticTreeElement? {
        elements[id]
    }

    /// The item that's current while the user types in a text field, such as
    /// the selected result of a search.
    func activeItem(of node: Ghostty.SemanticTree.Node) -> SemanticTreeElement? {
        guard node.isTextField, let active = node.active, shown.contains(active) else { return nil }
        return elements[active]
    }

    func children(of node: Ghostty.SemanticTree.Node) -> [SemanticTreeElement] {
        node.children.compactMap { elements[$0] }
    }

    /// The table that an element is, or is a cell of.
    func table(around element: SemanticTreeElement) -> SemanticTable? {
        var next = element
        if element.node.isCell {
            repeat {
                guard next !== root, let parent = next.parentID.flatMap({ elements[$0] }), !parent.node.isCell else { return nil }
                next = parent
            } while !next.node.isTable
        }
        guard next.node.isTable, elements[next.node.id] === next else { return nil }
        if let table = tables[next.node.id] { return table }
        let table = SemanticTable(next)
        tables[next.node.id] = table
        return table
    }

    /// The dialogs that an element is in, innermost first.
    private func dialogs(around element: SemanticTreeElement?) -> [SemanticTreeElement] {
        var found: [SemanticTreeElement] = []
        var next = element
        while let element = next {
            if element.node.isDialog { found.append(element) }
            next = element.node.id == snapshot?.tree.root ? nil : element.parentID.flatMap { elements[$0] }
        }
        return found
    }

    /// The innermost named part of the interface that an element is in, such as a
    /// panel or a list. The whole interface doesn't count.
    private func place(around element: SemanticTreeElement?) -> SemanticTreeElement? {
        var next = element
        while let element = next, element.node.id != snapshot?.tree.root {
            next = element.parentID.flatMap { elements[$0] }
            if let next, next.node.id != snapshot?.tree.root, next.node.isPlace, !name(of: next.node).isEmpty { return next }
        }
        return nil
    }

    /// How much a name or description made from other nodes can say, in
    /// characters, and how many nodes it's made from.
    static let relatedTextLimit = 4096
    static let relatedNodeLimit = 1000

    /// What the nodes that another one refers to say, with everything in them.
    /// Every node of a tree can refer to one that holds the whole tree, so this
    /// stops at a limit instead of reading all of it for each.
    private func texts(_ ids: [UInt32]) -> String {
        var text = ""
        var left = Self.relatedNodeLimit
        var todo = Array(ids.compactMap { elements[$0]?.node }.prefix(left).reversed())
        while let node = todo.popLast(), left > 0, text.utf8.count < Self.relatedTextLimit {
            left -= 1
            for part in [node.label, node.protected ? nil : node.value] {
                guard let part, !part.isEmpty else { continue }
                if !text.isEmpty { text += ", " }
                text += part.prefix(max(0, Self.relatedTextLimit - text.utf8.count))
            }
            todo += children(of: node).prefix(left).map(\.node).reversed()
        }
        return text
    }

    private func name(of node: Ghostty.SemanticTree.Node) -> String {
        node.label ?? texts(node.labelledBy)
    }

    /// The text of the nodes that label one that has no label of its own, such as
    /// a check box that's also the label of the field after it.
    func nameFromOthers(of node: Ghostty.SemanticTree.Node) -> String? {
        guard node.label == nil, !node.labelledBy.isEmpty else { return nil }
        let text = texts(node.labelledBy)
        return text.isEmpty ? nil : text
    }

    /// The text of the nodes that describe one that has no description of its own.
    func descriptionFromOthers(of node: Ghostty.SemanticTree.Node) -> String? {
        node.description == nil && !node.describedBy.isEmpty ? texts(node.describedBy) : nil
    }

    private func description(of node: Ghostty.SemanticTree.Node) -> String? {
        node.description ?? descriptionFromOthers(of: node)
    }

    /// The description and position, for announcements.
    private func help(of node: Ghostty.SemanticTree.Node) -> String? {
        let parts = [description(of: node), node.position].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// What to say about a dialog when the focus moves into it. Browsers have
    /// VoiceOver say the same, in the same order.
    private func introduction(of dialog: Ghostty.SemanticTree.Node) -> String {
        var parts = [name(of: dialog)]
        if dialog.role == "alertdialog" { parts.append(dialog.description ?? texts(dialog.describedBy)) }
        parts.append(NSAccessibility.Role.window.description(with: .dialog) ?? "dialog")
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var surfaceIsFocused: Bool { source.isFocused() }

    /// The part of the screen a node covers.
    func frame(of node: Ghostty.SemanticTree.Node) -> NSRect {
        guard let view, let window = view.window else { return .zero }
        let rect = localFrame(of: node)
        return window.convertToScreen(view.convert(rect, to: nil))
    }

    /// The part of the screen that a range of the text of some cells covers.
    func frame(of range: NSRange, in cells: SemanticCells) -> NSRect? {
        guard let view, let window = view.window, let grid = snapshot?.grid else { return nil }
        let area = cells.area(of: range)
        let rect = localFrame(col: area.col, row: area.row, cols: area.cols, rows: area.rows, grid: grid, in: view)
        return window.convertToScreen(view.convert(rect, to: nil))
    }

    /// Where some cells of the program's screen are. While the user is scrolled
    /// back, that's further down, and what's out of view then is nowhere.
    private func localFrame(col: Int, row: Int, cols: Int, rows: Int, grid: Ghostty.SemanticTree.Grid, in view: NSView) -> NSRect {
        var row = row, rows = rows
        if let scrollbar = source.scrollbar(), scrollbar.rowsBack > 0 {
            let top = max(0, row + scrollbar.rowsBack)
            let bottom = min(Int(scrollbar.len), row + rows + scrollbar.rowsBack)
            guard top < bottom else { return .zero }
            (row, rows) = (top, bottom - top)
        }
        let size = view.convertFromBacking(NSSize(
            width: Double(cols) * grid.cellWidth,
            height: Double(rows) * grid.cellHeight))
        let origin = view.convertFromBacking(NSSize(
            width: grid.x + Double(col) * grid.cellWidth,
            height: grid.y + Double(row) * grid.cellHeight))
        let y = view.isFlipped ? origin.height : view.bounds.height - origin.height - size.height
        return NSRect(x: origin.width, y: y, width: size.width, height: size.height)
            .intersection(view.bounds)
    }

    private func localFrame(of node: Ghostty.SemanticTree.Node) -> NSRect {
        guard let view, let snapshot else { return .zero }
        if let bounds = node.bounds, bounds.count == 4 {
            let grid = snapshot.grid
            let top = snapshot.tree.region.map { grid.cursorRow - $0.above } ?? 0
            return localFrame(col: bounds[0], row: bounds[1] + top, cols: bounds[2], rows: bounds[3], grid: grid, in: view)
        }
        if let place = placesOutOfView[node.id] {
            // VoiceOver draws its outline as soon as its cursor gets there, before the program
            // has scrolled, so this is already where the program is about to put it.
            let isComing = scrolledToReached && reached?.node.id == node.id && now() - reachedAt < 1
            return frameOutOfView(place, atEdge: isComing, grid: snapshot.grid, in: view)
        }
        let placed = children(of: node).filter { $0.node.bounds != nil }
        guard !placed.isEmpty else {
            // A group that's out of view as a whole is where its contents are.
            let places = children(of: node).compactMap { placesOutOfView[$0.node.id] }
            if let first = places.first {
                return places.dropFirst().reduce(frameOutOfView(first, grid: snapshot.grid, in: view)) {
                    $0.union(frameOutOfView($1, grid: snapshot.grid, in: view))
                }
            }
            return boundsAround(node).map { localFrame(of: $0) } ?? view.bounds
        }
        // Those that are out of view aren't in the corner.
        let frames = placed.map { localFrame(of: $0.node) }.filter { !$0.isEmpty }
        return frames.dropFirst().reduce(frames.first ?? .zero) { $0.union($1) }
    }

    private struct PlaceOutOfView {
        let col: Int, row: Int, cols: Int
        /// The row at the edge of the view that it comes in at.
        let edge: Int
    }

    /// Where the parts are that a program can scroll to but that aren't on the screen, as
    /// it can't say that itself. Each gets a row of its own above or below the view, in
    /// the order of the tree, as if the view went on. VoiceOver goes up and down by where
    /// things are, and if all of them were in the same place, nothing would be above the
    /// first one on the screen.
    private var placesOutOfView: [UInt32: PlaceOutOfView] {
        if let places = knownPlacesOutOfView { return places }
        var places: [UInt32: PlaceOutOfView] = [:]
        var leaves: [Ghostty.SemanticTree.Node] = [], seen: Set<UInt32> = []
        func visit(_ node: Ghostty.SemanticTree.Node, in area: [Int]?) {
            guard seen.insert(node.id).inserted else { return }
            let area = node.bounds ?? area
            let start = leaves.count
            guard !node.children.isEmpty else { return leaves.append(node) }
            children(of: node).forEach { visit($0.node, in: area) }
            guard let area, area.count == 4 else { return }
            // The next one on the screen for each, or the last one before it.
            var next: Int?
            for index in (start..<leaves.count).reversed() {
                if leaves[index].bounds?.count == 4 { next = index; continue }
                guard let on = next, needsPlace(leaves[index]) else { continue }
                let bounds = leaves[on].bounds ?? area
                places[leaves[index].id] = .init(col: bounds[0], row: area[1] - (on - index), cols: bounds[2], edge: area[1])
            }
            var last: Int?
            for index in start..<leaves.count {
                if leaves[index].bounds?.count == 4 { last = index; continue }
                guard let on = last, needsPlace(leaves[index]) else { continue }
                let bounds = leaves[on].bounds ?? area
                places[leaves[index].id] = .init(col: bounds[0], row: area[1] + area[3] - 1 + (index - on), cols: bounds[2],
                                                edge: area[1] + area[3] - 1)
            }
        }
        func needsPlace(_ node: Ghostty.SemanticTree.Node) -> Bool {
            node.bounds == nil && places[node.id] == nil && accepts("scroll_into_view", node)
        }
        if let root { visit(root.node, in: nil) }
        knownPlacesOutOfView = places
        return places
    }

    /// This isn't cut off at the edge of the surface, where it would be empty.
    private func frameOutOfView(_ place: PlaceOutOfView, atEdge: Bool = false, grid: Ghostty.SemanticTree.Grid, in view: NSView) -> NSRect {
        let top = snapshot?.tree.region.map { grid.cursorRow - $0.above } ?? 0
        // A size loses its minus sign when it's converted, so rows above the surface are
        // counted after that.
        let cell = view.convertFromBacking(NSSize(width: grid.cellWidth, height: grid.cellHeight))
        let start = view.convertFromBacking(NSSize(width: grid.x, height: grid.y))
        let size = NSSize(width: Double(place.cols) * cell.width, height: cell.height)
        let origin = NSPoint(x: start.width + Double(place.col) * cell.width, y: start.height + Double((atEdge ? place.edge : place.row) + top) * cell.height)
        let y = view.isFlipped ? origin.y : view.bounds.height - origin.y - size.height
        return NSRect(x: origin.x, y: y, width: size.width, height: size.height)
    }

    /// The nearest node around this one that says where it is. A table's row often
    /// does when its cells don't, and an outline around the row says more than one
    /// around the whole terminal.
    private func boundsAround(_ node: Ghostty.SemanticTree.Node) -> Ghostty.SemanticTree.Node? {
        var next = elements[node.id]
        while let element = next, element.node.id != snapshot?.tree.root {
            next = element.parentID.flatMap { elements[$0] }
            if let next, next.node.bounds != nil { return next.node }
        }
        return nil
    }

    /// The smallest node at a point on the screen.
    func hitTest(_ point: NSPoint) -> SemanticTreeElement? {
        guard var element = root else { return nil }
        while let child = children(of: element.node).last(where: {
            $0.node.bounds != nil && frame(of: $0.node).contains(point)
        }) {
            element = child
        }
        return element
    }

    // MARK: Cells

    /// How long to use what was read, unless something says that it changed.
    /// Nothing does while the window is covered. Screen readers ask for many
    /// things at once, and each would read the screen again.
    static let cellsLast: TimeInterval = 0.5
    /// Programs can draw far more often than anyone can listen.
    static let cellsPause: TimeInterval = 0.05

    /// What's in the cells of a node that stands for a part of the screen.
    func cells(of node: Ghostty.SemanticTree.Node) -> SemanticCells? {
        guard node.showsCells else { return nil }
        let time = now()
        if let read = cells[node.id], time - read.at < Self.cellsLast { return read.cells }
        let read = source.cells(node.id).flatMap { try? JSONDecoder().decode(SemanticCells.self, from: $0) }
        cells[node.id] = (read, time)
        return read
    }

    /// The screen or the cursor may have changed.
    func cellsChanged() {
        guard !checkingCells, shown.contains(where: { elements[$0]?.node.showsCells == true }) else { return }
        checkingCells = true
        later(Self.cellsPause) { [weak self] in
            self?.checkingCells = false
            self?.notifyCells()
        }
    }

    /// Tell the platform what's new in the cells since the last time.
    private func notifyCells() {
        cells = [:]
        let told = toldCells
        toldCells = [:]
        // Someone who arrives here hears all of the text anyway.
        let arrived = focused !== outputElement
        if arrived {
            output.drop()
            isHeld = false
        }
        outputElement = focused
        for id in shown {
            guard let element = elements[id], let new = cells(of: element.node) else { continue }
            toldCells[id] = (element, new)
            guard let old = told[id], old.element === element else { continue }
            // A program can also scroll its text under a cursor that stays where it
            // is, which is a move to another line for whoever is listening.
            let moved = new.caret != nil && (new.caret != old.cells.caret || new.caretLine != old.cells.caretLine)
            let printed = element === focused && !arrived && surfaceIsFocused ? new.output(since: old.cells) : nil
            // VoiceOver reads what's between the old place of the cursor and the
            // new one. After lines have scrolled, that's a piece of some other line.
            // So it's told together with the announcement, which cuts that off.
            if let printed {
                isHeld = true
                gather(printed)
                continue
            }
            guard moved || new.text != old.cells.text else { continue }
            // The prompt often comes while the last line is being said, and going
            // there would cut that off.
            if element === focused, surfaceIsFocused, output.isBeingSaid(now: now(), sinceKey: sinceKey()) {
                if !isHeld {
                    isHeld = true
                    gather([])
                }
                continue
            }
            if element === focused, isHeld {
                // The prompt can come a moment after the lines before it.
                if !output.lines.isEmpty, now() - sinceKey() < output.addedAt { continue }
                // Someone types already, and VoiceOver would read the piece instead.
                isHeld = false
                post(element, .valueChanged, nil)
                post(element, .selectedTextChanged, nil)
                let before = old.cells.caretLine ?? "", line = new.caretLine ?? ""
                let typed = line.hasPrefix(before) ? line.dropFirst(before.count).trimmingCharacters(in: .whitespaces) : ""
                if !typed.isEmpty { say(typed) }
                continue
            }
            // VoiceOver says nothing about a move without the first of these, even if
            // the text is the same.
            post(element, .valueChanged, nil)
            if moved { post(element, .selectedTextChanged, nil) }
        }
    }

    /// VoiceOver only says by itself what's printed in Terminal.app. Anywhere else
    /// it goes to the new place of the cursor, which is after the output.
    private func gather(_ lines: [String]) {
        output.add(lines, now: now())
        if output.isDue(now: now(), sinceKey: sinceKey()) { return sayOutput() }
        later(output.delay(now: now(), sinceKey: sinceKey())) { [weak self, version = output.version] in
            guard let self, output.version == version else { return }
            sayOutput()
        }
    }

    private func sayOutput() {
        guard let element = outputElement, element === focused else { return output.drop() }
        // This would cut off what was announced just before, or be lost to it.
        guard quiet.until <= now() else {
            return later(quiet.until - now()) { [weak self, version = output.version] in
                guard let self, output.version == version else { return }
                sayOutput()
            }
        }
        // What comes after a key takes over from the echo. The rest waits its turn.
        let first = now() - sinceKey() > output.saidAt
        var text = output.take(now: now())
        // Nothing was printed but another prompt, so the program before it is done.
        // If there isn't one, the program is running and the user may type. VoiceOver
        // has to know where the cursor is by then, or it reads the piece instead of
        // the first letter. A space is what it says for an empty line.
        if text.isEmpty, isHeld {
            text = cells(of: element.node)?.caretLine?.trimmingCharacters(in: .whitespaces) ?? ""
            if text.isEmpty { text = " " }
        }
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
        let isAnnounced = announced.contains { now() - $0.at < 2 && words($0.text) == words(text) }
            || requests.contains { words($0.text) == words(text) }
        guard !text.isEmpty, !isAnnounced else { return }
        let wasHeld = isHeld
        if isHeld {
            isHeld = false
            post(element, .valueChanged, nil)
            post(element, .selectedTextChanged, nil)
        }
        say(text, assertive: first || wasHeld)
    }

    /// The same command can print the same again, so this isn't remembered as
    /// something that the program announced.
    private func say(_ text: String, assertive: Bool = true) {
        announce(text, assertive: assertive)
        announced.removeLast()
    }

    // MARK: Actions

    func accepts(_ name: String, _ node: Ghostty.SemanticTree.Node) -> Bool {
        guard let accepts = snapshot?.accepts, !node.disabled else { return false }
        let text = name == "set_value" || name == "set_selection"
        return (text ? accepts.text : accepts.numeric) && node.actions.contains(name)
    }

    @discardableResult
    func perform(_ name: String, _ data: [String: Any] = [:], on node: Ghostty.SemanticTree.Node) -> Bool {
        var action: [String: Any] = ["do": name]
        if !data.isEmpty { action["data"] = data }
        guard let json = try? JSONSerialization.data(withJSONObject: action) else { return false }
        return source.perform(node.id, json)
    }

    /// VoiceOver's cursor got to an element, which may be out of view in something that
    /// scrolls. The program is asked once to show it: scrolling sends a new tree, and
    /// VoiceOver may then set the focus on the same element again. Nor does a program that
    /// scrolls on by itself, or a user who does, get pulled back.
    func cursorReached(_ element: SemanticTreeElement) {
        guard element !== reached else { return }
        reached = element
        scrolledToReached = accepts("scroll_into_view", element.node) && perform("scroll_into_view", on: element.node)
        reachedAt = now()
    }

    // MARK: Updates

    /// The tree changed, or there's something to announce. Programs can update
    /// far more often than anyone can listen, so this only looks at the latest
    /// tree once per pass of the run loop.
    func changed() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshing = false
            self?.refresh()
        }
    }

    func refresh() {
        let old = snapshot
        let oldElements = elements
        let oldShown = shown
        let oldFocus = focused
        let oldWhereabouts = whereabouts()
        let oldItem = oldFocus.flatMap { activeItem(of: $0.node) }
        let oldNodes = elements.mapValues { $0.node }
        let oldText = liveText()
        let oldName = oldFocus.map { name(of: $0.node) }
        let oldDescription = oldFocus.flatMap { description(of: $0.node) }

        do {
            snapshot = try source.tree().map(Ghostty.SemanticTree.decode)
        } catch {
            // What's in the tree is never logged, and the error could quote it.
            Ghostty.logger.warning("semantic tree couldn't be decoded")
            snapshot = nil
        }

        elements = [:]
        knownPlacesOutOfView = nil
        tables = [:]
        cells = [:]
        for node in snapshot?.tree.nodes ?? [] {
            // Programs may give an id to a different control once the old one
            // has gone, which is a new element as far as the platform knows.
            if let element = oldElements[node.id], element.node.role == node.role {
                element.node = node
                elements[node.id] = element
            } else {
                elements[node.id] = SemanticTreeElement(presenter: self, node: node)
            }
        }
        elements.values.forEach { $0.parentID = nil }
        for element in elements.values {
            for child in element.node.children {
                elements[child]?.parentID = element.node.id
            }
        }
        shown = []
        var visit = snapshot.map { [$0.tree.root] } ?? []
        while let id = visit.popLast() {
            guard let node = elements[id]?.node else { continue }
            shown.insert(id)
            visit += node.children
        }

        let edited = focused.map { focus in
            focus.node.isTextField && oldNodes[focus.node.id].map { ($0.value ?? "") != (focus.node.value ?? "") } ?? false
        } ?? false
        if edited { typedAt = now() }
        suggestion = typedSuggestion(oldFocus: oldFocus, oldItem: oldItem, edited: edited, oldNodes: oldNodes)
        updateNewHeaders()
        notify(
            old: old, oldElements: oldElements, oldNodes: oldNodes, oldShown: oldShown,
            oldFocus: oldFocus, oldItem: oldItem
        )
        notifyCells()
        let arrived = focused != nil && focused !== oldFocus && surfaceIsFocused
        if old != nil, focused !== oldFocus, surfaceIsFocused { focusMoves += 1 }
        if focused !== oldFocus { arrivedAt = now() }
        // What was already there when the program appeared isn't news.
        let changed = old != nil && holdChanges(from: oldText)
        requests += takeRequests()
        introduce(from: oldWhereabouts)
        if let focus = focused, focus === oldFocus, let before = oldNodes[focus.node.id] {
            let word = focus.node.isRow && focus.node.checked != before.checked ? SemanticWords.checked(focus.node) : nil
            if !focus.node.hasSameState(as: before), word == nil { spokeAt = now() }
            // VoiceOver says nothing by itself when the focused element becomes invalid or busy.
            opening += [openingWord(for: focus.node, before: before)].compactMap { $0 } + SemanticWords.problems(of: focus.node, since: before)
            // What's wrong is in the description. It comes with a new name anyway.
            let description = description(of: focus.node)
            if focus.node.invalid, description != oldDescription, name(of: focus.node) == oldName { problem = description }
            if let text = word ?? newValue(of: focus, since: before) { answer = text }
            if name(of: focus.node) == oldName, description != oldDescription, let description, !description.isEmpty,
               describesKey(focus, since: before) { answer = description }
        }
        announceRenames()
        let ticked = focused.map { $0 === oldFocus && $0.node.checked != oldNodes[$0.node.id]?.checked } ?? false
        let item = focused.flatMap { activeItem(of: $0.node) }
        planNews(changed: changed, arrived: arrived, ticked: ticked, newItem: item !== oldItem ? item : nil)
    }

    /// Whether a key was pressed since the focus came here, so that what changes now
    /// is likely to come of it.
    private var hasAnsweredKey: Bool {
        let elapsed = sinceKey()
        return elapsed < 1 && now() - elapsed > arrivedAt
    }

    /// Whether a new description is all that a key did, such as "lines 2 to 9 of 59" after
    /// scrolling. VoiceOver isn't told about descriptions, and says whatever else is new.
    /// One that changes by itself, or while the user types, would be a nuisance.
    private func describesKey(_ focus: SemanticTreeElement, since old: Ghostty.SemanticTree.Node) -> Bool {
        let node = focus.node
        return hasAnsweredKey && !node.hasCaret && !node.invalid && !isLive(focus) && node.hasSameState(as: old)
            && node.value == old.value && node.num == old.num
    }

    /// The choice that an arrow key put in a combo box that can be typed in. VoiceOver
    /// takes it for an edit, and only reads the letters that differ from the last one.
    /// An item of its list is read by itself.
    private func newValue(of focus: SemanticTreeElement, since old: Ghostty.SemanticTree.Node) -> String? {
        let node = focus.node
        guard node.role == "combobox", node.isTextField, !node.protected, activeItem(of: node) == nil,
              node.value != old.value, let value = node.value, !value.isEmpty, lastKey == .moves, hasAnsweredKey else { return nil }
        return value
    }

    private struct CellPlace {
        let table: UInt32, id: UInt32, row: Int, col: Int
        let columnHeaders: String, rowHeaders: String
    }

    /// The headers to say with a cell that the focus moved to: the column's if
    /// that's another one than before, the row's if that is, and both for the
    /// first cell. VoiceOver only says them by itself when its own cursor moves.
    func newHeaders(of element: SemanticTreeElement) -> String? {
        newHeaders?.id == element.node.id ? newHeaders?.text : nil
    }

    private func updateNewHeaders() {
        // What was said stays while the user is elsewhere, and coming back is
        // like the first time.
        guard surfaceIsFocused else { return cellPlace = nil }
        guard let element = focused, element.node.isCell, let table = table(around: element), let cell = table.cell(element) else {
            cellPlace = nil
            newHeaders = nil
            return
        }
        func text(_ headers: [SemanticTreeElement]) -> String {
            headers.map { header in
                let name = name(of: header.node)
                return name.isEmpty ? texts([header.node.id]) : name
            }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        let old = cellPlace?.table == table.id ? cellPlace : nil
        let now = CellPlace(
            table: table.id, id: element.node.id, row: cell.row, col: cell.col,
            columnHeaders: text(table.columnHeaders(at: cell.col)), rowHeaders: text(table.rowHeaders(at: cell.row)))
        cellPlace = now
        var newColumn = true, newRow = true
        if let old {
            // Rows that come or go can move the cell that the focus was on.
            let before = elements[old.id].flatMap { table.cell($0) }
            let moved = old.id != now.id
            newColumn = moved && (before?.col ?? old.col) != now.col || old.columnHeaders != now.columnHeaders
            newRow = moved && (before?.row ?? old.row) != now.row || old.rowHeaders != now.rowHeaders
            if !moved, !newColumn, !newRow { return }
        }
        // A header isn't its own.
        let parts = [newColumn && !cell.isColumnHeader ? now.columnHeaders : "", newRow && !cell.isRowHeader ? now.rowHeaders : ""]
        newHeaders = (now.id, parts.filter { !$0.isEmpty }.joined(separator: ", "))
        // VoiceOver asks for them as the focus moves. When its own cursor comes
        // back to the cell later on, it says the headers itself, and they would
        // be there twice.
        headerMoves += 1
        later(1) { [weak self, headerMoves] in
            guard let self, self.headerMoves == headerMoves else { return }
            newHeaders = nil
        }
    }

    private func notify(
        old: Ghostty.SemanticTree?,
        oldElements: [UInt32: SemanticTreeElement],
        oldNodes: [UInt32: Ghostty.SemanticTree.Node],
        oldShown: Set<UInt32>,
        oldFocus: SemanticTreeElement?,
        oldItem: SemanticTreeElement?
    ) {
        guard let view, old != nil || snapshot != nil else { return }

        let nodes = elements.mapValues { $0.node }
        var layoutChanged = old == nil || snapshot == nil || shown != oldShown
        var scrolledIn: SemanticTreeElement?
        for (id, element) in oldElements where elements[id] !== element {
            post(element, .uiElementDestroyed, nil)
            layoutChanged = true
        }
        for (id, element) in elements {
            guard let before = oldNodes[id], oldElements[id] === element else {
                layoutChanged = true
                continue
            }
            let now = element.node
            if before.children != now.children { layoutChanged = true }
            // A clock that ticks or a log that grows has another value, not another title.
            let isRenamed = before.ownLabel != now.ownLabel || now.label == nil && (before.labelledBy != now.labelledBy
                || now.labelledBy.contains { oldNodes[$0]?.label != nodes[$0]?.label || oldNodes[$0]?.value != nodes[$0]?.value })
            if isRenamed { post(element, .titleChanged, nil) }
            notifyText(of: element, from: before, to: now, isLeft: element === oldFocus && element !== focused)
            // So that VoiceOver's cursor goes along. Only for the element that it's likely
            // to be on, because everything moves when a program scrolls.
            if element === focused, element === oldFocus, let old = before.bounds, let new = now.bounds, old != new {
                post(element, .moved, nil)
                if old.dropFirst(2) != new.dropFirst(2) { post(element, .resized, nil) }
            } else if element === reached, scrolledToReached, before.bounds != now.bounds {
                // It may not have had a place before.
                post(element, .moved, nil)
                post(element, .resized, nil)
                scrolledIn = element
            }
            if before.invalid != now.invalid { post(element, .invalidStatusChanged, nil) }
            if before.busy != now.busy { post(element, .elementBusyChanged, nil) }
            if before.expanded != now.expanded, let expanded = now.expanded {
                let isRow = now.role == "treeitem" || now.role == "row"
                post(element, !isRow ? .expandedChanged : expanded ? .rowExpanded : .rowCollapsed, nil)
            }
            let selected = selection(of: now, in: nodes)
            if selection(of: before, in: oldNodes) != selected, suggestion == nil || selected != suggestion.map({ [$0.node.id] }) {
                // VoiceOver would say the row's first cell and then the row, which has the focus.
                if focused !== oldFocus, let row = focused, row.node.role == "row", element.hasNamedRows, element.contains(row) { continue }
                post(element, element.hasRows ? .selectedRowsChanged : .selectedChildrenChanged, nil)
            }
        }
        // VoiceOver looks again at where things are, and so where its outline goes.
        if let scrolledIn { post(view, .layoutChanged, [.uiElements: [scrolledIn]]) } else if layoutChanged { post(view, .layoutChanged, nil) }

        let focus = focused
        if focus !== oldFocus, surfaceIsFocused {
            post(focus ?? view, .focusedUIElementChanged, nil)
        }
        // The focus stays in the field, where the user is typing, so this is
        // how browsers say that another item is current. After typing, VoiceOver
        // would start on the item and then cut it off to echo the letter, so
        // it's announced instead.
        if suggestion == nil, let focus, let item = activeItem(of: focus.node), item !== oldItem, surfaceIsFocused {
            post(focus, .selectedChildrenChanged, nil)
        }
    }

    /// Moves that come closer together than this are one, and it's told once the
    /// caret has rested. Otherwise VoiceOver gets a line for each repeat of a key
    /// that's held down, and can't say any of them.
    static let quickMove: TimeInterval = 0.25
    static let caretRest: TimeInterval = 0.15

    /// A key was pressed in the surface. People skim with the arrow keys, and hear
    /// the beginning of every line, so these moves never wait.
    func keyPressed(_ keyCode: UInt16) {
        switch keyCode {
        case 115, 116, 119, 121, 123...126: lastKey = .moves // Home, Page Up, End, Page Down and the arrows
        case 36, 48, 51, 76, 117: lastKey = .edits // Return, Tab, Delete, Enter and Forward Delete
        default: lastKey = .other
        }
    }

    /// Nil if the text was edited, or if the user isn't the one who does this.
    private func caretMove(
        from old: Ghostty.SemanticTree.Node,
        to new: Ghostty.SemanticTree.Node
    ) -> SemanticCaretMove? {
        // What a shell prints also moves its caret and its lines.
        guard new.role != "terminal", sinceKey() < 5, let move = SemanticCaretMove(from: old, to: new) else { return nil }
        // A new line at the bottom looks like scrolling.
        return move.isOtherPart && lastKey == .edits ? nil : move
    }

    private func notifyText(
        of element: SemanticTreeElement,
        from before: Ghostty.SemanticTree.Node,
        to node: Ghostty.SemanticTree.Node,
        isLeft: Bool
    ) {
        let isInUse = element === focused && surfaceIsFocused
        if element === focused, !isInUse || toldCaret.map({ $0.element !== element }) ?? false { toldCaret = nil }
        guard !isEqual(before.platformValue, node.platformValue) || before.sel != node.sel else { return }
        // Text that only shows an item of a list, say, has no caret.
        guard node.hasCaret, isInUse else {
            if !isEqual(before.platformValue, node.platformValue) { post(element, .valueChanged, nil) }
            // VoiceOver would read the line of the caret in a field that the user has just left.
            if before.sel != node.sel, node.hasCaret, !isLeft { post(element, .selectedTextChanged, nil) }
            return
        }
        caretMoves += 1
        let told = toldCaret?.node ?? before
        let time = now()
        if !node.hasSelection, let step = caretMove(from: before, to: node) {
            // The text went by under the caret, which is still on its line. The next
            // move is told from where VoiceOver thinks that it is.
            if !step.isMove { return toldCaret = (element, told) }
            let isQuick = time - caretMovedAt < Self.quickMove
            caretMovedAt = time
            if isQuick, lastKey != .moves {
                toldCaret = (element, told)
                later(Self.caretRest) { [weak self, caretMoves] in
                    guard let self, self.caretMoves == caretMoves, let told = toldCaret else { return }
                    toldCaret = nil
                    guard told.element === focused, surfaceIsFocused else { return }
                    tellText(of: told.element, from: told.node, to: told.element.node)
                }
                return
            }
        }
        toldCaret = nil
        tellText(of: element, from: told, to: node)
    }

    private func tellText(
        of element: SemanticTreeElement,
        from before: Ghostty.SemanticTree.Node,
        to node: Ghostty.SemanticTree.Node
    ) {
        let isChanged = !isEqual(before.platformValue, node.platformValue)
        guard let move = caretMove(from: before, to: node), move.isMove,
              !node.hasSelection, !before.hasSelection || move.lines != 0 else {
            if isChanged { post(element, .valueChanged, nil) }
            if before.sel != node.sel { post(element, .selectedTextChanged, nil) }
            return
        }
        let line = node.caretLine, isBlank = line.allSatisfy(\.isWhitespace)
        // VoiceOver only reads the line if an arrow key took the caret to the next one or
        // the one before, in the same text, and says nothing at all about an empty one.
        // After a letter it takes the move for typing, and reads the word at the caret.
        guard move.isOtherPart || abs(move.lines) > 1 || (move.lines != 0 && (isBlank || lastKey != .moves)) else {
            return post(element, .selectedTextChanged, move.info)
        }
        // It compares the next move with the text and the caret that it was last told
        // about, so it needs both, although it reads the wrong thing for them. What was
        // moved to comes last, to cut that off.
        if isChanged { post(element, .valueChanged, nil) }
        post(element, .selectedTextChanged, nil)
        // It makes no sound for a space.
        say(isBlank ? SemanticWords.blank : line)
    }

    private func isEqual(_ a: Any?, _ b: Any?) -> Bool {
        (a as? NSObject) == (b as? NSObject)
    }

    private func selection(
        of node: Ghostty.SemanticTree.Node,
        in nodes: [UInt32: Ghostty.SemanticTree.Node]
    ) -> [UInt32] {
        // An outline has all of its rows, also the ones inside other rows.
        guard node.role != "treeitem" else { return [] }
        var selected: [UInt32] = [], todo = Array(node.children.reversed()), seen = Set<UInt32>()
        while let id = todo.popLast() {
            guard seen.insert(id).inserted, let child = nodes[id] else { continue }
            if child.selected == true { selected.append(id) }
            if node.role == "tree", ["treeitem", "group", "rowgroup"].contains(child.role) { todo += child.children.reversed() }
        }
        return selected
    }

    // MARK: Announcements

    /// Where the focus was before an update, and what it was called.
    private struct Whereabouts {
        let focus: SemanticTreeElement?
        let item: SemanticTreeElement?
        let dialogs: [SemanticTreeElement]
        let place: SemanticTreeElement?
        let placeName: String?
    }

    private func whereabouts() -> Whereabouts {
        let focus = focused, place = place(around: focus)
        return Whereabouts(
            focus: focus, item: focus.flatMap { activeItem(of: $0.node) }, dialogs: dialogs(around: focus), place: place, placeName: place.map { name(of: $0.node) })
    }

    /// Nothing says by itself that the focus is now in a dialog or in another
    /// panel, only that it's on one of its buttons or items. If the dialog has the
    /// focus itself, that says it.
    private func introduce(from old: Whereabouts) {
        guard let focus = focused, !focus.node.isDialog else { return }
        let moved = focus !== old.focus
        // VoiceOver doesn't say an item of a combo box again if it was the last
        // one it said, not even when the user has typed in between.
        let item = focus.node.isItem ? text(of: focus.node) : nil
        let repeats = moved && item != nil && item == lastItem && old.focus?.node.role == "combobox"
        lastItem = item ?? lastItem
        let dialog = dialogs(around: focus).first
        let place = place(around: focus)
        var said: (() -> String?)?
        if moved, let dialog, !old.dialogs.contains(where: { $0 === dialog }) {
            said = { [weak self, weak dialog] in
                guard let self, let dialog, dialogs(around: focused).first === dialog else { return nil }
                return introduction(of: dialog.node)
            }
        } else if moved, let place, place !== old.place, name(of: place.node) != old.placeName {
            said = { [weak self, weak place] in
                guard let self, let place, self.place(around: focused) === place else { return nil }
                return name(of: place.node)
            }
        }
        // A search has its first result when it opens or soon after, and the
        // focus is in the field. From an item, the focus goes back to the field
        // when the user types, and then the item would talk over the echo.
        // One that comes from typing is said once the user pauses.
        let opens = !(old.focus?.node.isItem ?? false) && old.item == nil && activeItem(of: focus.node) != nil && suggestion == nil
        guard said != nil || opens || repeats else { return }
        // VoiceOver cuts off an announcement when it starts on the element that
        // has the focus. One that comes once it has started waits its turn. After
        // 300 ms it sometimes says nothing.
        later(0.15) { [weak self, weak focus, focusMoves] in
            guard let self else { return }
            var parts = [said?()]
            if repeats, let focus, focused === focus { parts = [text(of: focus.node), help(of: focus.node)] + parts }
            if opens, let focus, focused === focus, let item = activeItem(of: focus.node) {
                parts += [text(of: item.node), help(of: item.node)]
                if let text = textsAtUser()[item.node.id] { renames.saying(item.node.id, text, now: now()) }
            }
            if self.focusMoves == focusMoves { parts += takeNews() }
            let text = Self.joined(parts.compactMap { $0 })
            // VoiceOver starts on its hint for the item, which would come first.
            if !text.isEmpty { announce(text, assertive: repeats) }
        }
    }

    /// The item that's current now because of what the user typed, if it's
    /// another one than before. Programs can update the items after the field,
    /// even after the next key, so what counts is whether the last key changed
    /// the text or came right after one that did. The arrow keys don't change
    /// it, or they fill in the item itself.
    private func typedSuggestion(
        oldFocus: SemanticTreeElement?,
        oldItem: SemanticTreeElement?,
        edited: Bool,
        oldNodes: [UInt32: Ghostty.SemanticTree.Node]
    ) -> SemanticTreeElement? {
        guard let focus = focused, focus === oldFocus, let item = activeItem(of: focus.node) else {
            waitsForPause = false
            return nil
        }
        let id = item.node.id
        let isNew = item !== oldItem
        let isRenamed = !isNew && oldNodes[id].map { name(of: $0) != name(of: item.node) } ?? false
        if isNew || isRenamed { suggestedAt = now() }
        guard typedAt >= now() - max(sinceKey(), SemanticRenames.pause), focus.node.value != name(of: item.node),
              let text = textsAtUser()[id], !text.name.isEmpty
        else {
            // Another key made it current, so it doesn't have to wait.
            if isNew || isRenamed { waitsForPause = false }
            return nil
        }
        if isNew { renames.replace(oldItem?.node.id, with: id, saying: text) }
        let isCutOff = edited && renames.typed(id, text, now: now())
        if isNew || isRenamed || isCutOff { waitsForPause = true }
        return isNew ? item : nil
    }

    /// What the nodes that the user is at say: the focused one, and the current
    /// item of a text field. Live regions are announced anyway.
    private func textsAtUser() -> [UInt32: SemanticRenames.Text] {
        guard let focus = focused else { return [:] }
        var texts: [UInt32: SemanticRenames.Text] = [:]
        for element in [focus, activeItem(of: focus.node)].compactMap({ $0 }) where !isLive(element) {
            let node = element.node
            // The text of a log can be long, and a new label doesn't make it news.
            texts[node.id] = .init(
                role: node.role, name: name(of: node),
                value: node.isTextGroup || node.isTextField || node.role == "terminal" || node.protected || node.num != nil ? nil : node.value,
                description: description(of: node), help: help(of: node))
        }
        return texts
    }

    private func isLive(_ element: SemanticTreeElement) -> Bool {
        var next: SemanticTreeElement? = element
        while let element = next {
            if element.node.liveness != .off { return true }
            next = element.node.id == snapshot?.tree.root ? nil : element.parentID.flatMap { elements[$0] }
        }
        return false
    }

    /// Say so when a node that the user is at gets another name. The platform
    /// is told, but VoiceOver keeps quiet about it.
    private func announceRenames() {
        let time = now()
        guard let wait = renames.update(textsAtUser(), now: time, keyAt: time - sinceKey(), waitsForPause: waitsForPause) else { return }
        later(wait) { [weak self] in self?.sayRenames() }
    }

    private func sayRenames() {
        let time = now(), texts = textsAtUser()
        var said: (id: UInt32, text: SemanticRenames.Text)?
        if let focus = focused, let item = activeItem(of: focus.node), let text = texts[item.node.id],
           renames.isDue(item.node.id, text, now: time) {
            let keyAt = time - sinceKey()
            let left = keyAt + SemanticRenames.pause - time
            if waitsForPause, left > 0.01 {
                renames.postpone(until: time + left)
                later(left) { [weak self] in self?.sayRenames() }
                return
            }
            // A key that neither changed the text nor the item, such as Return,
            // means that the user is done with it.
            if waitsForPause, typedAt < keyAt, suggestedAt < keyAt {
                renames.cancel(item.node.id, text)
            } else {
                said = (item.node.id, text)
            }
            waitsForPause = false
        }
        var interrupts = renameInterrupts()
        var parts = renames.say(texts, now: time)
        // VoiceOver only says the last of two, so what waits goes into the same
        // one, unless it has yet to begin on another element.
        let joins = joinsSuggestion && !renames.isWaiting
        if joins || !parts.isEmpty, !quiet.holdsAlerts || time >= quiet.until {
            joinsSuggestion = false
            interrupts = interrupts || isUrgent
            parts += takeNews()
        }
        let text = Self.joined(parts)
        if !text.isEmpty { announce(text, assertive: interrupts) }
        if let said { renames.saying(said.id, said.text, now: time) }
    }

    /// Whether a new name answers a key press, such as Play turning into Pause.
    /// VoiceOver would otherwise finish its hint about the button first, which
    /// takes seconds, and only say the last of the names that came meanwhile.
    /// It never cuts off what was said since the key, or the echo of typing.
    private func renameInterrupts() -> Bool {
        guard let focus = focused, !focus.node.isTextField else { return false }
        let elapsed = sinceKey()
        return elapsed < 1 && now() - elapsed > spokeAt
    }

    /// What each live region says.
    private func liveText() -> [UInt32: String] {
        elements.compactMapValues { element in
            guard element.node.liveness != .off, shown.contains(element.node.id) else { return nil }
            return text(of: element.node, withLive: false)
        }
    }

    /// What a node and everything in it says, with or without the live regions in
    /// it, which say what changes in them themselves.
    private func text(of node: Ghostty.SemanticTree.Node, withLive: Bool = true) -> String {
        let own = [node.label, node.protected ? nil : node.value].compactMap { $0 }
        let inside = children(of: node).filter { withLive || $0.node.liveness == .off }
        return (own + inside.map { text(of: $0.node, withLive: withLive) })
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    /// Keep what live regions say that's new until there's a good moment for it.
    /// Returns whether there is any.
    private func holdChanges(from old: [UInt32: String]) -> Bool {
        let new = liveText().filter { !$0.value.isEmpty && old[$0.key] != $0.value }
        held.merge(new) { $1 }
        return !new.isEmpty
    }

    /// How many announcements of live regions there can be in a second. The rest
    /// are put together (§12.7).
    static let liveLimit = 4

    /// Decide when to say what waits. Of two announcements at once, VoiceOver only
    /// says the last, so all of it always goes into one.
    ///
    /// Choosing something in a menu closes it, so the focus moves in the same
    /// update as a status or an alert says what happened. VoiceOver would cut that
    /// off to say what has the focus now, so it waits until VoiceOver has begun on
    /// that. If the focus moves on before then, it waits again. `introduce` takes it
    /// along if it has something to say about the place that the focus is in now.
    ///
    /// Ticking an item often changes a count too, and a filter list has a new
    /// first result and a new count at once. If the count is announced right away,
    /// VoiceOver doesn't say "checked", or the result.
    private func planNews(changed: Bool, arrived: Bool, ticked: Bool, newItem: SemanticTreeElement?) {
        // Only the surface in use gets to speak, and it's old news later on.
        guard surfaceIsFocused else {
            plans += 1
            (held, requests, opening, problem, answer) = ([:], [], [], nil, nil)
            return
        }
        let time = now()
        let isTyping = waitsForPause && renames.isWaiting
        // What a live region says is announced anyway.
        let hasNewItem = newItem.map { !isLive($0) } ?? false
        if arrived {
            quiet = (time + SemanticRenames.delay, true)
        } else if isTyping {
            quiet.until = max(quiet.until, time + SemanticRenames.pause + 0.05)
        } else if ticked || hasNewItem {
            // An alert would cut "checked" off too, so it waits as after a focus change.
            quiet = (max(quiet.until, time + SemanticRenames.delay), true)
        }
        guard !held.isEmpty || !requests.isEmpty || !opening.isEmpty || problem != nil || answer != nil,
              arrived || isTyping || changed || !requests.isEmpty || !opening.isEmpty || problem != nil || answer != nil
        else { return }

        var due = time
        let isQuiet = quiet.until > time && (quiet.holdsAlerts || !isUrgent)
        if isQuiet { due = quiet.until }
        // A button turns from Pause into Start as a status says that the time is up. The
        // new name would cut that off, so it takes it along. This is only in case it doesn't.
        if !isTyping, let renameDue = renames.due, renameDue - time <= SemanticRenames.gapAfterKey {
            due = max(due, renameDue + 0.02)
        }
        // Only when nothing else has to be said, as that comes with it otherwise.
        liveAt.removeAll { time - $0 >= 1 }
        if requests.isEmpty, opening.isEmpty, problem == nil, answer == nil, liveAt.count >= Self.liveLimit {
            due = max(due, liveAt[liveAt.count - Self.liveLimit] + 1)
        }
        plans += 1
        let cutsOff = !(isQuiet && quiet.holdsAlerts)
        guard due > time else { return sayNews(cutsOff: cutsOff) }
        later(due - time) { [weak self, plans] in
            guard let self, self.plans == plans else { return }
            // The suggestion takes it along.
            if waitsForPause, renames.isWaiting { joinsSuggestion = true } else { sayNews(cutsOff: cutsOff) }
        }
    }

    /// `cutsOff` is whether something urgent may cut off what VoiceOver is saying.
    private func sayNews(cutsOff: Bool) {
        let assertive = cutsOff && isUrgent || answerInterrupts
        let text = Self.joined(takeNews())
        if !text.isEmpty { announce(text, assertive: assertive) }
    }

    /// Whether what waits is the answer to a key. VoiceOver would finish its hint first. It
    /// never cuts off what was said since the key.
    private var answerInterrupts: Bool {
        answer != nil && hasAnsweredKey && now() - sinceKey() > spokeAt
    }

    /// Whether an alert or an assertive announcement waits.
    private var isUrgent: Bool {
        requests.contains(where: \.assertive) || held.keys.contains { elements[$0]?.node.liveness == .assertive }
    }

    /// Everything that waits and is still true. Each is only said once.
    private func takeNews() -> [String] {
        let live = liveText()
        let changes = held.sorted { $0.key < $1.key }.filter { live[$0.key] == $0.value }.map(\.value)
        if !changes.isEmpty { liveAt.append(now()) }
        let messages = changes + requests.map(\.text)
        announced += messages.map { ($0, now()) }
        // An alert often says what's wrong as well.
        let wrong = problem.flatMap { problem in messages.contains { $0.contains(problem) } ? nil : problem }
        defer { (held, requests, opening, problem, answer) = ([:], [], [], nil, nil) }
        return opening + [answer, wrong].compactMap { $0 } + messages
    }

    /// One announcement from several, without saying the same thing twice.
    private static func joined(_ parts: [String]) -> String {
        var seen: Set<String> = []
        return parts.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ", ")
    }

    /// VoiceOver says by itself that a row opens or closes, but nothing for a
    /// button, not even with the notification that it gets from browsers. In a text
    /// field with a list, this would talk over what the user types.
    private func openingWord(for node: Ghostty.SemanticTree.Node, before old: Ghostty.SemanticTree.Node?) -> String? {
        guard let expanded = node.expanded, let before = old?.expanded, before != expanded,
              !node.isTextField, node.role != "treeitem", node.role != "row" else { return nil }
        return SemanticWords.state(expanded ? "expanded" : "collapsed")
    }

    private func takeRequests() -> [Ghostty.SemanticAnnouncement] {
        source.announcements().flatMap { try? JSONDecoder().decode([Ghostty.SemanticAnnouncement].self, from: $0) } ?? []
    }

    /// Only the surface in use gets to speak.
    private func announce(_ text: String, assertive: Bool) {
        announced = announced.filter { now() - $0.at < 2 } + [(text, now())]
        guard surfaceIsFocused, let window = view?.window else { return }
        spokeAt = now()
        // VoiceOver would drop this one for another that comes right after it.
        if quiet.until <= spokeAt { quiet.holdsAlerts = false }
        quiet.until = max(quiet.until, spokeAt + SemanticRenames.delay)
        let priority: NSAccessibilityPriorityLevel = assertive ? .high : .medium
        post(window, .announcementRequested, [.announcement: text, .priority: priority.rawValue])
    }
}

/// The words that VoiceOver itself uses for a state, in the user's language.
enum SemanticWords {
    private static let general = words(in: "SCRGeneral")
    static let invalid = general["invalidStatusGeneral"] ?? "invalid data"
    static let blank = state("blank")
    static let busy = words(in: "SCRBusyIndicator")["busy"] ?? "busy"

    static func state(_ english: String) -> String { general[english] ?? english }

    /// Whether a row is checked. VoiceOver says it for a checkbox, but doesn't read a row's value.
    static func checked(_ node: Ghostty.SemanticTree.Node) -> String? {
        guard node.isRow, let checked = node.checked else { return nil }
        switch checked {
        case .off: return state("unchecked")
        case .on: return state("checked")
        case .mixed: return general["mixedChecked"] ?? "mixed"
        }
    }

    /// What is invalid or busy in a node, and wasn't yet in the old one if there is one.
    static func problems(of node: Ghostty.SemanticTree.Node, since old: Ghostty.SemanticTree.Node? = nil) -> [String] {
        [node.invalid && old?.invalid != true ? invalid : nil, node.busy && old?.busy != true ? busy : nil].compactMap { $0 }
    }

    private static func words(in table: String) -> [String: String] {
        // Nothing depends on these files: without them, the words are in English.
        guard let url = Bundle(path: "/System/Library/PrivateFrameworks/ScreenReader.framework")?
            .url(forResource: table, withExtension: "loctable"),
              let languages = NSDictionary(contentsOf: url) as? [String: Any],
              let language = Bundle.preferredLocalizations(from: languages.keys.sorted(), forPreferences: Locale.preferredLanguages).first
        else { return [:] }
        return (languages[language] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }
}

extension NSAccessibility.Notification {
    /// A control other than a row opened or closed what it belongs to. AppKit has
    /// no name for this one. It's `kAXExpandedChangedNotification` in AXWebConstants.h.
    static let expandedChanged = NSAccessibility.Notification(rawValue: "AXExpandedChanged")
    /// What's in a field was rejected, or isn't any more. Browsers post it, and the
    /// next one when something starts or stops loading.
    static let invalidStatusChanged = NSAccessibility.Notification(rawValue: "AXInvalidStatusChanged")
    static let elementBusyChanged = NSAccessibility.Notification(rawValue: "AXElementBusyChanged")
}
