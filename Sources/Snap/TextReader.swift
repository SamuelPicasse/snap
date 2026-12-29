import AppKit
import VisionKit

/// Copy Text: Live Text, the same on-device recognition as Photos and Preview. It runs in a system process,
/// so Snap itself doesn't load a model.
enum TextReader {
    /// Puts the text in the screenshot on the clipboard. False, with the clipboard untouched, when there is none.
    @MainActor static func copy(from capture: Capture, annotations: [Annotation] = []) async throws -> Bool {
        let text = try await text(in: capture, annotations: annotations)
        guard !text.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    /// The text in the screenshot. Redacted areas are covered first, so they can't leak.
    @MainActor private static func text(in capture: Capture, annotations: [Annotation]) async throws -> String {
        let redacted = annotations.filter { $0.tool == .redact }
        guard let image = redacted.isEmpty ? capture.image
            : Exporter.render(capture, redacted, Beautify(), scale: capture.scale)?.makeImage() else { return "" }
        return try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init([.text])).transcript
    }
}
