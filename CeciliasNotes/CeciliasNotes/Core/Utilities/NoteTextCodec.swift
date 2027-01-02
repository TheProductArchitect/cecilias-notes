import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Styled note text as it is saved and synced, so it reads the same on
/// iPhone, iPad and Mac, on light paper and dark.
///
/// Text in the page's own ink is saved without a colour: a fixed black
/// would vanish on dark paper, a fixed white on light.
nonisolated enum NoteTextCodec {
    static func encode(_ text: NSAttributedString) -> Data? {
        let saved = NSMutableAttributedString(attributedString: text)
        for range in ranges(of: saved, where: isInk) { saved.removeAttribute(.foregroundColor, range: range) }
        return try? NSKeyedArchiver.archivedData(withRootObject: NSAttributedString(attributedString: saved), requiringSecureCoding: true)
    }

    static func decode(_ data: Data?, ink: PlatformColor) -> NSAttributedString? {
        guard let data, !data.isEmpty,
              let text = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSAttributedString.self, from: readable(data))
        else { return nil }
        let shown = NSMutableAttributedString(attributedString: text)
        #if os(macOS)
        restoreFonts(in: shown)
        #endif
        for range in ranges(of: shown, where: { $0.map(isInk) ?? true }) { shown.addAttribute(.foregroundColor, value: ink, range: range) }
        return NSAttributedString(attributedString: shown)
    }

    private static func ranges(of text: NSAttributedString, where wanted: (PlatformColor?) -> Bool) -> [NSRange] {
        var found: [NSRange] = []
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if wanted(value as? PlatformColor) { found.append(range) }
        }
        return found
    }

    private static func isInk(_ colour: PlatformColor?) -> Bool { colour.map(isInk) ?? false }

    /// Nearly black or nearly white, whichever paper it was typed on.
    private static func isInk(_ colour: PlatformColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        guard let rgb = colour.usingColorSpace(.deviceRGB) else { return false }
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        guard colour.getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        #endif
        let low = min(r, g, b), high = max(r, g, b)
        return a > 0.5 && high - low < 0.06 && (high < 0.2 || low > 0.85)
    }

    #if os(macOS)
    /// AppKit turns every system font saved by an iPhone or iPad into the
    /// plain one. Its size does come through, so the style rides in it:
    /// whole multiples of `step` are bold (2), italic (1) and serif (4).
    private static let step: CGFloat = 10_000

    private static func readable(_ data: Data) -> Data {
        guard data.range(of: Data("UIFontTraits".utf8)) != nil,
              var file = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var objects = file["$objects"] as? [Any] else { return data }
        for (i, object) in objects.enumerated() {
            guard var font = object as? [String: Any], font["UISystemFont"] as? Bool == true,
                  let size = font["UIFontPointSize"] as? Double, let traits = font["UIFontTraits"] as? Int else { continue }
            // "…{value = 6}", the place of the font's name among the objects.
            let place = font["UIFontName"].flatMap { String(describing: $0).split(separator: "=").last }.flatMap { Int($0.filter(\.isNumber)) }
            let name = place.flatMap { objects.indices.contains($0) ? objects[$0] as? String : nil } ?? ""
            let style = (traits & 3) + (name.contains("NewYork") ? 4 : 0)
            guard style > 0 else { continue }
            font["NSSize"] = size + Double(style) * step
            font["UIFontPointSize"] = size + Double(style) * step
            objects[i] = font
        }
        file["$objects"] = objects
        return (try? PropertyListSerialization.data(fromPropertyList: file, format: .binary, options: 0)) ?? data
    }

    private static func restoreFonts(in text: NSMutableAttributedString) {
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let font = value as? NSFont, font.pointSize >= step else { return }
            let style = Int(font.pointSize / step), size = font.pointSize - CGFloat(style) * step
            let weight: NSFont.Weight = style & 2 != 0 ? .semibold : .regular
            var made = font.fontName.contains("Mono") ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
            if style & 4 != 0, let serif = made.fontDescriptor.withDesign(.serif) { made = NSFont(descriptor: serif, size: size) ?? made }
            if style & 1 != 0 { made = NSFont(descriptor: made.fontDescriptor.withSymbolicTraits(made.fontDescriptor.symbolicTraits.union(.italic)), size: size) ?? made }
            text.addAttribute(.font, value: made, range: range)
        }
    }
    #else
    private static func readable(_ data: Data) -> Data { data }
    #endif
}
