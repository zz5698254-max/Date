import SwiftUI

@main
struct GuitarCamApp: App {
    @StateObject private var store = TakeStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: TakeStore
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            CameraScreen { take in path.append(take.id) }
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: String.self) { id in
                    if id == "library" {
                        LibraryScreen { path.append($0.id) }
                    } else if let take = store.takes.first(where: { $0.id == id }) {
                        EditorScreen(take: take)
                    }
                }
                .environment(\.openLibrary, { path.append("library") })
        }
        #if targetEnvironment(simulator)
        .onAppear {
            // 自動截圖用：-openTake <id> 直接打開某一支
            if let id = UserDefaults.standard.string(forKey: "openTake") { path = [id] }
        }
        #endif
    }
}

enum Theme {
    static let accent = Color(red: 0.93, green: 0.70, blue: 0.38)
    static let record = Color(red: 0.93, green: 0.27, blue: 0.23)
    static let panel = Color.black.opacity(0.55)
}

private struct OpenLibraryKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openLibrary: () -> Void {
        get { self[OpenLibraryKey.self] }
        set { self[OpenLibraryKey.self] = newValue }
    }
}
