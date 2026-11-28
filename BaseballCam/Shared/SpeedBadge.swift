import CoreImage
import CoreVideo

/// The pitch-speed graphic: an opaque box with e.g. "PITCH  72 mph".
/// Used on the delayed live stream (app) and in exports (DirectorLab).
enum SpeedBadge {
    static func image(text: String, frameHeight: Int) -> CIImage? {
        guard let generator = CIFilter(name: "CITextImageGenerator") else { return nil }
        let fontSize = max(18, Double(frameHeight) * 0.05)
        generator.setValue("PITCH  " + text, forKey: "inputText")
        generator.setValue(fontSize, forKey: "inputFontSize")
        generator.setValue(1, forKey: "inputScaleFactor")
        guard let textImage = generator.outputImage else { return nil }

        let pad = CGFloat(fontSize * 0.45)
        let box = CGRect(x: 0, y: 0, width: (textImage.extent.width + pad * 2).rounded(),
                         height: (textImage.extent.height + pad * 2).rounded())
        let background = CIImage(color: CIColor(red: 0.05, green: 0.12, blue: 0.3, alpha: 1)).cropped(to: box)
        let text = textImage.transformed(by: CGAffineTransform(translationX: pad - textImage.extent.minX,
                                                               y: pad - textImage.extent.minY))
        return text.composited(over: background).cropped(to: box)
    }

    /// Draws the (opaque) badge into the bottom-left corner of `pixelBuffer`, touching only the badge's own
    /// rectangle. The buffer must be one the caller owns, never a camera's capture buffer.
    static func draw(_ badge: CIImage, into pixelBuffer: CVPixelBuffer, context: CIContext) {
        let margin = CGFloat(CVPixelBufferGetHeight(pixelBuffer)) * 0.04
        let destination = CIRenderDestination(pixelBuffer: pixelBuffer)
        _ = try? context.startTask(toRender: badge, from: badge.extent, to: destination,
                                   at: CGPoint(x: margin, y: margin))
            .waitUntilCompleted()
    }

    static func label(speed: Double, unit: SpeedUnit) -> String {
        String(format: "%.0f %@", speed, unit.label)
    }
}
