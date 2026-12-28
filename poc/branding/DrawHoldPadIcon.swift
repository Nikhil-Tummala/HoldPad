import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Original trackpad mark: two edge rails, one touch point and a quiet centre.
guard CommandLine.arguments.count == 2,
      let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(2) }

func shape(_ rect: CGRect, radius: CGFloat, color: CGColor) {
    context.setFillColor(color)
    context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.fillPath()
}

let tile = CGRect(x: 86, y: 86, width: 852, height: 852)
context.saveGState()
context.addPath(CGPath(roundedRect: tile, cornerWidth: 188, cornerHeight: 188, transform: nil))
context.clip()
let indigo = CGColor(red: 0.22, green: 0.22, blue: 0.66, alpha: 1)
let ink = CGColor(red: 0.10, green: 0.11, blue: 0.32, alpha: 1)
let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [indigo, ink] as CFArray, locations: [0, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 250, y: 900), end: CGPoint(x: 745, y: 125), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
context.restoreGState()

shape(CGRect(x: 222, y: 286, width: 580, height: 452), radius: 96, color: CGColor(gray: 1, alpha: 0.96))
shape(CGRect(x: 245, y: 309, width: 534, height: 406), radius: 74, color: ink)
shape(CGRect(x: 282, y: 354, width: 100, height: 316), radius: 50, color: CGColor(red: 0.40, green: 0.87, blue: 0.78, alpha: 1))
shape(CGRect(x: 642, y: 354, width: 100, height: 316), radius: 50, color: CGColor(red: 0.62, green: 0.63, blue: 1, alpha: 1))
shape(CGRect(x: 478, y: 478, width: 68, height: 68), radius: 34, color: CGColor(gray: 1, alpha: 0.82))

let destinationURL = URL(fileURLWithPath: CommandLine.arguments[1])
guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { exit(1) }
