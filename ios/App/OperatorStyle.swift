import SwiftUI
import UIKit

/// The Mac app's tokens (`mac/src/ui.css`): a gray page, near-black and near-white ink,
/// and a monochrome accent. Light and dark follow the phone.
enum OperatorColor {
    static let background = dynamic(light: rgb(0xF5, 0xF5, 0xF7), dark: rgb(0x1E, 0x1E, 0x1F))
    static let surface = dynamic(light: rgb(0xFF, 0xFF, 0xFF), dark: rgb(0x2A, 0x2A, 0x2C))
    static let raised = dynamic(light: rgb(0xFF, 0xFF, 0xFF), dark: rgb(0x35, 0x35, 0x38))
    static let separator = dynamic(light: UIColor(white: 0, alpha: 0.08), dark: UIColor(white: 1, alpha: 0.08))
    static let border = dynamic(light: UIColor(white: 0, alpha: 0.13), dark: UIColor(white: 1, alpha: 0.14))
    static let text = dynamic(light: rgb(0x1D, 0x1D, 0x1F), dark: rgb(0xF5, 0xF5, 0xF7))
    static let secondary = dynamic(light: rgb(0x6E, 0x6E, 0x73), dark: rgb(0xA1, 0xA1, 0xA6))
    static let tertiary = dynamic(light: rgb(0x86, 0x86, 0x8B), dark: rgb(0x8E, 0x8E, 0x93))
    static let fill = dynamic(light: UIColor(white: 0, alpha: 0.055), dark: UIColor(white: 1, alpha: 0.08))
    /// The keyboard's recording red.
    static let recording = Color(red: 1, green: 0x45 / 255, blue: 0x3A / 255)

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
        UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}
