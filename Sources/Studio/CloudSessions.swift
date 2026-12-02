import Combine
import Foundation

/// The account's cloud sandboxes, for the sidebar and the palette: which exist, what state each is in, and
/// which folder on this Mac each one came from (so it shows under that project).
///
/// The list comes from Studio's server every few seconds while someone is signed in. Which folder a sandbox
/// belongs to is known only here: ⌘I records it, and a repository remembers the sandbox it was sent to
/// (.git/studio-cloud.json), which `adopt` picks up for sandboxes sent before this Mac kept track.
@MainActor
final class CloudSessions: ObservableObject {
    static let shared = CloudSessions()

    @Published private(set) var sandboxes: [CloudAPI.Sandbox] = []
    /// Sandbox id → the folder its session was sent from.
    @Published private(set) var folders: [String: String] = UserDefaults.standard.dictionary(forKey: "cloudSandboxFolders") as? [String: String] ?? [:]
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        // signing in or out changes the list at once
        Account.shared.$user.map { $0 != nil }.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }.store(in: &bag)
    }

    func refresh() async {
        guard Account.shared.user != nil else {
            if !sandboxes.isEmpty { sandboxes = [] }
            return
        }
        guard let list = try? await CloudAPI.sandboxes() else { return }   // offline: keep what was known
        if list != sandboxes { sandboxes = list }
    }

    func sandbox(_ id: String) -> CloudAPI.Sandbox? { sandboxes.first { $0.id == id } }

    /// A sandbox's session came from this folder.
    func note(_ sandbox: String, folder: String) {
        guard folders[sandbox] != folder else { return }
        folders[sandbox] = folder
        UserDefaults.standard.set(folders, forKey: "cloudSandboxFolders")
    }

    /// A project is open: if its repository was sent to a sandbox this Mac has no folder for, it is this one.
    func adopt(folder: String) {
        // the folder may be inside the repository: its link is at the top
        var dir = folder
        while dir != "/" && !FileManager.default.fileExists(atPath: dir + "/.git") { dir = (dir as NSString).deletingLastPathComponent }
        guard let data = FileManager.default.contents(atPath: dir + "/.git/studio-cloud.json"),
              let link = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              link["server"] as? String == Account.serverURL.absoluteString,
              let id = link["sandbox"] as? String, folders[id] == nil else { return }
        note(id, folder: folder)
    }

    /// How a sandbox shows in the list of sessions.
    static func status(_ s: CloudAPI.Sandbox?) -> SessionStatus {
        guard let s else { return .inactive }
        switch s.state {
        case "running": return !s.agentConnected ? .starting : s.working ? .working : .idle
        case "pending", "starting": return .starting
        case "error": return .exited
        default: return .inactive   // stopped: opening it starts it
        }
    }
}
