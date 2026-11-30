import SwiftUI

/// One agent's menu, the same wherever an agent shows: the chat's title capsule, a row in the chat
/// list, a row in the Overview, a worker's capsule in the right pane. Top-level agents and workers
/// get the same items; pinning a worker puts it under its coordinator in the chat list, archiving
/// one stops it.
///
/// The sheets and prompts the items open live once at the window's root (`KeyboardHost`), so a
/// menu can sit anywhere, even in a row that moves or disappears while its sheet is open.
struct AgentMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(Nav.self) private var nav
    let id: String

    // The Mac drops a menu item's icon unless the label style asks for it.
    var body: some View {
        items.labelStyle(.titleAndIcon)
    }

    @ViewBuilder
    private var items: some View {
        let agent = AgentFacts(id: id, model: model)
        Button { nav.keys.details = id } label: {
            Label("Details", systemImage: "info.circle")
        }
        Button { nav.keys.renaming = id } label: {
            Label("Rename", systemImage: "pencil")
        }
        Button { agent.togglePin(model) } label: {
            Label(agent.pinned ? "Unpin" : "Pin", systemImage: agent.pinned ? "pin.slash" : "pin")
        }
        Button { nav.keys.picking = agent.pickerTarget } label: {
            Label("Change Avatar", systemImage: "paintpalette")
        }
        Button { UIPasteboard.general.string = id } label: {
            Label("Copy ID", systemImage: "doc.on.doc")
        }
        if !agent.isWorker, !agent.archived {
            Menu {
                ForEach(model.sections, id: \.self) { section in
                    Button(section) { nav.move(id, to: section, model) }
                }
                Button { nav.keys.newSectionFor = id } label: {
                    Label("New Section", systemImage: "folder.badge.plus")
                }
                if agent.summary?.section != nil {
                    Button { nav.move(id, to: nil, model) } label: {
                        Label("Remove from Section", systemImage: "folder.badge.minus")
                    }
                }
            } label: {
                Label("Move to Section", systemImage: "folder")
            }
        }
        Button { agent.toggleArchive(model, nav) } label: {
            Label(agent.archived ? "Unarchive" : "Archive",
                  systemImage: agent.archived ? "tray.and.arrow.up" : "archivebox")
        }
    }
}

/// What the menu and its sheets need to know about one agent, from whatever the app has loaded:
/// its row in the chat list, or its place in a coordinator's swarm.
@MainActor
struct AgentFacts {
    let id: String
    let summary: SessionSummary?
    let swarm: SwarmDetail?
    let member: Member?

    init(id: String, model: AppModel) {
        self.id = id
        summary = model.summary(id) ?? model.archived.first { $0.id == id }
        let pair = model.member(for: id)
        // A coordinator is the first member of its own swarm: it is still a top-level agent.
        let isMember = pair != nil && pair?.swarm.id != id
        swarm = isMember ? pair?.swarm : nil
        member = isMember ? pair?.member : nil
        // A pinned worker's row shows before its coordinator's swarm has loaded.
        let pin = model.pinnedWorkers.lazy.compactMap { coord, pins in pins.first { $0.id == id }.map { (coord, $0) } }.first
        pinnedIn = pin?.0
        pinName = pin?.1.name
        coordinator = swarm?.id ?? pin?.0
        archivedTop = model.archived.contains { $0.id == id }
    }

    /// The coordinator a worker belongs to.
    private let coordinator: String?
    private let pinnedIn: String?
    private let pinName: String?
    private let archivedTop: Bool

    var isWorker: Bool { coordinator != nil || summary?.isWorker == true }
    var name: String {
        if let member { return member.label }
        if let title = summary?.title, !title.isEmpty { return plain(title) }
        return pinName ?? "Agent"
    }
    var pinned: Bool { isWorker ? pinnedIn != nil : summary?.isPinned == true }
    var archived: Bool {
        if let member { return ["stopped", "killed"].contains(member.state) }
        return archivedTop
    }
    var look: Look {
        if let swarm, let member { return Looks.members(swarm.members)[member.name] ?? Looks.member(member) }
        if let summary { return Looks.session(summary) }
        return Look(hex: IconPalette.auto[0])
    }
    var pickerTarget: IconPickerTarget {
        IconPickerTarget(id: id, name: name, look: look,
                         custom: [member?.shape ?? summary?.shape, member?.face ?? summary?.face,
                                  member?.color ?? summary?.color].contains { $0 != nil })
    }

    func togglePin(_ model: AppModel) {
        if let coordinator {
            model.togglePinnedWorker(id, name: member?.name ?? name, in: coordinator)
        } else if let summary {
            Task { await model.organize(id, ["pinned": AppModel.pinValue(!summary.isPinned)]) }
        }
    }

    func toggleArchive(_ model: AppModel, _ nav: Nav) {
        let archiving = !archived
        if archiving, let pinnedIn {
            model.togglePinnedWorker(id, name: member?.name ?? name, in: pinnedIn)
        }
        Task { await model.organize(id, ["archived": archiving]) }
        if archiving, !isWorker, nav.current == id { nav.home() }
    }
}

/// A conversation whose Details sheet is open.
struct InfoTarget: Identifiable {
    let id: String
}
