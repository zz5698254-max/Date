import AVFoundation
import SwiftUI
import UIKit

/// 一次彈唱。資料夾裡有 raw.mov（原始畫面＋無損音訊）、matte-*.mov（去背）、take.json。
struct Take: Codable, Identifiable, Hashable {
    var id: String
    var date: Date
    var seconds: Double
    var look: StageLook

    var folder: URL { TakeStore.takesFolder.appendingPathComponent(id, isDirectory: true) }
    var video: URL { folder.appendingPathComponent("raw.mov") }
    var thumbnail: URL { folder.appendingPathComponent("thumb.jpg") }

    var title: String { date.formatted(.dateTime.month().day().hour().minute()) }
    var length: String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

@MainActor
final class TakeStore: ObservableObject {
    @Published private(set) var takes: [Take] = []

    nonisolated static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    nonisolated static let takesFolder = documents.appendingPathComponent("Takes", isDirectory: true)

    init() {
        let manager = FileManager.default
        try? manager.createDirectory(at: Self.takesFolder, withIntermediateDirectories: true)
        let folders = (try? manager.contentsOfDirectory(at: Self.takesFolder, includingPropertiesForKeys: nil)) ?? []
        takes = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("take.json")) else { return nil }
            return try? JSONDecoder().decode(Take.self, from: data)
        }
        .sorted { $0.date > $1.date }
        let known = Set(takes.map(\.id))
        let lost = folders.filter { !known.contains($0.lastPathComponent) }
        if !lost.isEmpty { Task { await recover(lost) } }
    }

    /// 錄到一半 App 被關掉：影片還在，只是沒登記。補回清單。
    private func recover(_ folders: [URL]) async {
        for folder in folders {
            let video = folder.appendingPathComponent("raw.mov")
            guard let seconds = try? await AVURLAsset(url: video).load(.duration).seconds, seconds > 1 else { continue }
            let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate
            _ = add(id: folder.lastPathComponent, seconds: seconds, look: StageLook(), date: created ?? Date())
        }
    }

    /// 錄影前先準備好資料夾，錄完再呼叫 add。
    nonisolated static func newFolder() throws -> (id: String, video: URL) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let folder = takesFolder.appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (stamp, folder.appendingPathComponent("raw.mov"))
    }

    func add(id: String, seconds: Double, look: StageLook, date: Date = Date()) -> Take {
        let take = Take(id: id, date: date, seconds: seconds, look: look)
        takes.insert(take, at: 0)
        takes.sort { $0.date > $1.date }
        save(take)
        Task.detached(priority: .utility) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take.video))
            generator.maximumSize = CGSize(width: 480, height: 480)
            if let image = try? await generator.image(at: CMTime(seconds: min(2, seconds / 2), preferredTimescale: 600)).image {
                try? UIImage(cgImage: image).jpegData(compressionQuality: 0.8)?.write(to: take.thumbnail)
                await MainActor.run { self.objectWillChange.send() }
            }
        }
        return take
    }

    func update(_ take: Take) {
        guard let i = takes.firstIndex(where: { $0.id == take.id }), takes[i] != take else { return }
        takes[i] = take
        save(take)
    }

    func delete(_ take: Take) {
        try? FileManager.default.removeItem(at: take.folder)
        takes.removeAll { $0.id == take.id }
    }

    private func save(_ take: Take) {
        try? JSONEncoder().encode(take).write(to: take.folder.appendingPathComponent("take.json"), options: .atomic)
    }
}
