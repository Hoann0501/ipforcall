import AVFoundation
import Foundation
import UIKit
import WebRTC

final class CameraController: NSObject {
    let capturer: RTCCameraVideoCapturer
    private let captureQueue = DispatchQueue(label: "com.ipforcall.camera", qos: .userInitiated)

    private(set) var currentDevice: AVCaptureDevice?
    private(set) var currentPreset: QualityPreset
    private(set) var currentZoom: CGFloat = 1.0
    private(set) var isTorchOn: Bool = false
    private(set) var effectiveFps: Int32

    private var photoOutput: AVCapturePhotoOutput?
    private var activeStreamFormat: AVCaptureDevice.Format?
    private var isRunningDesired = false
    private var pendingPhotoCompletion: ((Result<(data: Data, width: Int, height: Int), Error>) -> Void)?

    init(videoSource: RTCVideoSource, preset: QualityPreset) {
        self.capturer = RTCCameraVideoCapturer(delegate: videoSource)
        self.capturer.captureSession.automaticallyConfiguresApplicationAudioSession = false
        self.currentPreset = preset
        self.effectiveFps = preset.fps
        super.init()
        registerSessionObservers()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start(completion: ((Error?) -> Void)? = nil) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isRunningDesired && self.capturer.captureSession.isRunning {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            self.isRunningDesired = true
            self.startLocked(fpsOverride: self.effectiveFps, completion: completion)
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        captureQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            let wasDesired = self.isRunningDesired
            self.isRunningDesired = false
            self.setTorchInternal(false)
            self.currentDevice = nil
            if !wasDesired && !self.capturer.captureSession.isRunning {
                DispatchQueue.main.async { completion?() }
                return
            }
            self.capturer.stopCapture {
                if self.capturer.captureSession.isRunning {
                    self.capturer.captureSession.stopRunning()
                }
                DispatchQueue.main.async { completion?() }
            }
        }
    }

    func applyPreset(_ preset: QualityPreset, fpsCap: Int32? = nil, completion: ((Error?) -> Void)? = nil) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.currentPreset = preset
            let targetFps = min(preset.fps, fpsCap ?? preset.fps)
            self.effectiveFps = targetFps
            guard self.isRunningDesired else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            self.capturer.stopCapture {
                self.captureQueue.async {
                    guard self.isRunningDesired else {
                        DispatchQueue.main.async { completion?(nil) }
                        return
                    }
                    self.startLocked(fpsOverride: targetFps, completion: completion)
                }
            }
        }
    }

    func applyThermalFpsCap(_ fpsCap: Int32?) {
        captureQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            let targetFps = min(self.currentPreset.fps, fpsCap ?? self.currentPreset.fps)
            if targetFps == self.effectiveFps { return }
            self.effectiveFps = targetFps
            self.configureFrameRate(device: device, fps: targetFps)
        }
    }

    func setZoom(_ requested: CGFloat) -> CGFloat {
        var applied: CGFloat = 1.0
        captureQueue.sync {
            guard let device = self.currentDevice else { return }
            let maxZoom = min(device.activeFormat.videoMaxZoomFactor, 5.0)
            let clamped = max(1.0, min(requested, maxZoom))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                self.currentZoom = clamped
                applied = clamped
            } catch {}
        }
        return applied
    }

    func triggerAutoFocus() {
        captureQueue.async { [weak self] in
            guard let device = self?.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()

                self?.captureQueue.asyncAfter(deadline: .now() + 0.8) {
                    guard let dev = self?.currentDevice else { return }
                    try? dev.lockForConfiguration()
                    if dev.isFocusModeSupported(.continuousAutoFocus) {
                        dev.focusMode = .continuousAutoFocus
                    }
                    dev.unlockForConfiguration()
                }
            } catch {}
        }
    }

    @discardableResult
    func setTorch(_ on: Bool) -> Bool {
        var result = false
        captureQueue.sync {
            result = self.setTorchInternal(on)
        }
        return result
    }

    func captureHighResPhoto(completion: @escaping (Result<(data: Data, width: Int, height: Int), Error>) -> Void) {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if self.pendingPhotoCompletion != nil {
                completion(.failure(NSError(domain: "IPForCall", code: -10, userInfo: [NSLocalizedDescriptionKey: "Đang xử lý ảnh trước đó"])))
                return
            }
            guard let device = self.currentDevice, let format = self.activeStreamFormat else {
                completion(.failure(NSError(domain: "IPForCall", code: -11, userInfo: [NSLocalizedDescriptionKey: "Camera chưa sẵn sàng chụp ảnh tĩnh"])))
                return
            }

            self.attachPhotoOutputTemporary()
            guard let output = self.photoOutput,
                  let conn = output.connection(with: .video),
                  conn.isEnabled && conn.isActive else {
                self.detachPhotoOutputAndRestore(device: device, format: format)
                completion(.failure(NSError(domain: "IPForCall", code: -11, userInfo: [NSLocalizedDescriptionKey: "Camera chưa sẵn sàng chụp ảnh tĩnh"])))
                return
            }

            self.pendingPhotoCompletion = completion
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg.rawValue])
            settings.isHighResolutionPhotoEnabled = output.isHighResolutionCaptureEnabled
            if device.hasFlash, output.supportedFlashModes.contains(.off) {
                settings.flashMode = .off
            }
            output.capturePhoto(with: settings, delegate: self)
        }
    }

    private func startLocked(fpsOverride: Int32, completion: ((Error?) -> Void)?) {
        guard let device = selectDevice(for: .front) else {
            let err = NSError(domain: "IPForCall", code: -1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy camera trước"])
            DispatchQueue.main.async { completion?(err) }
            return
        }
        currentDevice = device

        guard let format = selectBestFormat(for: device, targetWidth: currentPreset.width, targetHeight: currentPreset.height, targetFps: fpsOverride) else {
            let err = NSError(domain: "IPForCall", code: -2, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy định dạng video phù hợp"])
            DispatchQueue.main.async { completion?(err) }
            return
        }

        let maxSupportedFps = Int32(format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30.0)
        let clampedFps = max(10, min(fpsOverride, maxSupportedFps))
        activeStreamFormat = format

        capturer.startCapture(with: device, format: format, fps: Int(clampedFps)) { [weak self] err in
            if let self = self, err == nil {
                self.configureFrameRate(device: device, fps: clampedFps)
                self.configureAutoFocus(device: device)
            }
            DispatchQueue.main.async { completion?(err) }
        }
    }

    private func selectDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let devices = RTCCameraVideoCapturer.captureDevices()
        if let exact = devices.first(where: { $0.position == position }) {
            return exact
        }
        return devices.first
    }

    private func selectBestFormat(for device: AVCaptureDevice, targetWidth: Int32, targetHeight: Int32, targetFps: Int32) -> AVCaptureDevice.Format? {
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.max

        for fmt in formats {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let supportsFps = fmt.videoSupportedFrameRateRanges.contains { range in
                Double(targetFps) >= range.minFrameRate && Double(targetFps) <= range.maxFrameRate
            }
            if !supportsFps { continue }

            let pixelFmt = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            let isPreferredYuv = (pixelFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pixelFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let is16by9 = abs((Double(dims.width) / Double(max(1, dims.height))) - (16.0 / 9.0)) < 0.05
            let isOversized = dims.width > targetWidth || dims.height > targetHeight

            let diff = abs(Int(dims.width) - Int(targetWidth)) + abs(Int(dims.height) - Int(targetHeight))
            var penalty = 0
            if !isPreferredYuv { penalty += 100_000 }
            if !fmt.isVideoBinned { penalty += 80_000 }
            if !is16by9 { penalty += 40_000 }
            if isOversized { penalty += 500_000 }

            let score = diff + penalty
            if score < bestScore {
                bestScore = score
                bestFormat = fmt
            }
        }
        return bestFormat ?? formats.last
    }

    private func configureFrameRate(device: AVCaptureDevice, fps: Int32) {
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(10, fps)))
        do {
            try device.lockForConfiguration()
            let supports = device.activeFormat.videoSupportedFrameRateRanges.contains {
                Double(fps) >= $0.minFrameRate && Double(fps) <= $0.maxFrameRate
            }
            if supports {
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func configureAutoFocus(device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = true
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func attachPhotoOutputTemporary() {
        let session = capturer.captureSession
        session.beginConfiguration()
        if let existing = photoOutput {
            session.removeOutput(existing)
            photoOutput = nil
        }
        let output = AVCapturePhotoOutput()
        output.isHighResolutionCaptureEnabled = true
        if session.canAddOutput(output) {
            session.addOutput(output)
            photoOutput = output
        }
        session.commitConfiguration()
    }

    private func detachPhotoOutputAndRestore(device: AVCaptureDevice, format: AVCaptureDevice.Format) {
        let session = capturer.captureSession
        if let existing = photoOutput {
            session.beginConfiguration()
            session.removeOutput(existing)
            photoOutput = nil
            session.commitConfiguration()
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
        } catch {}
        configureFrameRate(device: device, fps: effectiveFps)
    }

    private func registerSessionObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleSessionNotification(_:)), name: .AVCaptureSessionWasInterrupted, object: nil)
        nc.addObserver(self, selector: #selector(handleSessionNotification(_:)), name: .AVCaptureSessionInterruptionEnded, object: nil)
        nc.addObserver(self, selector: #selector(handleSessionNotification(_:)), name: .AVCaptureSessionRuntimeError, object: nil)
    }

    @objc private func handleSessionNotification(_ note: Notification) {
        captureQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self, self.isRunningDesired else { return }
            let session = self.capturer.captureSession
            if !session.isRunning {
                session.startRunning()
                if let dev = self.currentDevice {
                    self.configureFrameRate(device: dev, fps: self.effectiveFps)
                }
            }
        }
    }

    @discardableResult
    private func setTorchInternal(_ on: Bool) -> Bool {
        guard let device = currentDevice, device.hasTorch, device.isTorchAvailable else {
            isTorchOn = false
            return false
        }
        do {
            try device.lockForConfiguration()
            if on {
                try device.setTorchModeOn(level: 0.85)
                isTorchOn = true
            } else {
                device.torchMode = .off
                isTorchOn = false
            }
            device.unlockForConfiguration()
            return isTorchOn
        } catch {
            isTorchOn = false
            return false
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let completion = pendingPhotoCompletion
        pendingPhotoCompletion = nil

        captureQueue.async { [weak self] in
            if let self = self, let dev = self.currentDevice, let fmt = self.activeStreamFormat {
                self.detachPhotoOutputAndRestore(device: dev, format: fmt)
            }
        }

        if let error = error {
            completion?(.failure(error))
            return
        }
        guard let rawData = photo.fileDataRepresentation(),
              let image = UIImage(data: rawData),
              let jpegData = image.jpegData(compressionQuality: 0.85) else {
            completion?(.failure(NSError(domain: "IPForCall", code: -12, userInfo: [NSLocalizedDescriptionKey: "Không nén được ảnh JPEG"])))
            return
        }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        completion?(.success((data: jpegData, width: width, height: height)))
    }
}
