import SwiftUI

/// Choosing a conversation's or a member's mark: its color, shape and face. A popover on iPad and
/// the Mac, a sheet on iPhone. Every change is saved at once; Automatic goes back to the app's own
/// choice for all three.
struct IconPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The conversation whose mark this is (a member's own conversation for a member).
    let id: String
    let name: String
    let look: Look
    let custom: Bool
    var showClose = false

    @State private var shape: String?
    @State private var face: String?
    @State private var hex: String?

    private var shown: Look { Look(shape: shape ?? look.shape, face: face ?? look.face, hex: hex ?? look.hex) }
    private var isCustom: Bool { custom || shape != nil || face != nil || hex != nil }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                header
                row("Color") { colors }
                row("Shape") { shapes }
                row("Face") { faces }
            }
            .padding(.bottom, 20)
        }
        .background {
            if !showClose {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .hidden()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCompactAdaptation(.sheet)
    }

    private var header: some View {
        HStack(spacing: 12) {
            AgentIcon(look: shown, size: 40)
            Text(name).font(.ui(size: 17, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 8)
            if isCustom {
                Button("Automatic") {
                    shape = nil
                    face = nil
                    hex = nil
                    save(["shape": NSNull(), "face": NSNull(), "color": NSNull()])
                    dismiss()
                }
                .font(.ui(size: 15, weight: .semibold))
            }
            if showClose {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.ink2)
                        .frame(width: 30, height: 30)
                        .background(Color.bubble, in: .circle)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.ui(size: 13, weight: .semibold)).foregroundStyle(Color.ink2)
                .padding(.horizontal, 20)
            content().padding(.horizontal, 14)
        }
        .padding(.top, 10)
    }

    private var colors: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 6) {
            ForEach(IconPalette.colors, id: \.hex) { c in
                Button {
                    hex = c.hex
                    save(["color": c.hex])
                } label: {
                    Circle().fill(Color(hex: c.hex)).frame(width: 26, height: 26)
                        .overlay(Circle().strokeBorder(Color.primary, lineWidth: 2).padding(-4)
                            .opacity(shown.hex == c.hex ? 1 : 0))
                        .frame(width: 36, height: 36)
                        .hitArea(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.name)
                .accessibilityAddTraits(shown.hex == c.hex ? .isSelected : [])
            }
        }
    }

    private var shapes: some View {
        choices(Bloub.shapes, selected: shown.shape) { n in
            AgentIcon(look: Look(shape: n, face: shown.face, hex: shown.hex), size: 34)
        } pick: { n in
            shape = n
            save(["shape": n])
        }
    }

    private var faces: some View {
        choices(Bloub.faces, selected: shown.face) { n in
            AgentIcon(look: Look(shape: shown.shape, face: n, hex: shown.hex), size: 34)
        } pick: { n in
            face = n
            save(["face": n])
        }
    }

    private func choices<Mark: View>(_ names: [String], selected: String, @ViewBuilder mark: @escaping (String) -> Mark,
                                     pick: @escaping (String) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 50), spacing: 2)], alignment: .leading, spacing: 2) {
            ForEach(names, id: \.self) { n in
                Button { pick(n) } label: {
                    mark(n)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(n == selected ? Color(.tertiarySystemFill) : .clear, in: .rect(cornerRadius: Corner.tile))
                        .hitArea(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(n)
                .accessibilityAddTraits(n == selected ? .isSelected : [])
            }
        }
    }

    private func save(_ change: [String: Any]) {
        Task { await model.organize(id, change) }
    }
}

/// Which conversation's mark is being picked.
struct IconPickerTarget: Equatable, Identifiable {
    let id: String
    let name: String
    let look: Look
    /// Any part of the mark was picked by hand.
    let custom: Bool
}

extension View {
    /// The picker as a sheet, for lists: a row can move to another section or place while its picker
    /// is open (a member starts working, a chat gets a message), which would close a popover on it.
    func iconPicker(_ target: Binding<IconPickerTarget?>) -> some View {
        modifier(IconPickerPresenter(target: target, popoverFor: nil))
    }

    /// The picker as a popover on a view that stays put (a pane's header), when `target` names it.
    func iconPicker(_ target: Binding<IconPickerTarget?>, for id: String) -> some View {
        modifier(IconPickerPresenter(target: target, popoverFor: id))
    }
}

/// Presents the picker and hands it the app model and navigation explicitly: on the Mac a popover's content does
/// not always inherit the presenter's environment, and a missing one there crashes the app.
private struct IconPickerPresenter: ViewModifier {
    @Environment(AppModel.self) private var model: AppModel?
    @Environment(Nav.self) private var nav: Nav?
    @Binding var target: IconPickerTarget?
    let popoverFor: String?

    func body(content: Content) -> some View {
        if let id = popoverFor {
            content.popover(isPresented: Binding(get: { target?.id == id }, set: { if !$0 { target = nil } }),
                            arrowEdge: .top) {
                if let t = target {
                    // A popover takes its size from a fixed frame; on iPhone it becomes a sheet and fills it.
                    IconPicker(id: t.id, name: t.name, look: t.look, custom: t.custom)
                        .frame(width: UIDevice.current.userInterfaceIdiom == .phone ? nil : 380,
                               height: UIDevice.current.userInterfaceIdiom == .phone ? nil : 520)
                        .environment(model)
                        .environment(nav)
                }
            }
        } else {
            content.sheet(item: $target) { t in
                IconPicker(id: t.id, name: t.name, look: t.look, custom: t.custom, showClose: true)
                    .frame(idealWidth: 420, idealHeight: 600)
                    .presentationSizing(.fitted)
                    .environment(model)
                    .environment(nav)
            }
        }
    }
}
