import CoreImage
import CoreMedia
import VideoToolbox

/// Draws the on-screen graphic (pitch speed, live score) into a copy of a camera frame, for the recorded files.
///
/// Only frames that show a graphic are copied: a few seconds after each pitch for the speed, but every
/// frame while a live score is burned in (Settings › Live score › In recordings), which costs GPU and heat.
/// The pool is capped: if the encoder still holds every copy, `stamp` returns nil and the frame is recorded
/// without the graphic rather than dropped. Use from one queue (the capture data queue).
final class BadgeStamper {
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?
    private var formatDescription: CMVideoFormatDescription?
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    func stamp(_ sampleBuffer: CMSampleBuffer, image: CIImage) -> CMSampleBuffer? {
        guard let source = sampleBuffer.imageBuffer else { return nil }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        guard let pool = pool(width: width, height: height, format: format), let transfer else { return nil }

        var output: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 12] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &output) == kCVReturnSuccess,
              let output,
              VTPixelTransferSessionTransferImage(transfer, from: source, to: output) == noErr else { return nil }
        CVBufferPropagateAttachments(source, output) // colour space etc.

        ScoreBug.draw(image, into: output, context: context)

        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: output) {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: output, formatDescriptionOut: &fd)
            formatDescription = fd
        }
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: sampleBuffer.duration,
                                        presentationTimeStamp: sampleBuffer.presentationTimeStamp,
                                        decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: output,
                                                 formatDescription: formatDescription, sampleTiming: &timing,
                                                 sampleBufferOut: &copy)
        return copy
    }

    private func pool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        if let key = poolKey, key.width == width, key.height == height, key.format == format, let pool { return pool }
        if transfer == nil {
            var session: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
            transfer = session
        }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &newPool)
        pool = newPool
        poolKey = (width, height, format)
        formatDescription = nil
        return newPool
    }
}
