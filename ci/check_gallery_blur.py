"""Render and measure the app's gallery blur kernel with Core Image."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "Sources" / "Theme.swift").read_text(encoding="utf-8")
kernel = re.search(r"(?ms)^enum GalleryBlurPixels \{.+?^\}", source).group()
out = root / "output"
out.mkdir(exist_ok=True)

harness = r"""
import Foundation
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

""" + kernel + r"""

let width = 260, height = 104
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let extent = CGRect(x: 0, y: 0, width: width, height: height)

func sample(_ image: CIImage, from x: Int, to end: Int, at y: Int) -> [UInt8] {
    let stride = (end - x) * 4
    var bytes = [UInt8](repeating: 0, count: stride)
    bytes.withUnsafeMutableBytes { buffer in
        GalleryBlurPixels.context.render(image, toBitmap: buffer.baseAddress!, rowBytes: stride,
          bounds: CGRect(x: x, y: y, width: end - x, height: 1), format: .RGBA8, colorSpace: colorSpace)
    }
    return Swift.stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] }
}
func detail(_ values: [UInt8]) -> Double {
    let edgeEnergy = zip(values, values.dropFirst()).map { first, second in abs(Double(first) - Double(second)) }
    return edgeEnergy.reduce(0, +) / Double(max(1, edgeEnergy.count))
}

let outputPath = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for (name, shade) in [("light", 114), ("dark", 34)] {
    let fixture = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for column in 0..<width {
        let left = column < width / 2
        let value = CGFloat(shade + (left ? 48 : 4) + (column % 6 < 3 ? 46 : 0)) / 255
        fixture.setFillColor(red: value, green: value * 0.86, blue: value * 0.72, alpha: 1)
        fixture.fill(CGRect(x: column, y: 0, width: 1, height: height))
    }
    let input = CIImage(cgImage: fixture.makeImage()!)
    let image = GalleryBlurPixels.apply(to: input, radius: 20.5)!
    let nearBottom = detail(sample(image, from: 20, to: 106, at: 7))
    let middle = detail(sample(image, from: 20, to: 106, at: 28))
    let top = detail(sample(image, from: 20, to: 106, at: 95))
    let unblurred = detail(sample(input, from: 20, to: 106, at: 7))
    precondition(nearBottom > unblurred * 0.95, "Bottom lost original detail")
    precondition(top <= middle * 0.85 && middle < nearBottom * 0.8, "Blur does not increase toward the status bar")
    let left = sample(image, from: 42, to: 43, at: 95)[0]
    let right = sample(image, from: 216, to: 217, at: 95)[0]
    precondition(Int(left) - Int(right) > 24, "Large shapes were lost")
    precondition(Int(left) < shade + 82, "A bright veil was added to the source")

    let file = outputPath.appendingPathComponent("gallery-blur-\(name).png")
    let png = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(png, GalleryBlurPixels.context.createCGImage(image, from: extent)!, nil)
    precondition(CGImageDestinationFinalize(png))
    print("\(name) detail bottom=\(nearBottom), middle=\(middle), top=\(top), preserved shape=\(Int(left) - Int(right))")
}
"""
with tempfile.TemporaryDirectory() as tmp:
    probe = Path(tmp) / "verify.swift"
    probe.write_text(harness, encoding="utf-8")
    result = subprocess.run(["xcrun", "swift", str(probe), str(out)], cwd=root,
                            capture_output=True, text=True, timeout=120)
    log = result.stdout + result.stderr
    (out / "gallery-blur.log").write_text(log, encoding="utf-8")
    print(log, end="")
    result.check_returncode()
