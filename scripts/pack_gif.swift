import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("pack_gif.swift error: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    fail("Usage: swift scripts/pack_gif.swift <out.gif> <delay_sec> <frame1.png> [frame2.png ...]")
}

let outPath = args[1]
guard let delaySec = Double(args[2]), delaySec > 0 else {
    fail("Invalid delay_sec: \(args[2])")
}
let framePaths = Array(args[3...])

let outURL = URL(fileURLWithPath: outPath)
let parentDir = outURL.deletingLastPathComponent()
do {
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
} catch {
    fail("Could not create parent directory \(parentDir.path): \(error)")
}

guard let dest = CGImageDestinationCreateWithURL(
    outURL as CFURL,
    UTType.gif.identifier as CFString,
    framePaths.count,
    nil
) else {
    fail("Could not create GIF destination at \(outPath)")
}

let fileProperties: [CFString: Any] = [
    kCGImagePropertyGIFDictionary: [
        kCGImagePropertyGIFLoopCount: 0,
        kCGImagePropertyGIFHasGlobalColorMap: false
    ]
]
CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)

for (idx, framePath) in framePaths.enumerated() {
    let url = URL(fileURLWithPath: framePath)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        fail("Failed to load PNG frame \(idx): \(framePath)")
    }
    // Hold slightly longer on the final completion frame for a clean visual beat
    let frameDelay = (idx == framePaths.count - 1) ? max(delaySec * 2.6, 0.35) : delaySec
    let frameProperties: [CFString: Any] = [
        kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: frameDelay,
            kCGImagePropertyGIFUnclampedDelayTime: frameDelay
        ]
    ]
    CGImageDestinationAddImage(dest, image, frameProperties as CFDictionary)
}

guard CGImageDestinationFinalize(dest) else {
    fail("Failed to finalize GIF at \(outPath)")
}

let attrs = try? FileManager.default.attributesOfItem(atPath: outPath)
let byteCount = (attrs?[.size] as? NSNumber)?.intValue ?? 0
let kb = Double(byteCount) / 1024.0
print(String(format: "Packed %d frames -> %@ (%.1f KB)", framePaths.count, outPath, kb))
