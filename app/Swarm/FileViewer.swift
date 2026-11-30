import SwiftUI
import UIKit

// A text file on the runner's Mac, opened from a `file:///…#L14-L18` link in an answer: the right
// pane on iPad and Mac, a full-screen cover on iPhone. The text comes from the runner's `/v1/file`;
// the linked lines are tinted and scrolled into view.

struct FileRef: Hashable, Codable {
    var path: String
    var lineStart: Int?
    var lineEnd: Int?

    var name: String { (path as NSString).lastPathComponent }

    /// An HTML file opens as a web page (through the runner's `/v1/fs`), not as text.
    var isPage: Bool {
        lines == nil && path.hasPrefix("/") && ["html", "htm"].contains((path as NSString).pathExtension.lowercased())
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
                    ProgressView()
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
                }
            }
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
        if !force, loadedPath == ref.path, !lines.isEmpty { return }
        if loading { return }
        loading = true
        defer { loading = false }
        error = nil
        do {
            let file = try await model.api.localFile(ref.path)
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
                Image(systemName: "doc.text")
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
