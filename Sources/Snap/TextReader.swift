import VisionKit

/// Copy Text: Live Text, the same on-device recognition as Photos and Preview. It runs in a system process,
/// so Snap itself doesn't load a model.
enum TextReader {
    /// The text in the screenshot. Redacted areas are covered first, so they can't leak.
    @MainActor static func text(in capture: Capture, annotations: [Annotation]) async throws -> String {
        let redacted = annotations.filter { $0.tool == .redact }
        guard let image = redacted.isEmpty ? capture.image
            : Exporter.render(capture, redacted, Beautify(), scale: capture.scale)?.makeImage() else { return "" }
        return try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init([.text])).transcript
    }
}
