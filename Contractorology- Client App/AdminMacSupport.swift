#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// The Mac version (Mac Catalyst): menu commands for New (⌘N), Refresh (⌘R) and Find (⌘F), handled by
// whichever section is showing, and the smallest window size. On iPhone these modifiers do nothing.

import SwiftUI
import UIKit

/// Whether this is the Mac app. Phone-only features (work day, location sharing, camera, scanner,
/// signature pad, push) are hidden when this is true.
enum MacApp {
    #if targetEnvironment(macCatalyst)
    static let isMac = true
    #else
    static let isMac = false
    #endif
}

/// A menu command a screen can handle.
struct MacCommandAction {
    let perform: () -> Void
}

extension FocusedValues {
    @Entry var macNewAction: MacCommandAction?
    @Entry var macRefreshAction: MacCommandAction?
    @Entry var macFindAction: MacCommandAction?
}

extension View {
    /// Lets the Mac menu's New, Refresh and Find reach this screen. Does nothing on iPhone.
    @ViewBuilder
    func macCommands(new: (() -> Void)? = nil, refresh: (() -> Void)? = nil,
                     find: Binding<Bool>? = nil) -> some View {
        #if targetEnvironment(macCatalyst)
        self
            .focusedSceneValue(\.macNewAction, new.map(MacCommandAction.init))
            .focusedSceneValue(\.macRefreshAction, refresh.map(MacCommandAction.init))
            .focusedSceneValue(\.macFindAction, find.map { binding in MacCommandAction { binding.wrappedValue = true } })
        #else
        self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
/// File > New, View > Refresh and Edit > Find.
struct AdminMacCommands: Commands {
    @FocusedValue(\.macNewAction) private var newAction
    @FocusedValue(\.macRefreshAction) private var refreshAction
    @FocusedValue(\.macFindAction) private var findAction

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New") { newAction?.perform() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(newAction == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Refresh") { refreshAction?.perform() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(refreshAction == nil)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find") { findAction?.perform() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(findAction == nil)
        }
    }
}

/// Keeps the Mac window from getting smaller than the sidebar and a usable detail column.
struct MacWindowMinimumSize: UIViewRepresentable {
    var size = CGSize(width: 960, height: 640)

    func makeUIView(context: Context) -> SizeView {
        let view = SizeView()
        view.size = size
        return view
    }

    func updateUIView(_ uiView: SizeView, context: Context) {}

    final class SizeView: UIView {
        var size: CGSize = .zero

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let restrictions = window?.windowScene?.sizeRestrictions else { return }
            restrictions.minimumSize = size
        }
    }
}
#endif
#endif
