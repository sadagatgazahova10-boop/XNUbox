import CoreText
import Metal
import MetalKit
import SwiftUI
import UIKit

/// Нативный Metal + CoreText рендерер для режима Classic TTY.
/// Рисует моноширинный буфер через CoreText в RGBA-поверхность и копирует её в `MTKView` drawable
/// через `MTLBlitCommandEncoder` (экономично по батарее: on-demand redraw без 120Hz цикла).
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
        view.backgroundColor = UIColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
        view.clearColor = MTLClearColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.commandQueue = view.device?.makeCommandQueue()
        context.coordinator.lines = lines
        context.coordinator.fontSize = fontSize
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.lines = lines
        context.coordinator.fontSize = fontSize
        uiView.setNeedsDisplay()
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        var commandQueue: MTLCommandQueue?
        var lines: [String] = []
        var fontSize: CGFloat = 12.5

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()
        }

        func draw(in view: MTKView) {
            guard let device = view.device,
                  let commandQueue,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }

            let width = max(1, Int(view.drawableSize.width))
            let height = max(1, Int(view.drawableSize.height))
            let scale = max(1.0, view.contentScaleFactor)

            guard let pixelBuffer = renderCoreTextBuffer(
                width: width,
                height: height,
                scale: scale
            ) else {
                return
            }

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            guard let staging = device.makeTexture(descriptor: desc) else { return }

            let bytesPerRow = width * 4
            pixelBuffer.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    staging.replace(
                        region: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: bytesPerRow
                    )
                }
            }

            let dst = drawable.texture
            let copyW = min(width, dst.width)
            let copyH = min(height, dst.height)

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
            let bytesPerRow = width * 4
            var data = Data(count: bytesPerRow * height)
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

                // Фон #09090B
                ctx.setFillColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                let scaledFontSize = fontSize * scale
                let lineHeight = scaledFontSize * 1.42
                let padX = 14.0 * scale
                let padY = 14.0 * scale

                let font = CTFontCreateWithName("Menlo-Regular" as CFString, scaledFontSize, nil)
                let visibleCapacity = max(1, Int((CGFloat(height) - padY * 2) / lineHeight))
                let slice = lines.suffix(visibleCapacity)

                var y = CGFloat(height) - padY - scaledFontSize
                for line in slice {
                    let color: CGColor
                    if line.hasPrefix("$ ") {
                        color = UIColor(red: 34.0 / 255.0, green: 211.0 / 255.0, blue: 238.0 / 255.0, alpha: 1.0).cgColor
                    } else if line.lowercased().contains("error") || line.lowercased().contains("ошибка") {
                        color = UIColor(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0, alpha: 1.0).cgColor
                    } else if line.contains("OK") || line.contains("CS_DEBUGGED: YES") {
                        color = UIColor(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0).cgColor
                    } else {
                        color = UIColor(white: 0.90, alpha: 1.0).cgColor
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
