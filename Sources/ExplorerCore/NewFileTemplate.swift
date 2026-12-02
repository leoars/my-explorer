// SPDX-License-Identifier: Apache-2.0
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// The kinds of file that New makes, as Windows' New submenu: an empty text or Markdown file,
/// or a blank white image that image editors open (an empty .png or .jpg would not be an image).
public enum NewFileTemplate: String, CaseIterable, Sendable {
    case text, png, jpeg, markdown

    public static let imageWidth = 800
    public static let imageHeight = 600

    public var pathExtension: String {
        switch self {
        case .text: return "txt"
        case .png: return "png"
        case .jpeg: return "jpg"
        case .markdown: return "md"
        }
    }

    /// The localization key of the menu item; its default file name is the key + ".name".
    public var localizationKey: String { "new_file.\(rawValue)" }

    /// The bytes of a new file of this kind.
    public func contents() throws -> Data {
        switch self {
        case .text, .markdown: return Data()
        case .png: return try Self.blankImage(type: .png, properties: [:])
        case .jpeg: return try Self.blankImage(type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.9])
        }
    }

    private static func blankImage(type: UTType, properties: [CFString: Any]) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: imageWidth, height: imageHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw FileMutationFailure(.io) }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw FileMutationFailure(.io) }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw FileMutationFailure(.io) }
        return data as Data
    }
}
