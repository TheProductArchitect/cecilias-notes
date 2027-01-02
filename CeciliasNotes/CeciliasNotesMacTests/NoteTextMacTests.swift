import AppKit
import XCTest
@testable import CeciliasNotesMac

/// Text styled on an iPhone or iPad looks the same on the Mac, and every
/// style the Mac offers survives saving.
@MainActor
final class NoteTextMacTests: XCTestCase {
    /// Saved by iOS 27.3, one style each.
    private let fromPhone = [
        "bold": "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGvEBQLDBMUHB0xMjhCQ0QrRUZHT1NYXFUkbnVsbNMNDg8QERJYTlNTdHJpbmdWJGNsYXNzXE5TQXR0cmlidXRlc4ACgBOAA1Rib2xk0xUWDhcZG1dOUy5rZXlzWk5TLm9iamVjdHOhGIAEoRqABYASVk5TRm9udNseHyAhIg4jJCUmJygoKSorLC0rLiowXxAiVUlGb250TWF4aW11bVBvaW50U2l6ZUFmdGVyU2NhbGluZ18QGVVJRm9udFBvaW50U2l6ZUZvclNjYWxpbmdfEBBVSUZvbnREZXNjcmlwdG9yVk5TTmFtZVZOU1NpemVcVUlGb250VHJhaXRzXxAPVUlGb250UG9pbnRTaXplXxAZVUlGb250VGV4dFN0eWxlRm9yU2NhbGluZ1pVSUZvbnROYW1lXFVJU3lzdGVtRm9udCMAAAAAAAAAAIAHgAYjQDEAAAAAAACAERACgACABglaLlNGVUktQm9sZNMzDjQ1NjdfEBdVSUZvbnREZXNjcmlwdG9yT3B0aW9uc18QGlVJRm9udERlc2NyaXB0b3JBdHRyaWJ1dGVzEoAAhASAEIAI0xUWDjk9QaM6OzyACYAKgAujPj9AgAyADYAOgA9fEBNOU0ZvbnRTaXplQXR0cmlidXRlXxAYTlNDVEZvbnRVSVVzYWdlQXR0cmlidXRlXxAgTlNDVEZvbnRVSVVzYWdlT3ZlcnJpZGVBdHRyaWJ1dGVfEBVDVEZvbnRFbXBoYXNpemVkVXNhZ2VfEA9DVEZvbnRCb2xkVXNhZ2XSSElKS1okY2xhc3NuYW1lWCRjbGFzc2VzXxATTlNNdXRhYmxlRGljdGlvbmFyeaNMTU5fEBNOU011dGFibGVEaWN0aW9uYXJ5XE5TRGljdGlvbmFyeVhOU09iamVjdNJISVBRXxAQVUlGb250RGVzY3JpcHRvcqJSTl8QEFVJRm9udERlc2NyaXB0b3LTSElUVVZXWyRjbGFzc2hpbnRzVlVJRm9udKJVTqEc0khJWVpcTlNEaWN0aW9uYXJ5oltOXE5TRGljdGlvbmFyedJISV1eXxASTlNBdHRyaWJ1dGVkU3RyaW5nol9OXxASTlNBdHRyaWJ1dGVkU3RyaW5nAAgAEQAaACQAKQAyADcASQBMAFEAUwBqAHAAdwCAAIcAlACWAJgAmgCfAKYArgC5ALsAvQC/AMEAwwDKAOEBBgEiATUBPAFDAVABYgF+AYkBlgGfAaEBowGsAa4BsAGyAbQBtQHAAccB4QH+AgMCBQIHAg4CEgIUAhYCGAIcAh4CIAIiAiQCOgJVAngCkAKiAqcCsgK7AtEC1QLrAvgDAQMGAxkDHAMvAzYDQgNJA0wDTgNTA2ADYwNwA3UDigONAAAAAAAAAgEAAAAAAAAAYAAAAAAAAAAAAAAAAAAAA6I=",
        "italic": "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGvEBULDBMUHB0xMjhCQ0QrRUZMTU5VWV5VJG51bGzTDQ4PEBESWE5TU3RyaW5nViRjbGFzc1xOU0F0dHJpYnV0ZXOAAoAUgANWaXRhbGlj0xUWDhcZG1dOUy5rZXlzWk5TLm9iamVjdHOhGIAEoRqABYARVk5TRm9udNseHyAhIg4jJCUmJygoKSorLC0rLiowXxAiVUlGb250TWF4aW11bVBvaW50U2l6ZUFmdGVyU2NhbGluZ18QGVVJRm9udFBvaW50U2l6ZUZvclNjYWxpbmdfEBBVSUZvbnREZXNjcmlwdG9yVk5TTmFtZVZOU1NpemVcVUlGb250VHJhaXRzXxAPVUlGb250UG9pbnRTaXplXxAZVUlGb250VGV4dFN0eWxlRm9yU2NhbGluZ1pVSUZvbnROYW1lXFVJU3lzdGVtRm9udCMAAAAAAAAAAIAHgAYjQDEAAAAAAACAExABgACABglfEBMuU0ZVSS1SZWd1bGFySXRhbGlj0zMONDU2N18QF1VJRm9udERlc2NyaXB0b3JPcHRpb25zXxAaVUlGb250RGVzY3JpcHRvckF0dHJpYnV0ZXMSgACEBIASgAjTFRYOOT0bozo7PIAJgAqAC6M+P0CADIANgA6AEV8QE05TRm9udFNpemVBdHRyaWJ1dGVfEBhOU0NURm9udFVJVXNhZ2VBdHRyaWJ1dGVfEBdOU0NURm9udFRyYWl0c0F0dHJpYnV0ZV8QEkNURm9udE9ibGlxdWVVc2FnZdMVFg5HSRuhSIAPoUqAEIARXxAVTlNDVEZvbnRTeW1ib2xpY1RyYWl0EAHST1BRUlokY2xhc3NuYW1lWCRjbGFzc2VzXE5TRGljdGlvbmFyeaJTVFxOU0RpY3Rpb25hcnlYTlNPYmplY3TST1BWV18QEFVJRm9udERlc2NyaXB0b3KiWFRfEBBVSUZvbnREZXNjcmlwdG9y009QWltcXVskY2xhc3NoaW50c1ZVSUZvbnSiW1ShHNJPUF9gXxASTlNBdHRyaWJ1dGVkU3RyaW5nomFUXxASTlNBdHRyaWJ1dGVkU3RyaW5nAAgAEQAaACQAKQAyADcASQBMAFEAUwBrAHEAeACBAIgAlQCXAJkAmwCiAKkAsQC8AL4AwADCAMQAxgDNAOQBCQElATgBPwFGAVMBZQGBAYwBmQGiAaQBpgGvAbEBswG1AbcBuAHOAdUB7wIMAhECEwIVAhwCIAIiAiQCJgIqAiwCLgIwAjICSAJjAn0CkgKZApsCnQKfAqECowK7Ar0CwgLNAtYC4wLmAvMC/AMBAxQDFwMqAzEDPQNEA0cDSQNOA2MDZgAAAAAAAAIBAAAAAAAAAGIAAAAAAAAAAAAAAAAAAAN7",
        "serif": "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGvEBELDBMUHB0xMjhAQStCQ0pOU1UkbnVsbNMNDg8QERJYTlNTdHJpbmdWJGNsYXNzXE5TQXR0cmlidXRlc4ACgBCAA1VzZXJpZtMVFg4XGRtXTlMua2V5c1pOUy5vYmplY3RzoRiABKEagAWADVZOU0ZvbnTbHh8gISIOIyQlJicoKCkqKywtKy4qMF8QIlVJRm9udE1heGltdW1Qb2ludFNpemVBZnRlclNjYWxpbmdfEBlVSUZvbnRQb2ludFNpemVGb3JTY2FsaW5nXxAQVUlGb250RGVzY3JpcHRvclZOU05hbWVWTlNTaXplXFVJRm9udFRyYWl0c18QD1VJRm9udFBvaW50U2l6ZV8QGVVJRm9udFRleHRTdHlsZUZvclNjYWxpbmdaVUlGb250TmFtZVxVSVN5c3RlbUZvbnQjAAAAAAAAAACAB4AGI0AxAAAAAAAAgA8QAIAAgAYJXxAQLk5ld1lvcmstUmVndWxhctMzDjQ1NjdfEBdVSUZvbnREZXNjcmlwdG9yT3B0aW9uc18QGlVJRm9udERlc2NyaXB0b3JBdHRyaWJ1dGVzEoAAhASADoAI0xUWDjk8G6I6O4AJgAqiPT6AC4AMgA1fEBNOU0ZvbnRTaXplQXR0cmlidXRlXxAYTlNDVEZvbnRVSVVzYWdlQXR0cmlidXRlXxAaQ1RGb250U3lzdGVtVUlTZXJpZlJlZ3VsYXLSREVGR1okY2xhc3NuYW1lWCRjbGFzc2VzXE5TRGljdGlvbmFyeaJISVxOU0RpY3Rpb25hcnlYTlNPYmplY3TSREVLTF8QEFVJRm9udERlc2NyaXB0b3KiTUlfEBBVSUZvbnREZXNjcmlwdG9y00RFT1BRUlskY2xhc3NoaW50c1ZVSUZvbnSiUEmhHNJERVRVXxASTlNBdHRyaWJ1dGVkU3RyaW5nolZJXxASTlNBdHRyaWJ1dGVkU3RyaW5nAAgAEQAaACQAKQAyADcASQBMAFEAUwBnAG0AdAB9AIQAkQCTAJUAlwCdAKQArAC3ALkAuwC9AL8AwQDIAN8BBAEgATMBOgFBAU4BYAF8AYcBlAGdAZ8BoQGqAawBrgGwAbIBswHGAc0B5wIEAgkCCwINAhQCFwIZAhsCHgIgAiICJAI6AlUCcgJ3AoICiwKYApsCqAKxArYCyQLMAt8C5gLyAvkC/AL+AwMDGAMbAAAAAAAAAgEAAAAAAAAAVwAAAAAAAAAAAAAAAAAAAzA=",
        "mono": "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGvEBELDBMUHB0xMjhAQStCQ0pOU1UkbnVsbNMNDg8QERJYTlNTdHJpbmdWJGNsYXNzXE5TQXR0cmlidXRlc4ACgBCAA1Rtb25v0xUWDhcZG1dOUy5rZXlzWk5TLm9iamVjdHOhGIAEoRqABYANVk5TRm9udNseHyAhIg4jJCUmJygoKSorLC0rLiowXxAiVUlGb250TWF4aW11bVBvaW50U2l6ZUFmdGVyU2NhbGluZ18QGVVJRm9udFBvaW50U2l6ZUZvclNjYWxpbmdfEBBVSUZvbnREZXNjcmlwdG9yVk5TTmFtZVZOU1NpemVcVUlGb250VHJhaXRzXxAPVUlGb250UG9pbnRTaXplXxAZVUlGb250VGV4dFN0eWxlRm9yU2NhbGluZ1pVSUZvbnROYW1lXFVJU3lzdGVtRm9udCMAAAAAAAAAAIAHgAYjQDEAAAAAAACADxAAgACABglfECQuQXBwbGVTeXN0ZW1VSUZvbnRNb25vc3BhY2VkLVJlZ3VsYXLTMw40NTY3XxAXVUlGb250RGVzY3JpcHRvck9wdGlvbnNfEBpVSUZvbnREZXNjcmlwdG9yQXR0cmlidXRlcxKAAAQEgA6ACNMVFg45PBuiOjuACYAKoj0+gAuADIANXxATTlNGb250U2l6ZUF0dHJpYnV0ZV8QGE5TQ1RGb250VUlVc2FnZUF0dHJpYnV0ZV8QH0NURm9udFN5c3RlbVVJTW9ub3NwYWNlZFJlZ3VsYXLSREVGR1okY2xhc3NuYW1lWCRjbGFzc2VzXE5TRGljdGlvbmFyeaJISVxOU0RpY3Rpb25hcnlYTlNPYmplY3TSREVLTF8QEFVJRm9udERlc2NyaXB0b3KiTUlfEBBVSUZvbnREZXNjcmlwdG9y00RFT1BRUlskY2xhc3NoaW50c1ZVSUZvbnSiUEmhHNJERVRVXxASTlNBdHRyaWJ1dGVkU3RyaW5nolZJXxASTlNBdHRyaWJ1dGVkU3RyaW5nAAgAEQAaACQAKQAyADcASQBMAFEAUwBnAG0AdAB9AIQAkQCTAJUAlwCcAKMAqwC2ALgAugC8AL4AwADHAN4BAwEfATIBOQFAAU0BXwF7AYYBkwGcAZ4BoAGpAasBrQGvAbEBsgHZAeAB+gIXAhwCHgIgAicCKgIsAi4CMQIzAjUCNwJNAmgCigKPApoCowKwArMCwALJAs4C4QLkAvcC/gMKAxEDFAMWAxsDMAMzAAAAAAAAAgEAAAAAAAAAVwAAAAAAAAAAAAAAAAAAA0g=",
        "h1": "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGvEBULDBMUHh8gNDU7RUZHLkhJSlJWW19VJG51bGzTDQ4PEBESWE5TU3RyaW5nViRjbGFzc1xOU0F0dHJpYnV0ZXOAAoAUgANSaDHTFRYOFxodV05TLmtleXNaTlMub2JqZWN0c6IYGYAEgAWiGxCABoACgBNWTlNGb250XxAVY2VjaWxpYXNub3Rlcy5oZWFkaW5n2yEiIyQlDiYnKCkqKyssLS4vMC4xLTNfECJVSUZvbnRNYXhpbXVtUG9pbnRTaXplQWZ0ZXJTY2FsaW5nXxAZVUlGb250UG9pbnRTaXplRm9yU2NhbGluZ18QEFVJRm9udERlc2NyaXB0b3JWTlNOYW1lVk5TU2l6ZVxVSUZvbnRUcmFpdHNfEA9VSUZvbnRQb2ludFNpemVfEBlVSUZvbnRUZXh0U3R5bGVGb3JTY2FsaW5nWlVJRm9udE5hbWVcVUlTeXN0ZW1Gb250IwAAAAAAAAAAgAiAByNAPgAAAAAAAIASEAKAAIAHCVouU0ZVSS1Cb2xk0zYONzg5Ol8QF1VJRm9udERlc2NyaXB0b3JPcHRpb25zXxAaVUlGb250RGVzY3JpcHRvckF0dHJpYnV0ZXMSgACEBIARgAnTFRYOPEBEoz0+P4AKgAuADKNBQkOADYAOgA+AEF8QE05TRm9udFNpemVBdHRyaWJ1dGVfEBhOU0NURm9udFVJVXNhZ2VBdHRyaWJ1dGVfECBOU0NURm9udFVJVXNhZ2VPdmVycmlkZUF0dHJpYnV0ZV8QFUNURm9udEVtcGhhc2l6ZWRVc2FnZV8QD0NURm9udEJvbGRVc2FnZdJLTE1OWiRjbGFzc25hbWVYJGNsYXNzZXNfEBNOU011dGFibGVEaWN0aW9uYXJ5o09QUV8QE05TTXV0YWJsZURpY3Rpb25hcnlcTlNEaWN0aW9uYXJ5WE5TT2JqZWN00ktMU1RfEBBVSUZvbnREZXNjcmlwdG9yolVRXxAQVUlGb250RGVzY3JpcHRvctNLTFdYWVpbJGNsYXNzaGludHNWVUlGb250olhRoR7SS0xcXVxOU0RpY3Rpb25hcnmiXlFcTlNEaWN0aW9uYXJ50ktMYGFfEBJOU0F0dHJpYnV0ZWRTdHJpbmeiYlFfEBJOU0F0dHJpYnV0ZWRTdHJpbmcACAARABoAJAApADIANwBJAEwAUQBTAGsAcQB4AIEAiACVAJcAmQCbAJ4ApQCtALgAuwC9AL8AwgDEAMYAyADPAOcA/gEjAT8BUgFZAWABbQF/AZsBpgGzAbwBvgHAAckBywHNAc8B0QHSAd0B5AH+AhsCIAIiAiQCKwIvAjECMwI1AjkCOwI9Aj8CQQJXAnIClQKtAr8CxALPAtgC7gLyAwgDFQMeAyMDNgM5A0wDUwNfA2YDaQNrA3ADfQOAA40DkgOnA6oAAAAAAAACAQAAAAAAAABjAAAAAAAAAAAAAAAAAAADvw==",
    ]

    func test_stylesFromPhone_areKept() throws {
        func font(_ name: String) throws -> NSFont {
            let text = try XCTUnwrap(NoteTextCodec.decode(Data(base64Encoded: fromPhone[name]!), ink: .labelColor), name)
            return try XCTUnwrap(text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, name)
        }
        XCTAssertTrue(try font("bold").fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(try font("italic").fontDescriptor.symbolicTraits.contains(.italic))
        XCTAssertTrue(try font("h1").fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertEqual(try font("h1").pointSize, 30)
        let serif = try font("serif").fontName; XCTAssertTrue(serif.contains("Serif") || serif.contains("NewYork"), serif)
        XCTAssertTrue(try font("mono").fontDescriptor.symbolicTraits.contains(.monoSpace))
        for name in ["bold", "italic", "serif", "mono"] { XCTAssertEqual(try font(name).pointSize, 17, name) }
    }

    /// The same choice means the same letters on every device.
    func test_sizesAndFamilies_matchTheIPad() {
        let sizes = MacRichTextHeading.allCases.map { MacRichTextController.defaultFont(heading: $0, size: .regular, family: .sans).pointSize }
        XCTAssertEqual(sizes, [NoteTypography.bodyPointSize, 20, 24, 30])
        for bold in [false, true] {
            let serif = MacRichTextController.buildFont(heading: .body, size: .regular, family: .serif, bold: bold, italic: bold)
            XCTAssertTrue(serif.fontName.contains("NewYork") || serif.fontName.contains("Serif"), serif.fontName)
            XCTAssertEqual(serif.fontDescriptor.symbolicTraits.contains(.bold), bold, serif.fontName)
            XCTAssertEqual(serif.fontDescriptor.symbolicTraits.contains(.italic), bold, serif.fontName)
        }
        XCTAssertEqual(MacRichTextAlignment.from(.natural), .left)
    }

    func test_inkFollowsThePaper() throws {
        for colour in [NSColor.black, .white, .labelColor] {
            let saved = NoteTextCodec.encode(NSAttributedString(string: "a", attributes: [.foregroundColor: colour]))
            XCTAssertEqual(NoteTextCodec.decode(saved, ink: .systemTeal)?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemTeal)
        }
        let red = NoteTextCodec.encode(NSAttributedString(string: "a", attributes: [.foregroundColor: NSColor.systemRed]))
        XCTAssertNotEqual(NoteTextCodec.decode(red, ink: .black)?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .black)
    }

    /// Each style in turn, as picked from the format bar.
    func test_everyStyle_showsSavesAndGoesOff() throws {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let controller = MacRichTextController()
        controller.attach(view)
        func fresh() { view.textStorage?.setAttributedString(NSAttributedString(string: "a line of text", attributes: MacRichTextCodec.defaultTypingAttributes())); view.setSelectedRange(NSRange(location: 0, length: 14)); controller.refresh() }
        func reopened() -> MacRichTextAttributeSnapshot {
            let content = TextContent(text: view.string); content.attributedTextData = MacRichTextCodec.encode(view.attributedString())
            view.textStorage?.setAttributedString(MacRichTextCodec.decode(from: content)); view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count)); controller.refresh()
            return controller.currentAttributes
        }
        fresh(); controller.toggleBold(); controller.refresh(); XCTAssertTrue(reopened().isBold); controller.toggleBold(); XCTAssertFalse(reopened().isBold)
        fresh(); controller.toggleItalic(); controller.refresh(); XCTAssertTrue(reopened().isItalic); controller.toggleItalic(); XCTAssertFalse(reopened().isItalic)
        fresh(); controller.toggleUnderline(); controller.refresh(); XCTAssertTrue(reopened().isUnderline); controller.toggleUnderline(); XCTAssertFalse(reopened().isUnderline)
        fresh(); controller.toggleStrikethrough(); controller.refresh(); XCTAssertTrue(reopened().isStrikethrough); controller.toggleStrikethrough(); XCTAssertFalse(reopened().isStrikethrough)
        for heading in MacRichTextHeading.allCases + [.body] { fresh(); controller.setHeading(heading); controller.refresh(); XCTAssertEqual(reopened().heading, heading) }
        fresh(); controller.setHeading(.h1); controller.refresh(); controller.setHeading(.body); XCTAssertFalse(reopened().isBold, "Body after a heading is not bold")
        for size in MacRichTextSize.allCases { fresh(); controller.setSize(size); controller.refresh(); XCTAssertEqual(reopened().size, size) }
        for family in MacRichTextFontFamily.allCases { fresh(); controller.setFamily(family); controller.refresh(); XCTAssertEqual(reopened().family, family) }
        for side in MacRichTextAlignment.allCases { fresh(); controller.setAlignment(side); controller.refresh(); XCTAssertEqual(reopened().alignment, side) }
        fresh(); controller.toggleBullet(); controller.refresh(); XCTAssertEqual(reopened().listMode, .bullet); XCTAssertTrue(view.string.hasPrefix("•"))
        fresh(); controller.toggleNumbered(); controller.refresh(); XCTAssertEqual(reopened().listMode, .numbered); XCTAssertTrue(view.string.hasPrefix("1."))
        fresh(); controller.setForeground(.systemRed); controller.refresh(); XCTAssertNotNil(reopened().foreground); controller.setForeground(nil); XCTAssertNil(reopened().foreground)
        fresh(); controller.setHighlight(.systemYellow); controller.refresh(); XCTAssertNotNil(reopened().highlight); controller.setHighlight(nil); XCTAssertNil(reopened().highlight)
    }

    func test_lists_keepEveryLinesStyle() {
        let text = NSMutableAttributedString(string: "one\n\ntwo\nthree")
        text.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 5, length: 3))
        let all = NoteTextList.set(.numbered, in: text, selection: NSRange(location: 0, length: text.length), typing: [:])
        XCTAssertEqual(text.string, "1. one\n\n2. two\n3. three"); XCTAssertEqual(all, NSRange(location: 0, length: text.length))
        XCTAssertEqual(text.attribute(.foregroundColor, at: 11, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertNil(text.attribute(.foregroundColor, at: 0, effectiveRange: nil)); XCTAssertNil(text.attribute(.foregroundColor, at: 18, effectiveRange: nil))
        _ = NoteTextList.set(.bullet, in: text, selection: NSRange(location: 1, length: 3), typing: [:])
        XCTAssertEqual(text.string, "• one\n\n2. two\n3. three")
        _ = NoteTextList.set(nil, in: text, selection: NSRange(location: 0, length: text.length), typing: [:])
        XCTAssertEqual(text.string, "one\n\ntwo\nthree")
        let empty = NSMutableAttributedString(string: "")
        XCTAssertEqual(NoteTextList.set(.bullet, in: empty, selection: NSRange(location: 0, length: 0), typing: [:]).location, 2); XCTAssertEqual(empty.string, "• ")
    }

    func test_lists_returnKey() {
        XCTAssertEqual(NoteTextList.returnPressed(in: "• one", at: 5), .next("• "))
        XCTAssertEqual(NoteTextList.returnPressed(in: "a\n9. nine", at: 9), .next("10. "))
        XCTAssertEqual(NoteTextList.returnPressed(in: "• one\n• ", at: 8), .end(NSRange(location: 6, length: 2)))
        XCTAssertNil(NoteTextList.returnPressed(in: "plain 1. x", at: 5))
    }
}
