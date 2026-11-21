import SwiftUI

/// A swarm's members grouped by what they are doing, and its board.
struct MembersView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarmID: String
    let current: String
    /// In the pane beside the conversation rather than in a sheet: the tab lives on `Nav`.
    var embedded = false
    let open: (Member) -> Void
    @State private var ownTab = 0
    @State private var boardSeen = false

    private var tab: Int {
        get { embedded ? (nav.pane == .board ? 1 : 0) : ownTab }
        nonmutating set {
            if embedded { nav.pane = newValue == 1 ? .board : .members } else { ownTab = newValue }
        }
    }

    private var swarm: SwarmDetail? { model.swarms[swarmID] }

#if targetEnvironment(macCatalyst)
    /// Room for the sheet's close button on the Mac.
    private static let closeRoom: CGFloat = 60
#else
    private static let closeRoom: CGFloat = 20
#endif

    static let groups: [(title: String, states: Set<String>)] = [
        ("Needs you", ["asking"]),
        ("Working", ["working"]),
        ("Idle", ["waiting"]),
        ("Stopped", ["stopped", "killed"]),
    ]

    var body: some View {
        // Both lists stay built once seen, so switching tabs only shows the other one instead of
        // laying out every board post again.
        ZStack {
            members.layer(visible: tab == 0)
            if boardSeen || tab == 1 { board.layer(visible: tab == 1) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.paper)
        .task(id: swarmID) {
            model.prefetchWorkers(for: swarmID, excluding: current)
            if swarm?.board.isEmpty ?? true { await model.ensureSwarm(swarmID) }
        }
        .onChange(of: tab) { _, next in
            if next == 1 { boardSeen = true }
            if next == 1, swarm?.board.isEmpty ?? true {
                Task { await model.ensureSwarm(swarmID) }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("View", selection: Binding(get: { tab }, set: { tab = $0 })) {
                Text("Agents").tag(0)
                Text("Board \(swarm?.board.count ?? 0)").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.leading, embedded ? 12 : 20)
            .padding(.trailing, embedded ? 12 : Self.closeRoom)
            .padding(.top, embedded ? 10 : 22)
            .padding(.bottom, 8)
            .background(Color.paper)
        }
    }

    private var members: some View {
        let all = swarm?.members ?? []
        return List {
            if let coord = model.summary(swarmID), current != swarmID {
                Section {
                    Button { open(Member(name: coord.title, conversation: swarmID, state: coord.working ? "working" : "waiting")) } label: {
                        MemberRow(member: Member(name: "coordinator", conversation: swarmID, state: coord.working ? "working" : "waiting",
                                                 lastPost: nil, activity: coord.title, updated: coord.updated))
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.paper)
                    .listRowSeparator(.hidden)
                }
            }
            ForEach(Self.groups, id: \.title) { group in
                let rows = all.filter { group.states.contains($0.state) }
                if !rows.isEmpty {
                    Section {
                        ForEach(rows) { m in
                            Button { open(m) } label: { MemberRow(member: m) }
                                .buttonStyle(.plain)
                                .listRowBackground(m.conversation == current ? Color.bubble : Color.paper)
                                .listRowSeparator(.hidden)
                        }
                    } header: {
                        Text("\(group.title) \(rows.count)").font(.ui(size: 14)).foregroundStyle(Color.ink2).textCase(nil)
                    }
                }
            }
        }
    }

    private var board: some View {
        let posts = (swarm?.board ?? []).reversed()
        return List(Array(posts)) { post in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("#\(post.seq)").font(.ui(size: 13, design: .monospaced)).foregroundStyle(Color.ink2)
                    Text(post.agent).font(.ui(size: 15, weight: .semibold))
                    Spacer()
                    if let time = post.time {
                        Text(String(time.dropFirst(11).prefix(5))).font(.ui(size: 13)).foregroundStyle(Color.ink2)
                    }
                }
                MarkdownText(text: post.text, size: 15)
            }
            .padding(.vertical, 6)
            .listRowBackground(Color.paper)
        }
    }
}

private extension View {
    func layer(visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

struct MemberRow: View {
    let member: Member

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StateGlyph(member: member.state, name: member.name).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(member.name).font(.ui(size: 17, weight: .semibold))
                    .foregroundStyle(["stopped", "killed"].contains(member.state) ? Color.ink2 : Color.primary)
                if let line {
                    Text(plain(line)).font(.ui(size: 14)).foregroundStyle(Color.ink2).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let u = member.updated, u > 0 {
                Text(ago(u)).font(.ui(size: 14)).foregroundStyle(Color.ink2).padding(.top, 2)
            }
        }
        .padding(.vertical, 8)
        .contentShape(.rect)
    }

    private var line: String? {
        if member.state == "working", let a = member.activity { return a }
        if let post = member.lastPost { return "#\(post.seq) " + post.text.replacingOccurrences(of: "\n", with: " ") }
        return member.activity
    }
}
