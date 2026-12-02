import SwiftUI
import AppKit
import SQLite3

// MARK: - Workspace: all of your work in the one window
//
// The one window used to list only what T3 Code ran. This adds the rest, read-only:
//   Claude Code sessions from every Claude profile's Code tab (claude-code-sessions/…/local_*.json: title, folder,
//     archived flag and the app's own after-turn status: blocked, review_ready or completed, with a one-line detail).
//   Codex threads (state_5.sqlite, opened read-only).
//   GitHub: every repo of the signed-in `gh` user and their open pull requests (`gh repo list`, `gh search prs`).
// A project is a GitHub repo: every local clone and Claude worktree of it counts as the same project, so all the
// clones and worktrees of my-app land under one my-app. Folders with no GitHub remote stay one project per folder.
// Sessions refresh every 60 s (only changed files are parsed again), GitHub every 15 minutes. Nothing is written
// to any Claude, Codex or git folder.

struct LocalSession: Identifiable, Equatable {
    let id: String            // "claude:<local id>" or "codex:<thread id>"
    let kind: OrchKind
    let account: String       // "Claude · Main", "Claude · Work", "Codex"
    let accountSlug: String?  // AccountStore slug, to open that Claude
    let title: String
    let folder: String        // the folder it worked in (the repo it wrote to, when Claude recorded one)
    let updated: Date
    let status: String        // "blocked", "review_ready", "completed" or ""
    let detail: String        // Claude's one-line after-turn summary
    let needs: String         // what it says it needs from you
    let transcriptId: String? // Claude CLI session id, or Codex thread id
    let transcript: String?   // Codex rollout file
    let branch: String?
    var repo: String? = nil   // "owner/name", lowercased

    var statusText: String {
        switch status {
        case "blocked": return "Needs you"
        case "review_ready": return "Ready for review"
        case "completed": return "Done"
        default: return ""
        }
    }
}

struct GHRepo: Equatable {
    let full: String          // "octocat/my-app"
    let name: String
    let url: String
    let pushed: Date?
    let archived: Bool
    let fork: Bool
    let isPrivate: Bool
    var key: String { full.lowercased() }
}

struct GHPull: Identifiable, Equatable {
    var id: String { url }
    let repo: String          // lowercased "owner/name"
    let number: Int
    let title: String
    let url: String
    let updated: Date?
    let draft: Bool
}

/// One project in the sidebar: a GitHub repo (with any local clones) or a plain folder.
struct WSProject: Identifiable {
    let id: String            // repo key or resolved folder path
    var name: String
    var path: String?         // the local clone requests run in
    var repo: GHRepo?
    var hub: [HubProject] = []
    var sessions: [LocalSession] = []
    var pulls: [GHPull] = []
    var last: Date = .distantPast
    var isTest = false
}

@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()
    nonisolated static let days = 14.0

    @Published private(set) var sessions: [LocalSession] = []
    @Published private(set) var repos: [GHRepo] = []
    @Published private(set) var pulls: [GHPull] = []
    /// Why GitHub is missing (gh not installed or not signed in), or "".
    @Published private(set) var ghNote = ""
    /// Resolved local repo root → lowercased "owner/name".
    @Published private(set) var remotes: [String: String] = [:]
    @Published private(set) var cloning: Set<String> = []

    private var started = false
    private var scanning = false
    private var lastGH = Date.distantPast
    private var timer: Timer?

    func start() {
        guard !started else { return }
        started = true
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in Workspace.shared.refresh() }
        }
    }

    func refresh(github: Bool = false) {
        if Demo.on { return }   // demo mode never reads real sessions or GitHub
        let profiles = Self.claudeProfiles()
        let localRepos = Hub.shared.projects.map(\.path)
        if !scanning {
            scanning = true
            Task.detached(priority: .utility) {
                var s = Scan.claude(profiles) + Scan.codex()
                let roots = Scan.repoRoots(localRepos + s.map(\.folder))
                s = s.map { var x = $0; x.repo = x.repo ?? Scan.repo(for: x.folder, roots: roots); return x }
                s.sort { $0.updated > $1.updated }
                let found = s
                await MainActor.run {
                    let w = Workspace.shared
                    w.scanning = false
                    if roots != w.remotes { w.remotes = roots }
                    if found != w.sessions { w.sessions = found }
                }
            }
        }
        if github || Date().timeIntervalSince(lastGH) > 900 {
            lastGH = Date()
            Task.detached(priority: .utility) {
                let r = Scan.github()
                await MainActor.run {
                    let w = Workspace.shared
                    w.ghNote = r.note
                    if !r.repos.isEmpty || !r.note.isEmpty { if r.repos != w.repos { w.repos = r.repos } }
                    if r.note.isEmpty, r.pulls != w.pulls { w.pulls = r.pulls }
                }
            }
        }
    }

    /// Claude profiles: (Application Support folder, label, AccountStore slug).
    static func claudeProfiles() -> [(dir: String, label: String, slug: String?)] {
        let base = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support"
        if let accounts = SettingsWindow.store?.accounts, !accounts.isEmpty {
            return accounts.map { a in
                (a.isMain ? base + "/Claude" : a.profileURL.path, "Claude · " + a.name, a.slug)
            }
        }
        return [(base + "/Claude", "Claude · Main", "main")]
    }

    // MARK: Projects

    /// Every project, with its sessions, threads and pull requests, newest activity first.
    func projects(hub: [HubProject]) -> [WSProject] {
        var out: [String: WSProject] = [:]
        let byName = Dictionary(repos.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        func key(forPath p: String) -> String {
            let real = Scan.resolve(p)
            return remotes[real] ?? real
        }
        for h in hub {
            let k = key(forPath: h.path)
            var p = out[k] ?? WSProject(id: k, name: h.name, path: h.path, repo: byName[k])
            if p.path == nil { p.path = h.path }
            p.hub.append(h)
            p.isTest = Self.isTestFolder(h.path) && byName[k] == nil
            out[k] = p
        }
        for s in sessions {
            var k = s.repo ?? Scan.resolve(Scan.gitRoot(s.folder) ?? Scan.stripWorktree(s.folder))
            // Sessions that never worked inside a repo (chats run from ~/Github or home) go together.
            if s.repo == nil, Scan.gitRoot(s.folder) == nil {
                k = "other"
                if out[k] == nil { out[k] = WSProject(id: k, name: "Not in a repo", path: nil) }
            }
            if out[k] == nil {
                let path = Scan.gitRoot(s.folder) ?? Scan.stripWorktree(s.folder)
                out[k] = WSProject(id: k, name: byName[k]?.name ?? URL(fileURLWithPath: path).lastPathComponent,
                                   path: FileManager.default.fileExists(atPath: path) ? path : nil, repo: byName[k],
                                   isTest: Self.isTestFolder(path))
            }
            out[k]!.sessions.append(s)
            out[k]!.last = max(out[k]!.last, s.updated)
        }
        for pr in pulls {
            if out[pr.repo] == nil {
                guard let r = byName[pr.repo] else { continue }
                out[pr.repo] = WSProject(id: pr.repo, name: r.name, path: localPath(for: pr.repo), repo: r)
            }
            out[pr.repo]!.pulls.append(pr)
            out[pr.repo]!.last = max(out[pr.repo]!.last, pr.updated ?? .distantPast)
        }
        for (k, p) in out where p.repo != nil && (p.name.isEmpty || p.name == URL(fileURLWithPath: p.path ?? "").lastPathComponent) {
            out[k]!.name = p.repo!.name
        }
        // T3 activity counts too.
        let rows = T3Board.shared.rows
        for (k, p) in out {
            let ids = Set(p.hub.compactMap(\.t3Id))
            if let t = rows.filter({ ids.contains($0.projectId) }).compactMap(\.updated).max() { out[k]!.last = max(p.last, t) }
        }
        // Same name twice (two plain folders): add the parent folder.
        var list = Array(out.values)
        let dupes = Dictionary(grouping: list, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }.keys
        list = list.map { p in
            guard dupes.contains(p.name.lowercased()), p.repo == nil, let path = p.path else { return p }
            var q = p; q.name = "\(p.name) · \(URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent)"; return q
        }
        return list.sorted { a, b in a.last != b.last ? a.last > b.last : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
    }

    /// GitHub repos with no clone on this Mac.
    func remoteOnly(_ projects: [WSProject]) -> [GHRepo] {
        let have = Set(projects.filter { $0.path != nil }.map(\.id))
        let local = Set(remotes.values)
        return repos.filter { !have.contains($0.key) && !local.contains($0.key) && !$0.archived }
    }

    func localPath(for repo: String) -> String? {
        remotes.filter { $0.value == repo }.keys.sorted { a, b in
            // The plain clone (~/Github/name) before branches and copies of it.
            let na = URL(fileURLWithPath: a).lastPathComponent.lowercased(), nb = URL(fileURLWithPath: b).lastPathComponent.lowercased()
            let name = String(repo.split(separator: "/").last ?? "")
            if (na == name) != (nb == name) { return na == name }
            return a.count < b.count
        }.first
    }

    static func isTestFolder(_ path: String) -> Bool {
        path.hasPrefix("/private/") || path.hasPrefix("/tmp/") || path.contains("/Library/Caches/") || path.hasPrefix(OrchEngine.worktreeDir)
    }

    /// Clones a GitHub repo into ~/Github/<name> with `gh repo clone`.
    func clone(_ r: GHRepo) {
        guard !cloning.contains(r.key) else { return }
        cloning.insert(r.key)
        let dest = FileManager.default.homeDirectoryForCurrentUser.path + "/Github/" + r.name
        Task.detached(priority: .userInitiated) {
            let res = FileManager.default.fileExists(atPath: dest)
                ? (1, "~/Github/\(r.name) already exists")
                : Scan.run(Scan.ghPath ?? "/usr/bin/false", ["repo", "clone", r.full, dest], timeout: 600)
            await MainActor.run {
                let w = Workspace.shared
                w.cloning.remove(r.key)
                if res.0 != 0 { showAlert("Couldn't clone \(r.full)", res.1.isEmpty ? "gh exited with \(res.0)" : String(res.1.suffix(400))) }
                w.refresh()
            }
        }
    }

    /// Brings that account's Claude forward (the session is in its Code tab, under the same title).
    func open(_ s: LocalSession) {
        if s.kind == .claude, let store = SettingsWindow.store, let a = store.accounts.first(where: { $0.slug == s.accountSlug }) {
            store.switchTo(a)
        } else if s.kind == .codex, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

// MARK: - Scanning (off the main thread)

enum Scan {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var claudeCache: [String: (mtime: Date, session: LocalSession?)] = [:]
    nonisolated(unsafe) private static var remoteCache: [String: (checked: Date, repo: String?)] = [:]

    static func resolve(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().path }

    /// The repo folder that holds this folder (its own .git folder, not a linked worktree), or nil.
    static func gitRoot(_ folder: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var p = stripWorktree(folder)
        while p.count > home.count {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p + "/.git", isDirectory: &isDir), isDir.boolValue { return p }
            p = (p as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// A Claude worktree (<repo>/.claude/worktrees/<name>) belongs to its repo.
    static func stripWorktree(_ p: String) -> String {
        if let r = p.range(of: "/.claude/worktrees/") { return String(p[..<r.lowerBound]) }
        return p
    }

    // Claude Code tab sessions

    static func claude(_ profiles: [(dir: String, label: String, slug: String?)]) -> [LocalSession] {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Workspace.days * 86_400)
        var out: [LocalSession] = []
        for prof in profiles {
            let root = prof.dir + "/claude-code-sessions"
            guard let level1 = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for a in level1 {
                guard let level2 = try? fm.contentsOfDirectory(atPath: root + "/" + a) else { continue }
                for b in level2 {
                    let dir = root + "/" + a + "/" + b
                    guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                    for f in files where f.hasPrefix("local_") && f.hasSuffix(".json") {
                        let path = dir + "/" + f
                        guard let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, m > cutoff else { continue }
                        lock.lock(); let hit = claudeCache[path]; lock.unlock()
                        if let hit, hit.mtime == m { if let s = hit.session { out.append(s) }; continue }
                        let s = parseClaude(path, label: prof.label, slug: prof.slug, cutoff: cutoff)
                        lock.lock(); claudeCache[path] = (m, s); lock.unlock()
                        if let s { out.append(s) }
                    }
                }
            }
        }
        return out
    }

    private static func parseClaude(_ path: String, label: String, slug: String?, cutoff: Date) -> LocalSession? {
        guard let d = FileManager.default.contents(atPath: path),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              o["isArchived"] as? Bool != true,
              let id = o["sessionId"] as? String else { return nil }
        let ms = (o["lastActivityAt"] as? NSNumber)?.doubleValue ?? (o["createdAt"] as? NSNumber)?.doubleValue ?? 0
        let updated = Date(timeIntervalSince1970: ms / 1000)
        guard updated > cutoff else { return nil }
        let cwd = o["cwd"] as? String ?? o["originCwd"] as? String ?? ""
        // The repo it wrote to says more than a parent folder like ~/Github.
        let wrote = (o["writtenRepositories"] as? [String] ?? []).first { FileManager.default.fileExists(atPath: $0) }
        // Else the first folder its shell worked in, when that's not the folder it started in.
        let shell = (o["shellFolders"] as? [String] ?? []).first { $0 != cwd && FileManager.default.fileExists(atPath: $0 + "/.git") }
        let folder = wrote ?? shell ?? cwd
        guard !folder.isEmpty, !folder.hasPrefix(OrchEngine.worktreeDir) else { return nil }
        let sum = o["postTurnSummary"] as? [String: Any] ?? [:]
        var title = (o["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Sessions started from a project thread or Remote Control keep a stock title; the transcript's own title says more.
        if title.isEmpty || title.hasPrefix("Local session") || title == "New session" {
            if let t = (o["cliSessionId"] as? String).flatMap(transcriptTitle) { title = t }
        }
        if title.isEmpty || title.hasPrefix("Local session"), let d = sum["status_detail"] as? String, !d.isEmpty {
            title = d.prefix(1).uppercased() + d.dropFirst()
        }
        if title.isEmpty { title = "Untitled session" }
        return LocalSession(id: "claude:" + id, kind: .claude, account: label, accountSlug: slug, title: title, folder: folder,
                            updated: updated, status: sum["status_category"] as? String ?? "",
                            detail: sum["status_detail"] as? String ?? "", needs: sum["needs_action"] as? String ?? "",
                            transcriptId: o["cliSessionId"] as? String, transcript: nil, branch: nil)
    }

    /// The transcript file for a Claude CLI session id, in any Claude config folder.
    static func transcriptFile(_ tid: String) -> String? {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.path
        let bases = [home + "/.claude/projects"] + ((try? fm.contentsOfDirectory(atPath: home))?.filter { $0.hasPrefix(".claude-") }.map { home + "/" + $0 + "/projects" } ?? [])
        for base in bases {
            for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] where fm.fileExists(atPath: "\(base)/\(d)/\(tid).jsonl") {
                return "\(base)/\(d)/\(tid).jsonl"
            }
        }
        return nil
    }

    /// The newest custom or AI title in a transcript's last 256 KB, else its first prompt.
    static func transcriptTitle(_ tid: String) -> String? {
        guard let file = transcriptFile(tid), let fh = FileHandle(forReadingAtPath: file) else { return nil }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        var best: String?
        for raw in fh.readDataToEndOfFile().split(separator: UInt8(ascii: "\n")) where raw.count < 4096 {
            guard let o = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
            if o["type"] as? String == "custom-title", let t = o["customTitle"] as? String, !t.isEmpty { best = t }
            else if o["type"] as? String == "ai-title", let t = o["aiTitle"] as? String, !t.isEmpty { best = t }
        }
        if let best { return best }
        try? fh.seek(toOffset: 0)
        for raw in (fh.readData(ofLength: 262_144)).split(separator: UInt8(ascii: "\n")) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any], o["type"] as? String == "user",
                  let m = o["message"] as? [String: Any] else { continue }
            let text = (m["content"] as? String) ?? (m["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.first ?? ""
            let line = text.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            if !line.isEmpty, !line.hasPrefix("<") { return String(line.prefix(120)) }
        }
        return nil
    }

    // Codex threads

    static func codex() -> [LocalSession] {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.codex"
        let url = URL(fileURLWithPath: home + "/state_5.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        var h: OpaquePointer?
        guard ReadOnlyDB.open(url, &h) == SQLITE_OK else { sqlite3_close(h); return [] }
        defer { sqlite3_close(h) }
        let since = Int(Date().timeIntervalSince1970 - Workspace.days * 86_400)
        let sql = """
            SELECT id, cwd, title, first_user_message, updated_at, rollout_path, git_origin_url, git_branch
            FROM threads WHERE archived = 0 AND has_user_event = 1 AND updated_at > \(since)
            ORDER BY updated_at DESC LIMIT 400
            """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        func col(_ i: Int32) -> String { sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" }
        var out: [LocalSession] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let cwd = col(1)
            guard !cwd.isEmpty, !cwd.hasPrefix(OrchEngine.worktreeDir), !cwd.contains("/.t3/") else { continue }
            var title = col(2).trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { title = col(3).trimmingCharacters(in: .whitespacesAndNewlines) }
            title = String(title.split(separator: "\n").first ?? "").trimmingCharacters(in: .whitespaces)
            if title.isEmpty { title = "Untitled thread" }
            out.append(LocalSession(id: "codex:" + col(0), kind: .codex, account: "Codex", accountSlug: nil, title: String(title.prefix(200)),
                                    folder: cwd, updated: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(st, 4))),
                                    status: "", detail: "", needs: "", transcriptId: col(0), transcript: col(5),
                                    branch: col(7).isEmpty ? nil : col(7), repo: githubRepo(col(6))))
        }
        return out
    }

    // Local repos and their GitHub remotes

    /// Resolved repo root → "owner/name" for every folder given plus every repo directly under ~/Github.
    static func repoRoots(_ folders: [String]) -> [String: String] {
        let fm = FileManager.default
        let gh = fm.homeDirectoryForCurrentUser.path + "/Github"
        var cands = Set(folders.map { stripWorktree($0) })
        for n in (try? fm.contentsOfDirectory(atPath: gh)) ?? [] { cands.insert(gh + "/" + n) }
        var out: [String: String] = [:]
        for f in cands {
            var isDir: ObjCBool = false
            // Only a repo's own .git folder (a linked worktree has a .git file).
            guard fm.fileExists(atPath: f + "/.git", isDirectory: &isDir), isDir.boolValue else { continue }
            let real = resolve(f)
            if let r = remote(real) { out[real] = r }
        }
        return out
    }

    static func repo(for folder: String, roots: [String: String]) -> String? {
        let f = resolve(stripWorktree(folder))
        if let r = roots[f] { return r }
        // Inside a repo: the longest root that contains it.
        return roots.filter { f.hasPrefix($0.key + "/") }.max { $0.key.count < $1.key.count }?.value
    }

    private static func remote(_ dir: String) -> String? {
        lock.lock(); let hit = remoteCache[dir]; lock.unlock()
        if let hit, Date().timeIntervalSince(hit.checked) < 3600 { return hit.repo }
        let r = run("/usr/bin/git", ["-C", dir, "remote", "get-url", "origin"], timeout: 10)
        let repo = r.0 == 0 ? githubRepo(r.1) : nil
        lock.lock(); remoteCache[dir] = (Date(), repo); lock.unlock()
        return repo
    }

    /// "git@github.com:owner/name.git" or "https://github.com/owner/name" → "owner/name" (lowercased).
    static func githubRepo(_ url: String) -> String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = u.range(of: "github.com") else { return nil }
        var rest = String(u[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":/"))
        if rest.hasSuffix(".git") { rest = String(rest.dropLast(4)) }
        let parts = rest.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])".lowercased()
    }

    // GitHub

    static var ghPath: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func github() -> (repos: [GHRepo], pulls: [GHPull], note: String) {
        guard let gh = ghPath else { return ([], [], "GitHub CLI (gh) isn't installed") }
        let iso = ISO8601DateFormatter()
        let r = run(gh, ["repo", "list", "--limit", "500", "--json", "nameWithOwner,name,url,pushedAt,isArchived,isFork,isPrivate"], timeout: 60)
        guard r.0 == 0, let rd = r.1.data(using: .utf8), let ra = try? JSONSerialization.jsonObject(with: rd) as? [[String: Any]] else {
            let msg = r.1.lowercased()
            return ([], [], msg.contains("auth") || msg.contains("login") ? "GitHub: run `gh auth login` in Terminal" : "GitHub didn't answer")
        }
        let repos = ra.compactMap { o -> GHRepo? in
            guard let full = o["nameWithOwner"] as? String else { return nil }
            return GHRepo(full: full, name: o["name"] as? String ?? full, url: o["url"] as? String ?? "https://github.com/" + full,
                          pushed: (o["pushedAt"] as? String).flatMap(iso.date), archived: o["isArchived"] as? Bool ?? false,
                          fork: o["isFork"] as? Bool ?? false, isPrivate: o["isPrivate"] as? Bool ?? false)
        }.sorted { ($0.pushed ?? .distantPast) > ($1.pushed ?? .distantPast) }
        let p = run(gh, ["search", "prs", "--author", "@me", "--state", "open", "--limit", "300",
                         "--json", "repository,number,title,url,updatedAt,isDraft"], timeout: 60)
        var pulls: [GHPull] = []
        if p.0 == 0, let pd = p.1.data(using: .utf8), let pa = try? JSONSerialization.jsonObject(with: pd) as? [[String: Any]] {
            pulls = pa.compactMap { o in
                guard let repo = (o["repository"] as? [String: Any])?["nameWithOwner"] as? String,
                      let n = (o["number"] as? NSNumber)?.intValue, let url = o["url"] as? String else { return nil }
                return GHPull(repo: repo.lowercased(), number: n, title: o["title"] as? String ?? "", url: url,
                              updated: (o["updatedAt"] as? String).flatMap(iso.date), draft: o["isDraft"] as? Bool ?? false)
            }.sorted { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
        }
        return (repos, pulls, "")
    }

    // Transcript tail, for the session pane

    struct Line: Identifiable { let id: Int; let role: String; let text: String }

    /// The last messages of a session (user and assistant text only).
    static func tail(_ s: LocalSession, max: Int = 40) -> [Line] {
        var file: String?
        if s.kind == .codex { file = s.transcript }
        else if let tid = s.transcriptId { file = transcriptFile(tid) }
        guard let file, let fh = FileHandle(forReadingAtPath: file) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let want: UInt64 = 1_500_000
        try? fh.seek(toOffset: size > want ? size - want : 0)
        let data = fh.readDataToEndOfFile()
        var out: [Line] = []
        for (i, raw) in data.split(separator: UInt8(ascii: "\n")).enumerated() {
            guard let o = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any] else { continue }
            var role = "", text = ""
            if s.kind == .codex {
                guard o["type"] as? String == "response_item", let p = o["payload"] as? [String: Any], p["type"] as? String == "message" else { continue }
                role = p["role"] as? String ?? ""
                text = (p["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            } else {
                guard let t = o["type"] as? String, t == "user" || t == "assistant", o["isSidechain"] as? Bool != true,
                      let m = o["message"] as? [String: Any] else { continue }
                role = t
                if let c = m["content"] as? String { text = c }
                else { text = (m["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n") }
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard role == "user" || role == "assistant", !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("Caveat:") else { continue }
            out.append(Line(id: i, role: role, text: String(text.prefix(4000))))
        }
        return Array(out.suffix(max))
    }

    // Process

    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["GH_PROMPT_DISABLED"] = "1"; env["GIT_TERMINAL_PROMPT"] = "0"; env["NO_COLOR"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (1, error.localizedDescription) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

// MARK: - Session pane

struct SessionPane: View {
    let session: LocalSession
    @ObservedObject private var model = OneModel.shared
    @State private var lines: [Scan.Line] = []
    @State private var loaded = false

    var body: some View {
        let s = session
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(s.title).font(.system(size: 15, weight: .semibold)).textSelection(.enabled).lineLimit(3)
                Text([URL(fileURLWithPath: Scan.stripWorktree(s.folder)).lastPathComponent, s.account, s.branch ?? "", s.statusText,
                      "updated " + s.updated.formatted(.relative(presentation: .named))].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Theme.caption).foregroundStyle(.secondary).lineLimit(1)
                if !s.detail.isEmpty { Text(s.detail).font(Theme.body).textSelection(.enabled).padding(.top, 2) }
                if !s.needs.isEmpty { Text("Needs: " + s.needs).font(Theme.body).foregroundStyle(.primary).textSelection(.enabled) }
            }
            HStack(spacing: 8) {
                Button(s.kind == .claude ? "Open in \(s.account)" : "Open Codex") { Workspace.shared.open(s) }
                Button("Show folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.folder)]) }
                Button("New request here") { model.composerFolder = Scan.stripWorktree(s.folder); OrchEngine.shared.allow(model.composerFolder) }
                Spacer()
            }
            .controlSize(.small)
            Divider().opacity(0.4)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if loaded && lines.isEmpty {
                            Text("No messages found for this session on this Mac.").font(Theme.body).foregroundStyle(.secondary)
                        }
                        ForEach(lines) { l in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l.role == "user" ? "You" : (s.kind == .codex ? "Codex" : "Claude")).font(Theme.caption).foregroundStyle(.secondary)
                                Text(l.text).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 7).fill(l.role == "user" ? Theme.platter : .clear))
                            .id(l.id)
                        }
                    }
                }
                .onChange(of: lines.count) { _, _ in if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: s.id + "\(s.updated.timeIntervalSince1970)") {
            let copy = s
            let l = await Task.detached(priority: .userInitiated) { Scan.tail(copy) }.value
            lines = l; loaded = true
        }
    }
}
