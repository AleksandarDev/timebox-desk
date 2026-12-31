import AppKit
import ImageIO

struct Pixel: Equatable, Hashable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    static let black = Pixel(0, 0, 0)
    static let running = Pixel(38, 214, 167)
    static let attention = Pixel(255, 164, 45)
    static let brightAttention = Pixel(255, 232, 132)
    static let unsettled = Pixel(96, 156, 255)

    var color: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}

struct PixelFrame: Equatable {
    static let size = 16
    var pixels = [Pixel](repeating: .black, count: size * size)

    subscript(x: Int, y: Int) -> Pixel {
        get { pixels[y * Self.size + x] }
        set { pixels[y * Self.size + x] = newValue }
    }

    static func dashboard(_ counts: ThreadCounts?, pulse: Bool = false, page: ThreadSource? = nil) -> Self {
        var frame = Self()
        let blocked = (counts?.blocked ?? 0) > 0
        let outsideBlocked = (counts?.outsideBlocked ?? 0) > 0
        let attentionIcon: [String]
        switch (blocked, outsideBlocked) {
        case (true, _): attentionIcon = ["000", "101", "101", "101", "000"]
        case (false, true): attentionIcon = ["100", "010", "001", "010", "100"]
        default: attentionIcon = ["010", "010", "010", "000", "010"]
        }
        let rows: [(Int?, Pixel, [String])] = [
            (counts?.running, .running, ["100", "110", "111", "110", "100"]),
            (counts?.attention, (blocked || outsideBlocked) && pulse ? .brightAttention : .attention, attentionIcon),
            (counts?.unsettled, .unsettled, ["111", "101", "010", "101", "111"])
        ]

        for (index, row) in rows.enumerated() {
            let (count, color, icon) = row
            let y = index * 5
            frame.paint(icon, atX: 0, y: y, color: color)
            let number = count.map { $0 > 999 ? "1k+" : String($0) } ?? "-"
            for (column, character) in number.reversed().enumerated() {
                frame.paint(glyphs[character]!, atX: 13 - 4 * column, y: y, color: color)
            }
        }
        if outsideBlocked {
            let marker = pulse ? Pixel.brightAttention : .attention
            frame[4, 6] = marker
            frame[4, 7] = marker
            frame[4, 8] = marker
        }
        if let page {
            switch page {
            case .t3: frame.paint(["1111"], atX: 0, y: 15, color: .running)
            case .codex: frame.paint(["1111"], atX: 4, y: 15, color: .unsettled)
            case .claude: frame.paint(["1111"], atX: 8, y: 15, color: .attention)
            case .orca: frame.paint(["1111"], atX: 12, y: 15, color: Pixel(187, 129, 255))
            }
        }
        return frame
    }

    static var completionCheckmark: Self {
        var frame = Self()
        for y in 0..<size {
            for x in 0..<size where x == 0 || x == 15 || y == 0 || y == 15 {
                frame[x, y] = [Pixel.running, .attention, .unsettled][min(2, x / 6)]
            }
        }
        frame.paint(["000001", "000011", "100110", "111100", "011000"], atX: 5, y: 5, color: .running)
        return frame
    }

    init() {}

    var rgbData: Data {
        Data(pixels.flatMap { [$0.red, $0.green, $0.blue] })
    }

    init?(rgbData: Data) {
        guard rgbData.count == Self.size * Self.size * 3 else { return nil }
        let bytes = Array(rgbData)
        pixels = stride(from: 0, to: bytes.count, by: 3).map {
            Pixel(bytes[$0], bytes[$0 + 1], bytes[$0 + 2])
        }
    }

    init(imageURL: URL) throws {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary) else { throw ImageError() }

        var rgba = [UInt8](repeating: 0, count: Self.size * Self.size * 4)
        let drewImage = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: Self.size,
                                          height: Self.size, bitsPerComponent: 8, bytesPerRow: Self.size * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let scale = CGFloat(Self.size) / CGFloat(max(image.width, image.height))
            let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
            let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: (Self.size - width) / 2,
                                           y: (Self.size - height) / 2, width: width, height: height))
            return true
        }
        guard drewImage else { throw ImageError() }
        pixels = stride(from: 0, to: rgba.count, by: 4).map { Pixel(rgba[$0], rgba[$0 + 1], rgba[$0 + 2]) }
    }

    private struct ImageError: LocalizedError {
        var errorDescription: String? { "This image couldn’t be opened." }
    }

    private mutating func paint(_ shape: [String], atX x: Int, y: Int, color: Pixel) {
        for (row, line) in shape.enumerated() {
            for (col, lit) in line.enumerated() where lit == "1" {
                self[x + col, y + row] = color
            }
        }
    }

    private static let glyphs: [Character: [String]] = [
        "0": ["111", "101", "101", "101", "111"],
        "1": ["010", "110", "010", "010", "111"],
        "2": ["111", "001", "111", "100", "111"],
        "3": ["111", "001", "111", "001", "111"],
        "4": ["101", "101", "111", "001", "001"],
        "5": ["111", "100", "111", "001", "111"],
        "6": ["111", "100", "111", "101", "111"],
        "7": ["111", "001", "010", "010", "010"],
        "8": ["111", "101", "111", "101", "111"],
        "9": ["111", "101", "111", "001", "111"],
        "k": ["101", "110", "100", "110", "101"],
        "+": ["000", "010", "111", "010", "000"],
        "-": ["000", "000", "111", "000", "000"]
    ]
}

enum TimeboxProtocol {
    // Divoom Timebox Evo static-image command described by RomRider and Timebox Studio.
    static func imagePayload(_ frame: PixelFrame) -> [UInt8] {
        var palette: [Pixel] = []
        var offsets: [Pixel: Int] = [:]
        let indices = frame.pixels.map { pixel -> Int in
            if let index = offsets[pixel] { return index }
            let index = palette.count
            offsets[pixel] = index
            palette.append(pixel)
            return index
        }
        let bits = max(1, Int.bitWidth - (palette.count - 1).leadingZeroBitCount)
        var packed = [UInt8](repeating: 0, count: (indices.count * bits + 7) / 8)
        for (index, color) in indices.enumerated() {
            let offset = index * bits
            packed[offset / 8] |= UInt8(truncatingIfNeeded: color << (offset % 8))
            if offset % 8 + bits > 8 {
                packed[offset / 8 + 1] |= UInt8(color >> (8 - offset % 8))
            }
        }
        let rgb = palette.flatMap { [$0.red, $0.green, $0.blue] }
        let length = 7 + rgb.count + packed.count
        return [0x44, 0x00, 0x0A, 0x0A, 0x04, 0xAA] + littleEndian(length)
            + [0, 0, 0, UInt8(truncatingIfNeeded: palette.count)] + rgb + packed
    }

    static func classic(_ payload: [UInt8]) -> Data {
        let body = littleEndian(payload.count + 2) + payload
        return Data([0x01] + body + checksum(body) + [0x02])
    }

    static func ble(_ payload: [UInt8], sequence: UInt8) -> Data {
        let command: [UInt8] = [1, sequence, 0, 0, 0] + payload
        let body = littleEndian(command.count + 2) + command
        return Data([0xFE, 0xEF, 0xAA, 0x55] + body + checksum(body))
    }

    private static func checksum(_ bytes: [UInt8]) -> [UInt8] {
        littleEndian(bytes.reduce(0) { $0 + Int($1) })
    }

    private static func littleEndian(_ value: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }
}
