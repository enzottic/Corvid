import CorvidClient
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// An image picked in the composer, already shrunk and re-encoded for sending.
struct ComposerImage: Identifiable, Equatable {
    let id = UUID()
    let upload: ImageUpload
    let preview: CGImage

    static func == (lhs: ComposerImage, rhs: ComposerImage) -> Bool { lhs.id == rhs.id }
}

enum ImagePrep {
    /// Long edge in pixels. Vision models downscale anything bigger, so sending more only costs time.
    static let maxPixelSize = 1600

    /// Decodes any image the system can read (HEIC, PNG, …), shrinks it and re-encodes it as JPEG.
    static func prepare(_ data: Data) -> ComposerImage? {
        guard let image = decode(data), let jpeg = encodeJPEG(image) else { return nil }
        return ComposerImage(upload: ImageUpload(mediaType: "image/jpeg", data: jpeg), preview: image)
    }

    /// Decodes an image, upright and no bigger than `maxPixelSize` on its long edge.
    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// Small removable thumbnails of the images waiting to be sent, shown above the text field.
struct ComposerImageStrip: View {
    let images: [ComposerImage]
    let remove: (ComposerImage) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(images) { image in
                    Image(decorative: image.preview, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(.rect(cornerRadius: 12))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                remove(image)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 20, height: 20)
                                    .background(.black.opacity(0.6), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove image")
                            .padding(4)
                        }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
        }
        .scrollIndicators(.hidden)
    }
}

/// The images attached to a sent message, right-aligned above its bubble.
struct MessageImages: View {
    let refs: [String]
    var cached: (String) -> CGImage? = { _ in nil }
    let load: (String) async -> CGImage?

    var body: some View {
        let size: CGFloat = refs.count == 1 ? 200 : 120
        HStack(spacing: 6) {
            ForEach(refs, id: \.self) { ref in
                MessageImage(ref: ref, size: size, cached: cached, load: load)
            }
        }
    }
}

private struct MessageImage: View {
    let ref: String
    let size: CGFloat
    let load: (String) async -> CGImage?
    @State private var image: CGImage?

    /// Starts with the image when it's already in memory, so a just-sent photo is drawn on the
    /// row's first frame and slides in with its bubble instead of popping in afterwards.
    init(ref: String, size: CGFloat, cached: (String) -> CGImage?, load: @escaping (String) async -> CGImage?) {
        self.ref = ref
        self.size = size
        self.load = load
        _image = State(initialValue: cached(ref))
    }

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(.fill.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 16))
        .task(id: ref) {
            if image == nil { image = await load(ref) }
        }
    }
}
