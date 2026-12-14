import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Preserve aspect and ink. Labels are drawn outside the crops and are never study evidence.
enum InkPanel {
    enum Failure: Error { case invalid }

    static func arrange(_ pieces: [Data], _ ids: [Int]) throws -> Data {
        guard !ids.isEmpty, ids.count <= 22, pieces.count == ids.count else { throw Failure.invalid }
        let columns = ids.count > 10 ? 2 : 1
        let rows = (ids.count + columns - 1) / columns
        let w = columns == 1 ? 1320 : 890
        let h = min(320, 1870 / rows)
        let size = CGSize(width: columns * w, height: rows * h)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.invalid }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        let attributes: [NSAttributedString.Key:Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 32, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(red:0.04,green:0.28,blue:0.70,alpha:1)
        ]
        for (i, data) in pieces.enumerated() {
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.invalid }
            let x = CGFloat(i % columns * w), y = CGFloat((rows - i / columns - 1) * h)
            context.setFillColor(gray: 0.89, alpha: 1)
            context.fill(CGRect(x:x,y:y,width:CGFloat(w),height:2))
            context.fill(CGRect(x:x,y:y,width:2,height:CGFloat(h)))
            context.textPosition = CGPoint(x:x+12,y:y+CGFloat(h)/2-11)
            let label = NSAttributedString(string: String(ids[i]), attributes: attributes)
            CTLineDraw(CTLineCreateWithAttributedString(label), context)
            let scale = min(CGFloat(w - 90)/CGFloat(image.width),CGFloat(h - 12)/CGFloat(image.height))
            let height = CGFloat(image.height) * scale
            context.draw(image,in:CGRect(x:x+72,y:y+(CGFloat(h)-height)/2,width:CGFloat(image.width)*scale,height:height))
        }
        let result = NSMutableData()
        guard let raster = context.makeImage(),
              let output = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil)
        else { throw Failure.invalid }
        CGImageDestinationAddImage(output, raster, [kCGImageDestinationLossyCompressionQuality:0.87] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw Failure.invalid }
        return result as Data
    }
}
