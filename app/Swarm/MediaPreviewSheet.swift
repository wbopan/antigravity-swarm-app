import SwiftUI
import UIKit

/// Native full-screen / sheet image viewer opened when tapping any image in the WebView transcript or composer.
struct MediaPreviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let urls: [String]
    @State private var index: Int
    @State private var images: [Int: UIImage] = [:]
    @State private var failed = Set<Int>()
    @State private var copied = false

    init(urls: [String], initialIndex: Int = 0) {
        self.urls = urls
        let clamped = urls.isEmpty ? 0 : min(max(0, initialIndex), urls.count - 1)
        _index = State(initialValue: clamped)
    }

    private var currentImage: UIImage? { images[index] }

    private var currentTitle: String {
        guard urls.indices.contains(index) else { return "Image" }
        let raw = urls[index]
        if raw.hasPrefix("data:") { return urls.count > 1 ? "\(index + 1) / \(urls.count)" : "Image" }
        let clean = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
        let name = (clean as NSString).lastPathComponent
        if urls.count > 1 { return "\(index + 1) / \(urls.count)" }
        return name.isEmpty ? "Image" : name
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.paper.ignoresSafeArea()
                if urls.isEmpty {
                    ContentUnavailableView("Couldn't load image", image: Sym.asset("image"))
                } else {
                    TabView(selection: $index) {
                        ForEach(Array(urls.enumerated()), id: \.offset) { i, url in
                            ZStack {
                                if let img = images[i] {
                                    ZoomableImageView(image: img)
                                } else if failed.contains(i) {
                                    ContentUnavailableView("Couldn't load image", image: Sym.asset("image"))
                                } else {
                                    ProgressView()
                                }
                            }
                            .tag(i)
                            .task(id: url) { await load(index: i, url: url) }
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: urls.count > 1 ? .automatic : .never))
                }

#if targetEnvironment(macCatalyst)
                if urls.count > 1 {
                    HStack {
                        if index > 0 {
                            navArrow("arrow_back") { withAnimation { index -= 1 } }
                                .accessibilityLabel("Previous image")
                        }
                        Spacer()
                        if index + 1 < urls.count {
                            navArrow("chevron_right") { withAnimation { index += 1 } }
                                .accessibilityLabel("Next image")
                        }
                    }
                    .padding(.horizontal, 16)
                }
#endif
            }
            .navigationTitle(currentTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let img = currentImage {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack(spacing: 12) {
                            Button { copy(img) } label: {
                                RoundIcon(symbol: copied ? "check" : "content_copy")
                            }
                            .keyboardShortcut("c", modifiers: .command)
                            .accessibilityLabel("Copy image")

                            ShareLink(item: Image(uiImage: img), preview: SharePreview(currentTitle, image: Image(uiImage: img))) {
                                RoundIcon(symbol: "open_in_new")
                            }
                            .accessibilityLabel("Share image")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .background {
                Group {
                    Button("Previous") { if index > 0 { index -= 1 } }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button("Next") { if index + 1 < urls.count { index += 1 } }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
                .hidden()
            }
        }
    }

#if targetEnvironment(macCatalyst)
    private func navArrow(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Sym(symbol, size: 18)
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .glassEffect(.regular, in: .circle)
        }
        .buttonStyle(.plain)
    }
#endif

    private func copy(_ image: UIImage) {
        UIPasteboard.general.image = image
        copied = true
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            copied = false
        }
    }

    private func load(index i: Int, url: String) async {
        guard images[i] == nil else { return }
        guard let data = await ChatMediaCache.shared.loadImageData(for: url, api: model.api) else {
            failed.insert(i)
            return
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            UIImage(data: data)?.preparingForDisplay()
        }.value
        if let decoded {
            images[i] = decoded
        } else {
            failed.insert(i)
        }
    }
}

/// `UIScrollView`-backed zoomable image with pinch-to-zoom and double-tap zoom.
private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        context.coordinator.imageView = imageView

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(tap)

        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1, animated: false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func doubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scroll = recognizer.view as? UIScrollView else { return }
            if scroll.zoomScale > 1.05 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let targetScale: CGFloat = 2.5
                let w = scroll.bounds.width / targetScale
                let h = scroll.bounds.height / targetScale
                let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
                scroll.zoom(to: rect, animated: true)
            }
        }
    }
}
