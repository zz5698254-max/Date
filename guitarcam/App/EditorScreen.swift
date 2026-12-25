import AVKit
import Photos
import SwiftUI

/// 執行緒安全的取消旗標。
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor
final class EditorModel: ObservableObject {
    enum Phase: Equatable { case analyzing, ready, failed(String) }

    @Published private(set) var phase: Phase = .analyzing
    @Published private(set) var progress = 0.0
    @Published private(set) var remaining: String?
    @Published private(set) var still: UIImage?
    @Published private(set) var exporting: Double?
    @Published private(set) var exported: URL?
    @Published private(set) var saved = false
    @Published var message: String?
    @Published var fast = false { didSet { fastFlag.isOn = fast; meterStart = nil } }
    @Published var look: StageLook { didSet { if look != oldValue { lookChanged() } } }

    let take: Take
    let player = AVPlayer()

    private var assembly: StageAssembly?
    private var stillFrame: (frame: CVPixelBuffer, matte: CVPixelBuffer)?
    private let fastFlag = Flag()
    private var analysisCancel: Flag?
    private var exportCancel: Flag?
    private var exportInterrupted = false
    private var active = false
    private var refresh: Task<Void, Never>?
    private var meterStart: (time: Date, progress: Double)?

    init(take: Take) {
        self.take = take
        look = take.look
        if MatteIndex.load(take.folder).finished { progress = 1 }
    }

    // MARK: 去背

    func resume() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if assembly == nil, analysisCancel == nil { analyze() }
        active = true
        restartExportIfNeeded()
    }

    /// 匯出被切出 App 打斷時，等舊的收尾完、人也回來了，再重新匯出。
    private func restartExportIfNeeded() {
        guard exportInterrupted, active, exporting == nil else { return }
        exportInterrupted = false
        export()
    }

    /// 切出 App 時 iOS 不給用 GPU，先停下來，回來自動接著做。
    func suspend() {
        active = false
        analysisCancel?.isOn = true
        analysisCancel = nil
        if exporting != nil {
            exportInterrupted = true
            exportCancel?.isOn = true
        }
        player.pause()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func retry() {
        phase = .analyzing
        analyze()
    }

    private func analyze() {
        let cancel = Flag(), take = take, fastFlag = fastFlag
        analysisCancel = cancel
        meterStart = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                if stillFrame == nil, !MatteIndex.load(take.folder).finished { await loadStill() }
                try await MatteAnalyzer.run(
                    video: take.video, folder: take.folder, segmenter: VisionSegmenter(live: false),
                    fast: { fastFlag.isOn }, isCancelled: { cancel.isOn },
                    progress: { value in Task { @MainActor [weak self] in self?.advance(value) } })
                let loaded = try await StageAssembly.load(video: take.video, folder: take.folder)
                guard !cancel.isOn else { return }
                assembly = loaded
                analysisCancel = nil
                phase = .ready
                await showInPlayer()
            } catch is CancellationError {
            } catch {
                guard !cancel.isOn else { return }
                analysisCancel = nil
                phase = .failed(error.localizedDescription)
            }
            if exporting == nil { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    private func advance(_ value: Double) {
        progress = value
        let now = Date()
        guard let start = meterStart else {
            meterStart = (now, value)
            return
        }
        let spent = now.timeIntervalSince(start.time), done = value - start.progress
        guard spent > 3, done > 0.001 else { return }
        let left = spent / done * (1 - value)
        remaining = left < 60 ? "不到 1 分鐘" : "約 \(Int((left / 60).rounded(.up))) 分鐘"
    }

    // MARK: 等待時先看一張合成照，背景可以先挑

    private func loadStill() async {
        let take = take
        let result = await Task.detached(priority: .userInitiated) { () -> (CVPixelBuffer, CVPixelBuffer)? in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take.video))
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 2)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 2)
            guard let image = try? await generator.image(at: CMTime(seconds: take.seconds * 0.4, preferredTimescale: 600)).image,
                  let frame = Self.buffer(image.width, image.height), let matte = Self.buffer(image.width, image.height) else { return nil }
            let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            StageRenderer.context.render(CIImage(cgImage: image), to: frame, bounds: rect, colorSpace: StageRenderer.videoColorSpace)
            CVBufferSetAttachment(frame, kCVImageBufferCGColorSpaceKey, StageRenderer.videoColorSpace, .shouldPropagate)
            guard let subject = try? VisionSegmenter(live: false).matte(for: frame, refreshObjects: true) else { return nil }
            MatteStabilizer().render(subject, frame: frame, into: matte)
            return (frame, matte)
        }.value
        stillFrame = result.map { ($0.0, $0.1) }
        await renderStill()
    }

    private func renderStill() async {
        guard let stillFrame else { return }
        let look = look
        still = await Task.detached(priority: .userInitiated) {
            let frame = CIImage(cvPixelBuffer: stillFrame.frame)
            var image = frame
            if let backdrop = BackdropLibrary.prepare(look, size: frame.extent.size) {
                image = StageRenderer.compose(frame: frame, matte: CIImage.raw(stillFrame.matte), backdrop: backdrop, seed: 1)
            }
            return StageRenderer.context.createCGImage(image, from: frame.extent).map { UIImage(cgImage: $0) }
        }.value
    }

    nonisolated private static func buffer(_ width: Int, _ height: Int) -> CVPixelBuffer? {
        var result: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                             kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &result)
        return result
    }

    // MARK: 換背景

    private func lookChanged() {
        exported = nil
        saved = false
        refresh?.cancel()
        refresh = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            if assembly == nil { await renderStill() } else { await applyLook() }
        }
    }

    private func showInPlayer() async {
        guard let assembly else { return }
        let item = AVPlayerItem(asset: assembly.composition)
        let look = look
        item.videoComposition = await Task.detached { Self.videoComposition(assembly, look) }.value
        player.replaceCurrentItem(with: item)
        still = nil
        stillFrame = nil
        player.play()
    }

    private func applyLook() async {
        guard let assembly, let item = player.currentItem else { return }
        let look = look
        let composition = await Task.detached(priority: .userInitiated) { Self.videoComposition(assembly, look) }.value
        guard look == self.look else { return }
        item.videoComposition = composition
        if player.rate == 0 {
            await player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    nonisolated private static func videoComposition(_ assembly: StageAssembly, _ look: StageLook) -> AVVideoComposition? {
        BackdropLibrary.prepare(look, size: assembly.size).map { assembly.videoComposition($0) }
    }

    // MARK: 匯出

    func export() {
        guard let assembly, exporting == nil else { return }
        player.pause()
        exporting = 0
        let cancel = Flag(), look = look, take = take
        exportCancel = cancel
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("彈唱-\(take.id).mp4")
            do {
                let backdrop = await Task.detached { BackdropLibrary.prepare(look, size: assembly.size) }.value
                try await StageExporter.export(assembly, backdrop: backdrop, to: url, isCancelled: { cancel.isOn },
                                               progress: { value in Task { @MainActor [weak self] in
                                                   if self?.exporting != nil { self?.exporting = value }
                                               } })
                exported = url
                try await Self.saveToPhotos(url)
                saved = true
            } catch is CancellationError {
            } catch {
                message = error.localizedDescription
            }
            exporting = nil
            UIApplication.shared.isIdleTimerDisabled = false
            restartExportIfNeeded()
        }
    }

    func cancelExport() { exportCancel?.isOn = true }

    nonisolated private static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw PhotosDenied() }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
        }
    }

    private struct PhotosDenied: LocalizedError {
        var errorDescription: String? { "影片做好了，但沒有照片權限，所以沒存進相簿。可以用「分享」存檔，或到設定打開照片權限。" }
    }
}

struct EditorScreen: View {
    @EnvironmentObject private var store: TakeStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: EditorModel

    init(take: Take) { _model = StateObject(wrappedValue: EditorModel(take: take)) }

    var body: some View {
        GeometryReader { geo in
            if geo.size.width > geo.size.height {
                HStack(spacing: 0) {
                    stage
                    ScrollView { panel }.frame(width: min(360, geo.size.width * 0.42)).scrollBounceBehavior(.basedOnSize)
                }
            } else {
                VStack(spacing: 0) {
                    stage
                    panel
                }
            }
        }
        .background(.black)
        .navigationTitle(model.take.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.resume() }
        .onDisappear {
            model.suspend()
            save()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.resume() }
            if phase == .background {
                model.suspend()
                save()
            }
        }
        .alert("提醒", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好") {}
        } message: {
            Text(model.message ?? "")
        }
    }

    private func save() {
        var take = model.take
        take.look = model.look
        store.update(take)
    }

    private var stage: some View {
        ZStack {
            if model.phase == .ready {
                VideoPlayer(player: model.player)
            } else if let still = model.still {
                Image(uiImage: still).resizable().scaledToFit()
            } else if let thumb = UIImage(contentsOfFile: model.take.thumbnail.path) {
                Image(uiImage: thumb).resizable().scaledToFit().blur(radius: 14).opacity(0.6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var panel: some View {
        VStack(spacing: 16) {
            status
            BackdropStrip(selection: $model.look.backdrop)
            if model.look.backdrop != .original {
                VStack(spacing: 6) {
                    slider("背景虛化", $model.look.blur)
                    slider("光線融合", $model.look.blend)
                }
                .padding(.horizontal, 20)
            }
            actions.padding(.horizontal, 20)
        }
        .padding(.vertical, 16)
        .disabled(model.exporting != nil)
        .animation(.snappy, value: model.look.backdrop == .original)
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .ready:
            EmptyView()
        case .failed(let why):
            VStack(spacing: 8) {
                Text("去背沒有完成").font(.headline)
                Text(why).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("再試一次") { model.retry() }.buttonStyle(.bordered)
            }
            .padding(.horizontal, 20)
        case .analyzing:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("正在把你和吉他去背 \(Int(model.progress * 100))%").monospacedDigit()
                    Spacer()
                    if let left = model.remaining { Text(left).foregroundStyle(.secondary) }
                }
                .font(.subheadline)
                ProgressView(value: model.progress)
                Toggle(isOn: $model.fast) {
                    Text("快速模式（吉他邊緣稍微粗一點）").font(.footnote).foregroundStyle(.secondary)
                }
                Text("只需要做一次，之後換背景都是即時的。離開畫面會暫停，回來會接著做。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
        }
    }

    private func slider(_ name: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 14) {
            Text(name).font(.footnote).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
            Slider(value: value, in: 0...1).accessibilityLabel(name)
        }
    }

    @ViewBuilder private var actions: some View {
        if let value = model.exporting {
            HStack(spacing: 14) {
                ProgressView(value: value)
                Text("\(Int(value * 100))%").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                Button("取消") { model.cancelExport() }.font(.footnote)
            }
            .frame(height: 50)
            .environment(\.isEnabled, true)
        } else {
            HStack(spacing: 12) {
                Button { model.export() } label: {
                    Label(model.saved ? "已存到照片" : "存到照片", systemImage: model.saved ? "checkmark" : "square.and.arrow.down")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .disabled(model.phase != .ready || model.saved)
                if let url = model.exported {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up").frame(minWidth: 34, minHeight: 34) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("分享")
                }
            }
        }
    }
}
