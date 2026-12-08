import SwiftUI

// Zoom transition for sheets: a control is marked as the source (`zoomSource`) and the sheet content zooms from it
// (`zoomed(from:in:)`). Falls back to the standard presentation where no source is available.

extension View {
    /// Marks this control as the one a sheet zooms out of under `id`.
    @ViewBuilder
    func zoomSource(_ id: some Hashable, in namespace: Namespace.ID?) -> some View {
        #if os(iOS) || os(watchOS)
        if let namespace {
            matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// The content of a sheet that zooms out of the control marked with `id` (`zoomSource`).
    @ViewBuilder
    func zoomed(from id: some Hashable, in namespace: Namespace.ID?) -> some View {
        #if os(iOS) || os(watchOS)
        if let namespace {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

extension ToolbarContent {
    /// Marks this toolbar item as the one a sheet zooms out of under `id` (`zoomed(from:in:)`).
    func zoomSource(_ id: some Hashable, in namespace: Namespace.ID) -> some ToolbarContent {
        #if os(iOS)
        matchedTransitionSource(id: id, in: namespace)
        #else
        self
        #endif
    }
}

extension EnvironmentValues {
    /// The namespace the sheets of a screen zoom in, for controls drawn by a view of their own (a panel's row, the
    /// sync button) to mark themselves as the source.
    @Entry var zoomNamespace: Namespace.ID?
}
