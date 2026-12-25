import CoreImage
import ImageIO
import PhotosUI
import SwiftUI
import UIKit

/// 內建背景＋使用者從相簿加的背景。
@MainActor
final class BackdropLibrary: ObservableObject {
    static let shared = BackdropLibrary()

    static let builtin: [(id: String, name: String)] = [
        ("window_light", "午後窗光"),
        ("wood_slats", "胡桃木牆"),
        ("velvet_green", "墨綠絨幕"),
        ("velvet_red", "酒紅絨幕"),
        ("night_bokeh", "夜燈"),
        ("canvas_backdrop", "手繪畫布"),
        ("midnight_blue", "午夜藍"),
        ("concrete", "清水模"),
    ]

    @Published private(set) var custom: [String] = []
    private var thumbnails: [Backdrop: UIImage] = [:]
    private static let folder = TakeStore.documents.appendingPathComponent("Backgrounds", isDirectory: true)

    private init() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        custom = files.filter { $0.hasSuffix(".jpg") }.sorted(by: >)
    }

    nonisolated static func url(for backdrop: Backdrop) -> URL? {
        switch backdrop {
        case .original, .room: return nil
        case .builtin(let id): return Bundle.main.url(forResource: id, withExtension: "jpg")
        case .custom(let file):
            return TakeStore.documents.appendingPathComponent("Backgrounds", isDirectory: true).appendingPathComponent(file)
        }
    }

    nonisolated static func prepare(_ look: StageLook, size: CGSize) -> PreparedBackdrop? {
        switch look.backdrop {
        case .original: return nil
        case .room: return PreparedBackdrop(look: look, image: nil, size: size)
        case .builtin, .custom:
            // 自訂背景被刪掉時，退回虛化自己的房間
            let image = url(for: look.backdrop).flatMap { CIImage(contentsOf: $0) }
            return PreparedBackdrop(look: look, image: image, size: size)
        }
    }

    func thumbnail(_ backdrop: Backdrop) -> UIImage? {
        if let hit = thumbnails[backdrop] { return hit }
        guard let url = Self.url(for: backdrop), let image = Self.downsample(url: url, side: 220) else { return nil }
        thumbnails[backdrop] = image
        return image
    }

    func add(_ item: PhotosPickerItem) async -> Backdrop? {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = Self.downsample(source: source, side: 2600),
              let jpeg = image.jpegData(compressionQuality: 0.92) else { return nil }
        let name = String(format: "%.0f.jpg", Date().timeIntervalSince1970 * 1000)
        guard (try? jpeg.write(to: Self.folder.appendingPathComponent(name))) != nil else { return nil }
        custom.insert(name, at: 0)
        return .custom(name)
    }

    func delete(_ file: String) {
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(file))
        custom.removeAll { $0 == file }
    }

    private static func downsample(url: URL, side: CGFloat) -> UIImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { downsample(source: $0, side: side) }
    }

    private static func downsample(source: CGImageSource, side: CGFloat) -> UIImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// 橫向捲動的背景選單，錄影頁和編輯頁共用。
struct BackdropStrip: View {
    @ObservedObject private var library = BackdropLibrary.shared
    @Binding var selection: Backdrop
    @State private var picked: PhotosPickerItem?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    PhotosPicker(selection: $picked, matching: .images) {
                        cell(name: "我的照片", selected: false) { Image(systemName: "plus").font(.title3) }
                    }
                    symbol(.original, "原始畫面", "video")
                    symbol(.room, "房間虛化", "camera.aperture")
                    ForEach(library.custom, id: \.self) { file in
                        photo(.custom(file), "自訂")
                            .contextMenu {
                                Button("刪除這張背景", systemImage: "trash", role: .destructive) {
                                    if selection == .custom(file) { selection = .room }
                                    library.delete(file)
                                }
                            }
                    }
                    ForEach(BackdropLibrary.builtin, id: \.id) { photo(.builtin($0.id), $0.name) }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task { if let added = await library.add(item) { selection = added } }
        }
    }

    private func symbol(_ backdrop: Backdrop, _ name: String, _ icon: String) -> some View {
        Button { selection = backdrop } label: {
            cell(name: name, selected: selection == backdrop) { Image(systemName: icon).font(.title3) }
        }
        .id(backdrop)
    }

    private func photo(_ backdrop: Backdrop, _ name: String) -> some View {
        Button { selection = backdrop } label: {
            cell(name: name, selected: selection == backdrop) {
                if let image = library.thumbnail(backdrop) {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
        }
        .id(backdrop)
    }

    private func cell<Content: View>(name: String, selected: Bool, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 5) {
            Color.white.opacity(0.10)
                .overlay { content() }
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(selected ? Theme.accent : .white.opacity(0.14), lineWidth: selected ? 2.5 : 1)
                }
            Text(name)
                .font(.caption2)
                .foregroundStyle(selected ? Theme.accent : .white.opacity(0.75))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .frame(minWidth: 62)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
