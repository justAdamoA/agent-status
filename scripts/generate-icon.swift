import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift generate-icon.swift <source.png> <output.icns>\n", stderr)
    exit(2)
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])

guard let sourceImage = NSImage(contentsOf: sourceURL),
      let tiff = sourceImage.tiffRepresentation,
      let sourceRep = NSBitmapImageRep(data: tiff),
      let sourceCG = sourceRep.cgImage else {
    fputs("Error: could not load source PNG at \(sourceURL.path)\n", stderr)
    exit(1)
}

try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

func renderScaledPNG(from cgImage: CGImage, pixels: Int) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))

    guard let scaled = ctx.makeImage() else {
        fatalError("Failed to make scaled CGImage")
    }
    let rep = NSBitmapImageRep(cgImage: scaled)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    return png
}

// Modern PNG-only Apple ICNS chunks (avoids legacy icp4/icp5/icp6 IconServices bug)
let chunks: [(osType: String, pixels: Int)] = [
    ("ic11", 32),   // 16x16@2x
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024)  // 512x512@2x
]

var renderedCache: [Int: Data] = [:]
var tocEntries = Data()
var payloadBody = Data()

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

for chunk in chunks {
    let png = renderedCache[chunk.pixels] ?? {
        let d = renderScaledPNG(from: sourceCG, pixels: chunk.pixels)
        renderedCache[chunk.pixels] = d
        return d
    }()
    let chunkSize = UInt32(8 + png.count)

    tocEntries.append(contentsOf: chunk.osType.utf8)
    appendUInt32BE(chunkSize, to: &tocEntries)

    payloadBody.append(contentsOf: chunk.osType.utf8)
    appendUInt32BE(chunkSize, to: &payloadBody)
    payloadBody.append(png)
}

var body = Data()
body.append(contentsOf: "TOC ".utf8)
appendUInt32BE(UInt32(8 + tocEntries.count), to: &body)
body.append(tocEntries)
body.append(payloadBody)

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

try icns.write(to: outputURL)
