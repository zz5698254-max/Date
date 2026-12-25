import AVFoundation
import SwiftUI

struct CameraScreen: View {
    let onTake: (Take) -> Void

    @EnvironmentObject private var store: TakeStore
    @Environment(\.openLibrary) private var openLibrary
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraController()
    @AppStorage("countdown") private var countdown = 5
    @AppStorage("look") private var savedLook = Data()
    @State private var look = StageLook()

    private var isIdle: Bool { camera.phase == .idle }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            ZStack {
                viewfinder
                if case .countdown(let n) = camera.phase { countdownNumber(n) }
                if wide { wideControls } else { tallControls }
                if camera.permissionDenied { permission }
            }
        }
        .background(.black)
        .statusBarHidden(camera.phase == .recording)
        .onAppear {
            if let saved = try? JSONDecoder().decode(StageLook.self, from: savedLook) { look = saved }
            camera.onFinish = { id, seconds in onTake(store.add(id: id, seconds: seconds, look: look)) }
            camera.setLiveLook(look)
            camera.start()
        }
        .onDisappear { camera.stop() }
        .onChange(of: look) { _, new in
            savedLook = (try? JSONEncoder().encode(new)) ?? Data()
            camera.setLiveLook(new)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { camera.start() } else if phase == .background { camera.stop() }
        }
        .alert("提醒", isPresented: Binding(get: { camera.message != nil }, set: { if !$0 { camera.message = nil } })) {
            Button("好") {}
        } message: {
            Text(camera.message ?? "")
        }
    }

    // MARK: 畫面

    private var viewfinder: some View {
        ZStack {
            CameraPreview(camera: camera)
            if let image = camera.composite {
                Image(uiImage: image).resizable().scaledToFit()
            }
        }
        .ignoresSafeArea()
        .accessibilityLabel("相機畫面")
    }

    private func countdownNumber(_ n: Int) -> some View {
        Text("\(n)")
            .font(.system(size: 180, weight: .thin, design: .rounded))
            .monospacedDigit()
            .shadow(color: .black.opacity(0.6), radius: 20)
            .contentTransition(.numericText(countsDown: true))
            .animation(.snappy, value: n)
            .allowsHitTesting(false)
    }

    // MARK: 控制

    private var tallControls: some View {
        VStack(spacing: 0) {
            topBar.padding(.horizontal, 16).padding(.top, 6)
            Spacer()
            VStack(spacing: 16) {
                if isIdle { BackdropStrip(selection: $look.backdrop) }
                HStack {
                    side { libraryButton }
                    recordButton
                    side { flipButton }
                }
                .padding(.horizontal, 24)
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background { if isIdle { Theme.panel.ignoresSafeArea() } }
        }
    }

    private var wideControls: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                topBar.padding(.top, 10)
                Spacer()
                if isIdle { BackdropStrip(selection: $look.backdrop).padding(.vertical, 8).background(Theme.panel, in: .rect(cornerRadius: 18)) }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            VStack {
                side { flipButton }
                recordButton.padding(.vertical, 12)
                side { libraryButton }
            }
            .padding(.vertical, 12)
            .frame(width: 104)
            .frame(maxHeight: .infinity)
            .background { if isIdle { Theme.panel.ignoresSafeArea() } }
        }
    }

    private func side<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: 56)
            .opacity(isIdle ? 1 : 0)
            .disabled(!isIdle)
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Label(camera.micName.isEmpty ? "麥克風" : camera.micName, systemImage: "mic.fill")
                    .font(.caption)
                    .lineLimit(1)
                LevelBar(level: camera.level, tooLoud: camera.tooLoud).frame(width: 150, height: 4)
                if camera.tooLoud {
                    Text("太大聲，手機拿遠一點").font(.caption2).foregroundStyle(Theme.record)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.panel, in: .rect(cornerRadius: 14))

            Spacer(minLength: 0)

            if let start = camera.startedAt, camera.phase == .recording {
                HStack(spacing: 7) {
                    Circle().fill(Theme.record).frame(width: 9, height: 9)
                    Text(timerInterval: start...Date.distantFuture, countsDown: false).monospacedDigit()
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Theme.panel, in: .capsule)
            } else if isIdle {
                Menu {
                    Picker("倒數", selection: $countdown) {
                        Text("馬上開始").tag(0)
                        Text("3 秒").tag(3)
                        Text("5 秒").tag(5)
                        Text("10 秒").tag(10)
                    }
                } label: {
                    Label(countdown == 0 ? "不倒數" : "\(countdown) 秒", systemImage: "timer")
                        .font(.callout)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Theme.panel, in: .capsule)
                }
                .accessibilityLabel("倒數時間")
            }
        }
    }

    private var recordButton: some View {
        Button {
            switch camera.phase {
            case .idle: camera.record(after: countdown)
            case .countdown: camera.cancelCountdown()
            case .recording: camera.stopRecording()
            case .saving: break
            }
        } label: {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4)
                switch camera.phase {
                case .idle: Circle().fill(Theme.record).padding(8)
                case .countdown: Image(systemName: "xmark").font(.title2.weight(.semibold)).foregroundStyle(.white)
                case .recording: RoundedRectangle(cornerRadius: 7).fill(Theme.record).padding(23)
                case .saving: ProgressView().tint(.white)
                }
            }
            .frame(width: 76, height: 76)
            .background(.black.opacity(0.25), in: .circle)
            .animation(.snappy(duration: 0.2), value: camera.phase)
        }
        .disabled(camera.permissionDenied || camera.phase == .saving)
        .sensoryFeedback(.impact, trigger: camera.phase == .recording)
        .accessibilityLabel(camera.phase == .recording ? "停止錄影" : isIdle ? "開始錄影" : "取消倒數")
    }

    private var libraryButton: some View {
        Button { openLibrary() } label: {
            Color.white.opacity(0.12)
                .overlay {
                    if let take = store.takes.first, let image = UIImage(contentsOfFile: take.thumbnail.path) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "film.stack")
                    }
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .foregroundStyle(.white)
        .accessibilityLabel("我的錄影")
    }

    private var flipButton: some View {
        Button { camera.flip() } label: {
            Image(systemName: "arrow.triangle.2.circlepath.camera")
                .font(.title2)
                .frame(width: 50, height: 50)
                .background(.white.opacity(0.12), in: .circle)
        }
        .foregroundStyle(.white)
        .accessibilityLabel(camera.isFront ? "換成後鏡頭" : "換成前鏡頭")
    }

    private var permission: some View {
        VStack(spacing: 14) {
            Text("需要相機和麥克風權限").font(.headline)
            Text("到設定打開這兩項，回來就能錄。").font(.subheadline).foregroundStyle(.secondary)
            Button("打開設定") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(.black)
        }
        .padding(28)
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
    }
}

struct LevelBar: View {
    let level: Double
    let tooLoud: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18))
                Capsule()
                    .fill(tooLoud ? Theme.record : Theme.accent)
                    .frame(width: max(4, geo.size.width * level))
                    .animation(.linear(duration: 0.08), value: level)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct CameraPreview: UIViewRepresentable {
    let camera: CameraController

    final class Host: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.backgroundColor = .black
        view.preview.session = camera.session
        view.preview.videoGravity = .resizeAspect
        camera.attach(view.preview)
        return view
    }

    func updateUIView(_ view: Host, context: Context) {}
}
