import CompanionAPI
import PhotosUI
import SwiftUI
import UIKit

/// A picture prepared for sending: a downscaled JPEG within the iCloud record budget, and its
/// thumbnail. The Mac stores it and hands its path on, so every provider can open it (ADR 0025).
struct ComposerPicture: Equatable {
    let jpeg: Data
    let thumbnail: UIImage?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.jpeg == rhs.jpeg
    }
}

/// What a composer's picture slot shows. Nothing leaves the phone before "Senden".
enum ComposerPictureState: Equatable {
    case none
    case preparing
    case ready(ComposerPicture)
    case failed(String)

    var jpeg: Data? {
        if case let .ready(picture) = self {
            picture.jpeg
        } else {
            nil
        }
    }

    /// Prepares a picture off the main thread; a missing or oversized one ends as `.failed`.
    static func prepared(_ load: @escaping @Sendable () async throws -> Data?) async -> Self {
        guard let original = try? await load() else { return .failed(String(localized: "Kein Bild gefunden")) }
        guard let jpeg = await Task.detached(operation: { ChatImage.jpeg(from: original) }).value else {
            return .failed(String(localized: "Das Bild ließ sich nicht verkleinern"))
        }
        return .ready(ComposerPicture(jpeg: jpeg, thumbnail: ChatImage.thumbnail(jpeg, maxSide: 168)))
    }
}

/// Fotos, camera or clipboard for one composer's picture slot.
struct ComposerPictureMenu: View {
    @Binding var state: ComposerPictureState
    var foreground = Theme.paper
    @State private var photoItem: PhotosPickerItem?
    @State private var showsPhotos = false
    @State private var showsCamera = false

    var body: some View {
        Menu {
            Button("Foto oder Screenshot wählen", systemImage: "photo.on.rectangle") { showsPhotos = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Foto aufnehmen", systemImage: "camera") { showsCamera = true }
            }
            Button("Bild aus der Zwischenablage", systemImage: "doc.on.clipboard") {
                // Read off the main thread on purpose: the read waits for the system's paste
                // permission prompt, and on the main thread the whole app froze meanwhile.
                load { UIPasteboard.general.image?.jpegData(compressionQuality: 0.95) }
            }
        } label: {
            Image(systemName: "plus").font(.headline).fixedSymbol().foregroundStyle(foreground)
                .frame(width: 44, height: 44)
                .background(Circle().fill(foreground.opacity(0.14)))
        }
        .accessibilityLabel("Bild anhängen")
        .disabled(state == .preparing)
        .photosPicker(isPresented: $showsPhotos, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            load { try await item.loadTransferable(type: Data.self) }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraCapture { photo in
                let data = photo.jpegData(compressionQuality: 0.95)
                load { data }
            }
            .ignoresSafeArea()
        }
    }

    private func load(_ source: @escaping @Sendable () async throws -> Data?) {
        state = .preparing
        Task { state = await ComposerPictureState.prepared(source) }
    }
}

/// The chosen picture above the field, with remove; or why none could be attached.
struct ComposerPicturePreview: View {
    @Binding var state: ComposerPictureState
    /// What the receiver does with it, when that is worth saying.
    var note: LocalizedStringKey?

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .preparing:
            Label("Bild wird vorbereitet …", systemImage: "photo").font(.footnote).foregroundStyle(.secondary)
        case let .ready(picture):
            HStack(spacing: 10) {
                if let thumbnail = picture.thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bild wird mitgesendet").font(.footnote).foregroundStyle(.secondary)
                    if let note {
                        Text(note).font(.caption2).foregroundStyle(Theme.paper)
                    }
                }
                Spacer()
                Button("Bild entfernen", systemImage: "xmark.circle.fill") { state = .none }
                    .labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary)
            }
        case let .failed(problem):
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(Theme.paper)
        }
    }
}

/// The system camera; hands over the photo and closes.
struct CameraCapture: UIViewControllerRepresentable {
    let capture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(capture: capture) { dismiss() }
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let capture: (UIImage) -> Void
        let close: () -> Void

        init(capture: @escaping (UIImage) -> Void, close: @escaping () -> Void) {
            self.capture = capture
            self.close = close
        }

        func imagePickerController(
            _: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any],
        ) {
            if let photo = info[.originalImage] as? UIImage {
                capture(photo)
            }
            close()
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) {
            close()
        }
    }
}
