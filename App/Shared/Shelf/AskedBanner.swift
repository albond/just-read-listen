import Library
import SwiftUI

/// The holder's banner: another device asks this one for books it holds. "Send Now" sends them
/// with the next sync, AirDrop sends them straight. On cellular or in Low Data Mode, where sending waits, it asks
/// once: "iPad asked for a book of 34 MB. Send over cellular?" A banner put away stays away for those requests.
struct AskedBanner: View {
    let sync: SyncCenter
    @State private var dismissed: Set<String> = []

    var body: some View {
        let shown = sync.askedOfMe.filter { !dismissed.contains($0.id) }
        if let first = shown.first {
            let device = shown.filter { $0.device == first.device }
            let name = first.deviceName.isEmpty ? SyncCenter.kindName(first.kind) : first.deviceName
            let waits = device.contains { $0.held == .wifi || $0.held == .lowdata }
            let bytes = device.reduce(Int64(0)) { $0 + $1.bytes }
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(waits ? String(localized: "\(name) asked for a book of \(bytes.formatted(.byteCount(style: .file))). Send over cellular?")
                               : String(localized: "Books \(name) asked for: \(device.count)"))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: SyncCenter.kindImage(first.kind))
                }
                HStack(spacing: 8) {
                    Button(waits ? String(localized: "Send") : String(localized: "Send Now")) {
                        sync.sendNow(device)
                        dismissed.formUnion(device.map(\.id))
                    }
                    .buttonStyle(.borderedProminent)
                    // Apple TV has no AirDrop or share sheet.
                    #if !os(tvOS)
                    ShareLink(items: sync.files(of: device)) {
                        Text("AirDrop")
                    }
                    .buttonStyle(.bordered)
                    #endif
                    Spacer(minLength: 0)
                    Button("Not Now") { dismissed.formUnion(device.map(\.id)) }
                        .buttonStyle(.bordered)
                }
                .controlSize(.small)
                .lineLimit(1)
            }
            .padding(14)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            // It lights in and out as glass does, rather than sliding as a flat block.
            .glassEffectTransition(.materialize)
            .padding(.horizontal, 16).padding(.bottom, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("askedBanner")
        }
    }
}
