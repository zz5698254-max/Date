import AVFoundation
import CoreImage
import UIKit

/// 相機、麥克風、錄影。錄影時不做任何去背運算，確保畫面不掉格、手機不過熱。
final class CameraController: NSObject, ObservableObject {
    enum Phase: Equatable { case idle, countdown(Int), recording, saving }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var permissionDenied = false
    @Published private(set) var isFront = true
    @Published private(set) var micName = ""
    @Published private(set) var level: Double = 0
    @Published private(set) var tooLoud = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var composite: UIImage?
    @Published var message: String?

    let session = AVCaptureSession()
    var onFinish: ((_ id: String, _ seconds: Double) -> Void)?

    private let queue = DispatchQueue(label: "camera")
    private let previewQueue = DispatchQueue(label: "camera.preview", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    // 以下只在 queue 上使用
    private var configured = false
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var recorder: Recorder?
    private var frameSize = CGSize.zero
    private var audioFormat: CMFormatDescription?
    private var liveLook: StageLook?
    private var previewBusy = false
    private var lastPreview = CACurrentMediaTime()
    private var lastMeter = CACurrentMediaTime()
    private var captureAngle: CGFloat = 90
    private var previewAngle: CGFloat = 90
    private var mirrored = true

    // 以下只在 previewQueue 上使用
    private lazy var segmenter = VisionSegmenter(live: true)
    private var stabilizer = MatteStabilizer()
    private var backdrop: PreparedBackdrop?
    private var backdropSize = CGSize.zero
    private var previewCount = 0

    // 以下只在主執行緒使用
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservers: [NSKeyValueObservation] = []
    private var countdown: Task<Void, Never>?

    // MARK: 啟動

    func start() {
        Task { @MainActor in
            let camera = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            permissionDenied = !(camera && mic)
            guard camera, mic else { return }
            let orientation = Self.interfaceOrientation()
            queue.async {
                self.configureIfNeeded()
                self.configureAudio(orientation)
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func stop() {
        cancelCountdown()
        stopRecording()
        queue.async {
            if self.recorder == nil { self.session.stopRunning() }
        }
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        useCamera(.front)
        if let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        audioOutput.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        applyConnection()
        session.commitConfiguration()
        fixFrameRate()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(failed), name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    private func useCamera(_ position: AVCaptureDevice.Position) {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: camera) else { return }
        let old = videoInput
        if let old { session.removeInput(old) }
        guard session.canAddInput(input) else {
            if let old { session.addInput(old) }
            return
        }
        session.addInput(input)
        videoInput = input
        device = camera
        mirrored = position == .front
        DispatchQueue.main.async {
            self.isFront = position == .front
            self.composite = nil
            self.trackRotation(of: camera)
        }
    }

    /// 固定 30 格。要在 commitConfiguration 之後設，不然會被重設；暗處也不會自己降到 24 格。
    private func fixFrameRate() {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        let rate = CMTime(value: 1, timescale: 30)
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
            device.activeVideoMinFrameDuration = rate
            device.activeVideoMaxFrameDuration = rate
        }
        device.unlockForConfiguration()
    }

    func flip() {
        guard phase == .idle else { return }
        let orientation = Self.interfaceOrientation()
        queue.async {
            self.session.beginConfiguration()
            self.useCamera(self.mirrored ? .back : .front)
            self.applyConnection()
            self.session.commitConfiguration()
            self.fixFrameRate()
            self.configureAudio(orientation)
        }
    }

    /// 存檔的畫面不鏡像，不然右手彈會變左手彈。預覽才鏡像。
    private func applyConnection() {
        guard let connection = videoOutput.connection(with: .video) else { return }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        if recorder == nil, connection.isVideoRotationAngleSupported(captureAngle) { connection.videoRotationAngle = captureAngle }
    }

    // MARK: 旋轉

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        if let device = (session.inputs.compactMap { $0 as? AVCaptureDeviceInput }.first { $0.device.hasMediaType(.video) })?.device {
            trackRotation(of: device)
        }
    }

    private func trackRotation(of device: AVCaptureDevice) {
        rotationObservers.removeAll()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        rotationObservers = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] c, _ in
                DispatchQueue.main.async { self?.applyRotation(c) }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
                DispatchQueue.main.async { self?.applyRotation(c) }
            },
        ]
    }

    private func applyRotation(_ c: AVCaptureDevice.RotationCoordinator) {
        guard c === rotation else { return }
        let preview = c.videoRotationAngleForHorizonLevelPreview, capture = c.videoRotationAngleForHorizonLevelCapture
        if let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(preview) {
            connection.videoRotationAngle = preview
        }
        let orientation = Self.interfaceOrientation()
        queue.async {
            // 錄影途中轉手機不改方向，畫面尺寸才不會變
            guard self.recorder == nil else { return }
            self.previewAngle = preview
            guard capture != self.captureAngle else { return }
            self.captureAngle = capture
            self.applyConnection()
            self.configureAudio(orientation)
        }
    }

    private static func interfaceOrientation() -> UIInterfaceOrientation {
        dispatchPrecondition(condition: .onQueue(.main))
        return MainActor.assumeIsolated {
            (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.interfaceOrientation ?? .portrait
        }
    }

    // MARK: 麥克風

    /// 有接 USB 錄音介面就用它；否則用 iPhone 內建麥克風收立體聲。不用藍牙耳機的麥克風（音質差）。
    private func configureAudio(_ orientation: UIInterfaceOrientation) {
        guard recorder == nil else { return }
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try? audio.setPreferredSampleRate(48_000)
        try? audio.setActive(true)

        let inputs = audio.availableInputs ?? []
        if let external = inputs.first(where: { $0.portType == .usbAudio || $0.portType == .lineIn }) {
            try? audio.setPreferredInput(external)
        } else if let mic = inputs.first(where: { $0.portType == .builtInMic }) {
            try? audio.setPreferredInput(mic)
            let facing: AVAudioSession.Orientation = mirrored ? .front : .back
            if let source = mic.dataSources?.first(where: { $0.orientation == facing }),
               source.supportedPolarPatterns?.contains(.stereo) == true {
                try? source.setPreferredPolarPattern(.stereo)
                try? mic.setPreferredDataSource(source)
                let stereo: AVAudioSession.StereoOrientation
                switch orientation {
                case .landscapeLeft: stereo = .landscapeLeft
                case .landscapeRight: stereo = .landscapeRight
                case .portraitUpsideDown: stereo = .portraitUpsideDown
                default: stereo = .portrait
                }
                try? audio.setPreferredInputOrientation(stereo)
            }
        }
        publishMicName()
    }

    private func publishMicName() {
        let audio = AVAudioSession.sharedInstance()
        guard let input = audio.currentRoute.inputs.first else { return }
        let name = input.portType == .builtInMic ? "內建麥克風" : input.portName
        let text = audio.inputNumberOfChannels >= 2 ? "\(name)・立體聲" : name
        DispatchQueue.main.async { self.micName = text }
    }

    @objc private func routeChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        DispatchQueue.main.async {
            let orientation = Self.interfaceOrientation()
            self.queue.async {
                switch reason {
                case .newDeviceAvailable, .oldDeviceUnavailable: self.configureAudio(orientation)
                default: self.publishMicName()
                }
            }
        }
    }

    // MARK: 錄影

    func record(after seconds: Int) {
        guard phase == .idle else { return }
        countdown = Task { @MainActor in
            for left in stride(from: seconds, to: 0, by: -1) {
                phase = .countdown(left)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            beginRecording()
        }
    }

    func cancelCountdown() {
        guard case .countdown = phase else { return }
        countdown?.cancel()
        phase = .idle
    }

    private func beginRecording() {
        phase = .recording
        startedAt = Date()
        composite = nil
        UIApplication.shared.isIdleTimerDisabled = true
        queue.async {
            do {
                let free = try TakeStore.documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage ?? .max
                guard free > 800_000_000 else { throw CameraError.storage }
                guard self.session.isRunning, self.frameSize != .zero else { throw CameraError.notReady }
                self.lockCamera(true)
                let target = try TakeStore.newFolder()
                self.recorder = try Recorder(id: target.id, url: target.video, size: self.frameSize, audio: self.audioFormat)
            } catch {
                self.lockCamera(false)
                self.reset(message: error.localizedDescription)
            }
        }
    }

    func stopRecording() {
        guard phase == .recording else { return }
        phase = .saving
        // 切出 App 時跟系統多要一點時間，讓檔案好好收尾
        let grace = UIApplication.shared.beginBackgroundTask()
        func release() { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(grace) } }
        queue.async {
            guard let recorder = self.recorder else {
                release()
                return self.reset(message: nil)
            }
            self.recorder = nil
            self.lockCamera(false)
            recorder.finish { result in
                switch result {
                case .success(let seconds):
                    self.reset(message: nil)
                    DispatchQueue.main.async { self.onFinish?(recorder.id, seconds) }
                case .failure(let error):
                    self.reset(message: "這次沒有錄成功：\(error.localizedDescription)")
                }
                release()
            }
        }
    }

    private func reset(message: String?) {
        DispatchQueue.main.async {
            self.phase = .idle
            self.startedAt = nil
            if let message { self.message = message }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// 錄影中鎖住對焦、曝光、白平衡，畫面不會忽明忽暗，去背也更穩。
    private func lockCamera(_ locked: Bool) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        let focus: AVCaptureDevice.FocusMode = locked ? .locked : .continuousAutoFocus
        let exposure: AVCaptureDevice.ExposureMode = locked ? .locked : .continuousAutoExposure
        let white: AVCaptureDevice.WhiteBalanceMode = locked ? .locked : .continuousAutoWhiteBalance
        if device.isFocusModeSupported(focus) { device.focusMode = focus }
        if device.isExposureModeSupported(exposure) { device.exposureMode = exposure }
        if device.isWhiteBalanceModeSupported(white) { device.whiteBalanceMode = white }
        device.unlockForConfiguration()
    }

    @objc private func interrupted() {
        DispatchQueue.main.async {
            self.cancelCountdown()
            guard self.phase == .recording else { return }
            self.stopRecording()
            self.message = "錄影被來電或其他 App 打斷，已經錄到的部分有存下來。"
        }
    }

    @objc private func failed() {
        queue.async {
            if self.recorder == nil, !self.session.isRunning { self.session.startRunning() }
        }
    }

    // MARK: 背景預覽（只在還沒錄的時候跑）

    func setLiveLook(_ look: StageLook?) {
        let look = look?.backdrop == .original ? nil : look
        if look == nil { composite = nil }
        queue.async { self.liveLook = look }
    }

    private func renderPreview(_ buffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        guard let look = liveLook, !previewBusy, now - lastPreview > 0.09 else { return }
        previewBusy = true
        lastPreview = now
        let turn = (Int(previewAngle - captureAngle) % 360 + 360) % 360
        let mirror = mirrored
        previewQueue.async {
            let image = autoreleasepool { self.composePreview(buffer, look: look, turn: turn, mirror: mirror) }
            self.queue.async {
                self.previewBusy = false
                guard self.recorder == nil, self.liveLook != nil else { return }
                DispatchQueue.main.async {
                    guard self.phase != .recording, self.phase != .saving else { return }
                    self.composite = image
                }
            }
        }
    }

    private func composePreview(_ buffer: CVPixelBuffer, look: StageLook, turn: Int, mirror: Bool) -> UIImage? {
        let full = CIImage(cvPixelBuffer: buffer)
        let scale = 540 / min(full.extent.width, full.extent.height)
        let size = CGSize(width: (full.extent.width * scale).rounded(), height: (full.extent.height * scale).rounded())
        let rect = CGRect(origin: .zero, size: size)
        guard let small = Self.buffer(size), let matte = Self.buffer(size) else { return nil }
        StageRenderer.context.render(full.stretched(to: rect), to: small, bounds: rect, colorSpace: StageRenderer.videoColorSpace)
        CVBufferSetAttachment(small, kCVImageBufferCGColorSpaceKey, StageRenderer.videoColorSpace, .shouldPropagate)

        if backdropSize != size { stabilizer = MatteStabilizer() }
        if backdrop?.look != look || backdropSize != size {
            backdrop = BackdropLibrary.prepare(look, size: size)
            backdropSize = size
        }
        previewCount += 1
        guard let backdrop, let subject = try? segmenter.matte(for: small, refreshObjects: previewCount % 2 == 0) else { return nil }
        stabilizer.render(subject, frame: small, into: matte)
        var image = StageRenderer.compose(frame: CIImage(cvPixelBuffer: small), matte: CIImage.raw(matte), backdrop: backdrop,
                                          seed: Double(previewCount % 97))
        if turn != 0 { image = image.oriented(turn == 90 ? .right : turn == 180 ? .down : .left) }
        if mirror { image = image.oriented(.upMirrored) }
        return StageRenderer.context.createCGImage(image, from: image.extent).map { UIImage(cgImage: $0) }
    }

    private static func buffer(_ size: CGSize) -> CVPixelBuffer? {
        var result: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                             kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &result)
        return result
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
            if let recorder {
                recorder.video(sample)
                if recorder.failed { DispatchQueue.main.async { self.stopRecording() } }
            } else {
                frameSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                renderPreview(buffer)
            }
        } else {
            audioFormat = CMSampleBufferGetFormatDescription(sample)
            recorder?.audio(sample)
            meter(connection)
        }
    }

    private func meter(_ connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastMeter > 0.08 else { return }
        lastMeter = now
        let average = connection.audioChannels.map(\.averagePowerLevel).max() ?? -160
        let peak = connection.audioChannels.map(\.peakHoldLevel).max() ?? -160
        let value = Double(min(max((average + 50) / 50, 0), 1))
        DispatchQueue.main.async {
            self.level = value
            self.tooLoud = peak > -0.8
        }
    }
}

enum CameraError: LocalizedError {
    case storage, notReady, empty

    var errorDescription: String? {
        switch self {
        case .storage: return "手機空間不到 800 MB，先清一點空間再錄。"
        case .notReady: return "相機還沒準備好，再按一次。"
        case .empty: return "沒有收到畫面"
        }
    }
}

/// 寫檔：HEVC 畫面＋未壓縮 PCM 音訊。所有方法都在相機的 queue 上呼叫。
final class Recorder {
    let id: String
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInput: AVAssetWriterInput?
    private var start: CMTime?
    private var last = CMTime.zero

    var failed: Bool { writer.status == .failed }

    init(id: String, url: URL, size: CGSize, audio: CMFormatDescription?) throws {
        self.id = id
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // 每 10 秒落地一次，萬一當機，前面錄的還在
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 22_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = true
        videoInput.mediaTimeScale = MatteIndex.timescale
        writer.add(videoInput)
        if let asbd = audio?.audioStreamBasicDescription {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: min(2, Int(asbd.mChannelsPerFrame)),
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }
        guard writer.startWriting() else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
    }

    func video(_ sample: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        let time = sample.presentationTimeStamp
        if start == nil {
            writer.startSession(atSourceTime: time)
            start = time
        }
        if videoInput.isReadyForMoreMediaData, videoInput.append(sample) { last = time }
    }

    func audio(_ sample: CMSampleBuffer) {
        guard writer.status == .writing, let start, let audioInput, audioInput.isReadyForMoreMediaData,
              sample.presentationTimeStamp >= start else { return }
        audioInput.append(sample)
    }

    func finish(_ done: @escaping (Result<Double, Error>) -> Void) {
        guard let start, writer.status == .writing else {
            let error = writer.error ?? CameraError.empty
            writer.cancelWriting()
            return done(.failure(error))
        }
        let end = last + CMTime(value: 1, timescale: 30)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.endSession(atSourceTime: end)
        writer.finishWriting { [writer] in
            if writer.status == .completed {
                done(.success((end - start).seconds))
            } else {
                done(.failure(writer.error ?? CameraError.empty))
            }
        }
    }
}
