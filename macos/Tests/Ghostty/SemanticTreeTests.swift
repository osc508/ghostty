import AppKit
@testable import Ghostty
import GhosttyKit
import Testing

@MainActor
struct SemanticTreeTests {
    /// Stands in for a program and for the platform.
    final class Program {
        var tree: String?
        var announcements: String?
        /// What's on the screen where a node is.
        var cells: [UInt32: String] = [:]
        var cellReads = 0
        var scrollbar: Ghostty.Action.Scrollbar?
        var accepts = #"{"numeric":true,"text":true}"#
        var performed: [(UInt32, String)] = []
        var posted: [(AnyObject, NSAccessibility.Notification)] = []
        var announced: [String] = []
        /// Those that cut off what's being said.
        var interrupted: [String] = []
        var isFocused = true
        /// Moves on by itself, so that nothing here depends on how fast tests run.
        var time = 100.0

        func json() -> Data? {
            tree.map {
                Data(#"{"tree":\#($0),"accepts":\#(accepts),"grid":{"x":4,"y":2,"cell_width":10,"cell_height":20,"cursor_row":9}}"#.utf8)
            }
        }
    }

    let view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 600), styleMask: [], backing: .buffered, defer: true)
    let program = Program()
    let presenter: SemanticTreePresenter

    init() {
        window.isReleasedWhenClosed = false
        window.contentView = view
        let program = program
        presenter = SemanticTreePresenter(view: view, source: .init(
            tree: { program.json() },
            cells: { id in
                program.cellReads += 1
                return program.cells[id].map { Data($0.utf8) }
            },
            scrollbar: { program.scrollbar },
            announcements: { program.announcements.map { Data($0.utf8) } },
            setWanted: { _ in },
            perform: { program.performed.append(($0, String(decoding: $1, as: UTF8.self))); return true },
            isFocused: { program.isFocused }
        ))
        presenter.later = { $1() }
        presenter.now = { program.time }
        presenter.post = { element, notification, info in
            if let text = info?[.announcement] as? String {
                program.announced.append(text)
                if info?[.priority] as? Int == NSAccessibilityPriorityLevel.high.rawValue { program.interrupted.append(text) }
            }
            program.posted.append((element as AnyObject, notification))
        }
    }

    /// Every field is sent, as `Tree.jsonStringify` does.
    func node(_ id: Int, _ role: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        let absent = ["label", "value", "description", "placeholder", "selected", "checked", "expanded", "pressed", "has_popup", "orientation",
                      "num", "min", "max", "step", "pos", "size", "level", "rows", "cols", "row", "col", "live",
                      "active", "sel", "bounds", "lang"]
        let off = ["busy", "disabled", "required", "invalid", "protected", "multiline",
                   "multiselectable", "readonly"]
        var all: [String: Any] = ["id": id, "role": role]
        absent.forEach { all[$0] = NSNull() }
        off.forEach { all[$0] = false }
        ["children", "actions", "custom_actions", "labelled_by", "described_by", "controls"].forEach { all[$0] = [Any]() }
        return all.merging(fields) { $1 }
    }

    func show(
        _ nodes: [[String: Any]],
        focus: Int = 1,
        presentation: String = "replace",
        region: Int? = nil,
        cursor: Int? = nil
    ) throws {
        let tree: [String: Any] = [
            "name": "prog", "seq": 1, "root": 1, "focus": focus, "presentation": presentation,
            "region": region.map { rows in ["rows": rows].merging(cursor.map { ["cursor": $0] } ?? [:]) { $1 } } ?? NSNull(),
            "nodes": nodes,
        ]
        program.tree = String(decoding: try JSONSerialization.data(withJSONObject: tree), as: UTF8.self)
        program.posted = []
        program.announced = []
        program.time += 10
        presenter.refresh()
    }

    /// Stops the clock except in the function that this returns, which lets time
    /// pass and gives what was announced meanwhile.
    func keepTime() -> (Double) -> [String] {
        final class Clock { var time = 100.0, waiting: [(at: Double, run: () -> Void)] = [] }
        let clock = Clock(), program = program
        presenter.now = { clock.time }
        presenter.later = { clock.waiting.append((clock.time + $0, $1)) }
        return { seconds in
            program.announced = []
            program.interrupted = []
            let end = clock.time + seconds
            while let next = clock.waiting.indices.filter({ clock.waiting[$0].at <= end }).min(by: { clock.waiting[$0].at < clock.waiting[$1].at }) {
                let timer = clock.waiting.remove(at: next)
                clock.time = timer.at
                timer.run()
            }
            clock.time = end
            return program.announced
        }
    }

    func element(_ id: UInt32) throws -> SemanticTreeElement {
        try #require(presenter.element(id))
    }

    func posted(_ notification: NSAccessibility.Notification, on element: AnyObject) -> Bool {
        program.posted.contains { $0.0 === element && $0.1 == notification }
    }

    @Test func rootNamesTheProgram() throws {
        try show([node(1, "group", ["label": "Files", "children": [2]]), node(2, "button", ["label": "Run"])])
        #expect(presenter.root?.accessibilityLabel() == "prog, Files")
        #expect(presenter.root?.accessibilityParent() as? NSView === view)
        #expect(try element(2).accessibilityLabel() == "Run")
        #expect(try element(2).accessibilityRole() == .button)
        #expect(try element(2).accessibilityParent() as? SemanticTreeElement === presenter.root)
        #expect(presenter.replacesText)
        try show([node(1, "group")], presentation: "supplement")
        #expect(presenter.root?.accessibilityLabel() == "prog")
        #expect(!presenter.replacesText)
    }

    @Test func nodesCanBeNamedByOthers() throws {
        func form(_ label: String) -> [[String: Any]] {
            [node(1, "group", ["children": [2, 3, 4]]), node(2, "checkbox", ["label": label, "checked": true]),
             node(3, "textbox", ["value": "", "labelled_by": [2]]), node(4, "textbox", ["label": "Port", "labelled_by": [2]])]
        }
        try show(form("Proxy server"), focus: 3)
        let field = try element(3)
        #expect(field.accessibilityLabel() == "Proxy server")
        // Its own label comes first.
        #expect(try element(4).accessibilityLabel() == "Port")
        #expect(!posted(.titleChanged, on: field))

        try show(form("Proxy"), focus: 3)
        #expect(field.accessibilityLabel() == "Proxy")
        #expect(posted(.titleChanged, on: field))
        #expect(!posted(.titleChanged, on: try element(4)))

        // A password isn't a name.
        try show([node(1, "group", ["children": [2, 3]]), node(2, "textbox", ["value": "hunter2", "protected": true]),
                  node(3, "button", ["labelled_by": [2]])])
        #expect(try element(3).accessibilityLabel() == nil)
    }

    @Test func elementsLastAsLongAsTheirNodes() throws {
        try show([node(1, "listbox", ["children": [2, 3]]), node(2, "option", ["label": "a", "selected": true]), node(3, "option", ["label": "b", "selected": false])], focus: 2)
        let (list, a, b) = (try element(1), try element(2), try element(3))
        #expect(presenter.focused === a)
        #expect(posted(.layoutChanged, on: view))

        try show([node(1, "listbox", ["children": [2, 3]]), node(2, "option", ["label": "a", "selected": false]), node(3, "option", ["label": "b", "selected": true])], focus: 3)
        #expect(try element(2) === a && element(3) === b)
        #expect(presenter.focused === b)
        #expect(posted(.selectedRowsChanged, on: list))
        #expect(!posted(.layoutChanged, on: view))
        #expect(list.accessibilitySelectedRows() as? [SemanticTreeElement] == [b])

        // The id is now a different control.
        try show([node(1, "listbox", ["children": [2]]), node(2, "button", ["label": "a"])])
        #expect(try element(2) !== a)
        #expect(posted(.uiElementDestroyed, on: a) && posted(.uiElementDestroyed, on: b))
        #expect(posted(.layoutChanged, on: view))

        program.tree = nil
        program.posted = []
        presenter.refresh()
        #expect(presenter.root == nil && presenter.focused == nil && !presenter.replacesText)
        #expect(posted(.uiElementDestroyed, on: list))
    }

    /// VoiceOver reads the name of a group, which these are, and not its value.
    @Test(arguments: ["code", "note", "log", "timer"]) func someGroupsAreNamedAfterTheirText(_ role: String) throws {
        // The program only sends line breaks in code and logs.
        let text = role == "code" || role == "log" ? "make\nmake install" : "make install"
        try show([node(1, "document", ["children": [2, 3, 4, 5, 6, 7, 8]]),
                  node(2, role, ["value": text]),
                  node(3, role, ["label": "Install", "value": text]),
                  node(4, role, ["label": text, "value": text]),
                  node(5, role, ["label": "Editor", "value": text, "sel": ["anchor": 0, "focus": 0]]),
                  node(6, role, ["label": "Key", "value": "hunter2", "protected": true]),
                  node(7, role, ["label": "Live", "value": text, "live": "polite"]),
                  node(8, "figure", ["label": "Chart", "value": text])], focus: 2)
        let labels = try (2...8).map { try element($0).accessibilityLabel() }
        #expect(labels == [text, "Install, \(text)", text, "Editor", "Key", "Live, \(text)", "Chart"])
        // Another node can name it, and that can change.
        for name in ["Install", "Set up"] {
            try show([node(1, "document", ["children": [2, 3, 4]]), node(2, "text", ["value": name]),
                      node(3, role, ["value": text, "labelled_by": [2]]),
                      node(4, role, ["value": text, "labelled_by": [2], "sel": ["anchor": 0, "focus": 0]])], focus: 3)
            #expect(try element(3).accessibilityLabel() == "\(name), \(text)")
            #expect(try element(4).accessibilityLabel() == name)
        }
        #expect(posted(.titleChanged, on: try element(3)))
        // It can also be all there is.
        try show([node(1, role, ["value": text])])
        #expect(presenter.root?.accessibilityLabel() == "prog, \(text)")
        // Its text can still be read by character and line.
        try show([node(1, "document", ["children": [2]]), node(2, role, ["value": text])], focus: 2)
        #expect(try element(2).accessibilityValue() as? String == text)
        #expect(try element(2).accessibilityNumberOfCharacters() == text.utf16.count)
    }

    /// A clock that ticks or a log that grows would never stop talking.
    @Test(arguments: ["code", "note", "log", "timer"], [nil, "Build"] as [String?]) func textThatChangesIsNoNewName(_ role: String, _ label: String?) throws {
        var time = 100.0
        presenter.now = { time }
        presenter.sinceKey = { 100 }
        presenter.later = { time += $0; $1() }
        for focus in [2, 3] {
            func show(_ text: String, _ label: String?) throws {
                time += 10
                var fields: [String: Any] = ["value": text]
                if let label { fields["label"] = label }
                try self.show([node(1, "group", ["children": [2, 3]]), node(2, role, fields),
                               node(3, "button", ["label": "Other"])], focus: focus)
            }
            try show("0:01", label)
            try show("0:02", label)
            #expect(try element(2).accessibilityLabel() == (label.map { "\($0), 0:02" } ?? "0:02"))
            #expect(posted(.valueChanged, on: try element(2)))
            #expect(!posted(.titleChanged, on: try element(2)))
            #expect(program.announced == [])
            // Another label is one, and it's said without the text if the user is there.
            try show("0:02", "Tests")
            #expect(posted(.titleChanged, on: try element(2)))
            #expect(!posted(.valueChanged, on: try element(2)))
            #expect(program.announced == (focus == 2 ? ["Tests"] : []))
            // That's also so if both change at once.
            try show("0:03", "Lint")
            #expect(program.announced == (focus == 2 ? ["Lint"] : []))
        }
    }

    @Test func optionsSayTheirNameAndWhetherTheyAreChecked() throws {
        try show([node(1, "listbox", ["children": [2, 3]]),
                  node(2, "option", ["label": "Basil", "checked": false, "selected": true]), node(3, "option", ["label": "Thyme"])], focus: 2)
        let (basil, thyme) = (try element(2), try element(3))
        #expect(basil.accessibilityRole() == .checkBox && basil.accessibilityLabel() == "Basil")
        #expect(basil.accessibilityValue() as? NSNumber == 0)
        #expect(try element(1).accessibilitySelectedChildren() as? [SemanticTreeElement] == [basil])
        #expect(thyme.accessibilityRole() == .staticText && thyme.accessibilityLabel() == nil)
        #expect(thyme.accessibilityValue() as? String == "Thyme")

        try show([node(1, "listbox", ["children": [2, 3]]),
                  node(2, "option", ["label": "Basil", "checked": true, "selected": true]), node(3, "option", ["label": "Thyme"])], focus: 2)
        #expect(try element(2) === basil)
        #expect(basil.accessibilityValue() as? NSNumber == 1)
        #expect(posted(.valueChanged, on: basil))
    }

    @Test func focusIsFollowedOnlyInTheSurfaceInUse() throws {
        let items = [node(1, "listbox", ["children": [2, 3]]), node(2, "option"), node(3, "option")]
        try show(items, focus: 2)
        #expect(posted(.focusedUIElementChanged, on: try element(2)))
        try show(items, focus: 2)
        #expect(program.posted.isEmpty)
        try show(items, focus: 3)
        #expect(posted(.focusedUIElementChanged, on: try element(3)))
        #expect(try element(3).isAccessibilityFocused() && !element(2).isAccessibilityFocused())
        program.isFocused = false
        try show(items, focus: 2)
        #expect(program.posted.isEmpty)
        #expect(try !element(2).isAccessibilityFocused())
    }

    @Test func liveRegionsAreAnnouncedWhenTheyChange() throws {
        let nodes = { (count: String, alert: [[String: Any]]) in
            [self.node(1, "group", ["children": [2] + alert.map { $0["id"]! }]), self.node(2, "status", ["label": count])] + alert
        }
        try show(nodes("1 result", []))
        #expect(program.announced == [])
        try show(nodes("2 results", []))
        #expect(program.announced == ["2 results"])
        try show(nodes("2 results", [node(3, "alert", ["children": [4]]), node(4, "text", ["label": "Failed"])]))
        #expect(program.announced == ["Failed"])
        program.announcements = #"[{"text":"Saved","assertive":false}]"#
        try show(nodes("2 results", []))
        #expect(program.announced == ["Saved"])
        program.isFocused = false
        try show(nodes("3 results", []))
        #expect(program.announced == [])
    }

    @Test func whatAProgramStartsWithIsNotAnnounced() throws {
        let nodes = { (alert: String) in
            [self.node(1, "group", ["children": [2, 3]]), self.node(2, "status", ["label": "Ready"]), self.node(3, "alert", ["label": alert])]
        }
        try show(nodes("Offline"))
        #expect(program.announced == [])
        try show(nodes("Offline"))
        #expect(program.announced == [])
        try show(nodes("Online"))
        #expect(program.announced == ["Online"])
    }

    /// For the innermost one.
    @Test func aChangeInsideSeveralLiveRegionsIsAnnouncedOnce() throws {
        let nodes = { (line: String, upload: String) in
            [self.node(1, "group", ["children": [2]]), self.node(2, "log", ["live": "polite", "children": [3, 4]]),
             self.node(3, "text", ["label": line]), self.node(4, "text", ["live": "assertive", "label": upload])]
        }
        try show(nodes("Started", "40%"))
        try show(nodes("Started", "50%"))
        #expect(program.announced == ["50%"])
        try show(nodes("Nearly done", "50%"))
        #expect(program.announced == ["Nearly done"])
        try show(nodes("Done", "100%"))
        #expect(program.announced == ["Done, 100%"])
        // One of them is urgent.
        #expect(program.interrupted.last == "Done, 100%")
    }

    /// As browsers say it.
    @Test func buttonsSayWhatTheyOpen() throws {
        let hasPopup = NSAccessibility.Attribute(rawValue: "AXHasPopup"), popupValue = NSAccessibility.Attribute(rawValue: "AXPopupValue")
        try show([node(1, "group", ["children": [2, 3, 4, 5]]), node(2, "button", ["label": "Sort", "expanded": false, "has_popup": "menu"]),
                  node(3, "button", ["label": "Save"]), node(4, "button", ["label": "Bold", "pressed": true, "has_popup": "dialog"]),
                  node(5, "menuitem", ["label": "Recent", "has_popup": "menu"])])
        for (id, role, popup) in [(2, .popUpButton, "menu"), (3, .button, nil), (4, .checkBox, "dialog"), (5, .menuItem, "menu")]
            as [(UInt32, NSAccessibility.Role, String?)] {
            let element = try element(id)
            #expect(element.accessibilityRole() == role)
            #expect(element.accessibilityAttributeNames().contains(hasPopup) == (popup != nil))
            #expect(element.accessibilityAttributeNames().contains(popupValue) == (popup != nil))
            #expect(element.accessibilityAttributeValue(hasPopup) as? Bool == (popup == nil ? nil : true))
            #expect(element.accessibilityAttributeValue(popupValue) as? String == popup)
        }
    }

    @Test func countsWaitForATickedItem() throws {
        var waiting: [() -> Void] = []
        presenter.later = { waiting.append($1) }
        defer { presenter.later = { $1() } }
        func show(_ basil: Bool, _ thyme: Bool, _ text: String, focus: Int = 2, role: String = "status") throws {
            waiting = []
            try self.show([node(1, "listbox", ["children": [2, 3, 4]]), node(2, "option", ["label": "Basil", "checked": basil]),
                           node(3, "option", ["label": "Thyme", "checked": thyme]), node(4, role, ["label": text])], focus: focus)
        }
        try show(false, false, "0 packed")
        try show(true, false, "1 packed")
        #expect(program.announced == [] && waiting.count == 1)
        waiting.forEach { $0() }
        #expect(program.announced == ["1 packed"])
        // Neither a count by itself nor one with another item's state waits.
        try show(true, false, "one packed")
        #expect(program.announced == ["one packed"])
        try show(true, true, "2 packed")
        #expect(program.announced == ["2 packed"])
        try show(true, true, "2 packed", focus: 3)
        #expect(waiting.isEmpty)
        // An old count isn't said.
        try show(true, false, "1 packed", focus: 3)
        let old = waiting
        try show(true, true, "2 packed", focus: 3)
        old.forEach { $0() }
        #expect(program.announced == [])
        // An alert would cut "checked" off as well, so it waits, but not without a tick.
        try show(true, true, "Full", focus: 3, role: "alert")
        #expect(program.announced == ["Full"])
        try show(true, false, "Not full", focus: 3, role: "alert")
        #expect(program.announced == [] && waiting.count == 1)
        waiting.forEach { $0() }
        #expect(program.announced == ["Not full"] && program.interrupted == ["Full"])
    }

    @Test func aStatusWaitsForTheFocusToMove() throws {
        var waiting: [() -> Void] = []
        presenter.later = { waiting.append($1) }
        defer { presenter.later = { $1() } }
        func show(_ focus: Int, _ text: String, role: String = "status", menu: String = "File") throws {
            try self.show([
                node(1, "group", ["children": [2, 3, 5]]), node(2, "button", ["label": "Actions"]),
                node(3, "menu", ["label": menu, "children": [4, 6]]), node(4, "menuitem", ["label": "Open"]),
                node(5, role, ["label": text]), node(6, "menuitem", ["label": "Save"])], focus: focus)
        }
        func wait() -> [String] {
            let due = waiting
            waiting = []
            program.announced = []
            due.forEach { $0() }
            return program.announced
        }
        try show(2, "Ready")
        _ = wait()
        // After what has the focus now, and once.
        try show(4, "Ready")
        #expect(wait() == ["File"])
        try show(2, "Opened")
        #expect(program.announced == [])
        #expect(wait() == ["Opened"])
        #expect(wait() == [])
        // In one with the name of the place, as VoiceOver only says the last of two.
        try show(4, "Choose")
        #expect(program.announced == [])
        #expect(wait() == ["File, Choose"])
        // Without a move it's said right away.
        try show(4, "Hurry")
        #expect(program.announced == ["Hurry"] && wait() == [])
        // If the focus moves on, it waits again and isn't lost.
        try show(6, "Two left")
        let first = waiting
        waiting = []
        try show(4, "Two left")
        first.forEach { $0() }
        #expect(program.announced == [])
        #expect(wait() == ["Two left"])
        // One that has changed since isn't said, not even if it changes back.
        try show(6, "Saving")
        try show(6, "Saved")
        #expect(program.announced == ["Saved"])
        try show(6, "Saving")
        #expect(program.announced == ["Saving"])
        #expect(wait() == [])
        // So does an alert, and nothing is held for a surface that isn't in use.
        try show(4, "Fine", role: "alert")
        _ = wait()
        try show(6, "Failed", role: "alert")
        #expect(program.announced == [])
        #expect(wait() == ["Failed"])
        try show(6, "Failed again", role: "alert")
        #expect(program.announced == ["Failed again"] && wait() == [])
        try show(6, "Ready")
        _ = wait()
        program.isFocused = false
        try show(4, "Elsewhere")
        program.isFocused = true
        #expect(wait() == [])
    }

    @Test func menuItemsHaveAMarkIfTheyCanBeChecked() throws {
        let attribute = NSAccessibility.Attribute(rawValue: "AXMenuItemMarkChar")
        func mark(_ role: String, _ checked: Any?) throws -> String? {
            try show([node(1, "menu", ["children": [2]]), node(2, role, ["label": "Word Wrap", "checked": checked ?? NSNull()])], focus: 2)
            let item = try element(2)
            let value = item.accessibilityAttributeValue(attribute) as? String
            #expect(item.accessibilityAttributeNames().contains(attribute) == (value != nil))
            return value
        }
        for role in ["menuitemcheckbox", "menuitemradio"] {
            #expect(try mark(role, true) == "✓")
            #expect(try mark(role, false) == "")
            #expect(try posted(.valueChanged, on: element(2)))
        }
        #expect(try mark("menuitemcheckbox", "mixed") == "-")
        // Others have none: an ordinary item, and what isn't in a menu.
        #expect(try mark("menuitem", nil) == nil)
        #expect(try mark("checkbox", true) == nil)
    }

    @Test func errorsAndBusyStatesAreReported() throws {
        let invalid = NSAccessibility.Attribute(rawValue: "AXInvalid")
        let busy = NSAccessibility.Attribute(rawValue: "AXElementBusy")
        let multiselectable = NSAccessibility.Attribute(rawValue: "AXIsMultiSelectable")
        func show(field: [String: Any] = [:], list: [String: Any] = [:]) throws -> (SemanticTreeElement, SemanticTreeElement) {
            try self.show([node(1, "group", ["children": [2, 3]]),
                      node(2, "textbox", ["label": "Port", "value": "80a"].merging(field) { $1 }),
                      node(3, "listbox", ["label": "Hosts"].merging(list) { $1 })], focus: 2)
            return (try element(2), try element(3))
        }

        let (field, list) = try show()
        for element in [field, list] {
            #expect(element.accessibilityAttributeNames().contains(invalid) && element.accessibilityAttributeNames().contains(busy))
            #expect(element.accessibilityAttributeValue(invalid) as? String == "false")
            #expect(element.accessibilityAttributeValue(busy) as? Bool == false)
        }
        // Only something with rows can have several of them selected.
        #expect(list.accessibilityAttributeNames().contains(multiselectable))
        #expect(list.accessibilityAttributeValue(multiselectable) as? Bool == false)
        #expect(!field.accessibilityAttributeNames().contains(multiselectable))
        #expect(field.accessibilityAttributeValue(multiselectable) == nil)

        _ = try show(field: ["invalid": true])
        #expect(field.accessibilityAttributeValue(invalid) as? String == "true")
        #expect(list.accessibilityAttributeValue(invalid) as? String == "false")
        #expect(posted(.invalidStatusChanged, on: field) && !posted(.invalidStatusChanged, on: list))
        #expect(!posted(.elementBusyChanged, on: field) && !posted(.elementBusyChanged, on: list))

        // It's still invalid, which isn't news.
        _ = try show(field: ["invalid": true], list: ["busy": true, "multiselectable": true])
        #expect(list.accessibilityAttributeValue(busy) as? Bool == true)
        #expect(field.accessibilityAttributeValue(busy) as? Bool == false)
        #expect(list.accessibilityAttributeValue(multiselectable) as? Bool == true)
        #expect(posted(.elementBusyChanged, on: list) && !posted(.elementBusyChanged, on: field))
        #expect(!posted(.invalidStatusChanged, on: field) && !posted(.invalidStatusChanged, on: list))

        _ = try show()
        #expect(field.accessibilityAttributeValue(invalid) as? String == "false")
        #expect(list.accessibilityAttributeValue(busy) as? Bool == false)
        #expect(list.accessibilityAttributeValue(multiselectable) as? Bool == false)
        #expect(posted(.invalidStatusChanged, on: field) && !posted(.invalidStatusChanged, on: list))
        #expect(posted(.elementBusyChanged, on: list) && !posted(.elementBusyChanged, on: field))
    }

    /// VoiceOver heeds neither the attributes nor the notifications, so the words are
    /// in the content, and are announced for the element that the user is in.
    @Test func errorsAndBusyStatesAreSaid() throws {
        let (invalid, busy) = (SemanticWords.invalid, SemanticWords.busy)
        func show(_ fields: [String: Any] = [:], alert: String? = nil, focus: Int = 2) throws -> [String] {
            try self.show([node(1, "group", ["children": alert == nil ? [2, 3] : [2, 3, 4]]),
                      node(2, "textbox", ["label": "Port", "description": "A number"].merging(fields) { $1 }),
                      node(3, "textbox", ["label": "Host", "invalid": true])]
                + (alert.map { [node(4, "alert", ["label": $0])] } ?? []), focus: focus)
            return program.announced
        }
        func content(_ id: UInt32 = 2) throws -> [String] { try element(id).accessibilityCustomContent.map(\.value) }
        let both: [String: Any] = ["invalid": true, "busy": true]

        #expect(!invalid.isEmpty && !busy.isEmpty)
        _ = try show()
        #expect(try content() == ["A number"] && content(3) == [invalid])
        #expect(try show(both) == ["\(invalid), \(busy)"])
        #expect(try content() == [invalid, busy, "A number"])
        // Nothing is said when it ends.
        #expect(try show() == [])
        #expect(try content() == ["A number"])
        #expect(try show(["invalid": true]) == [invalid])
        // It's said once.
        #expect(try show(["invalid": true]) == [])
        #expect(try show(both) == [busy])
        #expect(try show() == [])
        // Of two announcements at once, VoiceOver only says the last.
        #expect(try show(["invalid": true], alert: "Not a port") == ["\(invalid), Not a port"])
        // Where the focus moves to, the content says it.
        #expect(try show(focus: 3) == [])
    }

    /// The website's Form With Errors example: Return
    /// finds two errors, a status counts them, and the focus stays on the first.
    @Test func anErrorAndAStatusAreOneAnnouncement() throws {
        func show(_ status: String, server: String? = nil, password: String? = nil) throws {
            func field(_ id: Int, _ label: String, _ error: String?) -> [String: Any] {
                node(id, "textbox", ["label": label, "value": "", "required": true, "invalid": error != nil, "description": error ?? NSNull()])
            }
            try self.show([node(1, "group", ["children": [2, 3, 4]]), field(2, "Server", server), field(3, "Password", password),
                      node(4, "status", ["label": status])], focus: 2)
        }
        try show("Not connected")
        try show("Not connected: 2 to fix", server: "Enter a server", password: "Enter a password")
        #expect(program.announced == ["\(SemanticWords.invalid), Enter a server, Not connected: 2 to fix"])
        #expect(program.interrupted == [])
        for id: UInt32 in [2, 3] { #expect(try posted(.invalidStatusChanged, on: element(id))) }
        // A second error elsewhere isn't about the field that the user is in.
        try show("Not connected: 1 to fix", password: "Enter a password")
        #expect(program.announced == ["Not connected: 1 to fix"])
    }

    /// VoiceOver only says the last of several at once.
    @Test func whatComesAtOnceIsOneAnnouncement() throws {
        let wait = keepTime()
        func show(_ count: String, _ state: String = "Ready", asks: [(String, Bool)] = [], checked: Bool = false, focus: Int = 2, role: String = "status") throws {
            program.announcements = String(decoding: try JSONSerialization.data(withJSONObject: asks.map { ["text": $0.0, "assertive": $0.1] as [String: Any] }), as: UTF8.self)
            try self.show([node(1, "group", ["children": [2, 3, 4, 5]]), node(2, "checkbox", ["label": "Basil", "checked": checked]),
                           node(3, "status", ["label": count]), node(4, role, ["label": state]), node(5, "button", ["label": "Other"])], focus: focus)
            program.announcements = nil
        }
        // What a program says as it starts comes after what has the focus.
        try show("0 packed", asks: [("Welcome", false)])
        #expect(program.announced == [])
        #expect(wait(5) == ["Welcome"])
        try show("1 packed", "Saved", asks: [("Synced", false), ("Shared", false)])
        #expect(program.announced == ["1 packed, Saved, Synced, Shared"] && program.interrupted == [])
        _ = wait(5)
        // It's urgent if any of it is, and the same words are said once.
        try show("2 packed", "Lost", asks: [("Lost", false)], role: "alert")
        #expect(program.interrupted == ["2 packed, Lost"] && program.announced == program.interrupted)
        _ = wait(5)
        try show("2 packed", "Found", asks: [("Hurry", true)])
        #expect(program.interrupted == ["Found, Hurry"])
        _ = wait(5)
        // All of it waits for "checked", and for an element that gets the focus.
        try show("3 packed", "Full", asks: [("Synced", false)], checked: true)
        #expect(program.announced == [])
        #expect(wait(5) == ["3 packed, Full, Synced"])
        try show("4 packed", "Full", asks: [("Hurry", true)], checked: true, focus: 5)
        #expect(program.announced == [])
        #expect(wait(0.1) == [])
        #expect(wait(5) == ["4 packed, Hurry"] && program.interrupted == [])
        // One that comes right after another waits until VoiceOver has begun on that.
        try show("5 packed", "Full", checked: true, focus: 5)
        #expect(program.announced == ["5 packed"])
        #expect(wait(0.05) == [])
        try show("5 packed", "Full", asks: [("Synced", false)], checked: true, focus: 5)
        #expect(program.announced == [])
        #expect(wait(5) == ["Synced"])
    }

    /// §12.7. The latest text is always said.
    @Test func liveRegionsThatChangeAllTheTimeAreLimited() throws {
        let wait = keepTime()
        func show(_ percent: Int, _ state: String = "Copying") throws -> [String] {
            try self.show([node(1, "group", ["children": [2, 3, 4]]), node(2, "button", ["label": "Stop"]),
                           node(3, "status", ["label": "\(percent)%"]), node(4, "status", ["label": state])], focus: 2)
            return program.announced
        }
        _ = try show(0)
        _ = wait(5)
        var said: [String] = []
        for percent in 1...60 { said += try show(percent, percent < 58 ? "Copying" : "Nearly done") + wait(0.05) }
        // Three seconds.
        #expect((9...13).contains(said.count))
        said += wait(5)
        #expect(said.last?.contains("60%") == true && said.contains { $0.contains("Nearly done") })
        #expect(Set(said).count == said.count)
        // It isn't slow after that.
        #expect(try show(61, "Nearly done") == ["61%"])
    }

    /// VoiceOver would drop the item that the user gets to for a count that's
    /// announced right away.
    @Test func aCountComesWithTheItem() throws {
        let wait = keepTime()
        var keyAt = 0.0
        let now = presenter.now
        presenter.sinceKey = { now() - keyAt }
        func show(_ value: String, _ items: [Int], active: Int, key: Bool = true) throws {
            if key { keyAt = now() }
            try self.show([node(1, "group", ["children": [2, 3, 4]]),
                           node(2, "searchbox", ["label": "Search", "value": value, "controls": [3], "active": active]),
                           node(3, "listbox", ["children": items]), node(4, "status", ["label": "\(active) of \(items.count)"])]
                + items.map { node($0, "option", ["label": "item \($0)"]) }, focus: 2)
        }
        try show("", [10, 11, 12], active: 10)
        #expect(wait(5) == ["item 10"])
        // Typing: once the user pauses.
        try show("s", [11, 12], active: 11)
        #expect(wait(0.1) == [] )
        try show("sk", [12], active: 12)
        #expect(program.announced == [] && wait(0.2) == [])
        #expect(wait(5) == ["item 12, 12 of 1"])
        // It's still the same item, and the count has changed.
        try show("s", [12, 13], active: 12)
        #expect(program.announced + wait(5) == ["12 of 2"])
        // The arrow keys: VoiceOver says the item itself.
        try show("s", [12, 13], active: 13)
        #expect(program.announced == [] && wait(0.1) == [])
        #expect(wait(5) == ["13 of 2"])
    }

    /// What's wrong is in the description, which can come from another node.
    @Test func theMessageComesWithTheError() throws {
        let invalid = SemanticWords.invalid
        func show(_ message: String?, by other: Bool = false, label: String = "Port", alert: String = "", hint: String? = nil) throws -> [String] {
            var field: [String: Any] = ["label": label, "invalid": message != nil]
            if other { field["described_by"] = [3] } else { field["description"] = message ?? hint }
            try self.show([node(1, "group", ["children": [2, 3, 4]]), node(2, "textbox", field), node(3, "text", ["label": message ?? hint ?? ""]),
                           node(4, "alert", ["label": alert])], focus: 2)
            return program.announced
        }
        for other in [false, true] {
            _ = try show(nil, by: other)
            #expect(try show("Not a number", by: other) == ["\(invalid), Not a number"])
            #expect(try show("Not a number", by: other) == [])
            // The user tried again, and it's something else.
            #expect(try show("Too high", by: other) == ["Too high"])
            #expect(try show(nil, by: other) == [])
            // An alert says it as well.
            #expect(try show("Too low", by: other, alert: "Port: Too low") == ["\(invalid), Port: Too low"])
            #expect(try show(nil, by: other) == [])
        }
        // A hint isn't what's wrong.
        #expect(try show(nil, hint: "A number") == [])
        #expect(try show("A number") == [invalid])
    }

    /// Shows something 10 ms after a key press or without one, 10 seconds after the last, and
    /// returns what was announced, with "!" where it cut off what was being said.
    func keyAnswers() -> (_ key: UInt16?, _ nodes: [[String: Any]], _ focus: Int) throws -> [String] {
        final class Keys { var at = -100.0 }
        let wait = keepTime(), keys = Keys(), presenter = presenter, program = program
        presenter.sinceKey = { presenter.now() - keys.at }
        return { key, nodes, focus in
            _ = wait(10)
            if let key {
                keys.at = presenter.now()
                presenter.keyPressed(key)
            }
            _ = wait(0.01)
            program.interrupted = []
            try self.show(nodes, focus: focus)
            // Announcements that don't wait are made at once.
            let atOnce = program.announced, interrupted = program.interrupted
            let later = wait(1)
            let all = interrupted + program.interrupted
            return (atOnce + later).map { all.contains($0) ? "!\($0)" : $0 }
        }
    }

    @Test func aNewDescriptionAnswersAKey() throws {
        let press = keyAnswers()
        func lines(_ text: String, key: UInt16? = 125, focus: Int = 2, role: String = "group", _ fields: [String: Any] = [:]) throws -> [String] {
            try press(key, [node(1, "document", ["children": [2, 3]]), node(2, role, ["label": "Log", "description": text].merging(fields) { $1 }),
                            node(3, "button", ["label": "Close"])], focus)
        }
        _ = try lines("lines 1 to 8 of 59")
        #expect(try lines("lines 2 to 9 of 59") == ["!lines 2 to 9 of 59"])
        #expect(try lines("lines 2 to 9 of 59") == [])
        // One that changes by itself, or that the user isn't at, or that VoiceOver reads on arrival.
        #expect(try lines("lines 3 to 10 of 59", key: nil) == [])
        #expect(try lines("lines 4 to 11 of 59", focus: 3) == [])
        #expect(try lines("lines 5 to 12 of 59") == [])
        // VoiceOver says what else is new, and what the user types.
        #expect(try lines("loud", role: "slider", ["num": 1]) == [])
        #expect(try lines("louder", role: "slider", ["num": 2]) == [])
        _ = try lines("2 letters left", key: 0, role: "textbox", ["value": "a"])
        #expect(try lines("1 letter left", key: 0, role: "textbox", ["value": "ab"]) == [])
    }

    @Test func aHeldKeySaysTheLastDescription() throws {
        let wait = keepTime(), presenter = presenter
        var keyAt = 0.0
        presenter.sinceKey = { presenter.now() - keyAt }
        try show([node(1, "group", ["description": "line 0"])])
        _ = wait(10)
        var said: [String] = []
        for line in 1...10 {
            keyAt = presenter.now()
            _ = wait(0.001)
            try show([node(1, "group", ["description": "line \(line)"])])
            said += program.announced + wait(0.03)
        }
        said += wait(1)
        #expect(said.first == "line 1")
        #expect(said.last == "line 10")
        #expect(said.count <= 4)
        #expect(Set(said).count == said.count)
    }

    /// VoiceOver doesn't read the value of a row.
    @Test func rowsSayWhetherTheyAreChecked() throws {
        let checked = SemanticWords.state("checked"), unchecked = SemanticWords.state("unchecked")
        let press = keyAnswers()
        func show(_ state: Any, key: UInt16? = 49, role: String = "treeitem", focus: Int = 2, status: String = "") throws -> [String] {
            try press(key, [node(1, role == "row" ? "table" : "tree", ["children": [2, 3, 4]]), node(2, role, ["label": "docs", "checked": state]),
                            node(3, role, ["label": "notes"]), node(4, "status", ["label": status])], focus)
        }
        for role in ["treeitem", "row"] {
            _ = try show(false, role: role)
            #expect(try element(2).accessibilityCustomContent.map(\.value).first == unchecked)
            #expect(try element(3).accessibilityCustomContent.allSatisfy { ![checked, unchecked].contains($0.value) })
            #expect(try show(true, role: role) == ["!\(checked)"])
            #expect(try element(2).accessibilityCustomContent.map(\.value).first == checked)
            #expect(try show("mixed", role: role) == ["!" + SemanticWords.state("mixedChecked")])
            // With what the program says about it, and by itself.
            #expect(try show(false, role: role, status: "0 selected") == ["!\(unchecked), 0 selected"])
            #expect(try show(true, key: nil, role: role, status: "0 selected") == [checked])
            // Not one that the user isn't at.
            #expect(try show(false, role: role, focus: 3, status: "0 selected") == [])
        }
    }

    /// VoiceOver would only read the letters that differ.
    @Test func aChoiceInAComboBoxIsReadWhole() throws {
        let press = keyAnswers(), program = program
        func show(_ value: String, key: UInt16? = 125, active: Int? = nil) throws -> [String] {
            var field: [String: Any] = ["label": "Color", "value": value, "sel": ["anchor": 0, "focus": 0]]
            field["active"] = active
            return try press(key, [node(1, "group", ["children": [2, 3]]), node(2, "combobox", field),
                                   node(3, "listbox", ["children": [4]]), node(4, "option", ["label": "blue"])], 2)
        }
        _ = try show("red")
        #expect(try show("green") == ["!green"])
        #expect(program.posted.contains { $0.1 == .valueChanged })
        // The program may say it too.
        program.announcements = #"[{"text":"blue","assertive":false}]"#
        #expect(try show("blue") == ["!blue"])
        program.announcements = nil
        // Typing is echoed, and one that changes by itself isn't an answer.
        #expect(try show("blues", key: 1) == [])
        #expect(try show("red", key: nil) == [])
        // VoiceOver reads the item.
        _ = try show("red", active: 4)
        #expect(try show("blue", active: 4) == [])
    }

    /// VoiceOver would read the line of the caret in the field that the focus leaves.
    @Test func aFieldThatTheFocusLeavesKeepsQuiet() throws {
        func show(_ caret: Int, focus: Int) throws {
            try self.show([node(1, "group", ["children": [2, 3]]), node(2, "textbox", ["label": "Name", "value": "Ada", "sel": ["anchor": caret, "focus": caret]]),
                           node(3, "textbox", ["label": "City", "value": "", "sel": ["anchor": 0, "focus": 0]])], focus: focus)
        }
        try show(3, focus: 2)
        try show(0, focus: 3)
        #expect(!posted(.selectedTextChanged, on: try element(2)))
        #expect(posted(.focusedUIElementChanged, on: try element(3)))
        // One that the user wasn't at, and the one that the user is at.
        try show(1, focus: 3)
        #expect(posted(.selectedTextChanged, on: try element(2)))
        try show(1, focus: 2)
        try show(2, focus: 2)
        #expect(posted(.selectedTextChanged, on: try element(2)))
    }

    /// VoiceOver's cursor passes over a group that has a value and no name.
    @Test func liveRegionsAreNamedAfterTheirText() throws {
        func label(_ role: String, _ fields: [String: Any]) throws -> String? {
            try show([node(1, "group", ["children": [2, 3]]), node(2, role, fields), node(3, "text", ["label": "Oven"])])
            return try element(2).accessibilityLabel()
        }
        for (role, more) in [("status", [:]), ("alert", [:]), ("log", ["live": "polite"]), ("group", ["live": "assertive"])] as [(String, [String: Any])] {
            func with(_ fields: [String: Any]) throws -> String? { try label(role, fields.merging(more) { $1 }) }
            #expect(try with(["label": "Ready"]) == "Ready")
            #expect(try with(["value": "Ready"]) == "Ready")
            #expect(try with(["label": "State", "value": "Ready"]) == "State, Ready")
            #expect(try with(["label": "State", "value": "Ready", "protected": true]) == "State")
            #expect(try with(["labelled_by": [3], "value": "Ready"]) == "Oven, Ready")
            // It's announced, so it isn't a new title too.
            _ = try with(["value": "Ready"])
            _ = try with(["value": "Done"])
            #expect(try !posted(.titleChanged, on: element(2)) && posted(.valueChanged, on: element(2)))
        }
        // A static text is read from its value, and a button only has its name.
        #expect(try label("text", ["label": "40%", "live": "polite"]) == nil)
        #expect(try label("button", ["label": "Stop", "live": "polite"]) == "Stop")
    }

    /// The time is up: the button that the user is on turns from Pause into Start.
    @Test func aStatusComesWithANewName() throws {
        let wait = keepTime()
        var keyAt = 0.0
        let now = presenter.now
        presenter.sinceKey = { now() - keyAt }
        func show(_ name: String, _ state: String, role: String = "status") throws -> [String] {
            try self.show([node(1, "group", ["children": [2, 3]]), node(2, "button", ["label": name]), node(3, role, ["label": state])], focus: 2)
            return program.announced
        }
        for role in ["status", "alert"] {
            _ = try show("Pause", "", role: role)
            _ = wait(20)
            #expect(try show("Start", "Your tea is ready", role: role) == [])
            #expect(wait(2) == ["Start, Your tea is ready"])
            #expect(program.interrupted.count == (role == "alert" ? 1 : 0))
            // It's a while until the next name is said without a key press, so this doesn't wait for it.
            #expect(try show("Again", "Cold", role: role) == ["Cold"])
            _ = wait(20)
        }
        // The name can change back before it's said.
        _ = try show("Pause", "")
        _ = wait(20)
        #expect(try show("Start", "Ready") == [])
        #expect(try show("Pause", "Ready") == [])
        #expect(wait(5) == ["Ready"])
        // After a key press, one name comes soon after another.
        keyAt = now()
        _ = try show("Start", "Paused")
        #expect(wait(0.2) == ["Start, Paused"])
        keyAt = now()
        #expect(try show("Pause", "Running") == [])
        #expect(wait(1) == ["Pause, Running"])
    }

    /// It isn't said when it changes, so it would be old news.
    @Test(arguments: ["code", "note", "log", "timer"])
    func aNewNameComesWithoutTheText(role: String) throws {
        let wait = keepTime()
        func show(_ name: String, _ text: String) throws -> [String] {
            try self.show([node(1, "group", ["children": [2]]), node(2, role, ["label": name, "value": text])], focus: 2)
            return program.announced + wait(10)
        }
        _ = try show("Build", "0:01")
        #expect(try show("Build", "0:02") == [])
        #expect(try show("Tests", "0:02") == ["Tests"])
    }

    @Test func aNewNameComesWithADescriptionFromOthers() throws {
        let wait = keepTime()
        func show(_ name: String, _ hint: String) throws {
            try self.show([node(1, "group", ["children": [2, 3]]), node(2, "button", ["label": name, "described_by": [3]]), node(3, "text", ["label": hint])], focus: 2)
        }
        try show("Play", "Paused at 1:20")
        _ = wait(10)
        try show("Pause", "Side B")
        #expect(wait(10) == ["Pause, Side B"])
    }

    /// The platform's value is the state or the level of these.
    @Test func aValueBesideAStateIsInTheContent() throws {
        for (role, fields) in [("checkbox", ["checked": true]), ("button", ["pressed": false]), ("tab", ["selected": true]), ("heading", ["level": 2]),
                               ("option", ["checked": false])] as [(String, [String: Any])] {
            func content(_ more: [String: Any]) throws -> [String] {
                try show([node(1, role, ["label": "Wrap"].merging(fields) { $1 }.merging(more) { $1 })])
                return try element(1).accessibilityCustomContent.map(\.value)
            }
            #expect(try content(["value": "80 columns", "description": "For text"]) == ["80 columns", "For text"])
            #expect(try content(["value": "Wrap"]) == [])
            #expect(try content(["value": "80 columns", "protected": true]) == [])
        }
        // The platform says these itself.
        for role in ["textbox", "text", "button", "heading"] {
            try show([node(1, role, ["label": "Wrap", "value": "80 columns"])])
            #expect(try element(1).accessibilityCustomContent.isEmpty)
        }
        // VoiceOver reads neither the value nor the content of a menu item.
        try show([node(1, "menu", ["children": [2]]), node(2, "menuitemcheckbox", ["label": "Wrap", "value": "80", "description": "For text", "checked": true])])
        #expect(try element(2).accessibilityLabel() == "Wrap, 80, For text")
    }

    @Test func panelsAreIntroducedWhenTheFocusMovesIn() throws {
        let nodes = [
            node(1, "group", ["children": [2, 3]]),
            node(2, "listbox", ["label": "Files", "children": [4, 5]]), node(3, "listbox", ["label": "Branches", "children": [6]]),
            node(4, "option", ["label": "a.txt"]), node(5, "option", ["label": "b.txt"]), node(6, "option", ["label": "main"])]
        try show(nodes, focus: 4)
        #expect(program.announced == ["Files"])
        try show(nodes, focus: 5)
        #expect(program.announced == [])
        try show(nodes, focus: 6)
        #expect(program.announced == ["Branches"])
        // The list itself says its name.
        try show(nodes, focus: 2)
        #expect(program.announced == [])
    }

    @Test func aSearchSaysItsFirstResultWhenItOpens() throws {
        var time = 100.0, keyAt = 0.0
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { time += $0; $1() }
        func nodes(_ value: String, active: Int) -> [[String: Any]] {
            [node(1, "group", ["children": [2, 3]]), node(2, "combobox", ["label": "Search", "value": value, "active": active, "controls": [3]]),
             node(3, "listbox", ["label": "Results", "children": [4, 5]]),
             node(4, "option", ["label": "one", "pos": 1, "size": 2]), node(5, "option", ["label": "two", "pos": 2, "size": 2])]
        }
        func press(_ nodes: [[String: Any]], focus: Int) throws {
            time += 10
            keyAt = time
            try show(nodes, focus: focus)
        }
        try press(nodes("", active: 4), focus: 2)
        #expect(program.announced == ["one, 1 of 2"])
        try press(nodes("t", active: 5), focus: 2)
        #expect(program.announced == ["two, 2 of 2"])
        // The results can come after the field.
        try press(nodes("", active: 9), focus: 2)
        try press(nodes("", active: 4), focus: 2)
        #expect(program.announced == ["one, 1 of 2"])
        try press(nodes("t", active: 5), focus: 2)
        try press(nodes("t", active: 5), focus: 5)
        #expect(program.announced == ["Results"])
        // Typing takes the focus back, and is echoed.
        try press(nodes("tw", active: 5), focus: 2)
        #expect(program.announced == [])
    }

    @Test func aComboBoxIsATextFieldWhileTheUserIsInItsList() throws {
        let nodes = [node(1, "group", ["children": [2, 3]]), node(2, "combobox", ["label": "Fruit", "value": "b", "controls": [3]]),
                     node(3, "listbox", ["children": [4]]), node(4, "option", ["label": "Banana"])]
        let name = NSAccessibility.Role.comboBox.description(with: nil)
        try show(nodes, focus: 2)
        #expect(try element(2).accessibilityRole() == .comboBox)
        #expect(try element(2).accessibilityRoleDescription() == name)
        try show(nodes, focus: 4)
        #expect(try element(2).accessibilityRole() == .textField)
        #expect(try element(2).accessibilityRoleDescription() == name)
    }

    @Test func anItemIsSaidAgainAfterTyping() throws {
        func nodes(_ value: String) -> [[String: Any]] {
            [node(1, "group", ["children": [2, 3]]), node(2, "combobox", ["label": "Fruit", "value": value, "controls": [3]]),
             node(3, "listbox", ["label": "Matches", "children": [4, 5]]),
             node(4, "option", ["label": "Blackberry", "pos": 1, "size": 2]), node(5, "option", ["label": "Blueberry", "pos": 2, "size": 2])]
        }
        try show(nodes("b"), focus: 2)
        try show(nodes("b"), focus: 5)
        #expect(program.announced == ["Matches"])
        try show(nodes("bl"), focus: 2)
        #expect(program.announced == [])
        try show(nodes("bl"), focus: 5)
        #expect(program.announced == ["Blueberry, 2 of 2, Matches"])
        // Another item is said by VoiceOver itself.
        try show(nodes("b"), focus: 2)
        try show(nodes("b"), focus: 4)
        #expect(program.announced == ["Matches"])
        // So is the same one, within the list.
        try show(nodes("b"), focus: 5)
        try show(nodes("b"), focus: 4)
        #expect(program.announced == [])
    }

    @Test func openFoldersSayWhatIsInThem() throws {
        try show([
            node(1, "tree", ["children": [2, 3, 4, 5, 6]]),
            node(2, "treeitem", ["label": "src", "level": 1, "expanded": true]), node(3, "treeitem", ["label": "a", "level": 2, "expanded": true]),
            node(4, "treeitem", ["label": "b", "level": 3]), node(5, "treeitem", ["label": "c", "level": 2]), node(6, "treeitem", ["label": "d", "level": 1])])
        func rows(_ id: UInt32) throws -> [UInt32]? {
            (try element(id).accessibilityDisclosedRows() as? [SemanticTreeElement])?.map(\.node.id)
        }
        #expect(try rows(2) == [3, 5])
        #expect(try rows(3) == [4])
        #expect(try rows(6) == [])
        #expect(try element(5).accessibilityDisclosedByRow() as? SemanticTreeElement === element(2))
        #expect(try element(6).accessibilityDisclosedByRow() == nil)
    }

    /// VoiceOver only says that a row opens or closes if it's directly in the outline.
    @Test func nestedRowsAreLikeAFlatList() throws {
        func files(open: Bool, current: UInt32, grouped: Bool = false) -> [[String: Any]] {
            let inside: [UInt32] = open ? [4, 5] : []
            return [
                node(1, "tree", ["label": "Files", "children": [2, 7]]),
                node(2, "treeitem", ["label": "src", "expanded": true, "pos": 1, "size": 2, "children": [3, 6, 8]]),
                node(3, "treeitem", ["label": "components", "expanded": open, "selected": current == 3, "pos": 1, "size": 2,
                                     "children": grouped && open ? [9] : inside]),
                node(4, "treeitem", ["label": "button", "selected": current == 4]), node(5, "treeitem", ["label": "menu"]),
                node(6, "treeitem", ["label": "app", "pos": 2, "size": 2]), node(7, "treeitem", ["label": "README", "pos": 2, "size": 2]),
                node(8, "button", ["label": "Delete"])] + (grouped && open ? [node(9, "group", ["children": inside])] : [])
        }
        try show(files(open: false, current: 3), focus: 3)
        #expect(ids(try element(1).accessibilityChildren()) == [2, 3, 6, 7])
        #expect(ids(try element(1).accessibilityRows()) == [2, 3, 6, 7])
        #expect(ids(try element(2).accessibilityChildren()) == [8])
        #expect(try element(3).accessibilityParent() as? SemanticTreeElement === element(1))
        #expect(try element(8).accessibilityParent() as? SemanticTreeElement === element(2))

        for grouped in [false, true] {
            try show(files(open: false, current: 3), focus: 3)
            try show(files(open: true, current: 3, grouped: grouped), focus: 3)
            #expect(posted(.rowExpanded, on: try element(3)))
            #expect(ids(try element(1).accessibilityChildren()) == [2, 3, 4, 5, 6, 7])
            #expect(ids(try element(3).accessibilityChildren()) == [])
            #expect(ids(try element(3).accessibilityDisclosedRows() as? [Any]) == [4, 5])
            #expect(try element(4).accessibilityParent() as? SemanticTreeElement === element(1))
            #expect(try element(4).accessibilityDisclosedByRow() as? SemanticTreeElement === element(3))
            #expect(try [2, 3, 4, 7].map { try element($0).accessibilityDisclosureLevel() } == [0, 1, 2, 0])
            // The program doesn't say how deep they are, but VoiceOver can still ask.
            for selector in [#selector(SemanticTreeElement.accessibilityDisclosureLevel), #selector(SemanticTreeElement.accessibilityDisclosedRows),
                             #selector(SemanticTreeElement.accessibilityDisclosedByRow)] {
                #expect(try element(4).isAccessibilitySelectorAllowed(selector))
                #expect(try !element(8).isAccessibilitySelectorAllowed(selector))
            }
            #expect(try [2, 3, 4, 5, 6, 7].map { try element($0).accessibilityIndex() } == [0, 1, 2, 3, 4, 5])

            // The outline's selection changes, and not the folder's.
            try show(files(open: true, current: 4, grouped: grouped), focus: 4)
            #expect(posted(.selectedRowsChanged, on: try element(1)))
            #expect(!posted(.selectedChildrenChanged, on: try element(2)))
            #expect(!posted(.selectedChildrenChanged, on: try element(3)))
            try show(files(open: false, current: 3), focus: 3)
            #expect(posted(.rowCollapsed, on: try element(3)))
        }
    }

    /// The ids of a list of elements that assistive technology gets.
    private func ids(_ elements: [Any]?) -> [UInt32]? {
        (elements as? [SemanticTreeElement])?.map(\.node.id)
    }

    @Test(arguments: [true, false]) func cellsHaveHeaders(_ placed: Bool) throws {
        func cell(_ id: Int, _ role: String, _ row: Int, _ col: Int) -> [String: Any] {
            node(id, role, placed ? ["label": "\(id)", "row": row, "col": col] : ["label": "\(id)"])
        }
        try show([
            node(1, "grid", ["children": [10, 20, 30], "rows": 3, "cols": 2]),
            node(10, "row", ["children": [11, 12]]), cell(11, "columnheader", 0, 0), cell(12, "columnheader", 0, 1),
            node(20, "row", ["children": [21, 22]]), cell(21, "rowheader", 1, 0), cell(22, "gridcell", 1, 1),
            node(30, "row", ["children": [31, 32]]), cell(31, "rowheader", 2, 0), cell(32, "gridcell", 2, 1)])
        let columns = #selector(SemanticTreeElement.accessibilityColumnHeaderUIElements)
        let rows = #selector(SemanticTreeElement.accessibilityRowHeaderUIElements)
        #expect(ids(try element(1).accessibilityColumnHeaderUIElements()) == [11, 12])
        #expect(ids(try element(1).accessibilityRowHeaderUIElements()) == [21, 31])
        #expect(ids(try element(32).accessibilityColumnHeaderUIElements()) == [12])
        #expect(ids(try element(32).accessibilityRowHeaderUIElements()) == [31])
        #expect(ids(try element(31).accessibilityColumnHeaderUIElements()) == [11])
        #expect(try element(32).isAccessibilitySelectorAllowed(columns))
        #expect(try element(32).isAccessibilitySelectorAllowed(rows))
        // No header is its own, and rows have none.
        #expect(try !element(31).isAccessibilitySelectorAllowed(rows))
        #expect(try !element(12).isAccessibilitySelectorAllowed(columns))
        #expect(try !element(12).isAccessibilitySelectorAllowed(rows))
        #expect(try !element(30).isAccessibilitySelectorAllowed(columns))
        #expect(try element(32).accessibilityRowIndexRange() == NSRange(location: 2, length: 1))
        #expect(try element(32).accessibilityColumnIndexRange() == NSRange(location: 1, length: 1))
        #expect(try element(1).accessibilityCell(forColumn: 1, row: 2) as? SemanticTreeElement === element(32))
        #expect(try element(1).accessibilityCell(forColumn: 2, row: 2) == nil)
    }

    @Test func headersFollowTheTable() throws {
        // A long table that has scrolled, two header rows, and a table in a cell.
        func show(_ rows: [Int]) throws {
            try self.show([
                node(1, "table", ["children": rows, "rows": 50001]), node(2, "rowgroup", ["children": [10, 20]]),
                node(10, "row", ["children": [11, 12]]), node(11, "columnheader"), node(12, "columnheader"),
                node(20, "row", ["children": [21, 22]]), node(21, "columnheader"), node(22, "columnheader"),
                node(30, "row", ["children": [31, 32], "row": 900]), node(31, "cell"), node(32, "cell", ["children": [40]]),
                node(40, "table", ["children": [41]]), node(41, "row", ["children": [42]]), node(42, "cell")])
        }
        try show([2, 30])
        #expect(ids(try element(32).accessibilityColumnHeaderUIElements()) == [12, 22])
        #expect(try element(32).accessibilityRowIndexRange().location == 900)
        #expect(ids(try element(42).accessibilityColumnHeaderUIElements()) == [])
        #expect(ids(try element(1).accessibilityRowHeaderUIElements()) == [])
        try show([30])
        #expect(ids(try element(32).accessibilityColumnHeaderUIElements()) == [])
        #expect(try !element(32).isAccessibilitySelectorAllowed(#selector(SemanticTreeElement.accessibilityColumnHeaderUIElements)))
    }

    @Test func aCellComesWithItsNewHeaders() throws {
        var later: [() -> Void] = []
        presenter.later = { later.append($1) }
        func show(_ focus: Int, first: Int = 1, email: String = "Email") throws -> [String] {
            let rows = [first, first + 1].map { row in
                [node(row * 10, "row", ["children": [row * 10 + 1, row * 10 + 2, row * 10 + 3], "row": row]),
                 node(row * 10 + 1, "rowheader", ["label": "Name \(row)"]), node(row * 10 + 2, "gridcell", ["label": "Mail \(row)"]),
                 node(row * 10 + 3, "gridcell", ["label": "City \(row)", "description": "Capital"])]
            }
            try self.show([
                node(1, "group", ["children": [2, 9]]), node(9, "button", ["label": "Close"]),
                node(2, "grid", ["children": [3, first * 10, first * 10 + 10], "rows": 9, "cols": 3]),
                node(3, "row", ["children": [4, 5, 6], "row": 0]), node(4, "columnheader", ["label": "Name"]),
                // A header's text can be inside it.
                node(5, "columnheader", ["children": [7]]), node(7, "text", ["value": email]), node(6, "columnheader", ["label": "City"])]
                + rows.flatMap { $0 }, focus: focus)
            return try element(UInt32(focus)).accessibilityCustomContent.map(\.value)
        }
        #expect(try show(12) == ["Email, Name 1"])
        #expect(try show(13) == ["City", "Capital"])
        #expect(try show(23) == ["Name 2", "Capital"])
        // Nothing else has them, and they stay for a moment.
        #expect(try element(12).accessibilityCustomContent.isEmpty)
        #expect(try show(23) == ["Name 2", "Capital"])
        // What's left from the cells before doesn't take them away, but then
        // they go, and an update doesn't bring them back.
        later.dropLast().forEach { $0() }
        #expect(try show(23) == ["Name 2", "Capital"])
        later.last?()
        #expect(try show(23) == ["Capital"])
        // A header isn't its own.
        #expect(try show(21) == ["Name"])
        #expect(try show(11) == [])
        #expect(try show(5) == [])
        // To another row and column at once, and then the header changes.
        #expect(try show(22) == ["Name 2"])
        #expect(try show(13) == ["City, Name 1", "Capital"])
        #expect(try show(12) == ["Email"])
        #expect(try show(12, email: "Address") == ["Address"])
        // The table scrolls, and the cell that had the focus is gone.
        #expect(try show(32, first: 3) == ["Email, Name 3"])
        #expect(try show(42, first: 3) == ["Name 4"])
        // Coming back is like the first time.
        #expect(try show(9, first: 3) == [])
        #expect(try show(42, first: 3) == ["Email, Name 4"])
        program.isFocused = false
        #expect(try show(42, first: 3) == ["Email, Name 4"])
        program.isFocused = true
        #expect(try show(43, first: 3) == ["City, Name 4", "Capital"])
    }

    @Test(arguments: [true, false]) func aTableOfNamedRowsIsAnOutline(_ named: Bool) throws {
        func show(_ current: Int, focus: Int? = nil) throws {
            try self.show([
                node(1, "grid", ["children": [2, 10, 20], "rows": 3, "cols": 1]),
                node(2, "row", ["children": [3]]), node(3, "columnheader", ["label": "Name"])]
                + [10, 20].flatMap { id in
                    [node(id, "row", ["children": [id + 1], "selected": id == current].merging(named ? ["label": "Row \(id)"] : [:]) { $1 }),
                     node(id + 1, "gridcell", ["label": "Cell \(id)"])]
                }, focus: focus ?? current)
        }
        try show(10)
        #expect(try element(1).accessibilityRole() == (named ? .outline : .table))
        #expect(try element(10).accessibilityRole() == .row)
        #expect(try element(10).accessibilitySubrole() == .tableRow)
        // The cells stay in the row, with their headers.
        #expect(ids(try element(10).accessibilityChildren()) == [11])
        #expect(ids(try element(11).accessibilityColumnHeaderUIElements()) == [3])
        #expect(try element(1).accessibilityCell(forColumn: 0, row: 2) as? SemanticTreeElement === element(21))
        // The focus says which row it is, so the selection doesn't have to.
        try show(20)
        #expect(posted(.focusedUIElementChanged, on: try element(20)))
        #expect(posted(.selectedRowsChanged, on: try element(1)) == !named)
        #expect(ids(try element(1).accessibilitySelectedRows()) == [20])
        // The row with the focus stays, and another one is selected.
        try show(10, focus: 20)
        #expect(posted(.selectedRowsChanged, on: try element(1)))
    }

    @Test func otherNodesCanDescribeAField() throws {
        let nodes = { (fields: [String: Any]) in
            [self.node(1, "group", ["children": [2, 3]]), self.node(2, "textbox", ["label": "Instructions", "value": ""].merging(fields) { $1 }),
             self.node(3, "text", ["label": "Gate code or other information"])]
        }
        let read = { try self.element(2).accessibilityCustomContent.map(\.value) }
        try show(nodes(["described_by": [3]]), focus: 2)
        #expect(try read() == ["Gate code or other information"])
        // Its own description comes first.
        try show(nodes(["described_by": [3], "description": "Optional"]), focus: 2)
        #expect(try read() == ["Optional"])
        try show(nodes([:]), focus: 2)
        #expect(try read() == [])
    }

    @Test func thereIsALimitToTheTextOfOtherNodes() throws {
        let long = String(repeating: "a", count: 3000)
        try show([
            node(1, "group", ["children": [2, 3, 6]]),
            node(2, "textbox", ["label": "Notes", "value": "", "described_by": [3]]),
            node(3, "group", ["label": "Help", "children": [4, 5]]), node(4, "text", ["value": long]), node(5, "text", ["value": long]),
            node(6, "textbox", ["label": "Name", "value": "", "described_by": [4]])], focus: 2)
        let read = { (id: UInt32) in try #require(try self.element(id).accessibilityCustomContent.first?.value) }
        #expect(try read(2).hasPrefix("Help, aaa"))
        #expect(try read(2).count <= SemanticTreePresenter.relatedTextLimit + 2)
        #expect(try read(6) == long)
    }

    @Test func dialogsAreIntroducedOnceWhenTheFocusMovesIn() throws {
        let nodes = { (role: String, fields: [String: Any]) in
            [self.node(1, "group", ["children": [2, 3]]), self.node(2, "button", ["label": "Delete"]),
             self.node(3, role, ["children": [4, 5, 6]].merging(fields) { $1 }), self.node(4, "text", ["label": "Three files"]),
             self.node(5, "button", ["label": "Cancel"]), self.node(6, "dialog", ["label": "More", "children": [7]]), self.node(7, "button", ["label": "Help"])]
        }
        let named: [String: Any] = ["label": "Really", "description": "No way back"]
        try show(nodes("alertdialog", named), focus: 2)
        #expect(program.announced == [])
        try show(nodes("alertdialog", named), focus: 5)
        #expect(program.announced == ["Really, No way back, dialog"])
        // Not while the focus is in it, also when it comes back from an inner one.
        try show(nodes("alertdialog", named), focus: 4)
        #expect(program.announced == [])
        try show(nodes("alertdialog", named), focus: 7)
        #expect(program.announced == ["More, dialog"])
        try show(nodes("alertdialog", named), focus: 5)
        #expect(program.announced == [])
        // Again once it has been left.
        try show(nodes("alertdialog", named), focus: 2)
        #expect(program.announced == [])
        try show(nodes("alertdialog", named), focus: 5)
        #expect(program.announced == ["Really, No way back, dialog"])
        // Only an alert's description, and other nodes can give the texts.
        try show(nodes("dialog", named), focus: 2)
        try show(nodes("dialog", named), focus: 5)
        #expect(program.announced == ["Really, dialog"])
        try show(nodes("alertdialog", ["labelled_by": [2], "described_by": [4]]), focus: 2)
        try show(nodes("alertdialog", ["labelled_by": [2], "described_by": [4]]), focus: 5)
        #expect(program.announced == ["Delete, Three files, dialog"])
        // The platform reads the dialog when it has the focus itself.
        try show(nodes("alertdialog", named), focus: 2)
        try show(nodes("alertdialog", named), focus: 3)
        #expect(program.announced == [])
        program.isFocused = false
        try show(nodes("alertdialog", named), focus: 2)
        try show(nodes("alertdialog", named), focus: 5)
        #expect(program.announced == [])
        // Not if the focus has already left by the time it would be said.
        program.isFocused = true
        var waiting: [() -> Void] = []
        presenter.later = { waiting.append($1) }
        try show(nodes("alertdialog", named), focus: 2)
        try show(nodes("alertdialog", named), focus: 5)
        #expect(waiting.count == 1 && program.announced == [])
        try show(nodes("alertdialog", named), focus: 2)
        waiting.forEach { $0() }
        #expect(program.announced == [])
    }

    @Test func newNamesAreSaidWhereTheUserIs() throws {
        var time = 100.0, keyAt = 0.0
        var waiting: [(at: Double, run: () -> Void)] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { waiting.append((time + $0, $1)) }
        /// Lets time pass, and returns what was said.
        func wait(_ seconds: Double) -> [String] {
            program.announced = []
            let end = time + seconds
            while let next = waiting.indices.filter({ waiting[$0].at <= end }).min(by: { waiting[$0].at < waiting[$1].at }) {
                let timer = waiting.remove(at: next)
                time = timer.at
                timer.run()
            }
            time = end
            return program.announced
        }
        func button(_ label: String, _ fields: [String: Any] = [:], focus: Int = 2) throws {
            try show([node(1, "group", ["children": [2, 3]]), node(2, "button", ["label": label].merging(fields) { $1 }),
                      node(3, "button", ["label": "Other"])], focus: focus)
        }

        try button("Pause")
        #expect(wait(10) == [])
        try button("Play")
        #expect(program.announced == [])
        #expect(wait(1) == ["Play"])
        // Not again, and not when it's back before it would be said.
        try button("Play", ["description": "Space"])
        #expect(wait(10) == [])
        try button("Pause", ["description": "Space"])
        try button("Play", ["description": "Space"])
        #expect(wait(10) == [])
        // Nor where the user isn't, or when the focus moves there with it.
        try button("Stop", focus: 3)
        #expect(wait(10) == [])
        try button("Start", focus: 2)
        #expect(wait(10) == [])
        try button("Stop", focus: 2)
        try button("Stop", focus: 3)
        #expect(wait(10) == [])

        // A name that never settles is said now and then, with the last one said.
        try button("0%")
        _ = wait(10)
        var said: [String] = []
        for i in 1...100 {
            try button("\(i)%")
            said += wait(0.1)
        }
        said += wait(10)
        #expect(said.count == 3 && said.last == "100%")
        // Keys make it quicker, also for one that's already waiting.
        try button("a")
        #expect(wait(1) == ["a"])
        try button("b")
        #expect(wait(1) == [])
        keyAt = time
        try button("c")
        #expect(wait(0.2) == ["c"])
        #expect(wait(10) == [])

        // A row that has another item in it, focused or current.
        func rows(_ field: String, _ label: String, _ pos: Int) throws {
            try show([node(1, "group", ["children": [2, 3]]), node(2, field, ["label": "Find", "controls": [3], "active": 4]),
                      node(3, "listbox", ["children": [4]]), node(4, "option", ["label": label, "pos": pos, "size": 9])], focus: 2)
        }
        for field in ["searchbox", "listbox"] {
            try rows(field, "cedar", 3)
            _ = wait(10)
            try rows(field, "dune", 4)
            #expect(wait(1) == ["dune, 4 of 9"])
            _ = wait(10)
        }

        // Live regions already say it.
        try button("Low", ["live": "polite"])
        _ = wait(10)
        try button("High", ["live": "polite"])
        #expect(program.announced == ["High"])
        #expect(wait(10) == [])
    }

    @Test func aSuggestionIsSaidAfterTyping() throws {
        var time = 100.0, keyAt = 0.0
        var waiting: [(at: Double, run: () -> Void)] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { waiting.append((time + $0, $1)) }
        func wait(_ seconds: Double) -> [String] {
            program.announced = []
            let end = time + seconds
            while let next = waiting.indices.filter({ waiting[$0].at <= end }).min(by: { waiting[$0].at < waiting[$1].at }) {
                let timer = waiting.remove(at: next)
                time = timer.at
                timer.run()
            }
            time = end
            return program.announced
        }
        /// Shows a field and its suggestions, as ids and names, the first of
        /// which is current unless another is. Returns whether the platform is
        /// told of another item, which makes VoiceOver read it right away.
        func show(_ value: String, _ items: [(Int, String)], active: Int? = nil, key: Bool = true, live: Bool = false) throws -> Bool {
            if key { keyAt = time - 0.01 }
            let active = active ?? items.first?.0
            let options = items.enumerated().map { index, item in
                node(item.0, "option", ["label": item.1, "pos": index + 1, "size": items.count, "selected": item.0 == active])
            }
            try self.show([node(1, "group", ["children": [2, 3]]),
                           node(2, "combobox", ["label": "Search", "value": value, "controls": [3], "active": active.map { $0 as Any } ?? NSNull()]),
                           node(3, "listbox", ["label": "Results", "children": items.map(\.0), "live": live ? "polite" : NSNull()])] + options, focus: 2)
            return try posted(.selectedChildrenChanged, on: element(2)) || posted(.selectedChildrenChanged, on: element(3))
        }

        _ = try show("", [(4, "agents"), (5, "mcps"), (6, "skills")])
        #expect(wait(10) == ["agents, 1 of 3"])
        // New ids, and an item that was in the list already.
        #expect(try !show("m", [(7, "mcps"), (8, "models")]))
        #expect(program.announced == [])
        #expect(wait(10) == ["mcps, 1 of 2"])
        #expect(try !show("mo", [(8, "models")]))
        #expect(wait(10) == ["models, 1 of 1"])
        // The same item stays current, or gets another id.
        #expect(try !show("mod", [(8, "models")]))
        #expect(try !show("mode", [(9, "models")]))
        #expect(wait(10) == [])

        // The arrow keys move through the list, also if they fill it in.
        _ = try show("m", [(10, "mcps"), (11, "models")])
        _ = wait(10)
        #expect(try show("m", [(10, "mcps"), (11, "models")], active: 11))
        #expect(wait(10) == [])
        #expect(try show("mcps", [(10, "mcps"), (11, "models")], active: 10))
        #expect(wait(10) == [])

        // The items can come after the field.
        #expect(try !show("s", [(10, "mcps"), (11, "models")]))
        time += 0.3
        #expect(try !show("s", [(12, "skills")], key: false))
        #expect(wait(10) == ["skills, 1 of 1"])

        // Fast typing only has the latest one said, once, also when it gets
        // another name or the list goes away in between.
        #expect(try !show("st", [(13, "stats")]))
        #expect(wait(0.05) == [])
        #expect(try !show("sta", [(14, "status")]))
        #expect(wait(0.05) == [])
        #expect(try !show("star", [(14, "start")]))
        #expect(wait(10) == ["start, 1 of 1"])
        _ = try show("x", [])
        _ = wait(10)
        _ = try show("", [(15, "agents")])
        #expect(wait(0.05) == [])
        #expect(try !show("e", [(16, "exit")]))
        #expect(wait(10) == ["exit, 1 of 1"])

        // Live regions already say it.
        _ = try show("e", [(16, "exit")], live: true)
        _ = wait(10)
        _ = try show("h", [(17, "help")], live: true)
        #expect(program.announced == ["Results, help"])
        #expect(wait(10) == [])
    }

    @Test func aSuggestionWaitsUntilTheTypingPauses() throws {
        var time = 100.0, keyAt = 0.0
        var waiting: [(at: Double, run: () -> Void)] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { waiting.append((time + $0, $1)) }
        /// Lets time pass, and returns what was said and how long after the
        /// last key, in hundredths of a second.
        func wait(_ seconds: Double) -> [String] {
            let end = time + seconds
            var said: [String] = []
            while let next = waiting.indices.filter({ waiting[$0].at <= end }).min(by: { waiting[$0].at < waiting[$1].at }) {
                let timer = waiting.remove(at: next)
                time = timer.at
                program.announced = []
                timer.run()
                said += program.announced.map { "\($0) @\(Int(((time - keyAt) * 100).rounded()))" }
            }
            time = end
            return said
        }
        /// Presses a key, and shows what it did 20 ms later.
        func key(_ value: String, _ items: [(Int, String)], active: Int? = nil, focus: Int = 2) throws {
            keyAt = time
            time += 0.02
            try show(value, items, active: active, focus: focus)
        }
        func show(_ value: String, _ items: [(Int, String)], active: Int? = nil, focus: Int = 2) throws {
            let active = active ?? items.first?.0
            let options = items.enumerated().map { node($1.0, "option", ["label": $1.1, "pos": $0 + 1, "size": items.count]) }
            try self.show([node(1, "group", ["children": [2, 3, 9]]), node(9, "button", ["label": "Other"]),
                           node(2, "searchbox", ["label": "Search", "value": value, "controls": [3], "active": active.map { $0 as Any } ?? NSNull()]),
                           node(3, "listbox", ["label": "Results", "children": items.map(\.0)])] + options, focus: focus)
        }
        let all = [(10, "agents"), (11, "skills"), (12, "stats")], few = [(11, "skills"), (12, "stats")], one = [(11, "skills")]
        try show("", all)
        #expect(wait(10).count == 1)

        // One letter at a time.
        try key("s", few)
        #expect(wait(5) == ["skills, 1 of 2 @25"])
        // It was said already, so it isn't said again.
        try key("sk", one)
        #expect(wait(5) == [])

        // A burst that keeps the first suggestion, with new ids or the same.
        for ids in [[20, 21, 22], [30, 30, 30]] {
            try key("", all)
            _ = wait(5)
            for (id, value) in zip(ids, ["s", "sk", "ski"]) {
                try key(value, [(id, "skills")])
                #expect(wait(0.12) == [])
            }
            #expect(wait(5) == ["skills, 1 of 1 @25"])
        }
        // Another one with each letter, and a list that opens on the first.
        try key("", [])
        _ = wait(5)
        for (value, name) in [("s", "skills"), ("st", "stats"), ("sta", "status")] {
            try key(value, [(40, name)])
            #expect(wait(0.18) == [])
        }
        #expect(wait(5) == ["status, 1 of 1 @25"])

        // The next letter cuts it off, so it's said again.
        try key("", all)
        _ = wait(5)
        try key("s", few)
        #expect(wait(0.3) == ["skills, 1 of 2 @25"])
        try key("sk", one)
        #expect(wait(5) == ["skills, 1 of 1 @25"])
        // The items come after the next letter.
        try key("", all)
        _ = wait(5)
        try key("s", all)
        #expect(wait(0.05) == [])
        keyAt = time
        time += 0.02
        try show("s", few)
        #expect(!(try posted(.selectedChildrenChanged, on: element(2))))
        time += 0.02
        try show("sk", one)
        #expect(wait(5) == ["skills, 1 of 1 @25"])

        // Return, a list that closes and another focus cancel it.
        try key("", all)
        _ = wait(5)
        try key("s", few)
        #expect(wait(0.1) == [])
        keyAt = time
        #expect(wait(5) == [])
        // But it wasn't said then, so typing on does.
        try key("sk", one)
        #expect(wait(5) == ["skills, 1 of 1 @25"])
        for closes in [true, false] {
            try key("", all)
            _ = wait(5)
            try key("s", few)
            #expect(wait(0.1) == [])
            try key("s", closes ? [] : few, focus: closes ? 2 : 9)
            #expect(wait(5) == [])
        }

        // An arrow key moves on right away, also with a name that's reused.
        try key("", all)
        _ = wait(5)
        try key("s", few)
        _ = wait(5)
        try key("s", few, active: 12)
        #expect(try posted(.selectedChildrenChanged, on: element(2)))
        #expect(wait(5) == [])
        try key("s", [(11, "skills"), (12, "status")], active: 12)
        #expect(wait(5) == ["status @17"])
    }

    @Test func aNewNameInterruptsAfterAKeyPress() throws {
        var time = 100.0, keyAt = 0.0
        var waiting: [() -> Void] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { waiting.append($1) }
        /// Shows a button or something else 10 ms after a key press or without
        /// one, and returns what cut off the speech once everything was said.
        func show(_ label: String, key: Bool = true, role: String = "button", _ fields: [String: Any] = [:]) throws -> [String] {
            time += 10
            program.announced = []
            program.interrupted = []
            if key { keyAt = time - 0.01 }
            try self.show([node(1, "group", ["children": [2, 3]]), node(2, role, ["label": label].merging(fields) { $1 }),
                           node(3, "option", ["label": label])], focus: 2)
            time += 0.15
            let timers = waiting
            waiting = []
            timers.forEach { $0() }
            return program.interrupted
        }

        _ = try show("Play")
        #expect(try show("Pause") == ["Pause"])
        #expect(try show("Play") == ["Play"])
        // One that changes by itself waits its turn.
        #expect(try show("Pause", key: false) == [])
        #expect(program.announced == ["Pause"])
        // So does one that would cut off what else the key did.
        #expect(try show("Play", ["pressed": true]) == [])
        #expect(program.announced == ["Play"])
        program.announcements = #"[{"text":"Saved","assertive":false}]"#
        // Something else that came of the key is said along with it.
        #expect(try show("Pause", ["pressed": true]) == ["Pause, Saved"])
        program.announcements = nil
        #expect(try show("Play", ["pressed": true]) == ["Play"])
        // And the current item of a field, which would cut off the echo.
        _ = try show("cedar", role: "searchbox", ["active": 3])
        #expect(try show("dune", role: "searchbox", ["active": 3, "label": "Find"]) == [])
    }

    @Test func onlyAcceptedActionsAreOffered() throws {
        let nodes = [node(1, "button", ["actions": ["click", "focus", "set_value"], "custom_actions": [["id": 7, "label": "Stage"]]])]
        try show(nodes)
        let button = try element(1)
        #expect(button.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))
        #expect(!button.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformIncrement)))
        #expect(button.accessibilityPerformPress())
        #expect(!button.accessibilityPerformIncrement())
        let custom = try #require(button.accessibilityCustomActions()?.first)
        #expect(custom.name == "Stage" && custom.handler?() == true)
        // VoiceOver's cursor landing on a node isn't an action.
        button.setAccessibilityFocused(true)
        #expect(program.performed.map(\.0) == [1, 1])
        #expect(program.performed[0].1 == #"{"do":"click"}"#)
        #expect(program.performed[1].1.contains(#""id":7"#))

        program.accepts = #"{"numeric":false,"text":false}"#
        try show(nodes)
        #expect(!button.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))
        #expect(!button.accessibilityPerformPress() && button.accessibilityCustomActions() == nil)
    }

    /// VoiceOver's cursor can get to text that's scrolled out of view.
    @Test func whatTheCursorGetsToIsScrolledIntoView() throws {
        func show(_ shown: ClosedRange<Int>, _ more: [String: Any] = [:]) throws {
            try self.show([node(1, "region", ["children": [2, 3, 4, 5]])] + (2...4).map { id in
                node(id, "text", ["label": "Line \(id)"].merging(shown.contains(id) ? ["bounds": [0, id - shown.lowerBound, 10, 1]] : ["actions": ["scroll_into_view"]]) { $1 })
            } + [node(5, "textbox", ["label": "Message", "actions": ["focus", "set_value"]].merging(more) { $1 })], focus: 5)
        }
        let scroll = #"{"do":"scroll_into_view"}"#
        try show(3...4)
        let (above, shown, field) = (try element(2), try element(3), try element(5))
        // What's in view stays where it is, and nothing gets the program's focus.
        field.setAccessibilityFocused(true)
        shown.setAccessibilityFocused(true)
        #expect(program.performed.isEmpty)
        above.setAccessibilityFocused(false)
        #expect(program.performed.isEmpty)
        above.setAccessibilityFocused(true)
        #expect(program.performed.map(\.0) == [2] && program.performed.map(\.1) == [scroll])
        // VoiceOver may come to the same element again before and after the new tree.
        above.setAccessibilityFocused(true)
        try show(2...3)
        #expect(try element(2) === above && posted(.moved, on: above) && !posted(.moved, on: shown))
        #expect(!posted(.focusedUIElementChanged, on: above))
        above.setAccessibilityFocused(true)
        // The user scrolls on by themselves, which doesn't move the cursor.
        try show(3...4)
        above.setAccessibilityFocused(true)
        #expect(program.performed.count == 1)
        // Another visit is another landing.
        shown.setAccessibilityFocused(true)
        above.setAccessibilityFocused(true)
        #expect(program.performed.map(\.1) == [scroll, scroll])

        // Nothing is sent to a program that takes no actions.
        program.accepts = #"{"numeric":false,"text":false}"#
        try show(3...4)
        shown.setAccessibilityFocused(true)
        above.setAccessibilityFocused(true)
        #expect(program.performed.count == 2)
    }

    /// VoiceOver goes up and down by where things are.
    @Test func textOutOfViewIsAboveOrBelowTheView() throws {
        func text(_ id: Int, _ bounds: [Int]? = nil) -> [String: Any] {
            node(id, "text", ["label": "Line \(id)"].merging(bounds.map { ["bounds": $0] } ?? ["actions": ["scroll_into_view"]]) { $1 })
        }
        // It's near the top of the window, so that some are above that too.
        let view = [2, 1, 40, 4]
        func show(_ shown: [Int: [Int]]) throws {
            try self.show([node(1, "region", ["children": [2, 3], "bounds": view]),
                           node(2, "group", ["children": [4, 5]]), node(3, "group", ["children": [6, 7, 8, 9, 10], "bounds": view])]
                + (4...10).map { text($0, shown[$0]) })
        }
        try show([7: [4, 1, 30, 1], 8: [4, 3, 30, 1]])
        func frames(_ ids: ClosedRange<UInt32>) throws -> [NSRect] { try ids.map { try element($0).accessibilityFrame() } }
        let all = try frames(4...10)
        // Each is below the one before it, and the same height and width as a row on the screen.
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.minY >= $1.maxY })
        #expect(all.allSatisfy { $0.size == all[3].size && $0.minX == all[3].minX })
        let area = try element(3).accessibilityFrame()
        #expect(all[2].minY == area.maxY && all[5].maxY == area.minY)
        // The group that's out of view is around its two, and above the other one.
        #expect(try element(2).accessibilityFrame() == all[0].union(all[1]))
        // VoiceOver draws its outline before the program has scrolled, so what its cursor gets
        // to is at the edge that it comes in at. That's not for long if nothing happens.
        let reached = try element(5)
        reached.setAccessibilityFocused(true)
        #expect(reached.accessibilityFrame() == NSRect(x: all[1].minX, y: area.maxY - all[1].height, width: all[1].width, height: all[1].height))
        #expect(try element(4).accessibilityFrame() == all[0] && element(6).accessibilityFrame() == all[2])
        program.time += 2
        #expect(reached.accessibilityFrame() == all[1])
        // They move along when it scrolls. VoiceOver is told to look again, once.
        try show([4: [4, 1, 30, 1], 5: [4, 3, 30, 1]])
        #expect(program.posted.filter { $0.1 == .layoutChanged }.count == 1 && posted(.moved, on: reached) && program.announced.isEmpty)
        let scrolled = try frames(4...10)
        #expect(zip(scrolled, scrolled.dropFirst()).allSatisfy { $0.minY >= $1.maxY })
        // Without the action there's no way to get there, and it has no place.
        try self.show([node(1, "region", ["children": [2, 3], "bounds": view]), node(2, "text", ["label": "Far"]), text(3, [4, 1, 30, 1])])
        #expect(try element(2).accessibilityFrame() == element(1).accessibilityFrame())
    }

    @Test func textOutOfViewOffersToScrollThere() throws {
        try show([node(1, "region", ["children": [2, 3, 4]]),
                  node(2, "text", ["label": "Above", "actions": ["scroll_into_view"]]), node(3, "text", ["label": "Shown"]),
                  node(4, "button", ["label": "Run", "actions": ["click", "scroll_into_view"]])])
        let names = #selector(NSObject.accessibilityActionNames)
        let above = try element(2)
        #expect(above.responds(to: names) && above.accessibilityActionNames().map(\.rawValue) == ["AXScrollToVisible"])
        // A button would lose its press, and its cursor scrolls there anyway.
        #expect(try !element(3).responds(to: names) && !element(4).responds(to: names))
        above.accessibilityPerformAction(.init(rawValue: "AXScrollToVisible"))
        #expect(program.performed.map(\.1) == [#"{"do":"scroll_into_view"}"#])
        above.accessibilityPerformAction(.press)
        #expect(program.performed.count == 1)
        try element(4).setAccessibilityFocused(true)
        #expect(program.performed.map(\.0) == [2, 4] && program.performed.last?.1 == #"{"do":"scroll_into_view"}"#)
    }

    @Test func pressingWhatOnlyTakesTheFocusFocusesIt() throws {
        try show([node(1, "group", ["children": [2, 3]]),
                  node(2, "textbox", ["label": "Name", "actions": ["focus"]]), node(3, "textbox", ["label": "City"])])
        let press = #selector(NSAccessibilityElement.accessibilityPerformPress)
        #expect(try element(2).isAccessibilitySelectorAllowed(press) && !element(3).isAccessibilitySelectorAllowed(press))
        #expect(try element(2).accessibilityPerformPress())
        #expect(program.performed.map(\.1) == [#"{"do":"focus"}"#])
    }

    /// Like AppKit's own, a disabled button has a press action that does nothing, or VoiceOver
    /// says "no action available" instead of "dimmed".
    @Test func disabledButtonsCanBePressedInVain() throws {
        let press = #selector(NSAccessibilityElement.accessibilityPerformPress)
        try show([node(1, "toolbar", ["children": [2, 3, 4, 5]]),
                  node(2, "button", ["label": "Done", "actions": ["click"]]),
                  node(3, "button", ["label": "Move up", "disabled": true, "actions": ["click"]]),
                  node(4, "button", ["label": "Move down", "disabled": true]),
                  node(5, "text", ["label": "Plants", "disabled": true])], focus: 3)
        #expect(try element(2).isAccessibilityEnabled())
        for id: UInt32 in [3, 4] {
            let button = try element(id)
            #expect(!button.isAccessibilityEnabled() && button.isAccessibilitySelectorAllowed(press) && !button.accessibilityPerformPress())
        }
        #expect(try !element(5).isAccessibilitySelectorAllowed(press))
        #expect(program.performed.isEmpty)
    }

    /// VoiceOver says neither the name nor the number of a splitter.
    @Test func splittersAndScrollBarsWithANumberAreLikeSliders() throws {
        func show(_ role: String, _ bounds: [Int], _ fields: [String: Any] = ["num": 40, "min": 20, "max": 80]) throws -> SemanticTreeElement {
            try self.show([node(1, "group", ["children": [2]]), node(2, role, ["label": "Files", "bounds": bounds].merging(fields) { $1 })], focus: 2)
            return try element(2)
        }
        let orientation = #selector(NSAccessibilityElement.accessibilityOrientation)
        for (role, name) in [("separator", NSAccessibility.Role.splitter), ("scrollbar", .scrollBar)] {
            var bar = try show(role, [30, 0, 1, 5])
            #expect(bar.accessibilityRole() == .slider && bar.accessibilityRoleDescription() == name.description(with: nil))
            #expect(bar.accessibilityLabel() == "Files" && bar.accessibilityValueDescription() == "40")
            #expect(bar.accessibilityOrientation() == .vertical && bar.isAccessibilitySelectorAllowed(orientation))
            // It goes along with what it sets.
            _ = try show(role, [40, 0, 1, 5], ["num": 50, "min": 20, "max": 80])
            #expect(posted(.moved, on: bar) && !posted(.resized, on: bar) && posted(.valueChanged, on: bar))
            _ = try show(role, [40, 0, 1, 6], ["num": 50, "min": 20, "max": 80])
            #expect(posted(.resized, on: bar))
            _ = try show(role, [40, 0, 1, 6], ["num": 50, "min": 20, "max": 80])
            #expect(!posted(.moved, on: bar))
            bar = try show(role, [0, 5, 20, 1])
            #expect(bar.accessibilityOrientation() == .horizontal)
            // One that only divides.
            bar = try show(role, [0, 5, 20, 1], [:])
            #expect(bar.accessibilityRole() == name && bar.accessibilityValueDescription() == nil)
        }
        #expect(try !show("button", [0, 5, 20, 1], [:]).isAccessibilitySelectorAllowed(orientation))
    }

    /// It tells people which arrow keys to press.
    @Test func whatTheProgramSaysAboutOrientationComesFirst() throws {
        let orientation = #selector(NSAccessibilityElement.accessibilityOrientation)
        for (role, fields, want) in [
            ("slider", ["orientation": "vertical"], .vertical), ("slider", ["orientation": "vertical", "bounds": [0, 0, 20, 1]], .vertical),
            ("slider", ["orientation": "horizontal", "bounds": [0, 0, 1, 9]], .horizontal), ("slider", ["bounds": [0, 0, 20, 1]], .horizontal),
            ("tablist", ["orientation": "vertical"], .vertical), ("listbox", ["orientation": "horizontal"], .horizontal),
            ("slider", [:], .unknown), ("tablist", ["bounds": [0, 0, 9, 9]], .unknown),
        ] as [(String, [String: Any], NSAccessibilityOrientation)] {
            try show([node(1, "group", ["children": [2]]), node(2, role, fields)])
            #expect(try element(2).accessibilityOrientation() == want)
            #expect(try element(2).isAccessibilitySelectorAllowed(orientation) == (want != .unknown))
        }
    }

    @Test func textOffsetsAreConverted() throws {
        try show([node(1, "textbox", ["multiline": true, "value": "a👻b\ncd", "sel": ["anchor": 5, "focus": 2], "actions": ["set_selection"]])])
        let field = try element(1)
        #expect(field.accessibilityRole() == .textArea)
        #expect(field.accessibilitySelectedTextRange() == NSRange(location: 3, length: 3))
        #expect(field.accessibilitySelectedText() == "b\nc")
        #expect(field.accessibilityLine(for: 4) == 0 && field.accessibilityLine(for: 5) == 1)
        #expect(field.accessibilityRange(forLine: 1) == NSRange(location: 5, length: 2))
        field.setAccessibilitySelectedTextRange(NSRange(location: 3, length: 2))
        let json = try JSONSerialization.jsonObject(with: Data(program.performed[0].1.utf8)) as? [String: Any]
        #expect(json?["data"] as? [String: Int] == ["anchor": 2, "focus": 4])
    }

    @Test func onlyWhatHasASetterIsSettable() throws {
        func settable(_ fields: [String: Any]) throws -> [Bool] {
            try show([node(1, "treeitem", ["label": "src"].merging(fields) { $1 })])
            return try ["AXFocused", "AXTitle", "AXNoSuchThing", "AXExpanded", "AXDisclosing"].map {
                try element(1).accessibilityIsAttributeSettable(.init(rawValue: $0))
            }
        }
        #expect(try settable([:]) == [true, false, false, false, false])
        #expect(try settable(["expanded": false, "actions": ["expand"]]) == [true, false, false, true, true])
    }

    @Test func fieldsToTypeInAreSettable() throws {
        func settable(_ role: String, _ fields: [String: Any]) throws -> [Bool] {
            try show([node(1, role, ["value": "text", "sel": ["anchor": 0, "focus": 0]].merging(fields) { $1 })])
            return try [NSAccessibility.Attribute.value, .selectedTextRange].map { try element(1).accessibilityIsAttributeSettable($0) }
        }
        #expect(try settable("textbox", [:]) == [true, true])
        #expect(try settable("searchbox", [:]) == [true, true])
        #expect(try settable("combobox", [:]) == [false, false])
        #expect(try settable("textbox", ["readonly": true]) == [false, false])
        #expect(try settable("textbox", ["disabled": true]) == [false, false])
        #expect(try settable("document", [:]) == [false, false])
        #expect(try settable("textbox", ["readonly": true, "actions": ["set_selection"]]) == [false, true])
        // The program still only gets the actions that it asked for.
        try show([node(1, "textbox", ["value": "text", "sel": ["anchor": 0, "focus": 0]])])
        try element(1).setAccessibilitySelectedTextRange(NSRange(location: 2, length: 0))
        try element(1).setAccessibilityValue("other")
        #expect(program.performed.isEmpty)
    }

    /// VoiceOver doesn't say the name of what's around the element that gets the focus.
    @Test(arguments: ["group", "figure", "tabpanel"]) func namedPlacesAreSaidOnTheWayIn(_ role: String) throws {
        let wait = keepTime()
        func said(_ focus: Int) throws -> [String] {
            try show([node(1, "group", ["children": [2, 3]]), node(2, "button", ["label": "Start"]),
                      node(3, role, ["label": "Visitors", "children": [4]]), node(4, "list", ["children": [5, 6]]),
                      node(5, "listitem", ["label": "Monday"]), node(6, "listitem", ["label": "Tuesday"])], focus: focus)
            return wait(2)
        }
        #expect(try said(2) == [])
        #expect(try said(5) == ["Visitors"])
        #expect(try said(6) == [])
    }

    @Test func placeholdersAreForEmptyFields() throws {
        func placeholder(_ fields: [String: Any]) throws -> String? {
            try show([node(1, "textbox", ["placeholder": "Optional"].merging(fields) { $1 })])
            return try element(1).accessibilityPlaceholderValue()
        }
        #expect(try placeholder([:]) == "Optional")
        #expect(try placeholder(["value": ""]) == "Optional")
        #expect(try placeholder(["value": "Text"]) == nil)
        #expect(try placeholder(["value": "hunter2", "protected": true]) == nil)
    }

    /// What VoiceOver is told when a text with lines is shown: each
    /// notification about it with its direction and granularity, if it has them.
    func textEvents() -> () -> [String] {
        final class Events { var list: [String] = [] }
        let events = Events(), post = presenter.post
        presenter.sinceKey = { 0 }
        presenter.post = { element, notification, info in
            if notification == .valueChanged { events.list.append("value") }
            if notification == .selectedTextChanged {
                let parts = ["AXTextSelectionDirection", "AXTextSelectionGranularity"].compactMap { info?[.init(rawValue: $0)] as? Int }
                events.list.append((["caret"] + parts.map(String.init)).joined(separator: " "))
            }
            if let text = info?[.announcement] as? String { events.list.append("\"\(text)\"") }
            post(element, notification, info)
        }
        return {
            defer { events.list = [] }
            return events.list
        }
    }

    func rows(_ range: ClosedRange<Int>) -> String { range.map { "row \($0)\n" }.joined() }

    func showText(_ text: String, _ caret: Int, anchor: Int? = nil) throws {
        try show([node(1, "textbox", ["multiline": true, "value": text, "sel": ["anchor": anchor ?? caret, "focus": caret]])])
    }

    @Test func caretMovesSayHowFarTheyWent() throws {
        let events = textEvents()
        func put(_ text: String, _ caret: Int, anchor: Int? = nil) throws -> [String] {
            _ = events()
            try showText(text, caret, anchor: anchor)
            return events()
        }
        presenter.keyPressed(125)
        _ = try put(rows(1...4), 0)
        // A character, a word, and the next line and the one before.
        #expect(try put(rows(1...4), 1) == ["caret 4 1"])
        #expect(try put(rows(1...4), 4) == ["caret 4 2"])
        #expect(try put(rows(1...4), 6) == ["caret 4 3"])
        #expect(try put(rows(1...4), 0) == ["caret 3 3"])
        // VoiceOver wouldn't read the line after a longer way, but has to know where the caret is.
        #expect(try put(rows(1...4), 18) == ["caret", "\"row 4\""])
        // The next lines scroll in, at the same offset and then at another.
        #expect(try put(rows(2...5), 18) == ["value", "caret", "\"row 5\""])
        #expect(try put(rows(1...4), 6) == ["value", "caret", "\"row 2\""])
        #expect(try put(rows(3...6), 0) == ["value", "caret", "\"row 3\""])
        // A page that has nothing in common with the last one.
        #expect(try put(rows(11...14), 7) == ["value", "caret", "\"row 12\""])
        // What's selected is left to VoiceOver, and so is typing.
        #expect(try put(rows(11...14), 10, anchor: 7) == ["caret"])
        #expect(try put(rows(11...14), 14) == ["caret 4 3"])
        #expect(try put(rows(11...12) + "xrow 13\n" + rows(14...14), 15) == ["value", "caret"])
        // VoiceOver takes a letter for typing, so it wouldn't read the line.
        _ = try put(rows(1...4), 0)
        presenter.keyPressed(38)
        #expect(try put(rows(1...4), 6) == ["caret", "\"row 2\""])
        #expect(try put(rows(1...4), 0) == ["caret", "\"row 1\""])
        #expect(try put(rows(1...4), 1) == ["caret 4 1"])
    }

    @Test func aTextThatScrollsUnderTheCaretIsToldWithTheNextMove() throws {
        let events = textEvents()
        presenter.keyPressed(125)
        try showText(rows(1...4), 12)
        _ = events()
        try showText(rows(2...5), 6)
        #expect(events() == [])
        try showText(rows(2...5), 12)
        #expect(events() == ["value", "caret", "\"row 4\""])
        try showText(rows(2...5), 18)
        #expect(events() == ["caret 4 3"])
    }

    @Test func emptyLinesAreSaid() throws {
        let events = textEvents()
        let blank = "\"\(SemanticWords.blank)\""
        #expect(SemanticWords.blank.contains { $0.isLetter })
        presenter.keyPressed(125)
        // Line 3 is empty and line 5 only has spaces.
        let text = "row 1\nrow 2\n\nrow 4\n   \nrow 6\n"
        try showText(text, 6)
        _ = events()
        try showText(text, 12)
        #expect(events() == ["caret", blank])
        try showText(text, 13)
        #expect(events() == ["caret 4 3"])
        try showText(text, 19)
        #expect(events() == ["caret", blank])
        // An empty line scrolls in.
        try showText("row 0\nrow 1\nrow 2\n", 12)
        _ = events()
        try showText("row 1\nrow 2\n\n", 12)
        #expect(events() == ["value", "caret", blank])
        // It's the same after a letter.
        presenter.keyPressed(38)
        try showText(text, 6)
        _ = events()
        try showText(text, 12)
        #expect(events() == ["caret", blank])
    }

    @Test func aNewLineAtTheBottomIsNotAMove() throws {
        let events = textEvents()
        try showText(rows(1...4), 23)
        _ = events()
        presenter.keyPressed(36)
        try showText(rows(2...4) + "\n", 18)
        #expect(events() == ["value", "caret"])
        // Nobody has pressed a key, so it's the program that does this.
        presenter.keyPressed(38)
        presenter.sinceKey = { 60 }
        try showText(rows(1...4), 6)
        #expect(events() == ["value", "caret"])
    }

    @Test func aHeldKeySaysTheFirstLineAndTheLast() throws {
        let events = textEvents(), wait = keepTime()
        func hold(_ key: UInt16) throws -> [String] {
            try showText(rows(10...13), 0)
            _ = wait(10)
            _ = events()
            // The caret goes down to the last line, and then the text scrolls.
            for i in 1...30 {
                presenter.keyPressed(key)
                try showText(rows(10 + max(i - 3, 0)...13 + max(i - 3, 0)), min(i, 3) * 7)
                _ = wait(0.033)
            }
            return events()
        }
        #expect(try hold(38) == ["caret", "\"row 11\""])
        #expect(wait(0.1) == [])
        #expect(events() == [])
        #expect(wait(0.1) == ["row 40"])
        #expect(events() == ["value", "caret", "\"row 40\""])
        // The next one is an ordinary move again.
        _ = wait(1)
        try showText(rows(37...40), 14)
        #expect(events() == ["caret", "\"row 39\""])
        // Every line has its turn with an arrow key.
        #expect(try hold(125).filter { $0.hasPrefix("\"") }.count == 27)
    }

    @Test func typingEndsTheWaitOfAMove() throws {
        let events = textEvents(), wait = keepTime()
        try showText(rows(1...4), 0)
        _ = wait(10)
        try showText(rows(1...4), 6)
        _ = wait(0.1)
        _ = events()
        try showText(rows(1...4), 12)
        #expect(events() == [])
        try showText(rows(1...2) + "x" + rows(3...4), 13)
        #expect(events() == ["value", "caret"])
        #expect(wait(1) == [])
        #expect(events() == [])
        // Someone who has gone elsewhere doesn't hear it either.
        try showText(rows(1...4), 0)
        _ = wait(10)
        try showText(rows(1...4), 6)
        _ = wait(0.1)
        try showText(rows(1...4), 18)
        program.isFocused = false
        _ = events()
        #expect(wait(1) == [])
        #expect(events() == [])
    }

    @Test func passwordsAreNotRead() throws {
        try show([node(1, "textbox", ["protected": true, "value": "hunter2"])])
        #expect(try element(1).accessibilitySubrole() == .secureTextField)
        #expect(try element(1).accessibilityValue() as? String == "")
    }

    @Test(arguments: ["spinbutton", "slider"]) func numbersToSetAreNotPercentages(_ role: String) throws {
        func show(_ num: Double, _ fields: [String: Any] = [:]) throws -> String? {
            try self.show([node(1, role, ["label": "Hours", "num": num, "min": 0, "max": 23].merging(fields) { $1 })])
            return try element(1).accessibilityValueDescription()
        }
        #expect(try show(7) == "7")
        #expect(try element(1).accessibilityValue() as? NSNumber == 7)
        #expect(try element(1).accessibilityMinValue() as? NSNumber == 0)
        #expect(try element(1).accessibilityMaxValue() as? NSNumber == 23)
        #expect(try show(8) == "8")
        #expect(posted(.valueChanged, on: try element(1)))
        #expect(try show(0) == "0")
        #expect(try show(-5, ["min": -10]) == "-5")
        #expect(try show(2.5) == "2.5")
        #expect(try show(0.1 + 0.2) == "0.3")
        #expect(try show(12000, ["max": 20000]) == "12000")
        #expect(try show(7, ["value": "7 in the morning"]) == "7 in the morning")
    }

    @Test(arguments: ["progressbar", "meter"]) func progressStaysAPercentage(_ role: String) throws {
        try show([node(1, role, ["num": 3, "min": 0, "max": 10])])
        #expect(try element(1).accessibilityValueDescription() == nil)
        try show([node(1, role, ["num": 3, "min": 0, "max": 10, "value": "3 of 10 files"])])
        #expect(try element(1).accessibilityValueDescription() == "3 of 10 files")
    }

    @Test func boundsBecomeFrames() throws {
        try show([node(1, "button", ["bounds": [2, 1, 3, 1]])])
        let scale = view.convertToBacking(NSSize(width: 1, height: 1)).width
        // 4 + 2 × 10 across and 2 + 1 × 20 down.
        let expected = NSRect(x: 24 / scale, y: 600 - 42 / scale, width: 30 / scale, height: 20 / scale)
        #expect(presenter.frame(of: try element(1).node) == window.convertToScreen(expected))
        // Three rows that end at row 9 start at row 7.
        try show([node(1, "button", ["bounds": [2, 1, 3, 1]])], region: 3)
        #expect(presenter.frame(of: try element(1).node) == window.convertToScreen(expected.offsetBy(dx: 0, dy: -140 / scale)))
        // Three rows drawn down from the cursor's start at row 9.
        try show([node(1, "button", ["bounds": [2, 1, 3, 1]])], region: 3, cursor: 0)
        #expect(presenter.frame(of: try element(1).node) == window.convertToScreen(expected.offsetBy(dx: 0, dy: -180 / scale)))
    }

    @Test func outlineRowsSayWhichOneTheyAre() throws {
        func places(_ ids: ClosedRange<UInt32>) throws -> [[String]] {
            try ids.map { try element($0).accessibilityCustomContent.map(\.value) }
        }
        // Rows inside rows, with the places that the program sends.
        try show([node(1, "tree", ["children": [2, 5]]), node(2, "treeitem", ["pos": 1, "size": 2, "children": [3, 4]]),
                  node(3, "treeitem", ["pos": 7, "size": 90]), node(4, "treeitem", ["pos": 8, "size": 90, "description": "modified"]),
                  node(5, "treeitem", ["pos": 2, "size": 2])])
        #expect(try places(2...5) == [["1 of 2"], ["7 of 90"], ["modified", "8 of 90"], ["2 of 2"]])
        // Without them they're counted, the same way in a flat list.
        try show([node(1, "tree", ["children": [2, 5]]), node(2, "treeitem", ["children": [3, 4]]),
                  node(3, "treeitem"), node(4, "treeitem"), node(5, "treeitem")])
        #expect(try places(2...5) == [["1 of 2"], ["1 of 2"], ["2 of 2"], ["2 of 2"]])
        try show([node(1, "tree", ["children": [2, 3, 4, 5]]), node(2, "treeitem", ["level": 1]), node(3, "treeitem", ["level": 2]),
                  node(4, "treeitem", ["level": 2]), node(5, "treeitem", ["level": 1])])
        #expect(try places(2...5) == [["1 of 2"], ["1 of 2"], ["2 of 2"], ["2 of 2"]])
        // VoiceOver counts the items of other lists itself.
        try show([node(1, "listbox", ["children": [2]]), node(2, "option", ["pos": 1, "size": 2])])
        #expect(try places(2...2) == [[]])
    }

    @Test func nodesWithoutBoundsUseTheOnesAroundThem() throws {
        func rows(_ row: Int) -> [[String: Any]] {
            [node(1, "group", ["children": [2, 9]]), node(2, "grid", ["children": [3, 6]]),
             node(3, "row", ["bounds": [0, row, 20, 1], "children": [4, 5]]),
             node(4, "rowheader", ["label": "node"]), node(5, "gridcell", ["label": "4812", "children": [7]]),
             node(6, "row", ["bounds": [0, row + 1, 20, 1]]), node(7, "link", ["bounds": [5, row, 2, 1]]),
             node(9, "status", ["value": "ready"])]
        }
        try show(rows(1))
        func frame(_ id: UInt32) throws -> NSRect { presenter.frame(of: try element(id).node) }
        #expect(try frame(4) == frame(3))
        // What's inside comes first, and without any bounds it's the whole terminal.
        #expect(try frame(5) == frame(7) && frame(2) == frame(3).union(frame(6)))
        #expect(try frame(9) == window.convertToScreen(view.convert(view.bounds, to: nil)))
        // One that has scrolled out of view is as far out as its row is.
        try show(rows(500))
        #expect(try frame(4) == frame(3) && frame(4).isEmpty)
        // A cell that only has its row's place doesn't hide the row from the pointer.
        try show([node(1, "grid", ["children": [2]]), node(2, "row", ["bounds": [0, 1, 20, 1], "children": [3]]), node(3, "gridcell", ["label": "node"])])
        let cell = try frame(3)
        #expect(presenter.hitTest(NSPoint(x: cell.midX, y: cell.midY)) === (try element(2)))
    }

    @Test func activeDescendantsTakeTheFocusExceptFromTextFields() throws {
        let items = [node(2, "option"), node(3, "option")]
        try show([node(1, "listbox", ["children": [2, 3], "active": 3])] + items)
        #expect(presenter.focused === (try element(3)))
        try show([node(1, "searchbox", ["children": [2, 3], "active": 3])] + items)
        #expect(presenter.focused === (try element(1)))
    }

    @Test func textFieldsReportTheirActiveItemAsSelected() throws {
        let list = node(4, "listbox", ["children": [2, 3]])
        let items = [node(2, "option"), node(3, "option", ["selected": true]), list]
        // An empty value can be left out, so the caret also makes it a field.
        let fields: [(String, [String: Any])] = [
            ("searchbox", [:]), ("combobox", ["value": ""]), ("combobox", ["sel": ["anchor": 0, "focus": 0]]),
        ]
        for (role, extra) in fields {
            let field = extra.merging(["children": [4], "controls": [4], "active": 3]) { $1 }
            try show([node(1, role, field)] + items)
            #expect(presenter.focused === (try element(1)))
            #expect(try element(1).accessibilitySelectedChildren() as? [SemanticTreeElement] == [try element(3)])
            #expect(try element(1).accessibilityLinkedUIElements() as? [SemanticTreeElement] == [try element(4)])
        }
        try show([node(1, "searchbox", ["children": [4], "active": 9])] + items)
        #expect(try element(1).accessibilitySelectedChildren()?.isEmpty == true)
    }

    /// VoiceOver doesn't look again at a button that has the focus unless it's told to.
    @Test(arguments: ["button", "combobox", "link"]) func openingAndClosingIsReported(_ role: String) throws {
        func details(open: Bool?) throws {
            var control: [String: Any] = ["label": "Details"]
            control["expanded"] = open
            try show([node(1, "group", ["children": open == true ? [2, 3] : [2]]), node(2, role, control)]
                + (open == true ? [node(3, "text", ["label": "24 tests passed"])] : []), focus: 2)
        }
        func isReported() throws -> Bool { posted(.expandedChanged, on: try element(2)) }

        try details(open: false)
        #expect(try !isReported())
        for open in [true, false] {
            try details(open: open)
            #expect(try isReported())
            #expect(try element(2).isAccessibilityExpanded() == open)
            // Only rows are reported as rows, and the focus hasn't moved.
            #expect(try !posted(.rowExpanded, on: element(2)) && !posted(.rowCollapsed, on: element(2)))
            #expect(try !posted(.focusedUIElementChanged, on: element(2)))
            try details(open: open)
            #expect(try !isReported())
        }
        // A control that no longer opens anything hasn't closed.
        try details(open: nil)
        #expect(try !isReported())
    }

    /// Without this, VoiceOver says nothing.
    @Test func openingAndClosingIsSaid() throws {
        let words = [true: SemanticWords.state("expanded"), false: SemanticWords.state("collapsed")]
        func said(_ role: String, _ open: Bool?, focus: Int = 2, status: String = "Ready", _ fields: [String: Any] = [:]) throws -> [String] {
            var control: [String: Any] = ["label": "Details"]
            control["expanded"] = open
            try show([node(1, "group", ["children": [2, 3, 4]]), node(2, role, control.merging(fields) { $1 }), node(3, "button", ["label": "Other"]),
                      node(4, "status", ["label": status])], focus: focus)
            return program.announced
        }
        for role in ["button", "link"] {
            #expect(try said(role, false).filter(words.values.contains) == [])
            #expect(try said(role, true) == [words[true]!])
            #expect(try said(role, true) == [])
            // VoiceOver only says the last of two, so what the program says is in the same one.
            #expect(try said(role, false, status: "Closed") == [words[false]! + ", Closed"])
            // It only just became a button that opens something, or it no longer is.
            #expect(try said(role, nil, status: "Closed") == [])
            #expect(try said(role, true, status: "Closed") == [])
        }
        // Not one that the user isn't at. If the focus comes at the same time,
        // VoiceOver says the state with the button.
        #expect(try said("button", false, focus: 3).filter(words.values.contains) == [])
        #expect(try said("button", true, focus: 3) == [])
        #expect(try said("button", false, focus: 2) == [])
        #expect(program.interrupted == [])
        // VoiceOver says this itself, or the user is typing.
        for (role, fields) in [("treeitem", [:]), ("row", [:]), ("combobox", ["value": "b"])] as [(String, [String: Any])] {
            #expect(try said(role, false, fields).filter(words.values.contains) == [])
            #expect(try said(role, true, fields) == [])
        }
    }

    @Test func rowsOpenAndCloseAsRows() throws {
        for role in ["treeitem", "row"] {
            for open in [false, true, false] {
                try show([node(1, "tree", ["children": [2]]), node(2, role, ["label": "src", "expanded": open])], focus: 2)
                #expect(try !posted(.expandedChanged, on: element(2)))
            }
            #expect(try posted(.rowCollapsed, on: element(2)))
        }
    }

    @Test func otherChangesToAComboBoxAreNotOpeningIt() throws {
        for open in [false, true] {
            for fields in [["value": ""], ["value": "b"], ["value": "b", "active": 4], ["value": "b", "label": "Fruit"]] as [[String: Any]] {
                try show([
                    node(1, "group", ["children": [2, 3]]),
                    node(2, "combobox", ["label": "Search", "expanded": open, "controls": [3]].merging(fields) { $1 }),
                    node(3, "listbox", ["children": [4]]), node(4, "option", ["label": "Banana"])], focus: 2)
                let opened = open && fields["value"] as? String == ""
                #expect(try posted(.expandedChanged, on: element(2)) == opened)
            }
        }
    }

    /// What the core reads from the screen for a node.
    func cells(_ text: String, widths: String? = nil, caret: Int? = nil, col: Int = 0, row: Int = 0) throws -> String {
        let widths = widths ?? String(text.unicodeScalars.map { $0 == "\n" ? "0" : "1" })
        let cells: [String: Any] = ["text": text, "widths": widths, "caret": caret ?? NSNull(), "col": col, "row": row]
        return String(decoding: try JSONSerialization.data(withJSONObject: cells), as: UTF8.self)
    }

    @Test func terminalNodesHaveTheTextOfTheirCells() throws {
        // "$ ls", "a日🎉é" with the accent as a code point of its own, and a blank row.
        program.cells = [2: try cells("$ ls\na日🎉e\u{301}\n", widths: "11110122100", caret: 7, col: 5, row: 3)]
        try show([node(1, "group", ["children": [2]]), node(2, "terminal", ["label": "Shell", "bounds": [5, 3, 20, 3]])], focus: 2)
        let shell = try element(2)
        #expect(presenter.focused === shell)
        #expect(shell.accessibilityRole() == .textArea && shell.accessibilityLabel() == "Shell")
        #expect(shell.accessibilityValue() as? String == "$ ls\na日🎉e\u{301}\n")
        for selector in [#selector(NSAccessibilityElement.accessibilityString(for:)), #selector(NSAccessibilityElement.accessibilitySelectedTextRange),
                         #selector(NSAccessibilityElement.accessibilityFrame(for:)), #selector(NSAccessibilityElement.accessibilityRange(forLine:))] {
            #expect(shell.isAccessibilitySelectorAllowed(selector))
        }

        // The emoji is two UTF-16 units, so it's at 7 and 8.
        #expect(shell.accessibilityNumberOfCharacters() == 12)
        #expect(shell.accessibilityVisibleCharacterRange() == NSRange(location: 0, length: 12))
        #expect(shell.accessibilityString(for: NSRange(location: 7, length: 2)) == "🎉")
        #expect(shell.accessibilitySelectedTextRange() == NSRange(location: 7, length: 0))
        #expect(shell.accessibilityInsertionPointLineNumber() == 1)
        #expect(shell.accessibilityLine(for: 4) == 0 && shell.accessibilityLine(for: 5) == 1 && shell.accessibilityLine(for: 12) == 2)
        #expect(shell.accessibilityRange(forLine: 0) == NSRange(location: 0, length: 5))
        #expect(shell.accessibilityRange(forLine: 1) == NSRange(location: 5, length: 7))
        #expect(shell.accessibilityRange(forLine: 2) == NSRange(location: 12, length: 0))

        // Cells are 10 by 20, from 4 across and 2 down.
        let scale = view.convertToBacking(NSSize(width: 1, height: 1)).width
        func frame(_ col: Int, _ row: Int, _ cols: Int, _ rows: Int = 1) -> NSRect {
            window.convertToScreen(NSRect(
                x: Double(4 + col * 10) / scale, y: 600 - Double(2 + (row + rows) * 20) / scale,
                width: Double(cols * 10) / scale, height: Double(rows * 20) / scale))
        }
        #expect(shell.accessibilityFrame(for: NSRange(location: 2, length: 2)) == frame(7, 3, 2))
        #expect(shell.accessibilityFrame(for: NSRange(location: 6, length: 1)) == frame(6, 4, 2))
        #expect(shell.accessibilityFrame(for: NSRange(location: 7, length: 2)) == frame(8, 4, 2))
        // The accent is in the same cell as its letter.
        #expect(shell.accessibilityFrame(for: NSRange(location: 10, length: 1)) == frame(10, 4, 1))
        #expect(shell.accessibilityFrame(for: NSRange(location: 0, length: 12)) == frame(5, 3, 6, 2))
        // Without any characters it's where they would be.
        #expect(shell.accessibilityFrame(for: NSRange(location: 4, length: 0)) == frame(9, 3, 1))
        #expect(shell.accessibilityFrame(for: NSRange(location: 4, length: 1)) == frame(9, 3, 1))
        #expect(shell.accessibilityFrame(for: NSRange(location: 12, length: 0)) == frame(5, 5, 1))
        #expect(shell.accessibilityFrame() == frame(5, 3, 20, 3))
    }

    @Test func placesFollowTheTextWhenTheUserScrollsBack() throws {
        // Three rows of a pane at the bottom of a screen with ten rows, and a button above it.
        program.cells = [2: try cells("one\ntwo\nsix", caret: 0, col: 5, row: 7)]
        try show([
            node(1, "group", ["children": [2, 3, 4]]), node(2, "terminal", ["label": "Shell", "bounds": [5, 7, 20, 3]]),
            node(3, "button", ["label": "Close", "bounds": [0, 0, 7, 1]]), node(4, "group", ["children": [5, 6]]),
            node(5, "button", ["label": "Up", "bounds": [0, 2, 7, 1]]), node(6, "button", ["label": "Down", "bounds": [0, 9, 7, 1]])], focus: 2)
        let shell = try element(2), close = try element(3), both = try element(4)
        func scroll(_ back: UInt64) {
            program.scrollbar = .init(c: ghostty_action_scrollbar_s(total: 100, offset: 90 - back, len: 10))
        }
        let scale = view.convertToBacking(NSSize(width: 1, height: 1)).width
        func frame(_ col: Int, _ row: Int, _ cols: Int, _ rows: Int = 1) -> NSRect {
            window.convertToScreen(NSRect(
                x: Double(4 + col * 10) / scale, y: 600 - Double(2 + (row + rows) * 20) / scale,
                width: Double(cols * 10) / scale, height: Double(rows * 20) / scale))
        }
        func line(_ line: Int) -> NSRect { shell.accessibilityFrame(for: NSRange(location: line * 4, length: 3)) }

        for scrolled in [false, true] {
            if scrolled { scroll(0) }
            #expect(shell.accessibilityFrame() == frame(5, 7, 20, 3) && close.accessibilityFrame() == frame(0, 0, 7))
            #expect(line(0) == frame(5, 7, 3) && line(2) == frame(5, 9, 3))
        }

        // Its first two rows are still in view, a row further down. The text is the same.
        scroll(1)
        #expect(shell.accessibilityFrame() == frame(5, 8, 20, 2) && close.accessibilityFrame() == frame(0, 1, 7))
        #expect(line(0) == frame(5, 8, 3) && line(1) == frame(5, 9, 3) && line(2).isEmpty)
        #expect(shell.accessibilityFrame(for: NSRange(location: 0, length: 11)) == frame(5, 8, 3, 2))
        #expect(both.accessibilityFrame() == frame(0, 3, 7))
        #expect(shell.accessibilityValue() as? String == "one\ntwo\nsix")
        #expect(presenter.hitTest(NSPoint(x: line(0).midX, y: line(0).midY)) === shell)
        #expect(presenter.hitTest(NSPoint(x: frame(5, 7, 1).midX, y: frame(5, 7, 1).midY)) !== shell)

        // Now all of it is out of view, and there's other text where it was.
        scroll(3)
        #expect(shell.accessibilityFrame().isEmpty && line(0).isEmpty && line(1).isEmpty && line(2).isEmpty)
        #expect(shell.accessibilityFrame(for: shell.accessibilitySelectedTextRange()).isEmpty)
        #expect(close.accessibilityFrame() == frame(0, 3, 7))
        scroll(50)
        #expect(close.accessibilityFrame().isEmpty && both.accessibilityFrame().isEmpty)

        scroll(0)
        #expect(line(2) == frame(5, 9, 3))
    }

    @Test func changesInCellsArePosted() throws {
        func post(_ text: String, _ caret: Int?) throws -> [NSAccessibility.Notification] {
            program.cells[2] = try cells(text, caret: caret)
            program.posted = []
            presenter.cellsChanged()
            let shell = try element(2)
            #expect(program.posted.allSatisfy { $0.0 === shell })
            #expect(shell.accessibilityValue() as? String == text)
            return program.posted.map(\.1)
        }
        let nodes = [node(1, "group", ["children": [2, 3]]), node(2, "terminal", ["label": "Shell"]), node(3, "button", ["label": "Close"])]
        program.cells = [2: try cells("$ \n", caret: 2)]
        try show(nodes, focus: 2)
        let shell = try element(2)
        #expect(!posted(.valueChanged, on: shell) && !posted(.selectedTextChanged, on: shell))

        #expect(try post("$ \n", 2) == [])
        #expect(try post("$ l\n", 3) == [.valueChanged, .selectedTextChanged])
        #expect(try post("$ l\n", 2) == [.valueChanged, .selectedTextChanged])
        // Output that leaves the cursor and its line alone.
        #expect(try post("$ l\nok", 2) == [.valueChanged])
        // Another line under a cursor that stays.
        #expect(try post("% l\nok", 2) == [.valueChanged, .selectedTextChanged])
        // The cursor goes elsewhere, and the text changes without it.
        #expect(try post("% l\nok", nil) == [])
        #expect(shell.accessibilitySelectedTextRange() == NSRange(location: 6, length: 0))
        #expect(try post("% l\nok!", nil) == [.valueChanged])

        // An update of the tree that has nothing to do with it.
        try show(nodes, focus: 3)
        #expect(!posted(.valueChanged, on: shell))
        // One that comes along with new text.
        program.cells[2] = try cells("$ \n", caret: 2)
        try show(nodes, focus: 2)
        #expect(posted(.valueChanged, on: shell) && posted(.selectedTextChanged, on: shell))
        #expect(program.announced.isEmpty)
    }

    @Test func printedLinesAreFound() throws {
        /// `^` is the cursor.
        func read(_ text: String) throws -> SemanticCells {
            let caret = text.unicodeScalars.firstIndex(of: "^").map { text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: $0) }
            let plain = text.replacingOccurrences(of: "^", with: "")
            return try JSONDecoder().decode(SemanticCells.self, from: Data(try cells(plain, caret: caret).utf8))
        }
        func output(_ old: String, _ new: String) throws -> [String]? { try read(new).output(since: read(old)) }

        #expect(try output("$ ls^\n\n\n", "$ ls\na.txt\nb.txt\n$ ^") == ["a.txt", "b.txt"])
        // Typing, deleting, moving, and a command without output.
        #expect(try output("$ l^\n\n", "$ ls^\n\n") == nil)
        #expect(try output("$ ls^\n\n", "$ l^\n\n") == nil)
        #expect(try output("$ ls^\n\n", "$ l^s\n\n") == nil)
        #expect(try output("\n$ ls^\n", "\n$ l^\n") == nil)
        #expect(try output("$ true^\n\n", "$ true\n$ ^\n") == [])
        #expect(try output("a\nb\n$ t^", "b\n$ t\n^") == [])
        // A command that goes on on the next row.
        #expect(try output("$ echo^\n\n", "$ echo\nx^\n") == [])
        // Clearing the screen.
        #expect(try output("$ ls\na.txt\n$ ^", "$ ^\n\n") == nil)
        // The pane scrolls, a little and past all of it.
        #expect(try output("$ ls\na.txt\n$ pwd^", "$ pwd\n/tmp\n$ ^") == ["/tmp"])
        #expect(try output("a\n$ seq 9^\n", "7\n8\n9\n$ ^") == ["7", "8", "9"])
        // Line by line, and then another prompt than before.
        #expect(try output("$ x^\n\n", "$ x\none\n^") == ["one"])
        #expect(try output("$ x\none\n^", "one\ntwo\n^") == ["two"])
        #expect(try output("$ x^\n\n", "$ x\nPassword: ^\n") == ["Password: "])
        // A line that's drawn over before the next one comes.
        #expect(try output("$ x\n50%^\n", "$ x\n100%\ndone\n^") == ["100%", "done"])
        // Programs that fill the screen: an editor, and one that shows new numbers.
        #expect(try output("^one\ntwo\nthree\nfile.txt", "two\n^three\nfour\nfile.txt") == nil)
        #expect(try output("cpu 10%\nmem 40%\n^", "cpu 12%\nmem 41%\n^") == nil)
        // The cursor isn't in there.
        #expect(try output("$ x^\n\n", "$ x\none\ntwo") == nil)
    }

    @Test func printedLinesWaitForWhatWasJustAnnounced() throws {
        let wait = keepTime()
        func draw(_ text: String) throws {
            program.cells[2] = try cells(text, caret: text.unicodeScalars.count)
            presenter.cellsChanged()
        }
        func show(_ status: String) throws {
            try self.show([node(1, "group", ["children": [2, 3]]), node(2, "terminal"), node(3, "status", ["value": status])], focus: 2)
        }
        program.cells = [2: try cells("$ make", caret: 6)]
        try show("Ready")
        _ = wait(1)
        try draw("$ make\nbuilt\n$ ")
        #expect(wait(0.15) == [])
        // The lines are due 0.05 seconds after this, which would cut it off.
        try show("Finished")
        #expect(program.announced == ["Finished"])
        #expect(wait(0.1) == [])
        #expect(wait(0.1) == ["built"])

        // And the other way around.
        try draw("$ make\nbuilt\n$ make\nagain\n$ ")
        #expect(wait(5) == ["again"])
        try draw("$ make\nbuilt\n$ make\nagain\n$ make\nthird\n$ ")
        var said: [String] = []
        for _ in 0..<50 where said.isEmpty { said = wait(0.02) }
        #expect(said == ["third"])
        program.announced = []
        try show("Ready")
        #expect(program.announced == [])
        #expect(wait(0.2) == ["Ready"])
    }

    @Test func printedLinesAreSaid() throws {
        var time = 100.0, keyAt = 100.0, timers: [(at: Double, run: () -> Void)] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { timers.append((time + $0, $1)) }
        func wait(_ seconds: Double) {
            let end = time + seconds
            while let index = timers.indices.filter({ timers[$0].at <= end + 1e-6 }).min(by: { timers[$0].at < timers[$1].at }) {
                let next = timers.remove(at: index)
                time = max(time, next.at)
                next.run()
            }
            time = end
        }
        func said() -> [String] {
            defer { program.announced = []; program.interrupted = [] }
            return program.announced
        }
        func draw(_ text: String, _ caret: Int? = nil) throws {
            program.cells[2] = try cells(text, caret: caret ?? text.unicodeScalars.count)
            presenter.cellsChanged()
        }
        func nodes(_ status: String = "") -> [[String: Any]] {
            [node(1, "group", ["children": [2, 3, 4]]), node(2, "terminal", ["label": "Shell"]), node(3, "button", ["label": "Close"]),
             node(4, "status", ["value": status])]
        }
        program.cells = [2: try cells("$ ls", caret: 4)]
        try show(nodes(), focus: 2)
        wait(1)
        #expect(said() == [])

        // It comes in two parts, and is said once.
        keyAt = time
        try draw("$ ls\na.txt\n")
        wait(0.1)
        try draw("$ ls\na.txt\nb.txt\n$ ")
        wait(0.15)
        #expect(program.announced == [])
        wait(1)
        #expect(program.interrupted == ["a.txt\nb.txt"])
        #expect(said() == ["a.txt\nb.txt"])

        // The same command again, right away.
        try draw("$ ")
        wait(0.1)
        keyAt = time
        try draw("$ ls\na.txt\nb.txt\n$ ")
        wait(0.3)
        #expect(said() == ["a.txt\nb.txt"])

        // Far more than anyone can listen to: some of it, now and then.
        try draw("$ yes")
        keyAt = time
        for i in 0..<400 {
            try draw((i..<(i + 8)).map { "line \($0) of a long log" }.joined(separator: "\n") + "\n")
            wait(0.05)
        }
        wait(60)
        let flood = said()
        #expect((2...4).contains(flood.count), "\(flood.count)")
        #expect(flood.allSatisfy { $0.count <= SemanticOutput.longest })
        #expect(flood.last?.hasSuffix("line 406 of a long log") == true)

        // The program says it itself.
        try draw("$ ")
        wait(1)
        try show(nodes(), focus: 2)
        try draw("$ x\nSaved it\n$ ")
        try show(nodes("Saved it"), focus: 2)
        wait(1)
        #expect(said() == ["Saved it"])

        // Nobody is there: in the program, or in the window.
        try show(nodes("Saved it"), focus: 3)
        wait(1)
        program.announced = []
        try draw("$ x\nSaved it\n$ y\nnews\n$ ")
        wait(1)
        #expect(said() == [])
        // It's read as a whole when the focus gets there.
        try show(nodes("Saved it"), focus: 2)
        wait(1)
        #expect(said() == [])
        try draw("$ z\nmore\n$ ")
        try show(nodes("Saved it"), focus: 3)
        wait(1)
        #expect(said() == [])
        try show(nodes("Saved it"), focus: 2)
        program.isFocused = false
        try draw("$ z\nmore\n$ q\nagain\n$ ")
        wait(1)
        #expect(said() == [])
    }

    @Test func newLinesAreToldWithTheAnnouncement() throws {
        var time = 100.0, timers: [() -> Void] = []
        presenter.now = { time }
        presenter.later = { timers.append($1) }
        func post(_ text: String) throws -> [NSAccessibility.Notification] {
            // Whatever was said before is over.
            time += 10
            program.cells[2] = try cells(text, caret: text.unicodeScalars.count)
            program.posted = []
            program.announced = []
            program.interrupted = []
            presenter.cellsChanged()
            while !timers.isEmpty { timers.removeFirst()() }
            return program.posted.map(\.1)
        }
        let change: [NSAccessibility.Notification] = [.valueChanged, .selectedTextChanged]
        let nodes = [node(1, "group", ["children": [2, 3]]), node(2, "terminal", ["label": "Shell"]), node(3, "button", ["label": "Close"])]
        program.cells = [2: try cells("a\nb\n$ t", caret: 7)]
        try show(nodes, focus: 2)
        timers = []
        // The command runs, and hasn't printed anything yet.
        #expect(try post("b\n$ t\n") == change + [.announcementRequested])
        #expect(program.announced == [" "])
        #expect(try post("$ t\nstep 1\n") == change + [.announcementRequested])
        #expect(program.interrupted == ["step 1"])
        // It ends, and all there is to say is the prompt.
        #expect(try post("$ t\nstep 1\n$ ") == change)
        #expect(try post("$ t\nstep 1\n$ true") == change)
        #expect(try post("step 1\n$ true\n$ ") == change + [.announcementRequested])
        #expect(program.announced == ["$"])
        // Typing and deleting are told right away, also in a program that reads.
        #expect(try post("step 1\n$ true\n$ l") == change)
        #expect(try post("step 1\n$ true\n$ ") == change)
        #expect(try post("$ true\n$ cat\n") == change + [.announcementRequested])
        #expect(try post("$ true\n$ cat\nh") == change)
        #expect(program.announced == [])

        // Nothing is announced elsewhere, so whoever listens has to look.
        try show(nodes, focus: 3)
        #expect(try post("$ cat\nh\nh\n") == change)
    }

    @Test func theFirstLetterAfterANewLineIsSaid() throws {
        var time = 100.0, keyAt = 0.0, timers: [() -> Void] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { $0 == SemanticTreePresenter.cellsPause ? $1() : timers.append($1) }
        /// Draw something 0.05 s later, with or without a key right before it.
        func draw(_ text: String, key: Bool = false) throws {
            time += 0.05
            if key { keyAt = time - 0.01 }
            program.cells[2] = try cells(text, caret: text.unicodeScalars.count)
            program.posted = []
            program.announced = []
            // What waits for a pause comes with `pause`.
            presenter.cellsChanged()
        }
        func pause() {
            time += 1
            while !timers.isEmpty { timers.removeFirst()() }
        }
        func told() -> [NSAccessibility.Notification] { program.posted.map(\.1) }
        let change: [NSAccessibility.Notification] = [.valueChanged, .selectedTextChanged]
        program.cells = [2: try cells("$ c", caret: 3)]
        try show([node(1, "group", ["children": [2]]), node(2, "terminal", ["label": "Shell"])], focus: 2)
        pause()

        // In a program that waits for input: after a pause VoiceOver says it.
        try draw("$ c\n", key: true)
        #expect(told() == [])
        pause()
        #expect(told() == change + [.announcementRequested] && program.announced == [" "])
        try draw("$ c\np", key: true)
        #expect(told() == change && program.announced == [])
        // Right after Return it's said here, once.
        try draw("$ c\np\n", key: true)
        try draw("$ c\np\nw", key: true)
        #expect(told() == change + [.announcementRequested] && program.announced == ["w"])
        pause()
        #expect(program.announced == ["w"])
        try draw("$ c\np\nwx", key: true)
        #expect(told() == change && program.announced == [])

        // At the prompt, after output that has been said.
        try draw("$ c\np\nwx\nwx\n$ ", key: true)
        pause()
        #expect(program.announced == ["wx"])
        try draw("$ c\np\nwx\nwx\n$ l", key: true)
        #expect(told() == change && program.announced == [])
        // And before it has been said, which then still happens.
        try draw("$ l\na.txt\n$ ", key: true)
        try draw("$ l\na.txt\n$ q", key: true)
        #expect(program.announced == ["q"])
        pause()
        #expect(program.announced == ["q", "a.txt"])

        // A prompt that comes a moment after the output waits with it.
        try draw("$ q\nb.txt\n", key: true)
        try draw("$ q\nb.txt\n$ ")
        #expect(told() == [])
        pause()
        #expect(told() == change + [.announcementRequested] && program.announced == ["b.txt"])
    }

    @Test func thePromptWaitsForTheLastLine() throws {
        var time = 100.0, keyAt = 0.0, timers: [(at: Double, run: () -> Void)] = []
        presenter.now = { time }
        presenter.sinceKey = { time - keyAt }
        presenter.later = { $0 == SemanticTreePresenter.cellsPause ? $1() : timers.append((time + $0, $1)) }
        func draw(_ text: String, key: Bool = false) throws {
            if key { keyAt = time - 0.01 }
            program.cells[2] = try cells(text, caret: text.unicodeScalars.count)
            program.posted = []
            program.announced = []
            presenter.cellsChanged()
        }
        func wait(_ seconds: Double) {
            time += seconds
            let due = timers.filter { $0.at <= time }
            timers.removeAll { $0.at <= time }
            due.forEach { $0.run() }
        }
        let change: [NSAccessibility.Notification] = [.valueChanged, .selectedTextChanged]
        program.cells = [2: try cells("$ t\n", caret: 4)]
        try show([node(1, "group", ["children": [2]]), node(2, "terminal", ["label": "Shell"])], focus: 2)
        wait(1)
        try draw("$ t\nstep 5 of 5\n")
        wait(0.25)
        #expect(program.announced == ["step 5 of 5"])

        // It takes about 0.7 s to say that, and the prompt comes before then.
        wait(0.2)
        try draw("$ t\nstep 5 of 5\n$ ")
        wait(0.2)
        #expect(program.posted.isEmpty && program.announced == [])
        wait(0.5)
        #expect(program.posted.map(\.1) == change + [.announcementRequested])
        #expect(program.announced == ["$"])

        // Whoever types doesn't have to wait, and only hears the letter.
        time += 10
        try draw("step 5 of 5\n$ \nstep 5 of 5\n")
        wait(0.25)
        #expect(program.announced == ["step 5 of 5"])
        try draw("step 5 of 5\n$ \nstep 5 of 5\n$ ")
        #expect(program.posted.isEmpty)
        wait(0.1)
        try draw("step 5 of 5\n$ \nstep 5 of 5\n$ l", key: true)
        #expect(program.posted.map(\.1) == change + [.announcementRequested])
        #expect(program.announced == ["l"])
        wait(1)
        #expect(program.announced == ["l"])
    }

    @Test func cellsAreOnlyReadWhenTheyAreShown() throws {
        program.cells = [2: try cells("secret", caret: 1)]
        func shell(_ fields: [String: Any]) throws -> SemanticTreeElement {
            program.cellReads = 0
            try show([node(1, "group", ["children": [2]]), node(2, "terminal", fields)], focus: 2)
            presenter.cellsChanged()
            return try element(2)
        }
        // A multiplexer that sends the text of its panes knows it best.
        let sent = try shell(["value": "from\nthe pane", "sel": ["anchor": 5, "focus": 5], "readonly": true])
        #expect(sent.accessibilityValue() as? String == "from\nthe pane")
        #expect(sent.accessibilitySelectedTextRange() == NSRange(location: 5, length: 0) && sent.accessibilityInsertionPointLineNumber() == 1)
        #expect(sent.accessibilityIsAttributeSettable(.selectedTextRange) == false)
        #expect(sent.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilitySelectedTextRange)))
        #expect(program.cellReads == 0)
        let secret = try shell(["protected": true])
        #expect(secret.accessibilityValue() == nil && program.cellReads == 0)

        // VoiceOver only follows the cursor where the user can type.
        #expect(try shell([:]).accessibilityIsAttributeSettable(.selectedTextRange))
        // Many questions read the screen once.
        program.cellReads = 0
        for _ in 0..<5 { #expect(try element(2).accessibilityNumberOfCharacters() == 6) }
        #expect(program.cellReads == 0)
        // It isn't on the screen.
        program.cells = [:]
        #expect(try shell([:]).accessibilityValue() as? String == "")
    }

    @Test func cellsAreReadAgainAfterAWhile() throws {
        var time = 0.0
        presenter.now = { time }
        program.cells = [1: try cells("one")]
        try show([node(1, "terminal")])
        program.cells = [1: try cells("two")]
        #expect(try element(1).accessibilityValue() as? String == "one")
        // Nothing says that they changed while the window is covered.
        time = 1
        #expect(try element(1).accessibilityValue() as? String == "two")
    }

    @Test func everyRoleInTheSpecIsMapped() {
        let roles = """
        region heading text separator toolbar document log status alert timer image note code terminal \
        button link checkbox radio radiogroup switch textbox searchbox combobox slider spinbutton progressbar meter \
        scrollbar list listbox option menu menubar menuitem menuitemcheckbox menuitemradio tablist tab tree treeitem \
        table grid row cell gridcell columnheader rowheader dialog alertdialog tooltip
        """
        for role in roles.split(separator: " ") {
            let data = try? JSONSerialization.data(withJSONObject: node(1, String(role)))
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let decoded = data.flatMap { try? decoder.decode(Ghostty.SemanticTree.Node.self, from: $0) }
            let (mapped, subrole) = decoded?.platformRole ?? (.group, nil)
            #expect(mapped != .group || subrole != nil, "\(role)")
        }
    }
}
