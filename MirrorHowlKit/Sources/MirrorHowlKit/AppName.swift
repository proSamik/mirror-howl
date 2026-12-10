import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The app's name with its icon, for sentences like "Open [icon] Mirror Howl on your iPhone", the same everywhere.
public enum AppName {
    public static let name = "Mirror Howl"
    /// The size of the "AppLogoInline" asset (the app icon, rounded, no margin) each app ships in its asset catalog.
    static let iconSize: CGFloat = 21

    /// Icon and bold name as one `Text`, to put inside a sentence set in `style`. An image in a `Text` sits on the
    /// baseline; it is moved so its middle is on the middle of the lowercase letters (half the x-height), which is
    /// where the eye reads the middle of a line.
    public static func inline(_ style: Font.TextStyle = .body) -> Text {
        Text(Image(decorative: "AppLogoInline")).baselineOffset(xHeight(style) / 2 - iconSize / 2) + Text(" \(name)").bold()
    }

    /// The x-height of the system font for a text style on this platform (13 pt body on the Mac, 17 pt on iOS).
    static func xHeight(_ style: Font.TextStyle) -> CGFloat {
        #if canImport(UIKit)
        UIFont.preferredFont(forTextStyle: platformStyle(style)).xHeight
        #else
        NSFont.preferredFont(forTextStyle: platformStyle(style)).xHeight
        #endif
    }

    #if canImport(UIKit)
    private static func platformStyle(_ style: Font.TextStyle) -> UIFont.TextStyle {
        switch style {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
    #else
    private static func platformStyle(_ style: Font.TextStyle) -> NSFont.TextStyle {
        switch style {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
    #endif
}
