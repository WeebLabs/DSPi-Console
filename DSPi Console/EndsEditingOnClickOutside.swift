import AppKit
import SwiftUI

// A grouped Form keeps a text field focused when the user clicks a label, the
// background or another control, so the edit never ends.  While the view is on
// screen, a click in its window outside the field being edited resigns focus.
private struct EndsEditingOnClickOutside: ViewModifier {
    @State private var monitor: Any?
    @State private var anchor = NSView()   // finds this view's window, so other windows are left alone

    func body(content: Content) -> some View {
        content
            .background(ViewAnchor(view: anchor))
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [anchor] event in
                    guard let window = event.window, window === anchor.window,
                          let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                          let field = editor.delegate as? NSTextField,
                          let hit = window.contentView?.superview?.hitTest(event.locationInWindow),
                          !hit.isDescendant(of: field) else { return event }
                    // Deferred so the click still lands.  A click into another
                    // field has already moved focus there, so leave that alone.
                    DispatchQueue.main.async {
                        if field.currentEditor() != nil { window.makeFirstResponder(nil) }
                    }
                    return event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }
}

private struct ViewAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension View {
    func endsEditingOnClickOutside() -> some View { modifier(EndsEditingOnClickOutside()) }
}
