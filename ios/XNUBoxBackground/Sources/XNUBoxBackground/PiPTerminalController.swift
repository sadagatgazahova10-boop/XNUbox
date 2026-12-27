import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import Foundation
import UIKit

/// Уровень 3: PiP Live Terminal (легальный визуальный фон поверх всех приложений).
/// Отрисовывает живой хвост `stdout` и прогресс в `AVSampleBufferDisplayLayer`,
/// чтобы система законно держала процесс XNUBox живым, пока пользователь наблюдает лог.
@MainActor
public final class PiPTerminalController: NSObject, ObservableObject {
    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var stdoutTail: [String] = []
    @Published public var progressFraction: Double?

    public let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var renderTimer: Timer?
    private let frameSize = CGSize(width: 640, height: 360)

    public override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        configurePiP()
    }

    private func configurePiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.pipController = controller
    }

    public func appendStdoutLine(_ line: String) {
        stdoutTail.append(line)
        if stdoutTail.count > 14 {
            stdoutTail.removeFirst(stdoutTail.count - 14)
        }
        if isActive {
            enqueueCurrentFrame()
        }
    }

    public func startPiP() {
        guard let pipController else { return }
        enqueueCurrentFrame()
        pipController.startPictureInPicture()
        startRenderLoop()
    }

    public func stopPiP() {
        pipController?.stopPictureInPicture()
        stopRenderLoop()
        isActive = false
    }

    private func startRenderLoop() {
        renderTimer?.invalidate()
        renderTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.enqueueCurrentFrame()
            }
        }
    }

    private func stopRenderLoop() {
        renderTimer?.invalidate()
        renderTimer = nil
    }

    private func enqueueCurrentFrame() {
        guard let sampleBuffer = makeTerminalSampleBuffer() else { return }
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func makeTerminalSampleBuffer() -> CMSampleBuffer? {
        let width = Int(frameSize.width)
        let height = Int(frameSize.height)
        var pixelBuffer: CVPixelBuffer?

        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let pb = pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            return nil
        }

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        // Flip coordinate space for UIKit text rendering
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        UIColor(red: 0.04, green: 0.06, blue: 0.10, alpha: 1.0).setFill()
        ctx.fill(CGRect(origin: .zero, size: frameSize))

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        ]
        NSString(string: "XNUBox · PiP Live Terminal").draw(at: CGPoint(x: 16, y: 12), withAttributes: titleAttrs)

        if let fraction = progressFraction {
            let barBg = CGRect(x: 16, y: 40, width: frameSize.width - 32, height: 6)
            UIColor(white: 0.2, alpha: 1.0).setFill()
            UIBezierPath(roundedRect: barBg, cornerRadius: 3).fill()

            let clamped = max(0, min(1, fraction))
            let barFill = CGRect(x: 16, y: 40, width: (frameSize.width - 32) * clamped, height: 6)
            UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1.0).setFill()
            UIBezierPath(roundedRect: barFill, cornerRadius: 3).fill()
        }

        let lineAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: UIColor(white: 0.88, alpha: 1.0)
        ]
        var y: CGFloat = progressFraction == nil ? 44 : 58
        for line in stdoutTail.suffix(12) {
            NSString(string: line).draw(
                in: CGRect(x: 16, y: y, width: frameSize.width - 32, height: 22),
                withAttributes: lineAttrs
            )
            y += 22
        }

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &formatDesc
        ) == noErr, let format = formatDesc else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }

        return sampleBuffer
    }
}

extension PiPTerminalController: AVPictureInPictureControllerDelegate {
    public nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isActive = true
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.stopRenderLoop()
            self?.isActive = false
        }
    }
}

extension PiPTerminalController: AVPictureInPictureSampleBufferPlaybackDelegate {
    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    public nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    public nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}
