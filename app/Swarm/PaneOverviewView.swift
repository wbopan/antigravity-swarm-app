import SwiftUI
import UIKit

// Native SwiftUI Level 1 Overview shared across Mac/iPad right pane and iPhone drawer.
// Overview order (clean Apple hierarchy, optional sections omitted when empty):
//   1. Attention (swarm only, when non-empty)
//   2. Swarm card (swarm only): the map, with the Board behind its corner button; a member tapped on
//      the map shows under it until it is tapped again or empty map space is.
//   3. Agents + Stopped Agents (swarm only, when non-empty; stopped collapsed by default)
//   4. Activity: Progress Reel (when frames exist)
//   5. Artifacts (single chat & swarm, when non-empty)
//   6. Webpages (only when openWebTabs is non-empty)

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
    /// The member picked on the map (its board name), shown under the map.
    @State private var mapSelection: String?
    @State private var expandAttention = false
    @State private var picking: IconPickerTarget?

    private var openWebTabs: [WebTab] {
        nav.webTabs(in: scopeID)
    }

    private var hasOverviewContent: Bool {
        swarm != nil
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

    /// A worker is the main chat: the pane then lists no other workers, only the way back to the
    /// coordinator.
    private var mainIsWorker: Bool {
        guard let swarm, current != swarm.id else { return false }
        return swarm.members.contains { $0.conversation == current }
    }

    private var activeAgents: [Member] {
        guard let swarm else { return [] }
        var result: [Member] = []
        if current != swarm.id, let coord = model.summary(swarm.id) {
            result.append(Member(
                name: "coordinator",
                conversation: swarm.id,
                state: model.agentState(swarm.id).map(\.wire.state) ?? "waiting",
                pose: model.agentState(swarm.id)?.wire.pose,
                lastPost: nil,
                activity: coord.title,
                updated: coord.updated,
                shape: Looks.session(coord).shape,
                face: Looks.session(coord).face,
                color: Looks.session(coord).hex
            ))
        }
        let rank: (Member) -> Int = { m in
            switch model.agentState(m) {
            case .asking: 0
            case .working, .speaking: 1
            default: 2
            }
        }
        if mainIsWorker { return result }
        // Workers pinned to the chat list come first, in pin order.
        let pins = (model.pinnedWorkers[swarm.id] ?? []).map(\.id)
        let pinRank: (Member) -> Int = { m in m.conversation.flatMap { pins.firstIndex(of: $0) } ?? Int.max }
        let live = swarm.members
            .filter { model.agentState($0) != .stopped }
            .enumerated()
            .sorted { lhs, rhs in
                let pl = pinRank(lhs.element)
                let pr = pinRank(rhs.element)
                if pl != pr { return pl < pr }
                let rl = rank(lhs.element)
                let rr = rank(rhs.element)
                return rl != rr ? rl < rr : lhs.offset < rhs.offset
            }
            .map(\.element)
        result.append(contentsOf: live)
        return result
    }

    private var stoppedAgents: [Member] {
        guard let swarm, !mainIsWorker else { return [] }
        return swarm.members.filter { model.agentState($0) == .stopped }
    }

    private var memberLooks: [String: Look] {
        guard let swarm else { return [:] }
        var looks = Looks.members(swarm.members)
        if let coord = model.summary(swarm.id) {
            looks["coordinator"] = Looks.session(coord)
        }
        return looks
    }

    var body: some View {
        let pages = openWebTabs
        ScrollView {
            if hasOverviewContent {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if !attentionItems.isEmpty {
                        attentionBar(attentionItems)
                    }
                    if let swarm {
                        swarmCard(swarm)
                    }
                    if swarm != nil, !activeAgents.isEmpty || !stoppedAgents.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            if !activeAgents.isEmpty {
                                agentsSection
                            }
                            if !stoppedAgents.isEmpty {
                                stoppedAgentsSection
                            }
                        }
                    }
                    if let swarm, !(swarm.frames ?? []).isEmpty {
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
            mapSelection = nil
            showStopped = false
            expandAttention = false
        }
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
                            name: m.name,
                            look: Looks.member(m),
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
                    Text(items.count == 1 ? primary.title : "\(items.count) items need attention")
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
                            Text(item.title)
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

    private func openAttention(_ item: SwarmAttention) {
        if let seq = item.seq {
            nav.openBoard(seq: seq)
            return
        }
        if let agent = item.agent,
           let member = swarm?.members.first(where: { $0.name == agent }),
           let conv = member.conversation {
            nav.openMember(conv)
            return
        }
        onOpenBoard()
    }

    // MARK: 2. Swarm card (map over the picked member)

    private func swarmCard(_ swarm: SwarmDetail) -> some View {
        let picked = mapSelection.flatMap { mapMember($0, in: swarm) }
        return OverviewCard {
            VStack(spacing: 0) {
                SwarmMapCard(swarm: swarm, scopeID: scopeID, selected: $mapSelection, onOpenBoard: onOpenBoard)
                if let picked {
                    Divider()
                    mapMemberDetail(picked.member, look: picked.look)
                        .transition(.opacity)
                }
            }
            .animation(Motion.quick, value: mapSelection)
        }
        .task(id: swarm.id) {
            // Launch argument for screenshots: -mapSelect <member name> picks that member on the map.
            guard let name = UserDefaults.standard.string(forKey: "mapSelect") else { return }
            try? await Task.sleep(for: .seconds(1))
            mapSelection = name
        }
    }

    /// The member a map node stands for; the coordinator has no member row, so it is made from its
    /// session.
    private func mapMember(_ name: String, in swarm: SwarmDetail) -> (member: Member, look: Look)? {
        if name == "coordinator" {
            guard let coord = model.summary(swarm.id) else { return nil }
            let look = Looks.session(coord)
            let m = Member(
                name: "coordinator",
                conversation: swarm.id,
                state: model.agentState(swarm.id).map(\.wire.state) ?? "waiting",
                pose: model.agentState(swarm.id)?.wire.pose,
                lastPost: nil,
                activity: nil,
                updated: coord.updated,
                shape: look.shape,
                face: look.face,
                color: look.hex
            )
            return (m, look)
        }
        guard let m = swarm.members.first(where: { $0.name == name }) else { return nil }
        return (m, memberLooks[m.name] ?? Looks.member(m))
    }

    /// A member picked on the map: its avatar, name, role and state (tapping opens its chat), then
    /// its newest thoughts and tool calls.
    private func mapMemberDetail(_ m: Member, look: Look) -> some View {
        let steps = Array((m.recent ?? []).suffix(5).reversed())
        let state = model.agentState(m)
        let gone = state == .stopped
        let roleText = m.name == "coordinator" ? model.summary(m.conversation ?? "")?.title : m.brief
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !nav.isIgnoringDrawerTap, m.conversation != nil else { return }
                onOpenMember(m)
            } label: {
                HStack(spacing: 11) {
                    AgentIcon(look: look, size: 30, state: state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.name == "coordinator" ? "Coordinator" : m.label)
                            .font(.ui(size: 15.5, weight: .semibold))
                            .foregroundStyle(gone ? Color.ink2 : Color.primary)
                            .lineLimit(1)
                        if let roleText, !roleText.isEmpty {
                            Text(roleText)
                                .font(.ui(size: 14))
                                .foregroundStyle(Color.ink2)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(Self.stateLabel(state))
                        .font(.ui(size: 13, weight: .medium))
                        .foregroundStyle(state.isBusy ? Color.accentColor : (state == .asking ? Color.orange : Color.ink2))
                    disclosureChevron
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .hitArea(.rect)
            }
            .buttonStyle(OverviewRowButtonStyle())
            .disabled(m.conversation == nil)

            if !steps.isEmpty {
                Divider().padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        mapStepRow(step, live: step.kind != "thought" && step.running == true && state.isBusy)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
            } else if let activity = m.activity, !activity.isEmpty {
                Divider().padding(.horizontal, 12)
                Text(plain(activity))
                    .font(.ui(size: 14))
                    .foregroundStyle(Color.primary)
                    .lineLimit(3)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
            }
        }
    }

    private func mapStepRow(_ step: MemberStep, live: Bool) -> some View {
        let thought = step.kind == "thought"
        return HStack(alignment: .firstTextBaseline, spacing: 9) {
            Sym(thought ? "psychology" : (step.icon ?? "build"), size: 16)
                .foregroundStyle(live ? Color.accentColor : Color.ink2)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            Text(plain(step.text))
                .font(.ui(size: 14))
                .italic(thought)
                .foregroundStyle(thought ? Color.ink2 : Color.primary)
                .lineLimit(thought ? 3 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let ts = step.ts {
                Text(clock(ts))
                    .font(.ui(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Color.ink2)
            }
        }
    }

    private static func stateLabel(_ state: AgentState) -> String {
        switch state {
        case .working, .speaking: "Working"
        case .asking: "Needs You"
        case .idle, .watching: "Waiting"
        case .stopped: "Stopped"
        }
    }

    private func statusLine(_ m: Member) -> String? {
        if model.agentState(m).isBusy, let a = m.activity, !a.isEmpty { return a }
        if let post = m.lastPost { return "#\(post.seq) " + post.text.replacingOccurrences(of: "\n", with: " ") }
        return m.activity
    }

    // MARK: 2. Swarm Activity (Board, Progress Reel)

    private func activitySection(_ swarm: SwarmDetail) -> some View {
        let frames = swarm.frames ?? []
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Activity")
            OverviewCard {
                VStack(spacing: 0) {
                    // Progress Reel row; the Board is the map's corner button.
                    if !frames.isEmpty {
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

    private var agentsSection: some View {
        let rows = activeAgents
        let looks = memberLooks
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Agents \(rows.count)")
            OverviewCard {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, m in
                        if index > 0 { rowDivider }
                        agentRow(m, look: looks[m.name] ?? Looks.member(m), stopped: false)
                    }
                }
            }
        }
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

    // MARK: 5. Stopped Agents

    private var stoppedAgentsSection: some View {
        let rows = stoppedAgents
        let looks = memberLooks
        return VStack(alignment: .leading, spacing: 6) {
            foldHeader("Stopped Agents \(rows.count)", open: $showStopped)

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

    private func agentRow(_ m: Member, look: Look, stopped: Bool) -> some View {
        let isCurrent = m.conversation == current
        let role = m.brief
        let line = statusLine(m)

        return Button {
            guard !nav.isIgnoringDrawerTap else { return }
            onOpenMember(m)
        } label: {
            HStack(alignment: .top, spacing: 11) {
                AgentIcon(look: look, size: 28, state: model.agentState(m))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(m.label)
                            .font(.ui(size: 16, weight: .semibold))
                            .foregroundStyle(stopped ? Color.ink2 : Color.primary)
                            .lineLimit(1)
                        if let swarmID = swarm?.id, let conv = m.conversation,
                           model.isPinnedWorker(conv, in: swarmID) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ui(11), weight: .semibold))
                                .foregroundStyle(Color.ink2)
                                .accessibilityLabel("Pinned")
                        }
                    }
                    if let role {
                        Text(role)
                            .font(.ui(size: 14))
                            .foregroundStyle(stopped ? Color.ink2 : Color.primary.opacity(0.8))
                            .lineLimit(1)
                    }
                    if let line, !line.isEmpty {
                        Text(plain(line))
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
