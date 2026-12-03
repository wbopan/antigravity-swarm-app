import SwiftUI
import UIKit

// A file on the work Mac, opened from a `file:///…#L14-L18` link in an answer: the right pane on
// iPad and Mac, a page in the drawer on iPhone. Text comes from the runner's `/v1/file` with the
// linked lines tinted and scrolled into view; an image comes as is from `/v1/fs` and zooms; any
// other binary file gets its name, size and a Share button.

struct FileRef: Hashable, Codable {
    var path: String
    var lineStart: Int?
    var lineEnd: Int?

    var name: String { (path as NSString).lastPathComponent }

    private var ext: String { (path as NSString).pathExtension.lowercased() }

    /// HTML, PDF and SVG open as a web page (through the runner's `/v1/fs`), not as text.
    var isPage: Bool {
        lines == nil && path.hasPrefix("/") && ["html", "htm", "pdf", "svg"].contains(ext)
    }

    /// A picture UIImage decodes, shown fitted to the pane.
    var isImage: Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"].contains(ext)
    }

    /// The runner path serving the file's bytes as they are.
    var rawPath: String {
        "/v1/fs" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }

    /// The linked lines as a range, start and end in order; nil when the link names none.
    var lines: ClosedRange<Int>? {
        guard let s = lineStart, s > 0 else { return nil }
        let e = max(s, lineEnd ?? s)
        return s...e
    }

    var lineLabel: String? {
        guard let lines else { return nil }
        return lines.count == 1 ? "L\(lines.lowerBound)" : "L\(lines.lowerBound)-\(lines.upperBound)"
    }

    /// `path:14-18`, the form editors and agents understand.
    var reference: String {
        guard let lines else { return path }
        return lines.count == 1 ? "\(path):\(lines.lowerBound)" : "\(path):\(lines.lowerBound)-\(lines.upperBound)"
    }
}

struct LocalFile: Decodable, Sendable {
    let path: String
    let name: String
    let size: Int
    let truncated: Bool
    let text: String
    var binary: Bool? = nil
}

struct FileViewerView: View {
    @Environment(AppModel.self) private var model
    let ref: FileRef
    var topPadding: CGFloat = 0
    var reloadTrigger: Int = 0

    @State private var lines: [AttributedString] = []
    @State private var loadedPath: String?
    @State private var truncated = false
    @State private var error: String?
    @State private var loading = false

    private static let font = Font.system(size: 12.5, design: .monospaced)

    var body: some View {
        if ref.isImage {
            FileImageView(ref: ref, topPadding: topPadding, reloadTrigger: reloadTrigger)
        } else if let binarySize {
            FileBinaryView(ref: ref, size: binarySize, topPadding: topPadding)
        } else {
            textBody
        }
    }

    @State private var binarySize: Int?

    private var textBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let error, lines.isEmpty {
                    VStack(spacing: 10) {
                        Text("Couldn't open file")
                            .font(.headline)
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(Color.ink2)
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await load(force: true) } }
                            .buttonStyle(.bordered)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity)
                    .padding(.top, topPadding + 60)
                } else if lines.isEmpty {
                    WaitSpinner()
                        .frame(maxWidth: .infinity)
                        .padding(.top, topPadding + 80)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text(ref.path)
                            .font(.caption)
                            .foregroundStyle(Color.ink2)
                            .textSelection(.enabled)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
                        ForEach(lines.indices, id: \.self) { i in
                            row(i)
                        }
                        if truncated {
                            Text("Only the first 2 MB are shown.")
                                .font(.caption)
                                .foregroundStyle(Color.ink2)
                                .padding(16)
                        }
                    }
                    .padding(.top, topPadding + 8)
                    .padding(.bottom, 40)
                    .transition(.arrive)
                }
            }
            .animation(Motion.arrive, value: lines.isEmpty)
            .background(Color.paper)
            .onChange(of: lines.count) { _, count in
                guard count > 0, let target = ref.lines?.lowerBound else { return }
                let anchor = max(1, min(count, target - 3))
                DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
            }
            .onChange(of: ref.lines) { _, range in
                guard let range, !lines.isEmpty else { return }
                withAnimation(.snappy) { proxy.scrollTo(max(1, range.lowerBound - 3), anchor: .top) }
            }
        }
        .task(id: ref.path) { await load(force: false) }
        .onChange(of: reloadTrigger) { _, _ in Task { await load(force: true) } }
    }

    private func row(_ i: Int) -> some View {
        let number = i + 1
        let marked = ref.lines?.contains(number) == true
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(Self.font)
                .monospacedDigit()
                .foregroundStyle(marked ? Color.accentColor : Color.ink2.opacity(0.7))
                .frame(minWidth: gutterWidth, alignment: .trailing)
            Text(lines[i])
                .font(Self.font)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 1)
        .background(marked ? Color.accentColor.opacity(0.14) : Color.clear)
        .overlay(alignment: .leading) {
            if marked {
                Rectangle().fill(Color.accentColor).frame(width: 3)
            }
        }
        .id(number)
    }

    private var gutterWidth: CGFloat {
        CGFloat(String(lines.count).count) * 8 + 4
    }

    private func load(force: Bool) async {
        if !force, loadedPath == ref.path, !lines.isEmpty || binarySize != nil { return }
        if loading { return }
        loading = true
        defer { loading = false }
        error = nil
        do {
            let file = try await model.api.localFile(ref.path)
            if file.binary == true {
                binarySize = file.size
                loadedPath = ref.path
                return
            }
            binarySize = nil
            let lang = Self.language(for: file.name)
            var split = file.text.components(separatedBy: "\n")
            if split.count > 1, split.last == "" { split.removeLast() }
            lines = split.map { Syntax.highlight($0, lang: lang) }
            truncated = file.truncated
            loadedPath = ref.path
        } catch {
            self.error = error.localizedDescription
            lines = []
        }
    }

    /// The language `Syntax` colors by, from the extension; prose files stay plain.
    static func language(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "md", "markdown", "txt", "rst", "log", "": return "text"
        case "py": return "python"
        case "sh", "bash", "zsh": return "bash"
        default: return ext
        }
    }
}

/// An image file, fitted to the pane on the paper background; pinch, double-tap or trackpad to zoom.
private struct FileImageView: View {
    @Environment(AppModel.self) private var model
    let ref: FileRef
    var topPadding: CGFloat
    var reloadTrigger: Int

    @State private var image: UIImage?
    @State private var error: String?

    var body: some View {
        ZStack {
            Color.paper
            if let image {
                ZoomableImageView(image: image)
                    .padding(.top, topPadding)
                    .transition(.arrive)
            } else if let error {
                VStack(spacing: 10) {
                    Text("Couldn't open image")
                        .font(.headline)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(Color.ink2)
                        .multilineTextAlignment(.center)
                    Button("Retry") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .padding(32)
            } else {
                WaitSpinner()
            }
        }
        .animation(Motion.arrive, value: image == nil)
        .task(id: ref.path) { image = nil; await load() }
        .onChange(of: reloadTrigger) { _, _ in Task { await load() } }
    }

    private func load() async {
        error = nil
        do {
            let data = try await model.api.data(ref.rawPath, timeout: 120)
            let decoded = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)?.preparingForDisplay()
            }.value
            guard let decoded else { throw CocoaError(.fileReadCorruptFile) }
            image = decoded
        } catch {
            if image == nil { self.error = error.localizedDescription }
        }
    }
}

/// A binary file the app can't show: its name and size, and the file itself to share or open
/// in another app once it has been fetched.
private struct FileBinaryView: View {
    @Environment(AppModel.self) private var model
    let ref: FileRef
    let size: Int
    var topPadding: CGFloat

    @State private var local: URL?
    @State private var error: String?

    private static let shareMax = 200 * 1024 * 1024

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Color.ink2)
            Text(ref.name)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("No preview")
                .font(.subheadline)
                .foregroundStyle(Color.ink2)
            Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                .font(.subheadline)
                .foregroundStyle(Color.ink2)
                .multilineTextAlignment(.center)
            if let local {
                ShareLink(item: local) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            } else if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Color.ink2)
            } else if size <= Self.shareMax {
                WaitSpinner()
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, topPadding)
        .background(Color.paper)
        .task(id: ref.path) { await fetch() }
    }

    private func fetch() async {
        guard size <= Self.shareMax else { return }
        do {
            let data = try await model.api.data(ref.rawPath, timeout: 300)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("files", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(ref.name)
            try data.write(to: url)
            local = url
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The title capsule above a file: its name and the linked lines; the menu copies the path.
struct FileCapsule: View {
    let ref: FileRef
    var height: CGFloat = PaneSafariBar.circleSize
    var fontSize: CGFloat = 13
    var onReload: () -> Void = {}

    var body: some View {
        Menu {
            Button {
                UIPasteboard.general.string = ref.reference
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
            Button(action: onReload) {
                Label("Reload", systemImage: "arrow.clockwise")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: ref.isImage ? "photo" : "doc.text")
                    .font(.system(size: fontSize - 0.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(ref.name)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let label = ref.lineLabel {
                    Text(label)
                        .font(.system(size: fontSize - 2, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: .capsule)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: height)
            .glassControl(.capsule)
        }
        .modifier(QuietMenu())
        .menuOrder(.fixed)
        .accessibilityLabel(ref.name)
    }
}

/// iPhone: the file as a page in the right drawer, with the same top bar as an artifact.
struct PhoneFilePage: View {
    @Environment(Nav.self) private var nav
    let ref: FileRef
    let scopeID: String?

    @State private var reloadTrigger = 0

    var body: some View {
        ZStack(alignment: .top) {
            FileViewerView(ref: ref, topPadding: PaneSafariBar.barHeight + 4, reloadTrigger: reloadTrigger)
                .ignoresSafeArea(.container, edges: .bottom)

            HStack(spacing: 8) {
                Button {
                    nav.phoneBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: PaneSafariBar.iconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
                        .glassControl(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")

                Spacer(minLength: 0)

                FileCapsule(ref: ref, height: PaneSafariBar.circleSize, fontSize: 15,
                            onReload: { reloadTrigger += 1 })

                Spacer(minLength: 0)

                Color.clear.frame(width: PaneSafariBar.circleSize, height: PaneSafariBar.circleSize)
            }
            .padding(.horizontal, MembersView.topBarHorizontalPad)
            .padding(.top, MembersView.topBarTopPad)
            .padding(.bottom, MembersView.topBarBottomPad)
        }
        .background(Color.paper)
    }
}
