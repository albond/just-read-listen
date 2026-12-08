import ReaderCore
import SwiftUI

/// Every picture of a book of text as a grid of thumbnails; a tap opens the book at the picture. The pictures of
/// the chapter the reader is in are ringed with the accent.
struct PanelImages: View {
    let model: ReaderModel
    let catalog: ImageCatalogModel
    let order: PanelOrder
    let picked: () -> Void

    @Environment(AppSettings.self) private var settings
    private static let cell: CGFloat = 96

    private struct LoadKey: Hashable {
        let catalog: ObjectIdentifier
        let content: Int
    }

    var body: some View {
        let entries = order.apply(catalog.entries)
        Group {
            if entries.isEmpty {
                if catalog.finished {
                    PanelEmpty(title: "No pictures", systemImage: "photo.on.rectangle", detail: "This book has no pictures.")
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cell, maximum: 140), spacing: 10)], spacing: 10) {
                            ForEach(entries) { entry in cell(entry).id(entry.id) }
                        }
                        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 12)
                    }
                    #if !os(visionOS)
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                    #endif
                    .onAppear {
                        if let here = entries.first(where: { $0.chapter == model.chapter }) { proxy.scrollTo(here.id, anchor: .center) }
                    }
                }
            }
        }
        // Keyed on the catalog too: the panel hands over a fresh one a pass after the content changed, and the
        // task must run again for it, not only for the old one it saw first.
        .task(id: LoadKey(catalog: ObjectIdentifier(catalog), content: model.contentToken)) {
            if let content = model.content { await catalog.load(content) }
        }
    }

    private func cell(_ entry: BookPictureEntry) -> some View {
        let current = entry.chapter == model.chapter
        let title = model.chapters.indices.contains(entry.chapter) ? model.chapters[entry.chapter].title : ""
        return Button {
            picked()
            Task {
                await model.go(to: entry.position(chapterTitle: title))
                await model.listenHere()
            }
        } label: {
            PanelThumbnail(model: model, catalog: catalog, path: entry.path, side: Self.cell)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay {
                    if current {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(settings.accent.color, lineWidth: 3)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Text("\(entry.chapter + 1)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressableTile)
        .accessibilityLabel(title.isEmpty ? String(localized: "Picture in chapter \(entry.chapter + 1)") : String(localized: "Picture in \(title)"))
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// One picture of the book, fitted into a square, decoded off the main thread.
private struct PanelThumbnail: View {
    let model: ReaderModel
    let catalog: ImageCatalogModel
    let path: String
    let side: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private var pixels: Int { Int((side * displayScale * 1.5).rounded()) }

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.06))
            .overlay {
                if let image = image ?? catalog.cachedThumbnail(path, pixels: pixels) {
                    Image(decorative: image, scale: displayScale).resizable().scaledToFit().padding(4)
                        .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .task(id: path) {
                guard image == nil, let content = model.content else { return }
                let made = await catalog.thumbnail(path, pixels: pixels, from: content)
                withAnimation(.easeOut(duration: 0.2)) { image = made }
            }
    }
}

/// The pages of a book of pages as thumbnails; the pages on screen are ringed with the accent.
struct PanelPages: View {
    let pager: PageReaderModel
    let order: PanelOrder
    let picked: () -> Void

    @Environment(AppSettings.self) private var settings

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 130), spacing: 12)], spacing: 14) {
                    ForEach(order.apply(Array(0..<pager.count)), id: \.self) { page in cell(page).id(page) }
                }
                .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 14)
            }
            #if !os(visionOS)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            #endif
            .onAppear { proxy.scrollTo(pager.page, anchor: .center) }
        }
    }

    private func cell(_ page: Int) -> some View {
        let current = pager.shownPages.contains(page)
        let marked = pager.reader.book?.bookmarks.contains { $0.position.chapter == page } ?? false
        return Button {
            pager.goFromPanel(to: page)
            picked()
        } label: {
            VStack(spacing: 5) {
                PageThumbnail(pager: pager, page: page, side: 100)
                    .scaledFrame(height: 102, relativeTo: .caption)
                    .overlay {
                        if current {
                            RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(settings.accent.color, lineWidth: 3).padding(-4)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if marked { Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(settings.accent.color).padding(4) }
                    }
                Text(pager.name(of: page))
                    .font(.caption2.weight(current ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(current ? AnyShapeStyle(settings.accent.tint) : AnyShapeStyle(.primary.opacity(0.62)))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressableTile)
        .accessibilityLabel("Page \(pager.name(of: page))")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
