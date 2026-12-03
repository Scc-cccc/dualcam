import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Photos

/// 双摄同时录制引擎。
///
/// 用 AVCaptureMultiCamSession 同时采集后置广角 + 前置摄像头 + 麦克风：
/// 两路视频走 AVCaptureVideoDataOutput（32BGRA），以当前主摄的帧为时钟，
/// 用 CIContext 实时合成（主摄全屏 + 另一路右下角画中画、带白边），
/// 再连同 AAC 音频一起写入一个 mp4，最后存入系统相册。
final class MultiCamEngine: NSObject, ObservableObject {

    // MARK: - 对外状态（供 UI 订阅，均在主线程更新）

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var statusMessage = "正在准备相机…"
    @Published private(set) var isReady = false

    // MARK: - 队列

    /// 会话配置专用队列（begin/commitConfiguration、startRunning 都在这里做）。
    private let sessionQueue = DispatchQueue(label: "com.az.dualcam.session")
    /// 所有样本回调与写文件操作都串行在这条队列上，避免 AVAssetWriter 跨线程访问。
    private let captureQueue = DispatchQueue(label: "com.az.dualcam.capture")

    // MARK: - 采集会话（主要在 sessionQueue 上配置）

    private let session = AVCaptureMultiCamSession()
    private var sessionConfigured = false
    private var backVideoPort: AVCaptureInput.Port?
    private var frontVideoPort: AVCaptureInput.Port?
    private let backVideoOutput = AVCaptureVideoDataOutput()
    private let frontVideoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var previewConnections: [AVCaptureConnection] = []
    private weak var mainPreviewLayer: AVCaptureVideoPreviewLayer?
    private weak var pipPreviewLayer: AVCaptureVideoPreviewLayer?

    /// 主/辅切换状态：true 表示前置是主摄。UI、sessionQueue、captureQueue 都会读写，用锁保护。
    private let stateLock = NSLock()
    private var _frontIsMain = false
    private var frontIsMain: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _frontIsMain
    }

    // MARK: - 合成与写入（以下属性只在 captureQueue 上访问）

    private var latestBackBuffer: CVPixelBuffer?
    private var latestFrontBuffer: CVPixelBuffer?
    private var wantsRecording = false
    private var writer: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var videoFormatDescription: CMVideoFormatDescription?
    private var writerStarted = false
    private var sessionStartPTS = CMTime.invalid
    private var canvasSize = CGSize.zero
    private var outputURL: URL?
    private let ciContext = CIContext()

    // MARK: - 计时

    private var timer: Timer?
    private var recordStartDate: Date?
    private var prepareStarted = false

    private struct ConfigError: Error {
        let message: String
    }

    // MARK: - 准备：权限 + 会话配置

    func prepare() {
        guard !prepareStarted else { return }
        prepareStarted = true
        Task { [weak self] in
            guard let self else { return }
            let cameraOK = await Self.requestAccess(for: .video)
            let micOK = await Self.requestAccess(for: .audio)
            _ = await Self.requestPhotoAddAuthorization()
            guard cameraOK, micOK else {
                self.setStatus("需要相机和麦克风权限才能录制，请到「设置 → DualCam」里允许使用相机和麦克风")
                return
            }
            guard AVCaptureMultiCamSession.isMultiCamSupported else {
                self.setStatus("此设备不支持双摄同时录制")
                return
            }
            self.sessionQueue.async { self.configureSession() }
        }
    }

    private static func requestAccess(for mediaType: AVMediaType) async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: mediaType) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private static func requestPhotoAddAuthorization() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        do {
            try configureSessionBody()
            session.commitConfiguration()
        } catch let error as ConfigError {
            session.commitConfiguration()
            setStatus(error.message)
            return
        } catch {
            session.commitConfiguration()
            setStatus("相机初始化失败：\(error.localizedDescription)")
            return
        }
        sessionConfigured = true
        session.startRunning()
        DispatchQueue.main.async {
            self.isReady = true
            self.statusMessage = "准备就绪，点红色按钮开始录制"
        }
    }

    private func configureSessionBody() throws {
        guard let backDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let frontDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let micDevice = AVCaptureDevice.default(for: .audio) else {
            throw ConfigError(message: "找不到可用的摄像头或麦克风")
        }

        configureDevice(backDevice)
        configureDevice(frontDevice)

        let backInput = try AVCaptureDeviceInput(device: backDevice)
        let frontInput = try AVCaptureDeviceInput(device: frontDevice)
        let micInput = try AVCaptureDeviceInput(device: micDevice)

        guard session.canAddInput(backInput),
              session.canAddInput(frontInput),
              session.canAddInput(micInput) else {
            throw ConfigError(message: "无法添加摄像头输入")
        }
        // 多摄会话必须用 WithNoConnections 的方式加输入/输出，再手动建连接。
        session.addInputWithNoConnections(backInput)
        session.addInputWithNoConnections(frontInput)
        session.addInputWithNoConnections(micInput)

        guard let backPort = backInput.ports.first(where: { $0.mediaType == .video }),
              let frontPort = frontInput.ports.first(where: { $0.mediaType == .video }),
              let micPort = micInput.ports.first(where: { $0.mediaType == .audio }) else {
            throw ConfigError(message: "无法获取摄像头端口")
        }
        backVideoPort = backPort
        frontVideoPort = frontPort

        let videoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        for output in [backVideoOutput, frontVideoOutput] {
            output.videoSettings = videoSettings
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: captureQueue)
            guard session.canAddOutput(output) else {
                throw ConfigError(message: "无法添加视频输出")
            }
            session.addOutputWithNoConnections(output)
        }
        audioOutput.setSampleBufferDelegate(self, queue: captureQueue)
        guard session.canAddOutput(audioOutput) else {
            throw ConfigError(message: "无法添加音频输出")
        }
        session.addOutputWithNoConnections(audioOutput)

        // 后置数据连接：竖屏方向，不镜像。
        let backConnection = AVCaptureConnection(inputPorts: [backPort], output: backVideoOutput)
        if backConnection.isVideoOrientationSupported {
            backConnection.videoOrientation = .portrait
        }
        guard session.canAddConnection(backConnection) else {
            throw ConfigError(message: "无法连接后置摄像头")
        }
        session.addConnection(backConnection)

        // 前置数据连接：竖屏方向，镜像，保证合成画面和预览里看到的一致。
        let frontConnection = AVCaptureConnection(inputPorts: [frontPort], output: frontVideoOutput)
        if frontConnection.isVideoOrientationSupported {
            frontConnection.videoOrientation = .portrait
        }
        if frontConnection.isVideoMirroringSupported {
            frontConnection.automaticallyAdjustsVideoMirroring = false
            frontConnection.isVideoMirrored = true
        }
        guard session.canAddConnection(frontConnection) else {
            throw ConfigError(message: "无法连接前置摄像头")
        }
        session.addConnection(frontConnection)

        let audioConnection = AVCaptureConnection(inputPorts: [micPort], output: audioOutput)
        guard session.canAddConnection(audioConnection) else {
            throw ConfigError(message: "无法连接麦克风")
        }
        session.addConnection(audioConnection)

        // 如果预览 Layer 已经就位（视图先出现），顺带把预览连接建好。
        rebuildPreviewConnections()
    }

    /// 给某个摄像头挑选多摄可用的格式：优先 1080p30 以内像素数最大的。
    private func configureDevice(_ device: AVCaptureDevice) {
        var bestFormat: AVCaptureDevice.Format?
        var bestPixels = 0
        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let width = Int(dimensions.width)
            let height = Int(dimensions.height)
            guard width <= 1920, height <= 1080 else { continue }
            guard format.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 29 }) else { continue }
            let pixels = width * height
            if pixels > bestPixels {
                bestPixels = pixels
                bestFormat = format
            }
        }
        guard let format = bestFormat else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            let frameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            device.unlockForConfiguration()
        } catch {
            // 锁格式失败就用设备默认格式，不阻断流程。
        }
    }

    // MARK: - 预览连接与主/辅切换

    /// PreviewView 创建后把两个预览 Layer 交给引擎。
    /// 注意：多摄模式下不能给 Layer 设置 session，必须通过 AVCaptureConnection 连接。
    func attachPreviewLayers(main: AVCaptureVideoPreviewLayer, pip: AVCaptureVideoPreviewLayer) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.mainPreviewLayer = main
            self.pipPreviewLayer = pip
            guard self.sessionConfigured else { return }
            self.session.beginConfiguration()
            self.rebuildPreviewConnections()
            self.session.commitConfiguration()
        }
    }

    /// 互换主摄与画中画：同时改预览连接和合成时的主次关系。
    func swapCameras() {
        stateLock.lock()
        _frontIsMain.toggle()
        stateLock.unlock()
        sessionQueue.async { [weak self] in
            guard let self, self.sessionConfigured else { return }
            self.session.beginConfiguration()
            self.rebuildPreviewConnections()
            self.session.commitConfiguration()
        }
    }

    /// 必须在 session 的 begin/commitConfiguration 之间、且在 sessionQueue 上调用。
    private func rebuildPreviewConnections() {
        for connection in previewConnections {
            session.removeConnection(connection)
        }
        previewConnections.removeAll()

        guard let mainLayer = mainPreviewLayer,
              let pipLayer = pipPreviewLayer,
              let backPort = backVideoPort,
              let frontPort = frontVideoPort else { return }

        let mainPort = frontIsMain ? frontPort : backPort
        let pipPort = frontIsMain ? backPort : frontPort

        let mainConnection = AVCaptureConnection(inputPort: mainPort, videoPreviewLayer: mainLayer)
        if mainConnection.isVideoOrientationSupported {
            mainConnection.videoOrientation = .portrait
        }
        if mainConnection.isVideoMirroringSupported {
            // 预览连接默认自动镜像，开着时直接设 isVideoMirrored 会抛异常崩溃，必须先关掉。
            mainConnection.automaticallyAdjustsVideoMirroring = false
            // 只有喂给连接的是前置摄像头时才镜像。
            mainConnection.isVideoMirrored = frontIsMain
        }

        let pipConnection = AVCaptureConnection(inputPort: pipPort, videoPreviewLayer: pipLayer)
        if pipConnection.isVideoOrientationSupported {
            pipConnection.videoOrientation = .portrait
        }
        if pipConnection.isVideoMirroringSupported {
            pipConnection.automaticallyAdjustsVideoMirroring = false
            pipConnection.isVideoMirrored = !frontIsMain
        }

        for connection in [mainConnection, pipConnection] where session.canAddConnection(connection) {
            session.addConnection(connection)
            previewConnections.append(connection)
        }
    }

    // MARK: - 录制控制（UI 在主线程调用）

    func startRecording() {
        guard !isRecording else { return }
        guard isReady else {
            setStatus("相机还没准备好，请稍候再试")
            return
        }
        isRecording = true
        statusMessage = "录制中…"
        recordStartDate = Date()
        elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let start = self.recordStartDate else { return }
            self.elapsed = Date().timeIntervalSince(start)
        }
        captureQueue.async { [weak self] in
            self?.wantsRecording = true
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        timer?.invalidate()
        timer = nil
        recordStartDate = nil
        statusMessage = "正在保存…"
        captureQueue.async { [weak self] in
            self?.finishRecording()
        }
    }

    // MARK: - 写文件（只在 captureQueue 上调用）

    /// 用第一帧主摄画面确定画布尺寸并启动 AVAssetWriter，会话从这一帧的 PTS 开始。
    private func startWriter(with sampleBuffer: CMSampleBuffer) -> Bool {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return false }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        canvasSize = CGSize(width: width, height: height)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DualCam-\(Int(Date().timeIntervalSince1970)).mp4")
        outputURL = url

        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 8_000_000
                ]
            ]
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
                ])

            let audioSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audioInput.expectsMediaDataInRealTime = true

            guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
                setStatus("录制初始化失败")
                return false
            }
            writer.add(videoInput)
            writer.add(audioInput)

            var formatDescription: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,
                                                               imageBuffer: pixelBuffer,
                                                               formatDescriptionOut: &formatDescription) == noErr,
                  let formatDescription else {
                setStatus("录制初始化失败")
                return false
            }

            guard writer.startWriting() else {
                setStatus("录制启动失败：\(writer.error?.localizedDescription ?? "未知错误")")
                return false
            }
            let startPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writer.startSession(atSourceTime: startPTS)

            self.writer = writer
            self.videoWriterInput = videoInput
            self.audioWriterInput = audioInput
            self.pixelBufferAdaptor = adaptor
            self.videoFormatDescription = formatDescription
            self.sessionStartPTS = startPTS
            self.writerStarted = true
            return true
        } catch {
            setStatus("录制初始化失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 把一帧主摄画面与最近的一帧副摄画面合成并追加到视频轨。
    private func compositeAndAppend(mainSampleBuffer: CMSampleBuffer) {
        guard let videoInput = videoWriterInput,
              let adaptor = pixelBufferAdaptor,
              let formatDescription = videoFormatDescription,
              let pool = adaptor.pixelBufferPool else { return }
        // 写不过来就丢帧，绝不阻塞采集。
        guard videoInput.isReadyForMoreMediaData else { return }
        guard let mainPixelBuffer = CMSampleBufferGetImageBuffer(mainSampleBuffer) else { return }

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var image = fillImage(CIImage(cvPixelBuffer: mainPixelBuffer), into: canvasRect)

        let pipPixelBuffer = frontIsMain ? latestBackBuffer : latestFrontBuffer
        if let pipPixelBuffer {
            let pipImage = CIImage(cvPixelBuffer: pipPixelBuffer)
            let margin = canvasSize.width * 0.03
            let pipWidth = canvasSize.width * 0.32
            let pipAspect = pipImage.extent.height / max(pipImage.extent.width, 1)
            let pipHeight = pipWidth * pipAspect
            // Core Image 坐标原点在左下角，所以右下角的 y 就是边距本身。
            let pipRect = CGRect(x: canvasSize.width - margin - pipWidth,
                                 y: margin,
                                 width: pipWidth,
                                 height: pipHeight)
            let border = CIImage(color: CIColor.white).cropped(to: pipRect.insetBy(dx: -4, dy: -4))
            image = border.composited(over: image)
            image = fillImage(pipImage, into: pipRect).composited(over: image)
        }

        var outPixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPixelBuffer) == kCVReturnSuccess,
              let outPixelBuffer else { return }
        ciContext.render(image, to: outPixelBuffer)

        var timingInfo = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(mainSampleBuffer, at: 0, timingInfoOut: &timingInfo) == noErr else { return }
        var outSampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: nil,
                                                 imageBuffer: outPixelBuffer,
                                                 dataReady: true,
                                                 makeDataReadyCallback: nil,
                                                 refcon: nil,
                                                 formatDescription: formatDescription,
                                                 sampleTiming: &timingInfo,
                                                 sampleBufferOut: &outSampleBuffer) == noErr,
              let outSampleBuffer else { return }
        videoInput.append(outSampleBuffer)
    }

    /// 等比缩放图片填满目标矩形（多余部分居中裁掉）。
    private func fillImage(_ image: CIImage, into rect: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = max(rect.width / extent.width, rect.height / extent.height)
        let tx = rect.minX + (rect.width - extent.width * scale) / 2 - extent.minX * scale
        let ty = rect.minY + (rect.height - extent.height * scale) / 2 - extent.minY * scale
        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
        return image.transformed(by: transform).cropped(to: rect)
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard wantsRecording, writerStarted,
              let audioInput = audioWriterInput,
              sessionStartPTS.isValid else { return }
        // 丢弃起始 PTS 之前的音频，保证音画对齐。
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts >= sessionStartPTS else { return }
        guard audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sampleBuffer)
    }

    private func finishRecording() {
        wantsRecording = false
        guard let writer = writer else {
            setStatus("录制时间太短，没有生成视频")
            DispatchQueue.main.async { self.elapsed = 0 }
            return
        }
        let url = outputURL
        videoWriterInput?.markAsFinished()
        audioWriterInput?.markAsFinished()
        self.writer = nil
        videoWriterInput = nil
        audioWriterInput = nil
        pixelBufferAdaptor = nil
        videoFormatDescription = nil
        writerStarted = false
        sessionStartPTS = .invalid
        outputURL = nil

        writer.finishWriting { [weak self] in
            guard let self else { return }
            if writer.status == .completed, let url {
                self.saveVideoToPhotos(url)
            } else {
                self.setStatus("录制失败：\(writer.error?.localizedDescription ?? "未知错误")")
                if let url {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            DispatchQueue.main.async { self.elapsed = 0 }
        }
    }

    private func saveVideoToPhotos(_ url: URL) {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else {
            setStatus("没有相册写入权限，视频未能保存，请到「设置 → DualCam」里允许添加照片")
            try? FileManager.default.removeItem(at: url)
            return
        }
        PHPhotoLibrary.shared().performChanges {
            _ = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
        } completionHandler: { [weak self] success, error in
            if success {
                self?.setStatus("已保存到相册")
            } else {
                self?.setStatus("保存到相册失败：\(error?.localizedDescription ?? "未知错误")")
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - 工具

    private func setStatus(_ message: String) {
        DispatchQueue.main.async {
            self.statusMessage = message
        }
    }
}

// MARK: - 样本回调

extension MultiCamEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    /// 三个输出共用这一个回调，且都投递到同一条串行 captureQueue 上，
    /// 所以这里对最新帧缓存和 AVAssetWriter 的访问天然是串行的。
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            appendAudio(sampleBuffer)
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let isBack = (output === backVideoOutput)
        if isBack {
            latestBackBuffer = pixelBuffer
        } else {
            latestFrontBuffer = pixelBuffer
        }

        // 只有当前主摄的帧才驱动合成与写入（主摄即主时钟）。
        let isMainCameraFrame = (isBack != frontIsMain)
        guard wantsRecording, isMainCameraFrame else { return }

        if !writerStarted {
            guard startWriter(with: sampleBuffer) else {
                wantsRecording = false
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.timer?.invalidate()
                    self.timer = nil
                    self.recordStartDate = nil
                }
                return
            }
        }
        compositeAndAppend(mainSampleBuffer: sampleBuffer)
    }
}
