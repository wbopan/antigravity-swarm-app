import SwiftUI
import UIKit

// Native SwiftUI Level 1 Overview shared across Mac/iPad right pane and iPhone drawer.
// Overview order (clean Apple hierarchy, optional sections omitted when empty):
//   1. Attention (swarm only, when non-empty)
//   2. Swarm card (swarm only): the map (the live members in one row, bridges arcing above and
//      below) over the lead's progress (when it keeps one); a member tapped on the map takes the
//      progress's place until it is tapped again or empty map space is.
//   3. Progress (a conversation that is not a swarm's lead, when it keeps one)
//   4. Agents + Archived (swarm only, when non-empty; archived collapsed by default)
//   5. Activity (swarm only): Board, Progress Reel (when frames exist)
//   6. Artifacts (single chat & swarm, when non-empty)
//   7. Webpages (only when openWebTabs is non-empty)
//   8. Remote Desktop (only when active/open desktop sessions exist in scope)

struct PaneOverviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let swarm: SwarmDetail?
    let scopeID: String
    let current: String
    var topPadding: CGFloat = 0
    let onOpenBoard: () -> Void
    let onOpenMember: (Member) -> Void

    @State private var showStopped = false
    /// The steps of a progress opened to their detail (`-openStep <id>` opens one for a screenshot).
    @State private var openSteps: Set<String> = Set(UserDefaults.standard.string(forKey: "openStep").map { [$0] } ?? [])
    @State private var expandAttention = false
    @State private var picking: IconPickerTarget?
    /// The Agents list's order (`AgentOrder`), taken when the Overview appears and again on a new
    /// post, a member coming or going, or one changing state; never while an agent streams.
    @State private var agentRank: [String] = []

    private var openWebTabs: [WebTab] {
        nav.webTabs(in: scopeID)
    }

    private var hasOverviewContent: Bool {
        swarm != nil
            || focusProgress != nil
            || model.summary(focusID) != nil
            || !sessionArtifacts.isEmpty
            || !openWebTabs.isEmpty
    }

    private var artifactOwnerID: String {
        if !current.isEmpty, !model.artifacts(for: current).isEmpty { return current }
        if !model.artifacts(for: scopeID).isEmpty { return scopeID }
        // A worker in the main column with no artifacts of its own shows its swarm's.
        if let id = swarm?.id, !model.artifacts(for: id).isEmpty { return id }
        return current.isEmpty ? scopeID : current
    }

    private var sessionArtifacts: [ArtifactSummary] {
        model.artifacts(for: artifactOwnerID).filter { $0.userFacing ?? true }
    }

    private var attentionItems: [SwarmAttention] {
        swarm?.attention ?? []
    }

    /// The agent this pane is about: the conversation in the main column.
    private var focusID: String { current.isEmpty ? scopeID : current }

    /// The focused agent as a member of its swarm; nil for the lead and for a chat of its own.
    private var focusMember: Member? {
        swarm?.members.first { !$0.isSubagent && $0.conversation == focusID }
    }

    /// The focused agent's own progress (never its parent's: that one shows on the parent's row).
    private var focusProgress: WorkProgress? { model.progress(for: focusID) }

    /// The swarm's lead as a member row, made from its session.
    private var leadMember: Member? {
        guard let swarm, let coord = model.summary(swarm.id) else { return nil }
        return Member(
            name: "coordinator",
            conversation: swarm.id,
            state: model.agentState(swarm.id).map(\.wire.state) ?? "waiting",
            pose: model.agentState(swarm.id)?.wire.pose,
            lastPost: nil,
            activity: coord.title,
            updated: coord.updated,
            shape: model.look(of: swarm.id).shape,
            face: model.look(of: swarm.id).face,
            color: model.look(of: swarm.id).hex
        )
    }

    /// Who the focused agent sits under: the worker that started it, else the lead.
    private var parentAgent: Member? {
        guard let me = focusMember else { return nil }
        if let p = me.parent, let m = swarm?.members.first(where: { !$0.isSubagent && $0.name == p }) { return m }
        return leadMember
    }

    /// The agents the focused one started: the workers under it (live ones) and its running subagents.
    private var startedAgents: [Member] {
        guard let swarm else { return [] }
        let mine = focusMember?.name ?? "coordinator"
        let workers = swarm.members.filter { !$0.isSubagent && model.agentState($0) != .stopped && ($0.parent ?? "coordinator") == mine }
        return workers + (subagentsByParent[mine] ?? [])
    }

    /// A worker is the main chat: the pane then lists no other workers, only the way back to the
    /// coordinator.
    private var mainIsWorker: Bool {
        guard let swarm, current != swarm.id else { return false }
        return swarm.members.contains { $0.conversation == current }
    }

    /// Subagents running under each member, by the parent's name ("coordinator" for the lead).
    private var subagentsByParent: [String: [Member]] {
        Dictionary(grouping: (swarm?.members ?? []).filter(\.isSubagent), by: { $0.parent ?? "coordinator" })
    }

    /// Under Progress: the parent first, then what the focused agent started that no step names.
    /// The parent stays first; then pinned workers in pin order (as in the chat list), then the rest
    /// by `agentRank`, where a member not ranked yet (just started) goes first.
    private var listedAgents: [Member] {
        let named = Set((focusProgress?.groups ?? []).flatMap(\.steps).flatMap { $0.involved ?? [] })
        let started = startedAgents.filter { !$0.isSubagent && !named.contains($0.name) }
        let pins = (swarm.flatMap { model.pinnedWorkers[$0.id] } ?? []).map(\.id)
        let pinned = pins.compactMap { id in started.first { $0.conversation == id } }
        let rank = Dictionary(agentRank.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let rest = started.filter { m in !pinned.contains { $0.id == m.id } }
            .enumerated()
            .sorted { a, b in
                let (ra, rb) = (rank[Self.rankKey(a.element)] ?? -1, rank[Self.rankKey(b.element)] ?? -1)
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
        return (parentAgent.map { [$0] } ?? []) + pinned + rest
    }

    private static func rankKey(_ m: Member) -> String { m.conversation ?? m.name }

    /// What re-sorts the Agents list: a post, a member coming or going, a change of state.
    private var agentRankSignature: String {
        (swarm?.members ?? []).filter { !$0.isSubagent }
            .map { "\(Self.rankKey($0)):\($0.lastPost?.seq ?? 0):\($0.state)" }
            .joined(separator: ",")
    }

    private func rerankAgents() {
        let rows = (swarm?.members ?? []).filter { !$0.isSubagent }.map { (id: Self.rankKey($0), at: $0.updated ?? 0) }
        agentRank = AgentOrder.rank(rows, opens: AgentOrder.recentOpens(), now: Date().timeIntervalSince1970)
    }

    private var stoppedAgents: [Member] {
        guard let swarm, !mainIsWorker else { return [] }
        return swarm.members.filter { !$0.isSubagent && model.agentState($0) == .stopped }
    }

    private var memberLooks: [String: Look] {
        guard let swarm else { return [:] }
        return model.looks(of: swarm)
    }

    var body: some View {
        let _ = Perf.count("body.PaneOverviewView")
        let pages = openWebTabs
        ScrollView {
            if hasOverviewContent {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if !attentionItems.isEmpty {
                        attentionBar(attentionItems)
                    }
                    scanCard
                    if let progress = focusProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            sectionHeader("Progress")
                            OverviewCard { progressBody(progress) }
                        }
                    }
                    if swarm != nil, !listedAgents.isEmpty || !stoppedAgents.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            if !listedAgents.isEmpty {
                                agentsSection
                            }
                            if !stoppedAgents.isEmpty {
                                stoppedAgentsSection
                            }
                        }
                    }
                    if let swarm {
                        activitySection(swarm)
                    }
                    if !sessionArtifacts.isEmpty {
                        artifactsSection(sessionArtifacts)
                    }
                    if !pages.isEmpty {
                        webpagesSection(pages)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, topPadding)
                .padding(.bottom, 34)
            } else {
                ContentUnavailableView("Nothing Open", systemImage: "square.grid.2x2")
                    .frame(maxWidth: .infinity)
                    .padding(.top, topPadding + 56)
                    .padding(.horizontal, 24)
            }
        }
        .background(Color.paper)
#if targetEnvironment(macCatalyst)
        .scrollEdgeEffectHidden(true, for: .top)
#endif
        .iconPicker($picking)
        .onChange(of: swarm?.id) { _, _ in
            showStopped = false
            expandAttention = false
        }
        .onAppear { rerankAgents() }
        .onChange(of: agentRankSignature) { _, _ in rerankAgents() }
        .task(id: "\(scopeID)|\(current)") {
            if !current.isEmpty, model.artifacts(for: current).isEmpty {
                Task { await model.loadArtifacts(current) }
            }
            if scopeID != current, model.artifacts(for: scopeID).isEmpty {
                Task { await model.loadArtifacts(scopeID) }
            }
            guard let swarm else { return }
            if swarm.id != scopeID, model.artifacts(for: swarm.id).isEmpty {
                Task { await model.loadArtifacts(swarm.id) }
            }
            model.prefetchWorkers(for: swarm.id, excluding: current)
            if swarm.board.isEmpty {
                await model.ensureSwarm(swarm.id)
            }
            // Launch argument for screenshots: -icon <member name> opens that member's icon picker.
            if let name = UserDefaults.standard.string(forKey: "icon") {
                for _ in 0..<30 {
                    try? await Task.sleep(for: .seconds(1))
                    if let m = model.swarms[swarm.id]?.members.first(where: { $0.name == name }),
                       let conv = m.conversation {
                        picking = IconPickerTarget(
                            id: conv,
                            name: m.label,
                            look: model.look(of: conv),
                            custom: [m.shape, m.face, m.color].contains { $0 != nil }
                        )
                        break
                    }
                }
            }
        }
    }

    // MARK: 0. Attention

    private func attentionBar(_ items: [SwarmAttention]) -> some View {
        let primary = items[0]
        let isHigh = items.contains { $0.severity == "high" || $0.kind == "error" || $0.kind == "quota" }
        let tint: Color = isHigh ? .red : .orange

        return VStack(spacing: 0) {
            Button {
                guard !nav.isIgnoringDrawerTap else { return }
                if items.count > 1 {
                    withAnimation(Motion.standard) { expandAttention.toggle() }
                } else {
                    openAttention(primary)
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: isHigh ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: ui(15), weight: .semibold))
                        .foregroundStyle(tint)
                    Text(items.count == 1 ? attentionTitle(primary) : "\(items.count) items need attention")
                        .font(.ui(size: 14.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Image(systemName: items.count > 1 ? (expandAttention ? "chevron.down" : "chevron.right") : "chevron.right")
                        .font(.system(size: ui(12), weight: .semibold))
                        .foregroundStyle(Color.ink2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .hitArea(.rect)
            }
            .buttonStyle(OverviewRowButtonStyle())

            if expandAttention, items.count > 1 {
                ForEach(items) { item in
                    Divider().padding(.leading, 38).padding(.trailing, 12)
                    Button {
                        guard !nav.isIgnoringDrawerTap else { return }
                        openAttention(item)
                    } label: {
                        HStack(spacing: 9) {
                            Circle()
                                .fill((item.severity == "high" || item.kind == "error") ? Color.red : Color.orange)
                                .frame(width: 7, height: 7)
                                .padding(.horizontal, 5)
                            Text(attentionTitle(item))
                                .font(.ui(size: 14))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Image(systemName: "chevron.right")
                                .font(.system(size: ui(11.5), weight: .semibold))
                                .foregroundStyle(Color.ink2)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .hitArea(.rect)
                    }
                    .buttonStyle(OverviewRowButtonStyle())
                }
            }
        }
        .background(tint.opacity(0.1), in: .rect(cornerRadius: Corner.card))
        .overlay(
            RoundedRectangle(cornerRadius: Corner.card)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
        )
        .clipShape(.rect(cornerRadius: Corner.card))
    }

    /// The banner line, naming the agent the way every other place does (the runner's own title
    /// carries its id).
    private func attentionTitle(_ item: SwarmAttention) -> String {
        guard let agent = item.agent else { return item.title }
        let name = model.agentLabel(agent, in: swarm)
        switch item.kind {
        case "asking": return "\(name) needs your input"
        case "quota": return "\(name) hit quota limit"
        case "error": return "\(name) hit an error"
        default: return item.title
        }
    }

    /// An agent's question or error opens that agent's conversation; a stalled swarm opens the board
    /// at the monitor's post.
    private func openAttention(_ item: SwarmAttention) {
        if item.kind != "stall", let agent = item.agent, let conv = model.agentConversation(agent, in: swarm) {
            nav.openMember(conv)
            return
        }
        if let seq = item.seq {
            nav.openBoard(seq: seq)
            return
        }
        onOpenBoard()
    }

    // MARK: 1. The agent itself

    private var scanCard: some View {
        let looks = memberLooks
        let me = focusMember
        let summary = model.summary(focusID)
        let look = me.map { looks[$0.name] ?? Looks.member($0) } ?? model.look(of: focusID)
        let name = me?.label ?? (summary?.title).flatMap { $0.isEmpty ? nil : plain($0) } ?? "Agent"
        let agent = { (m: Member) in AgentScanCard.Agent(member: m, look: looks[m.name] ?? Looks.member(m), label: m.label) }
        let parentLook = parentAgent.map { p in p.name == "coordinator" ? (sessionLook(of: p) ?? Looks.member(p)) : (looks[p.name] ?? Looks.member(p)) }
        return OverviewCard {
            AgentScanCard(
                id: focusID,
                name: name,
                look: look,
                state: me.map { model.agentState($0) } ?? model.agentState(focusID) ?? .idle,
                parent: parentAgent.map { AgentScanCard.Agent(member: $0, look: parentLook ?? Looks.member($0),
                                                           label: $0.name == "coordinator" ? model.agentLabel("coordinator", in: swarm) : $0.label) },
                started: startedAgents.map(agent),
                onOpen: onOpenMember
            )
        }
    }

    private func sessionLook(of m: Member) -> Look? {
        m.conversation.map { model.look(of: $0) }
    }

    // MARK: Progress (the same card as in the conversation)

    /// A progress as one list: a line per top-level step with its state, its output's icon and the
    /// marks of the agents on it. A step opens to what is under it: its figure, the steps set
    /// under it, the agents with what each one does, and its output.
    private func progressBody(_ progress: WorkProgress) -> some View {
        let byName = Dictionary((swarm?.members ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let looks = memberLooks
        let groups = progress.groups.filter { !$0.steps.isEmpty }
        return VStack(spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                progressGroup(group, membersByName: byName, looks: looks)
            }
        }
    }

    private func progressGroup(_ group: WorkProgress.Group, membersByName: [String: Member], looks: [String: Look]) -> some View {
        let tally = group.tally
        // The steps set under a top-level one go with it.
        var rows: [(step: WorkProgress.Step, subs: [WorkProgress.Step])] = []
        for step in group.steps {
            if (step.indent ?? 0) > 0, !rows.isEmpty { rows[rows.count - 1].subs.append(step) } else { rows.append((step, [])) }
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(group.title ?? "")
                    .lineLimit(1)
                Spacer(minLength: 8)
                if tally.total > 0 {
                    Text("\(tally.done)/\(tally.total)")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(tally.done)))
                        .animation(Motion.slow, value: tally.done)
                }
            }
            .font(.ui(size: 15))
            .foregroundStyle(Color.ink2)
            .padding(.bottom, 6)

            ForEach(rows, id: \.step.id) { row in
                progressStepRow(row.step, subs: row.subs, membersByName: membersByName, looks: looks)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func progressStepRow(_ step: WorkProgress.Step, subs: [WorkProgress.Step], membersByName: [String: Member], looks: [String: Look]) -> some View {
        let members = (step.involved ?? []).compactMap { membersByName[$0] }
        let path = step.path.flatMap { $0.isEmpty ? nil : $0 }
        let hasDetail = step.indicatorText != nil || step.etaText != nil || !subs.isEmpty || !members.isEmpty || path != nil
        let open = hasDetail && openSteps.contains(step.id)
        let quiet = step.status != "working"
        let title = step.title
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !nav.isIgnoringDrawerTap else { return }
                withAnimation(Motion.quick) {
                    if openSteps.contains(step.id) { openSteps.remove(step.id) } else { openSteps.insert(step.id) }
                }
            } label: {
                // One line always. Where the whole title and the agents' names fit (the Mac and iPad
                // pane), the names show beside it; otherwise only the marks, and the step opens to the names.
                ViewThatFits(in: .horizontal) {
                    stepLine(step, title: title, quiet: quiet, members: members, looks: looks, path: path, hasDetail: hasDetail, open: open, named: true)
                    stepLine(step, title: title, quiet: quiet, members: members, looks: looks, path: path, hasDetail: hasDetail, open: open, named: false)
                }
                .frame(minHeight: 38)
                .hitArea(.rect)
            }
            .buttonStyle(.plain)
            // Not `.disabled`: that would grey a step that has nothing under it.
            .allowsHitTesting(hasDetail)
            .accessibilityValue(open ? "Expanded" : hasDetail ? "Collapsed" : "")

            if open {
                VStack(alignment: .leading, spacing: 0) {
                    if let figure = step.indicatorText { progressFact("Progress", figure) }
                    if let eta = step.etaText { progressFact("Expected", eta) }
                    ForEach(subs) { sub in
                        HStack(spacing: 8) {
                            StepGlyph(step: sub)
                            Text(sub.title)
                                .strikethrough(sub.status == "cancelled")
                                .foregroundStyle(sub.status == "working" ? Color.primary : Color.ink2)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            if let figure = sub.indicatorText {
                                Text(figure).monospacedDigit().foregroundStyle(Color.ink2)
                            }
                        }
                        .frame(minHeight: 32)
                    }
                    ForEach(members) { m in
                        progressMemberRow(m, look: looks[m.name] ?? Looks.member(m))
                    }
                    if let path { progressOutputRow(path) }
                }
                .font(.ui(size: 15))
                .padding(.leading, 28)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
    }

    private func stepLine(_ step: WorkProgress.Step, title: String, quiet: Bool, members: [Member], looks: [String: Look],
                          path: String?, hasDetail: Bool, open: Bool, named: Bool) -> some View {
        HStack(spacing: 10) {
            StepGlyph(step: step, size: 18)
            Text(title)
                .font(.ui(size: 17, weight: quiet ? .regular : .medium))
                .strikethrough(step.status == "cancelled")
                .foregroundStyle(step.status == "cancelled" ? Color(.tertiaryLabel) : quiet ? Color.ink2 : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: named, vertical: false)
            Spacer(minLength: 6)
            if let path {
                if named {
                    HStack(spacing: 5) {
                        progressOutputIcon(path)
                        Text(progressOutputParts(path).name)
                            .font(.ui(size: 13))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 9)
                    .frame(height: 26)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .fixedSize()
                    .allowsHitTesting(false)
                } else {
                    progressOutputIcon(path).allowsHitTesting(false)
                }
            }
            if !members.isEmpty {
                HStack(spacing: named ? 4 : 2) {
                    ForEach(members.prefix(4)) { m in
                        let look = looks[m.name] ?? Looks.member(m)
                        if named {
                            HStack(spacing: 5) {
                                AgentIcon(look: look, size: 18, state: model.agentState(m), spinner: false)
                                Text(m.label)
                                    .font(.ui(size: 13, weight: .medium))
                                    .lineLimit(1)
                            }
                            .padding(.leading, 4)
                            .padding(.trailing, 9)
                            .frame(height: 26)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .fixedSize()
                        } else {
                            AgentIcon(look: look, size: 20, state: model.agentState(m))
                        }
                    }
                }
            }
            if hasDetail {
                Image(systemName: "chevron.right")
                    .font(.system(size: ui(11), weight: .semibold))
                    .foregroundStyle(Color(.tertiaryLabel))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 16, height: 16)
            }
        }
        .frame(minHeight: 38)
        .hitArea(.rect)
    }

    private func progressFact(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(Color.ink2)
            Spacer(minLength: 6)
            Text(value).monospacedDigit().foregroundStyle(Color.primary)
        }
        .frame(minHeight: 32)
    }

    private func progressOutputParts(_ path: String) -> (url: URL?, file: String, name: String) {
        let url = URL(string: path).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        let file = path.replacingOccurrences(of: "file://", with: "")
        let name = url.map { ($0.host ?? "") + ($0.path == "/" ? "" : $0.path) } ?? (file as NSString).lastPathComponent
        return (url, file, name)
    }

    /// A step's output as one small icon: a link's favicon (else a link mark), an image's thumbnail,
    /// any other file's mark.
    private func progressOutputIcon(_ path: String) -> some View {
        let (url, file, _) = progressOutputParts(path)
        let isImage = url == nil && ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains((file as NSString).pathExtension.lowercased())
        return Group {
            if let url, let host = url.host, let icon = URL(string: "https://\(host)/favicon.ico") {
                AsyncImage(url: icon) { phase in
                    if let image = phase.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Image(systemName: "link").font(.system(size: ui(11), weight: .semibold)).foregroundStyle(Color.accentColor)
                    }
                }
            } else if isImage {
                SwarmAsyncImage(path: "/v1/fs" + (file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file), contentMode: .fill)
            } else {
                Image(systemName: url == nil ? "doc.text" : "link")
                    .font(.system(size: ui(11), weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 16, height: 16)
        .clipShape(RoundedRectangle(cornerRadius: Corner.mark, style: .continuous))
    }

    /// The output under an open step: its icon and its name. A file opens beside the conversation,
    /// a link as a web page.
    private func progressOutputRow(_ path: String) -> some View {
        let (url, file, name) = progressOutputParts(path)
        return Button {
            guard !nav.isIgnoringDrawerTap else { return }
            if let url {
                nav.openWeb(url, in: scopeID)
            } else {
                nav.openFile(FileRef(path: file), in: scopeID)
            }
        } label: {
            HStack(spacing: 8) {
                progressOutputIcon(path)
                Text(name)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 32)
            .hitArea(.rect)
        }
        .buttonStyle(.plain)
    }

    /// An agent on an open step: its mark, its name and what it does on one line.
    private func progressMemberRow(_ m: Member, look: Look) -> some View {
        let state = model.agentState(m)
        let gone = state == .stopped
        return Button {
            guard !nav.isIgnoringDrawerTap else { return }
            onOpenMember(m)
        } label: {
            HStack(spacing: 8) {
                AgentIcon(look: look, size: 18, state: state)
                Text(m.label)
                    .fontWeight(.medium)
                    .foregroundStyle(gone ? Color.ink2 : Color.primary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let role = m.subtitle {
                    Text(role)
                        .foregroundStyle(Color.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 32)
            .hitArea(.rect)
        }
        .buttonStyle(.plain)
        .disabled(m.conversation == nil)
    }

    private func statusLine(_ m: Member) -> String? {
        if model.agentState(m).isBusy, let a = m.activity, !a.isEmpty { return a }
        if let post = m.lastPost { return post.text.replacingOccurrences(of: "\n", with: " ") }
        return m.activity
    }

    // MARK: 2. Swarm Activity (Board, Progress Reel)

    private func activitySection(_ swarm: SwarmDetail) -> some View {
        let frames = swarm.frames ?? []
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Activity")
            OverviewCard {
                VStack(spacing: 0) {
                    Button {
                        guard !nav.isIgnoringDrawerTap else { return }
                        onOpenBoard()
                    } label: {
                        HStack(spacing: 11) {
                            tile(symbol: "list.bullet.rectangle")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Board")
                                    .font(.ui(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                if let post = swarm.board.last {
                                    model.agentText(plain(post.title ?? post.text), size: 13.5)
                                        .font(.ui(size: 13.5))
                                        .foregroundStyle(Color.ink2)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            disclosureChevron
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .hitArea(.rect)
                    }
                    .buttonStyle(OverviewRowButtonStyle())
                    if !frames.isEmpty {
                        rowDivider
                        Button {
                            guard !nav.isIgnoringDrawerTap else { return }
                            nav.openReel()
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 11) {
                                    tile(symbol: "photo.stack")
                                    Text("Progress Reel")
                                        .font(.ui(size: 16, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    countBadge(frames.count)
                                    disclosureChevron
                                }
                                HStack(spacing: 6) {
                                    ForEach(Array(frames.suffix(4))) { frame in
                                        SwarmAsyncImage(path: frame.thumbUrl ?? frame.url, contentMode: .fill)
                                            .frame(height: 44)
                                            .frame(maxWidth: .infinity)
                                            .background(Color.paper)
                                            .clipShape(.rect(cornerRadius: Corner.row))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: Corner.row)
                                                    .strokeBorder(Color.line.opacity(0.55), lineWidth: 0.5)
                                            )
                                    }
                                }
                                .padding(.leading, 41)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .hitArea(.rect)
                        }
                        .buttonStyle(OverviewRowButtonStyle())
                    }
                }
            }
        }
    }

    private func countBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.ui(size: 13, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(Color.ink2)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.paper, in: .capsule)
            .overlay(Capsule().strokeBorder(Color.line.opacity(0.6), lineWidth: 0.5))
    }

    // MARK: 3. Artifacts (Single Chat & Swarm)

    private func artifactsSection(_ artifacts: [ArtifactSummary]) -> some View {
        let owner = artifactOwnerID
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Artifacts")
            OverviewCard {
                VStack(spacing: 0) {
                    ForEach(Array(artifacts.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { rowDivider }
                        Button {
                            guard !nav.isIgnoringDrawerTap else { return }
                            nav.openArtifact(item.relPath, in: owner)
                        } label: {
                            HStack(spacing: 11) {
                                tile(symbol: item.symbolName)
                                Text(item.name)
                                    .font(.ui(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                if item.needsReview {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(Color.orange)
                                            .frame(width: 7, height: 7)
                                        Text("Review")
                                            .font(.ui(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.orange)
                                    }
                                }
                                disclosureChevron
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .hitArea(.rect)
                        }
                        .buttonStyle(OverviewRowButtonStyle())
                    }
                }
            }
        }
    }

    // MARK: 6. Webpages (Shown Only When Open)

    private func webpagesSection(_ pages: [WebTab]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeader("Webpages")
                Spacer(minLength: 0)
                Button {
                    guard !nav.isIgnoringDrawerTap else { return }
                    nav.openWeb(nil, in: scopeID)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: ui(14), weight: .semibold))
                        .foregroundStyle(Color.ink2)
                        .frame(width: 26, height: 26)
                        .hitArea(.circle)
                }
                .buttonStyle(.plain)
                .help("New Web Page")
                .accessibilityLabel("New Web Page")
            }
            OverviewCard {
                VStack(spacing: 0) {
                    ForEach(Array(pages.enumerated()), id: \.element.id) { index, tab in
                        if index > 0 { rowDivider }
                        OverviewWebpageRow(tab: tab, scopeID: scopeID)
                    }
                }
            }
        }
    }


    // MARK: 3. Agents

    /// The parent, tagged and with the step it gave this agent, then the agents this one started that
    /// no step of its progress names, each with its subagents hung under it.
    private var agentsSection: some View {
        let rows = listedAgents
        let looks = memberLooks
        let parent = parentAgent
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Agents")
            OverviewCard {
                VStack(spacing: 0) {
                    let kids = subagentsByParent
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, m in
                        if index > 0 { rowDivider }
                        let isParent = m.id == parent?.id
                        let look = m.name == "coordinator" ? (sessionLook(of: m) ?? Looks.member(m)) : (looks[m.name] ?? Looks.member(m))
                        agentRow(m, look: look, stopped: false, parentStep: isParent ? parentStep(m) : nil, isParent: isParent)
                        if !isParent {
                            let mine = kids[m.name] ?? []
                            ForEach(Array(mine.enumerated()), id: \.element.id) { k, sub in
                                subagentRow(sub, look: looks[sub.name] ?? Looks.member(sub), last: k == mine.count - 1, stem: 26)
                            }
                        }
                    }
                }
            }
        }
    }

    /// The step of the parent's progress that names the focused agent.
    private func parentStep(_ parent: Member) -> WorkProgress.Step? {
        guard let conv = parent.conversation, let me = focusMember else { return nil }
        return model.progress(for: conv)?.groups.flatMap(\.steps).first { ($0.involved ?? []).contains(me.name) }
    }

    private func foldHeader(_ title: String, open: Binding<Bool>) -> some View {
        Button {
            guard !nav.isIgnoringDrawerTap else { return }
            withAnimation(Motion.standard) { open.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: ui(11.5), weight: .semibold))
                    .frame(width: 12)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.ui(size: 14, weight: .semibold))
            .foregroundStyle(Color.ink2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .hitArea(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    // MARK: 5. Archived (workers archived by the user or by their lead)

    private var stoppedAgentsSection: some View {
        let rows = stoppedAgents
        let looks = memberLooks
        return VStack(alignment: .leading, spacing: 6) {
            foldHeader("Archived \(rows.count)", open: $showStopped)

            if showStopped {
                OverviewCard {
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, m in
                            if index > 0 { rowDivider }
                            agentRow(m, look: looks[m.name] ?? Looks.member(m), stopped: true)
                        }
                    }
                }
            }
        }
    }

    /// A member: its mark, name and role, then what it is doing. The parent's row carries a Parent tag
    /// and, in place of its own doings, the step of its progress that is this agent's.
    private func agentRow(_ m: Member, look: Look, stopped: Bool, parentStep: WorkProgress.Step? = nil, isParent: Bool = false) -> some View {
        let isCurrent = m.conversation == current
        let role = isParent ? nil : m.subtitle
        let line = isParent ? nil : statusLine(m)
        let label = m.name == "coordinator" ? model.agentLabel("coordinator", in: swarm) : m.label

        return Button {
            guard !nav.isIgnoringDrawerTap else { return }
            onOpenMember(m)
        } label: {
            HStack(alignment: .top, spacing: 11) {
                AgentIcon(look: look, size: 28, state: model.agentState(m))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(label)
                            .font(.ui(size: 16, weight: .semibold))
                            .foregroundStyle(stopped ? Color.ink2 : Color.primary)
                            .lineLimit(1)
                        if isParent {
                            Text("Parent")
                                .font(.ui(size: 12, weight: .semibold))
                                .foregroundStyle(Color.ink2)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 1)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        if !stopped, let swarmID = swarm?.id, let conv = m.conversation,
                           model.isPinnedWorker(conv, in: swarmID) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ui(11), weight: .semibold))
                                .foregroundStyle(Color.ink2)
                                .accessibilityLabel("Pinned")
                        }
                    }
                    if let parentStep {
                        HStack(spacing: 6) {
                            StepGlyph(step: parentStep, size: 14)
                            Text(parentStep.title).lineLimit(1)
                        }
                        .font(.ui(size: 14))
                        .foregroundStyle(Color.ink2)
                    }
                    if let role {
                        Text(role)
                            .font(.ui(size: 14))
                            .foregroundStyle(stopped ? Color.ink2 : Color.primary.opacity(0.8))
                            .lineLimit(1)
                    }
                    if let line, !line.isEmpty {
                        model.agentText(plain(line), size: role == nil ? 14 : 13.5)
                            .font(.ui(size: role == nil ? 14 : 13.5))
                            .foregroundStyle(Color.ink2)
                            .lineLimit(role == nil ? 2 : 1)
                    }
                }
                Spacer(minLength: 6)
                HStack(spacing: 5) {
                    if let u = m.updated, u > 0 {
                        Text(ago(u))
                            .font(.ui(size: 13))
                            .monospacedDigit()
                            .foregroundStyle(Color.ink2)
                    }
                    disclosureChevron
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(isCurrent ? Color.primary.opacity(0.06) : Color.clear)
            .hitArea(.rect)
        }
        .buttonStyle(OverviewRowButtonStyle())
        .disabled(m.conversation == nil)
        .contextMenu {
            if let conv = m.conversation { AgentMenu(id: conv) }
        }
    }

    /// A subagent running under the row above: hung from it on a right-angle line (the map's rail),
    /// its hollow mark, its name, its newest step and how long it has run. No menu of the usual kind and
    /// no chevron: it opens read-only, and is gone once its parent's call returns.
    private func subagentRow(_ m: Member, look: Look, last: Bool, stem: CGFloat) -> some View {
        Button {
            guard !nav.isIgnoringDrawerTap, m.conversation != nil else { return }
            onOpenMember(m)
        } label: {
            HStack(spacing: 9) {
                AgentIcon(look: look, size: 18, state: model.agentState(m), spinner: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(m.label)
                        .font(.ui(size: 14.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if let doing = m.activity, !doing.isEmpty {
                        model.agentText(plain(doing), size: 13)
                            .font(.ui(size: 13))
                            .foregroundStyle(Color.ink2)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let since = m.since, since > 0 {
                    Text(Self.ran(since))
                        .font(.ui(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(Color.ink2)
                }
            }
            .padding(.leading, stem + 20)
            .padding(.trailing, 12)
            .padding(.vertical, 7)
            .background(alignment: .leading) {
                SubagentStem(last: last)
                    .stroke(Color(.separator), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: 14)
                    .padding(.leading, stem)
            }
            .hitArea(.rect)
        }
        .buttonStyle(OverviewRowButtonStyle())
        .contextMenu {
            if let conv = m.conversation { AgentMenu(id: conv) }
        }
    }

    /// How long a subagent has run: "40 s", "3 min", "1 h 5 min".
    private static func ran(_ since: Double) -> String {
        let s = max(0, Int(Date().timeIntervalSince1970 - since))
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }

    // MARK: Shared Card Primitives

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.ui(size: 14, weight: .semibold))
            .foregroundStyle(Color.ink2)
            .padding(.horizontal, 12)
    }

    private func tile(symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: ui(15), weight: .medium))
            .foregroundStyle(Color.ink2)
            .frame(width: 30, height: 30)
            .background(Color.paper, in: .rect(cornerRadius: Corner.tile))
            .overlay(RoundedRectangle(cornerRadius: Corner.tile).strokeBorder(Color.line.opacity(0.65), lineWidth: 0.5))
    }

    private var disclosureChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: ui(12), weight: .semibold))
            .foregroundStyle(Color.ink2)
    }

    private var rowDivider: some View {
        Divider()
            .padding(.leading, 53)
            .padding(.trailing, 12)
    }
}

private struct OverviewWebpageRow: View {
    @Environment(Nav.self) private var nav
    let tab: WebTab
    let scopeID: String
    @State private var hovering = false
    @State private var swipeOffset: CGFloat = 0

    private var isLoading: Bool { tab.isLive && tab.page.isLoading }

    private var showInlineClose: Bool {
#if targetEnvironment(macCatalyst)
        hovering
#else
        true
#endif
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if swipeOffset < -8 {
                Button(role: .destructive) {
                    withAnimation(Motion.standard) {
                        nav.closeTab(.web(tab.id), in: scopeID)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56)
                        .frame(maxHeight: .infinity)
                        .background(Color.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Webpage")
            }

            HStack(spacing: 11) {
                Button {
                    guard !nav.isIgnoringDrawerTap else { return }
                    if swipeOffset < -10 {
                        withAnimation(Motion.standard) { swipeOffset = 0 }
                        return
                    }
                    nav.show(tab.id)
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "globe")
                            .font(.system(size: ui(15), weight: .medium))
                            .foregroundStyle(Color.ink2)
                            .frame(width: 30, height: 30)
                            .background(Color.paper, in: .rect(cornerRadius: Corner.tile))
                            .overlay(RoundedRectangle(cornerRadius: Corner.tile).strokeBorder(Color.line.opacity(0.65), lineWidth: 0.5))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(tab.name)
                                    .font(.ui(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if isLoading {
                                    NativeSpinner(size: 13)
                                }
                            }
                            Text(tab.address.isEmpty ? "New Page" : tab.address)
                                .font(.ui(size: 14))
                                .foregroundStyle(Color.ink2)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .hitArea(.rect)
                }
                .buttonStyle(.plain)

                if showInlineClose {
                    Button {
                        nav.closeTab(.web(tab.id), in: scopeID)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.ink2)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(hovering ? 0.1 : 0.05), in: .circle)
                            .hitArea(.circle)
                    }
                    .buttonStyle(.plain)
                    .help("Close Webpage")
                    .accessibilityLabel("Close Webpage")
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: ui(12), weight: .semibold))
                    .foregroundStyle(Color.ink2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(hovering ? Color.primary.opacity(0.05) : Color.clear)
            .offset(x: swipeOffset)
#if !targetEnvironment(macCatalyst)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16)
                    .onChanged { value in
                        guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                        if value.translation.width < 0 {
                            swipeOffset = max(-68, value.translation.width)
                        } else if swipeOffset < 0 {
                            swipeOffset = min(0, swipeOffset + value.translation.width)
                        }
                    }
                    .onEnded { value in
                        withAnimation(Motion.standard) {
                            if value.translation.width < -96 {
                                nav.closeTab(.web(tab.id), in: scopeID)
                                swipeOffset = 0
                            } else if swipeOffset < -30 {
                                swipeOffset = -56
                            } else {
                                swipeOffset = 0
                            }
                        }
                    }
            )
#endif
        }
        .onHover { hovering = $0 }
        .contextMenu {
            if let url = tab.url {
                Button {
                    if let open = tab.browserURL { UIApplication.shared.open(open) }
                } label: {
                    Label("Open in Browser", systemImage: "arrow.up.right.square")
                }
                Button {
                    UIPasteboard.general.url = url
                } label: {
                    Label("Copy Link", systemImage: "link")
                }
                Divider()
            }
            Button(role: .destructive) {
                nav.closeTab(.web(tab.id), in: scopeID)
            } label: {
                Label("Close", systemImage: "xmark")
            }
        }
    }
}


private struct OverviewCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .background(Color.bubble.opacity(0.75), in: .rect(cornerRadius: Corner.card))
            .overlay(
                RoundedRectangle(cornerRadius: Corner.card)
                    .strokeBorder(Color.line.opacity(0.55), lineWidth: 0.5)
            )
            .clipShape(.rect(cornerRadius: Corner.card))
    }
}

private struct OverviewRowButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed
                    ? Color.primary.opacity(0.08)
                    : (hovering ? Color.primary.opacity(0.045) : Color.clear)
            )
            .onHover { hovering = $0 }
    }
}

/// The mark of a step's state, the same in every state: a 14pt circle in a 16pt box. Not started is
/// a hollow circle, working a ring filled as far as its figure goes or, with no figure, a spinner,
/// done a filled circle with a check, cancelled a circle with a bar. The transcript draws the same.
struct StepGlyph: View {
    let step: WorkProgress.Step
    /// The side of its box; the shapes are drawn for 16 and scaled.
    var size: CGFloat = 16

    var body: some View {
        // A change of state pops the new mark in (a step ticking off, starting, being cancelled).
        mark
            .id(step.status)
            .transition(.scale(scale: 0.4).combined(with: .opacity))
            .scaleEffect(size / 16)
            .frame(width: size, height: size)
            .animation(Motion.pop, value: step.status)
            .accessibilityHidden(true)
    }

    private var mark: some View {
        Group {
            switch step.status {
            case "completed":
                Circle().fill(Color.green).frame(width: 14, height: 14)
                    .overlay {
                        Path { p in
                            p.move(to: CGPoint(x: 3.9, y: 7.2))
                            p.addLine(to: CGPoint(x: 6.0, y: 9.3))
                            p.addLine(to: CGPoint(x: 10.1, y: 4.8))
                        }
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    }
            case "cancelled":
                Circle().stroke(Color(.tertiaryLabel), lineWidth: 1.5).frame(width: 12.5, height: 12.5)
                    .overlay { Capsule().fill(Color(.tertiaryLabel)).frame(width: 6.9, height: 1.5) }
            case "working":
                if let f = step.fraction {
                    ZStack {
                        Circle().stroke(Color.accentColor.opacity(0.2), lineWidth: 2.2)
                        Circle().trim(from: 0, to: max(0.04, CGFloat(f)))
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 11.8, height: 11.8)
                } else {
                    spinner
                }
            default:
                Circle().stroke(Color(.tertiaryLabel), lineWidth: 1.5).frame(width: 12.5, height: 12.5)
            }
        }
        .frame(width: 16, height: 16)
    }

    /// The system spinner's eight spokes, at this mark's size.
    private var spinner: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let turn = Int(context.date.timeIntervalSinceReferenceDate * 10) % 8
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                for k in 0..<8 {
                    let a = Double((k + turn) % 8) * .pi / 4
                    var p = Path()
                    p.move(to: CGPoint(x: c.x + sin(a) * 3.5, y: c.y - cos(a) * 3.5))
                    p.addLine(to: CGPoint(x: c.x + sin(a) * 6.8, y: c.y - cos(a) * 6.8))
                    g.stroke(p, with: .color(Color.secondary.opacity(0.25 + 0.75 * Double(k) / 7)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                }
            }
        }
        .frame(width: 16, height: 16)
    }
}


/// The line a subagent's row hangs from: down from the row above, turning right into the row's middle
/// (7 pt radius, the map's bend), and on down to the next subagent unless this is the last.
struct SubagentStem: Shape {
    let last: Bool

    func path(in r: CGRect) -> Path {
        var p = Path()
        let mid = r.midY, bend: CGFloat = 7
        p.move(to: CGPoint(x: r.minX, y: r.minY - 12))
        p.addLine(to: CGPoint(x: r.minX, y: mid - bend))
        p.addQuadCurve(to: CGPoint(x: r.minX + bend, y: mid), control: CGPoint(x: r.minX, y: mid))
        p.addLine(to: CGPoint(x: r.maxX, y: mid))
        if !last {
            p.move(to: CGPoint(x: r.minX, y: mid - bend))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        }
        return p
    }
}
