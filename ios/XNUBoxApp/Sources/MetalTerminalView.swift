import CoreText
import Metal
import MetalKit
import SwiftUI
import UIKit

/// Безопасный монохромный Metal + CoreText рендерер для режима Classic TTY.
/// Защищён от нулевых/NaN размеров, фонового GPU commit (iOS crash), ProMotion перегрузок
/// и использует системный моноширинный шрифт без жёсткой привязки к имени файла.
struct MetalTerminalView: UIViewRepresentable {
    let lines: [String]
    let fontSize: CGFloat

    init(lines: [String], fontSize: CGFloat = 12.5) {
        self.lines = lines
        self.fontSize = fontSize
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.backgroundColor = UIColor.black
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.preferredFramesPerSecond = 60
        view.delegate = context.coordinator
        context.coordinator.commandQueue = view.device?.makeCommandQueue()
        context.coordinator.lines = lines
        context.coordinator.fontSize = fontSize
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.lines = lines
        context.coordinator.fontSize = fontSize
        guard uiView.window != nil,
              uiView.bounds.width >= 2,
              uiView.bounds.height >= 2,
              UIApplication.shared.applicationState != .background else {
            return
        }
        uiView.setNeedsDisplay()
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        var commandQueue: MTLCommandQueue?
        var lines: [String] = []
        var fontSize: CGFloat = 12.5

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            guard size.width.isFinite, size.height.isFinite,
                  size.width >= 2, size.height >= 2,
                  view.window != nil,
                  UIApplication.shared.applicationState != .background else {
                return
            }
            view.setNeedsDisplay()
        }

        func draw(in view: MTKView) {
            // Критическая защита от фонового GPU-краша на iOS и нулевого/NaN размера drawable.
            guard UIApplication.shared.applicationState != .background,
                  view.window != nil,
                  view.drawableSize.width.isFinite,
                  view.drawableSize.height.isFinite,
                  view.drawableSize.width >= 2,
                  view.drawableSize.height >= 2 else {
                return
            }

            guard let device = view.device,
                  let commandQueue,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }

            let maxDim = 4096
            let width = min(maxDim, max(2, Int(view.drawableSize.width.rounded(.down))))
            let height = min(maxDim, max(2, Int(view.drawableSize.height.rounded(.down))))
            let scale = min(4.0, max(1.0, view.contentScaleFactor.isFinite ? view.contentScaleFactor : 2.0))

            let dst = drawable.texture
            let copyW = min(width, dst.width)
            let copyH = min(height, dst.height)
            guard copyW >= 2, copyH >= 2 else {
                return
            }

            guard let pixelBuffer = renderCoreTextBuffer(
                width: copyW,
                height: copyH,
                scale: scale
            ) else {
                return
            }

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: copyW,
                height: copyH,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            guard let staging = device.makeTexture(descriptor: desc) else { return }

            let bytesPerRow = copyW * 4
            pixelBuffer.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    staging.replace(
                        region: MTLRegionMake2D(0, 0, copyW, copyH),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: bytesPerRow
                    )
                }
            }

            if let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(
                    from: staging,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: copyW, height: copyH, depth: 1),
                    to: dst,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
            }

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private func renderCoreTextBuffer(width: Int, height: Int, scale: CGFloat) -> Data? {
            guard width >= 2, height >= 2 else { return nil }
            let bytesPerRow = width * 4
            let totalBytes = bytesPerRow.multipliedReportingOverflow(by: height)
            guard !totalBytes.overflow, totalBytes.partialValue > 0 else {
                return nil
            }

            var data = Data(count: totalBytes.partialValue)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

            let ok = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: bytesPerRow,
                        space: colorSpace,
                        bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }

                // OLED #000000
                ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                let scaledFontSize = max(9.0, fontSize * scale)
                let lineHeight = scaledFontSize * 1.44
                let padX = 16.0 * scale
                let padY = 14.0 * scale

                let uiFont = UIFont.monospacedSystemFont(ofSize: scaledFontSize, weight: .regular)
                let font: CTFont = uiFont
                let visibleCapacity = max(1, Int((CGFloat(height) - padY * 2) / lineHeight))
                let slice = lines.suffix(visibleCapacity)

                let whiteColor = UIColor.white.cgColor
                let bodyColor = UIColor(white: 0.84, alpha: 1.0).cgColor
                let dimColor = UIColor(white: 0.56, alpha: 1.0).cgColor

                var y = CGFloat(height) - padY - scaledFontSize
                for line in slice {
                    let color: CGColor
                    if line.hasPrefix("$ ") {
                        color = whiteColor
                    } else if line.hasPrefix("[") {
                        color = dimColor
                    } else {
                        color = bodyColor
                    }

                    let attrs: [NSAttributedString.Key: Any] = [
                        NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
                        NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): color
                    ]
                    let attrStr = NSAttributedString(string: line, attributes: attrs)
                    let ctLine = CTLineCreateWithAttributedString(attrStr)
                    ctx.textPosition = CGPoint(x: padX, y: y)
                    CTLineDraw(ctLine, ctx)
                    y -= lineHeight
                    if y < padY * 0.5 { break }
                }
                return true
            }

            return ok ? data : nil
        }
    }
}
