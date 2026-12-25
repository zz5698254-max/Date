import SwiftUI

struct LibraryScreen: View {
    let open: (Take) -> Void

    @EnvironmentObject private var store: TakeStore
    @State private var deleting: Take?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 16) {
                ForEach(store.takes) { take in
                    Button { open(take) } label: { card(take) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("刪除", systemImage: "trash", role: .destructive) { deleting = take }
                        }
                }
            }
            .padding(16)
        }
        .overlay {
            if store.takes.isEmpty {
                ContentUnavailableView("還沒有錄影", systemImage: "guitars", description: Text("回到相機，按紅色按鈕錄第一支。"))
            }
        }
        .navigationTitle("我的錄影")
        .confirmationDialog("刪除這支錄影？原始檔也會一起刪掉，已經存到照片的不受影響。",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { take in
            Button("刪除", role: .destructive) { store.delete(take) }
        }
    }

    private func card(_ take: Take) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.white.opacity(0.08)
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay {
                    if let image = UIImage(contentsOfFile: take.thumbnail.path) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    Text(take.length)
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: .capsule)
                        .padding(8)
                }
            Text(take.title).font(.footnote).foregroundStyle(.secondary)
        }
        .contentShape(.rect)
    }
}
