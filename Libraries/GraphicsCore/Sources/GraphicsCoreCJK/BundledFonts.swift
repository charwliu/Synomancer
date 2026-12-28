import Foundation

package enum BundledFonts {
    package static let directory = Bundle.module.bundleURL.appendingPathComponent("Fonts", isDirectory: true)
}
