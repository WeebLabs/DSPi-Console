import SwiftUI
import XCTest
@testable import DSPi_Console

/// A number field sends what was typed and nothing else.  It shows a rounded
/// value, so sending that back on leaving would change the setting.
final class NumberFieldTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var value: Float
        var sent: [Float] = []
        init(_ v: Float) { value = v }
        var binding: Binding<Float> { Binding(get: { self.value }, set: { self.sent.append($0); self.value = $0 }) }
    }
    private struct Host<Field: View>: View {
        @ObservedObject var model: Model
        let field: (Model) -> Field
        var body: some View { field(model).frame(width: 300, height: 120) }
    }

    private func spin(_ s: TimeInterval = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    private func textField(in view: NSView) -> NSTextField? {
        if let f = view as? NSTextField, f.isEditable { return f }
        return view.subviews.lazy.compactMap { self.textField(in: $0) }.first
    }

    /// Enters the field, types `texts` one after another, and leaves.
    private func visit<F: View>(_ model: Model, typing texts: [String] = [], whileInside: (() -> Void)? = nil,
                                field: @escaping (Model) -> F) throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: Host(model: model, field: field))
        window.orderFront(nil)
        defer { window.close() }
        spin()
        let input = try XCTUnwrap(textField(in: try XCTUnwrap(window.contentView)))
        XCTAssertTrue(window.makeFirstResponder(input))
        spin()
        whileInside?()
        spin()
        for text in texts {
            let editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            spin()
        }
        window.makeFirstResponder(nil)
        spin()
    }

    private func value(_ m: Model) -> ValueField { ValueField(label: "Hz", value: m.value, width: 80) { m.binding.wrappedValue = $0 } }
    private func gain(_ m: Model) -> CompactGainField { CompactGainField(gain: m.binding) }
    private func delay(_ m: Model) -> CompactDelayField { CompactDelayField(delay: m.binding, maxDelay: 100) }

    func testVisitingSendsNothing() throws {
        let hz = Model(1234.56), db = Model(-3.141), ms = Model(2.54)
        try visit(hz, field: value)
        try visit(db, field: gain)
        try visit(ms, field: delay)
        XCTAssertEqual([hz.sent, db.sent, ms.sent], [[], [], []])
    }

    func testTypingSendsOnce() throws {
        let hz = Model(1234.56), db = Model(-3.141), ms = Model(2.54)
        try visit(hz, typing: ["80"], field: value)
        try visit(db, typing: ["-6"], field: gain)
        try visit(ms, typing: ["10"], field: delay)
        XCTAssertEqual([hz.sent, db.sent, ms.sent], [[80], [-6], [10]])
    }

    func testNoNumberOrTheOldTextIsNoEdit() throws {
        let hz = Model(1234.56)
        try visit(hz, typing: ["abc"], field: value)
        try visit(hz, typing: ["80", "1234.6"], field: value)
        XCTAssertEqual(hz.sent, [])
    }

    /// A grouped Form leaves the cursor in a field when something else is clicked.
    func testClickingAwayEndsTheEdit() throws {
        let hz = Model(100)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: Host(model: hz) { m in
            Form {
                LabeledContent("Delay") { self.value(m) }
                Text("Something else").frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            }
            .formStyle(.grouped)
            .endsEditingOnClickOutside()
        })
        window.setContentSize(NSSize(width: 400, height: 220))
        window.orderFront(nil)
        defer { window.close() }
        spin()
        let content = try XCTUnwrap(window.contentView)
        let input = try XCTUnwrap(textField(in: content))
        func click(_ p: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown].reversed() {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            spin()
        }
        window.makeFirstResponder(input)
        spin()
        let editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("250", replacementRange: editor.selectedRange())
        spin()
        XCTAssertEqual(hz.sent, [])
        let field = input.convert(input.bounds, to: nil)
        try click(NSPoint(x: 60, y: field.minY - 40))
        XCTAssertNil(input.currentEditor(), "the cursor left the field")
        XCTAssertEqual(hz.sent, [250])
    }

    /// Another client's change while the cursor is in the field is not undone.
    func testAChangeFromElsewhereIsKept() throws {
        let hz = Model(1234.56), db = Model(-3)
        try visit(hz, whileInside: { hz.value = 500.25 }, field: value)
        try visit(db, whileInside: { db.value = -9 }, field: gain)
        XCTAssertEqual([hz.sent, db.sent], [[], []])
        XCTAssertEqual([hz.value, db.value], [500.25, -9])
    }
}
