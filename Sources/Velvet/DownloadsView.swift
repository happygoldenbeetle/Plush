import SwiftUI

/// The Downloads tab. Nothing is saved for offline yet, so it shows an empty state, with the
/// phone's storage along the bottom the way Netflix shows it: Velvet, everything else, free.
struct DownloadsView: View {
    @State private var storage: DeviceStorage?

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label {
                    Text("No downloads yet")
                } icon: {
                    // The same arrow as the tab in the tab bar, in My List's empty-state box.
                    Image(uiImage: TabIcon.downloads)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom) {
                if let storage { StorageBar(storage: storage).padding(.horizontal).padding(.bottom, 12) }
            }
            .background(Color.velvetBackground)
            .pageTitle("Downloads")
            .task { storage = await DeviceStorage.read() }
        }
    }
}

/// Space on the phone, in bytes.
struct DeviceStorage: Sendable {
    let total: Int64
    let free: Int64
    /// Velvet's own files: cached pictures and Home rows, settings, the app itself.
    let velvet: Int64

    var other: Int64 { max(total - free - velvet, 0) }

    /// Measured off the main thread: adding up Velvet's files walks every cached picture.
    static func read() async -> DeviceStorage? {
        await Task.detached(priority: .utility) {
            let home = URL(fileURLWithPath: NSHomeDirectory())
            guard let values = try? home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
                  let total = values.volumeTotalCapacity,
                  let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
            let velvet = size(of: home) + size(of: Bundle.main.bundleURL)
            return DeviceStorage(total: Int64(total), free: free, velvet: velvet)
        }.value
    }

    private static func size(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var bytes: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            bytes += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return bytes
    }
}

/// One bar split into Velvet, other apps and free space, with a key underneath.
private struct StorageBar: View {
    let storage: DeviceStorage

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Rectangle().fill(.white).frame(width: width(storage.velvet, geo.size.width))
                    Rectangle().fill(.white.opacity(0.45)).frame(width: width(storage.other, geo.size.width))
                    Rectangle().fill(.white.opacity(0.12))
                }
            }
            .frame(height: 6)
            .clipShape(.capsule)

            HStack(spacing: 14) {
                key("Velvet", storage.velvet, .white)
                key("Other", storage.other, .white.opacity(0.45))
                key("Free", storage.free, .white.opacity(0.12))
            }
            .font(.caption)
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }

    /// At least a sliver, so Velvet's share stays visible on a big phone.
    private func width(_ bytes: Int64, _ full: CGFloat) -> CGFloat {
        guard storage.total > 0, bytes > 0 else { return 0 }
        return max(full * CGFloat(bytes) / CGFloat(storage.total), 2)
    }

    private func key(_ title: String, _ bytes: Int64, _ colour: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(colour).frame(width: 7, height: 7)
            Text(title).foregroundStyle(.secondary)
            Text(bytes.formatted(.byteCount(style: .file))).foregroundStyle(.white)
        }
        .lineLimit(1)
    }
}
