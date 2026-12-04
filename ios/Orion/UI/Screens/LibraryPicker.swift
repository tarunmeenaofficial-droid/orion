import Photos
import SwiftUI

/// Orion's own photo/video picker: the system picker has no "Select All". Shows the library
/// (newest first) or one album, with Select All / Deselect All, and hands the chosen assets to the
/// transfer queue, which sends their untouched originals.
struct LibraryPicker: View {
    enum Kind: String, Identifiable {
        case videos, photos
        var id: String { rawValue }
        var mediaType: PHAssetMediaType { self == .videos ? .video : .image }
        var noun: String { self == .videos ? "video" : "photo" }
    }

    let kind: Kind
    let onSend: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var result: PHFetchResult<PHAsset>?
    @State private var selected: Set<String> = []
    @State private var albums: [PHAssetCollection] = []
    @State private var album: PHAssetCollection?
    @State private var limited = false
    @State private var denied = false
    @State private var manager = PHCachingImageManager()
    @State private var sizeCache: [String: Int64] = [:]   // asset id → bytes of its originals
    @State private var selectedBytes: Int64?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    private var count: Int { result?.count ?? 0 }
    private var allSelected: Bool { count > 0 && selected.count == count }

    var body: some View {
        VStack(spacing: 0) {
            if denied {
                ContentUnavailableView("No access to Photos", systemImage: "photo.badge.exclamationmark",
                                       description: Text("Allow it in iPhone Settings › Orion › Photos › Full Access."))
            } else if let result {
                if limited {
                    Text("Limited access: only the items you allowed are shown. Settings › Orion › Photos › Full Access shows everything.")
                        .font(.caption).foregroundStyle(Theme.muted).padding(8)
                }
                if result.count == 0 {
                    ContentUnavailableView("No \(kind.noun)s here", systemImage: kind == .videos ? "video.slash" : "photo")
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(0..<result.count, id: \.self) { i in
                                let asset = result.object(at: i)
                                AssetThumb(asset: asset, manager: manager, selected: selected.contains(asset.localIdentifier))
                                    .onTapGesture { toggle(asset.localIdentifier) }
                            }
                        }
                    }
                }
                sendBar
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .navigationTitle(album?.localizedTitle ?? (kind == .videos ? "All videos" : "All photos"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .principal) { albumMenu }
            ToolbarItem(placement: .topBarTrailing) {
                Button(allSelected ? "Deselect All" : "Select All") { selectAll(!allSelected) }
                    .disabled(count == 0)
            }
        }
        .task { await load() }
        .task(id: selected) { await measure() }
    }

    private var albumMenu: some View {
        Menu {
            Button(kind == .videos ? "All videos" : "All photos") { choose(nil) }
            ForEach(albums, id: \.localIdentifier) { a in
                Button(a.localizedTitle ?? "Album") { choose(a) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(album?.localizedTitle ?? (kind == .videos ? "All videos" : "All photos")).font(.headline)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
            .foregroundStyle(Theme.text)
        }
    }

    private var sendBar: some View {
        VStack(spacing: 6) {
            Button {
                let ids = Array(selected)
                dismiss()
                onSend(ids)
            } label: {
                Text(selected.isEmpty ? "Select \(kind.noun)s" : "Send \(selected.count) \(kind.noun)\(selected.count == 1 ? "" : "s") as originals")
                    .font(.headline).frame(maxWidth: .infinity).frame(height: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected.isEmpty)
            Text(summary).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
        }
        .padding(12)
        .background(.bar)
    }

    private var summary: String {
        var s = "\(selected.count) of \(count) selected"
        if !selected.isEmpty {
            if let b = selectedBytes { s += " · " + ByteCountFormatter().string(fromByteCount: b) } else { s += " · adding up…" }
        }
        return s + " · untouched originals, verified"
    }

    /// Total size of the selected originals (like a download's size), looked up off the main thread
    /// and remembered per item, so Select All on thousands of videos stays smooth.
    private func measure() async {
        guard !selected.isEmpty else {
            selectedBytes = 0
            return
        }
        try? await Task.sleep(nanoseconds: 250_000_000)  // wait until the selection settles
        if Task.isCancelled { return }
        selectedBytes = nil
        let missing = selected.filter { sizeCache[$0] == nil }
        if !missing.isEmpty {
            let sizes = await Task.detached(priority: .userInitiated) { TransferManager.originalSizes(Array(missing)) }.value
            if Task.isCancelled { return }
            sizeCache.merge(sizes) { a, _ in a }
        }
        selectedBytes = selected.reduce(Int64(0)) { $0 + (sizeCache[$1] ?? 0) }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        Haptics.tap()
    }

    private func selectAll(_ on: Bool) {
        guard let result else { return }
        if on {
            var ids = Set<String>()
            ids.reserveCapacity(result.count)
            result.enumerateObjects { a, _, _ in ids.insert(a.localIdentifier) }
            selected = ids
        } else {
            selected.removeAll()
        }
        Haptics.tap()
    }

    private func choose(_ a: PHAssetCollection?) {
        album = a
        selected.removeAll()
        result = fetch(in: a)
    }

    private func fetch(in collection: PHAssetCollection?) -> PHFetchResult<PHAsset> {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.predicate = NSPredicate(format: "mediaType == %d", kind.mediaType.rawValue)
        if let collection { return PHAsset.fetchAssets(in: collection, options: o) }
        return PHAsset.fetchAssets(with: o)
    }

    private func load() async {
        let st = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard st == .authorized || st == .limited else {
            denied = true
            return
        }
        limited = st == .limited
        result = fetch(in: nil)
        var list: [PHAssetCollection] = []
        let smart: [PHAssetCollectionSubtype] = kind == .videos ? [.smartAlbumFavorites, .smartAlbumSlomoVideos, .smartAlbumTimelapses]
                                                                 : [.smartAlbumFavorites, .smartAlbumLivePhotos, .smartAlbumScreenshots, .smartAlbumSelfPortraits]
        for s in smart {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: s, options: nil).enumerateObjects { c, _, _ in list.append(c) }
        }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in list.append(c) }
        albums = list
    }
}

/// One square thumbnail with selection mark and (for videos) the duration.
private struct AssetThumb: View {
    let asset: PHAsset
    let manager: PHCachingImageManager
    let selected: Bool
    @State private var image: UIImage?

    var body: some View {
        Color(white: 0.14)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(Self.duration(asset.duration))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : .white)
                    .background(Circle().fill(selected ? .white : .black.opacity(0.25)).padding(2))
                    .shadow(radius: 2)
                    .padding(5)
            }
            .overlay {
                if selected { Rectangle().stroke(Color.accentColor, lineWidth: 3) }
            }
            .contentShape(Rectangle())
            .task(id: asset.localIdentifier) { image = await thumbnail() }
    }

    private func thumbnail() async -> UIImage? {
        await withCheckedContinuation { cont in
            let o = PHImageRequestOptions()
            o.deliveryMode = .highQualityFormat  // exactly one callback
            o.resizeMode = .fast
            o.isNetworkAccessAllowed = true
            manager.requestImage(for: asset, targetSize: CGSize(width: 240, height: 240), contentMode: .aspectFill, options: o) { img, _ in
                cont.resume(returning: img)
            }
        }
    }

    private static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
