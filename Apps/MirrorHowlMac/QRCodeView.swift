import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// A crisp QR code: black modules on a white tile in light and dark mode (scanners need dark on light and a light quiet
/// zone around it), scaled without smoothing.
struct QRCodeView: View {
    let text: String
    var size: CGFloat = 150
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let image = Self.image(text) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .frame(width: size, height: size)
                .padding(size / 12) // quiet zone, white in both themes
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0 : 0.12)))
                .accessibilityLabel("Pairing QR code")
        }
    }

    /// One pixel per module; the view scales it up.
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
