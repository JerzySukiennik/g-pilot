// G-Pilot: a small crop around a grounded point with a red ring at its centre, for the yes/no check in Brain.verify.
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum Crop {
    /// 360×220 pixels of the 1280-wide frame around (x, y) in [0, 1000], black outside the frame, red ring of radius 22.
    static func ring(frame: Data, x: Int, y: Int, width: Int = 360, height: Int = 220) -> Data? {
        guard let src = CGImageSourceCreateWithData(frame as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let px = CGFloat(x) / 1000 * CGFloat(image.width)
        let py = CGFloat(y) / 1000 * CGFloat(image.height)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // CGContext has its origin bottom-left; place the full image so that (px, py) lands in the middle.
        let ox = CGFloat(width) / 2 - px
        let oy = CGFloat(height) / 2 - (CGFloat(image.height) - py)
        ctx.draw(image, in: CGRect(x: ox, y: oy, width: CGFloat(image.width), height: CGFloat(image.height)))
        ctx.setStrokeColor(CGColor(red: 1, green: 0.16, blue: 0.16, alpha: 1))
        ctx.setLineWidth(3)
        ctx.strokeEllipse(in: CGRect(x: CGFloat(width) / 2 - 22, y: CGFloat(height) / 2 - 22, width: 44, height: 44))
        guard let out = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
