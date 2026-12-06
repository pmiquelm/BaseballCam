import UIKit

/// The thumbnail of a video the app makes: a frame from the stream, with the video's title and
/// date across the bottom in big letters so it reads at the size YouTube shows it.
enum Thumbnail {
    static let size = CGSize(width: 1280, height: 720)

    /// A JPEG under YouTube's 2 MB limit, or nil.
    static func jpeg(frame: CGImage, title: String, date: Date) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            // The frame fills the picture (cropped if it isn't 16:9).
            let w = CGFloat(frame.width), h = CGFloat(frame.height)
            let scale = max(size.width / w, size.height / h)
            let drawn = CGSize(width: w * scale, height: h * scale)
            UIImage(cgImage: frame).draw(in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
                                                    width: drawn.width, height: drawn.height))

            // A dark band at the bottom, fading in, so white text reads over any picture.
            let colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.8).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height * 0.45),
                                      end: CGPoint(x: 0, y: size.height), options: [.drawsAfterEndLocation])
            }

            let margin: CGFloat = 56
            let width = size.width - 2 * margin
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.6)
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = CGSize(width: 0, height: 2)

            let dateText = date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
            let dateAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 44, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.9),
                .shadow: shadow,
            ]
            let dateHeight = ceil((dateText as NSString).size(withAttributes: dateAttributes).height)
            let dateY = size.height - margin - dateHeight
            (dateText as NSString).draw(in: CGRect(x: margin, y: dateY, width: width, height: dateHeight),
                                        withAttributes: dateAttributes)

            // The title as big as fits on two lines.
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            var fontSize: CGFloat = 96
            var titleAttributes: [NSAttributedString.Key: Any] = [:]
            var titleRect = CGRect.zero
            while true {
                titleAttributes = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .heavy),
                    .foregroundColor: UIColor.white,
                    .shadow: shadow,
                    .paragraphStyle: paragraph,
                ]
                titleRect = (title as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                             options: [.usesLineFragmentOrigin], attributes: titleAttributes,
                                                             context: nil)
                let lineHeight = (titleAttributes[.font] as! UIFont).lineHeight
                if titleRect.height <= lineHeight * 2.05 || fontSize <= 48 { break }
                fontSize -= 6
            }
            let lineHeight = (titleAttributes[.font] as! UIFont).lineHeight
            let titleHeight = min(ceil(titleRect.height), ceil(lineHeight * 2.05))
            (title as NSString).draw(with: CGRect(x: margin, y: dateY - 8 - titleHeight, width: width, height: titleHeight),
                                     options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                     attributes: titleAttributes, context: nil)
        }
        for quality in [0.85, 0.7, 0.5] as [CGFloat] {
            if let data = image.jpegData(compressionQuality: quality), data.count < 2_000_000 { return data }
        }
        return nil
    }
}
