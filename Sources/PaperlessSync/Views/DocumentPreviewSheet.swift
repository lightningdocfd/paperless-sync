// SPDX-License-Identifier: GPL-3.0-only
import PDFKit
import SwiftUI

/// Read-only, in-memory preview of an uploaded document, fetched from the Paperless server.
struct DocumentPreviewSheet: View {
    let documentID: Int
    let title: String
    let controller: AppController
    let onDismiss: () -> Void

    @State private var content: DocumentPreviewContent?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            previewBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, idealWidth: 720, minHeight: 520, idealHeight: 820)
        .task(id: documentID) { await load() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Paperless document #\(documentID)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("Open in Paperless") {
                controller.openDocumentInPaperless(documentID: documentID)
            }
            .disabled(controller.paperlessWebURL(documentID: documentID) == nil)
            .help("Open this document in the Paperless web interface")
            Button("Close", action: onDismiss)
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    @ViewBuilder
    private var previewBody: some View {
        if let errorMessage {
            ContentUnavailableView(
                "Preview Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
        } else if let content {
            switch content.kind {
            case .pdf:
                PDFPreviewView(data: content.data)
                    .accessibilityLabel("Document preview")
            case .image:
                if let image = NSImage(data: content.data) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    }
                    .accessibilityLabel("Document preview")
                } else {
                    unsupportedView("The image could not be decoded.")
                }
            case .unsupported(let mime):
                unsupportedView("Paperless Sync cannot display \(mime) previews.")
            }
        } else {
            ProgressView("Loading preview…")
        }
    }

    private func unsupportedView(_ message: String) -> some View {
        ContentUnavailableView("Preview Unavailable", systemImage: "doc", description: Text(message))
    }

    private func load() async {
        content = nil
        errorMessage = nil
        do {
            content = try await controller.fetchDocumentPreview(documentID: documentID)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Wraps `PDFView`; the document is built once per data value so zoom and scroll survive redraws.
private struct PDFPreviewView: NSViewRepresentable {
    let data: Data

    final class Coordinator {
        var loadedData: Data?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        guard context.coordinator.loadedData != data else { return }
        context.coordinator.loadedData = data
        view.document = PDFDocument(data: data)
    }
}
