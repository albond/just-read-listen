import Foundation
import ReaderLayout
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What the reader remembers on this device about its windows: the last settled situation per
/// kind of device and kind of window, and the strip kept clear at the top of each window shape. Both are caches in
/// Caches/LineIndex: no user data, never synced, rebuilt as windows report again when they are gone.
@MainActor
final class LayoutMemory {
    static let shared = LayoutMemory()

    private(set) var situations: SituationMemory
    private(set) var insets: TopInsetMemory
    private let folder: URL?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        folder = caches?.appending(path: "LineIndex", directoryHint: .isDirectory)
        situations = Self.read(SituationMemory.self, from: folder?.appending(path: "situations.json")) ?? SituationMemory()
        insets = Self.read(TopInsetMemory.self, from: folder?.appending(path: "shapes.json")) ?? TopInsetMemory()
    }

    // MARK: Situations

    /// The situation the last window of `kind` on this device settled on: a new window's first commit and the
    /// picture of its first page start from it.
    func previousSituation(kind: WindowKind) -> LayoutKey? {
        situations.previous(device: DeviceShape.idiom, kind: kind)
    }

    /// A window of `kind` settled, for sure, on `key`.
    func remember(_ key: LayoutKey, kind: WindowKind) {
        guard situations.previous(device: DeviceShape.idiom, kind: kind) != key else { return }
        situations.remember(key, device: DeviceShape.idiom, kind: kind)
        write(situations, to: "situations.json")
    }

    // MARK: Top inset

    /// The strip the text keeps clear at the top of a window of `shape` whose own safe top is `safeTop`: the status
    /// bar and sensor housing, never the navigation bar. Zero on the Mac.
    func topInset(shape: TopInsetMemory.Shape, safeTop: CGFloat) -> CGFloat {
        #if os(iOS)
        insets.inset(for: shape, device: DeviceShape.idiom, safeTop: safeTop)
        #else
        0
        #endif
    }

    /// A window of `shape` reports its safe top: the inset it keeps from now on, the largest for the shape.
    @discardableResult
    func note(safeTop: CGFloat, shape: TopInsetMemory.Shape) -> CGFloat {
        #if os(iOS)
        let before = insets
        let inset = insets.note(safeTop: safeTop, shape: shape, device: DeviceShape.idiom)
        if insets != before { scheduleInsetWrite() }
        return inset
        #else
        return 0
        #endif
    }

    #if os(iOS) || os(visionOS)
    /// The shape of a window: its size and side insets.
    static func shape(of window: UIWindow) -> TopInsetMemory.Shape {
        TopInsetMemory.Shape(width: window.bounds.width, height: window.bounds.height,
                             left: window.safeAreaInsets.left, right: window.safeAreaInsets.right)
    }

    /// The inset of a window, as it reports it now.
    func topInset(of window: UIWindow) -> CGFloat {
        note(safeTop: window.safeAreaInsets.top, shape: Self.shape(of: window))
    }

    /// The inset of the app's front window; zero before there is one.
    var frontTopInset: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let window = scene?.keyWindow else { return 0 }
        return topInset(of: window)
    }
    #else
    var frontTopInset: CGFloat { 0 }
    #endif

    // MARK: Files

    private var insetWrite: Task<Void, Never>?

    /// The window reports its inset often while it settles: the file is written once it has been quiet a moment.
    private func scheduleInsetWrite() {
        insetWrite?.cancel()
        insetWrite = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            write(insets, to: "shapes.json")
        }
    }

    private static func read<Value: Decodable>(_ type: Value.Type, from url: URL?) -> Value? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write(_ value: some Encodable, to name: String) {
        guard let folder, let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appending(path: name), options: .atomic)
    }
}

extension WindowKind {
    /// Whether a window of `size` fills its screen. On the Mac a window in full screen, on iOS a scene as large as
    /// the screen; any other window is free.
    @MainActor
    static func of(size: CGSize) -> WindowKind {
        #if os(macOS)
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        return window?.styleMask.contains(.fullScreen) == true ? .full : .free
        #elseif os(visionOS)
        // A window in space has no screen to fill.
        return .free
        #else
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let screen = scene?.screen.bounds.size, size.width > 0 else { return .full }
        let fills = abs(size.width - screen.width) < 1 && abs(size.height - screen.height) < 1
            || abs(size.width - screen.height) < 1 && abs(size.height - screen.width) < 1
        return fills ? .full : .free
        #endif
    }
}

extension AppSettings {
    /// The inputs of the reader's one layout (`ReaderGeometry.plan`) for a situation's `profile`: the text area in
    /// a view of `size` with the strips kept clear at its top and foot, the columns wanted, the line length and the
    /// width step. The pictures of the open page and the reader's views all build their inputs here.
    func geometryInputs(size: CGSize, topInset: CGFloat = 0, bottomInset: CGFloat = 0, statusLine: CGFloat = 0,
                        profile: LayoutProfile, columns: Int, exact: Bool = false, fold: Fold?) -> ReaderGeometry.Inputs {
        ReaderGeometry.Inputs(size: size, topInset: topInset, bottomInset: bottomInset, statusLine: statusLine,
                              margins: profile.margins, columns: columns, exact: exact, fontSize: shownFontSize,
                              maxTextWidth: maxLineWidth(for: profile), fold: fold, widthStep: widthStep)
    }
}
