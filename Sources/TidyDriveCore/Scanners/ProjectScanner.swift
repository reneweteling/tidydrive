import Foundation

/// Walks the project folders for regenerable dependencies and build output,
/// and for large files.
public struct ProjectScanner: Scanner {
    public let category: Category = .projects
    let maxDepth = 6

    public init() {}

    struct Found {
        var projectRoot: String
        var ecosystem: String
        var path: String
        /// The folder holding the marker, e.g. apps/web for apps/web/.next.
        var directory: String
        var artifact: String
    }

    /// Caches the next build or dev server start recreates by itself.
    static let selfHealingCaches: Set<String> = [
        ".next", ".turbo", ".parcel-cache", ".vite", ".svelte-kit", ".nuxt", ".astro", ".angular/cache", ".docusaurus"
    ]
    /// Scratch folders at a project root. They can hold screenshots and
    /// videos that cannot be made again, so they only go to the Trash.
    static let toolTempFolders = [".claude/tmp", ".playwright-cli", ".playwright-mcp"]
    /// Only offered when git ignores them.
    static let ignoredTempFolders = ["tmp", "temp", ".tmp"]

    struct ProjectInfo {
        var lastActivity: Date?
        var dirty: Bool
        var isGit: Bool
    }

    public func scan(_ context: ScanContext) -> ([CleanupItem], [ScanNote]) {
        let roots = context.settings.projectRoots.map { SafetyGuard.normalize(expandTilde($0, home: context.home)) }
            .filter { FileSystem.isDirectory($0) }
        guard !roots.isEmpty else {
            return ([], [ScanNote(category: .projects, message: "No project folder set. Add one in Settings, Projects.")])
        }

        var found: [Found] = []
        var projects = Set<String>()
        for root in roots {
            for child in FileSystem.subdirectories(of: root) where !child.hasPrefix(".") {
                // A linked git worktree has a .git file instead of a folder.
                // Git worktrees lists it as a whole, so it is not counted twice.
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: "\(root)/\(child)/.git", isDirectory: &isDir), !isDir.boolValue,
                   context.settings.categories.contains(.worktrees) { continue }
                walk("\(root)/\(child)", depth: 1, projectRoot: "\(root)/\(child)", into: &found, projects: &projects)
            }
        }

        let kept = Set(context.settings.keptProjects.map { SafetyGuard.normalize(expandTilde($0, home: context.home)) })
        found = found.filter { !Self.isKept($0.projectRoot, kept) }
        var temps = context.settings.categories.contains(.projects)
            ? projects.filter { !Self.isKept($0, kept) }.sorted().flatMap { tempFolders(in: $0, kept: kept) }
            : []

        var infos: [String: ProjectInfo] = [:]
        for project in Set((found + temps).map(\.projectRoot)) {
            infos[project] = projectInfo(project, context: context, found: found)
        }
        // Drop anything git tracks: a committed vendor/ or dist/ is source.
        found = found.filter { !isTracked($0.path, in: $0.projectRoot, git: infos[$0.projectRoot]?.isGit == true, context: context) }
        temps = temps.filter { mayOffer($0, git: infos[$0.projectRoot]?.isGit == true, context: context) }
        // A temp folder goes as a whole, so what is inside it (Ruby's
        // tmp/cache) is not listed again.
        let tempPaths = Set(temps.map(\.path))
        found = found.filter { f in !tempPaths.contains { f.path.hasPrefix($0 + "/") } }

        let hasCaches = found.contains { Self.selfHealingCaches.contains($0.artifact) }
        let servers = hasCaches ? devServers(context) : []
        found += temps
        let sizes = Sizer.sizes(found.map(\.path))
        let staleDays = context.settings.staleDays
        var items: [CleanupItem] = []
        for f in found {
            let info = infos[f.projectRoot] ?? ProjectInfo(lastActivity: nil, dirty: false, isGit: false)
            let age = info.lastActivity.map { Int(context.now.timeIntervalSince($0) / 86_400) }
            let stale = !info.dirty && (age ?? 0) >= staleDays
            let projectName = (f.projectRoot as NSString).lastPathComponent
            let relative = String(f.path.dropFirst(f.projectRoot.count + 1))
            // Ecosystem, project status, then an optional note on this folder.
            // The project tree in the review window reads the first two.
            var detail = f.ecosystem
            if info.dirty {
                detail += " · uncommitted changes"
            } else if let age {
                detail += info.isGit ? " · last commit \(Self.ago(age))" : " · last change \(Self.ago(age))"
            } else {
                detail += " · age unknown"
            }
            let temp = tempPaths.contains(f.path)
            let cache = Self.selfHealingCaches.contains(f.artifact)
            let inUse = cache && Self.isInUse(f, by: servers)
            if temp { detail += " · goes to the Trash" }
            if inUse { detail += " · dev server running" }
            items.append(CleanupItem(
                id: "project:\(f.path)",
                category: .projects,
                group: stale ? "Stale, untouched for \(staleDays)+ days" : "Active",
                title: "\(projectName)/\(relative)",
                detail: detail,
                path: f.path,
                size: sizes[f.path] ?? 0,
                risk: temp ? .safe : .rebuild,
                selectedByDefault: temp || (cache ? !inUse : stale),
                action: temp ? .trash([f.path]) : .delete([f.path]),
                project: f.projectRoot
            ))
        }

        if context.settings.categories.contains(.largeFiles) {
            items += largeFiles(roots: roots, context: context).filter { item in
                let path = item.path ?? ""
                return !Self.isKept(path, kept) && !tempPaths.contains { path.hasPrefix($0 + "/") }
            }
        }
        var notes: [ScanNote] = []
        if !kept.isEmpty {
            notes.append(ScanNote(category: .projects, message: "\(kept.count) kept project\(kept.count == 1 ? " is" : "s are") left alone. Manage them in Settings, Projects."))
        }
        return (items, notes)
    }

    // MARK: - Walking

    private func walk(_ dir: String, depth: Int, projectRoot: String, into found: inout [Found], projects: inout Set<String>) {
        let names = FileSystem.children(of: dir)
        let nameSet = Set(names)
        var project = projectRoot
        // A nested git repository (a monorepo checkout inside a folder of
        // checkouts) is its own project.
        if depth > 1, nameSet.contains(".git") { project = dir }
        projects.insert(project)

        var claimed = Set<String>()
        for rule in ProjectRules.all where rule.matchesMarker(in: nameSet) {
            for artifact in rule.artifacts(in: names) where !claimed.contains(artifact) {
                let path = "\(dir)/\(artifact)"
                guard isRealDirectory(path) else { continue }
                claimed.insert(artifact)
                // The top segment of a nested artifact (tmp in tmp/cache) is
                // still walked, but the artifact itself is not.
                found.append(Found(projectRoot: project, ecosystem: rule.ecosystem, path: path, directory: dir, artifact: artifact))
            }
        }

        guard depth < maxDepth else { return }
        for name in names {
            if name.hasPrefix(".") || claimed.contains(name) || ProjectRules.skipWhileWalking.contains(name) { continue }
            let path = "\(dir)/\(name)"
            guard isRealDirectory(path) else { continue }
            if name.hasSuffix(".app") || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") { continue }
            walk(path, depth: depth + 1, projectRoot: project, into: &found, projects: &projects)
        }
    }

    private func isRealDirectory(_ path: String) -> Bool {
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    // MARK: - Temp folders

    private func tempFolders(in root: String, kept: Set<String>) -> [Found] {
        let names = Set(FileSystem.children(of: root))
        return (Self.toolTempFolders + Self.ignoredTempFolders).compactMap { relative in
            // Every step has to be a real folder, so a symlinked .claude is
            // never followed. Names are compared exactly: Tmp is not tmp.
            var path = root
            var siblings = names
            for part in relative.split(separator: "/").map(String.init) {
                guard siblings.contains(part) else { return nil }
                path += "/" + part
                guard isRealDirectory(path) else { return nil }
                siblings = Set(FileSystem.children(of: path))
            }
            guard !kept.contains(where: { $0.hasPrefix(path + "/") }) else { return nil }
            return Found(projectRoot: root, ecosystem: "Temp files", path: path, directory: root, artifact: relative)
        }
    }

    /// Stricter than the check for build output: any doubt keeps the folder.
    private func mayOffer(_ temp: Found, git: Bool, context: ScanContext) -> Bool {
        let needsIgnore = Self.ignoredTempFolders.contains(temp.artifact)
        if git {
            let tracked = context.shell.run("git", ["-C", temp.projectRoot, "ls-files", "--", temp.artifact], timeout: 15)
            guard tracked.succeeded, tracked.stdout.isEmpty else { return false }
            if needsIgnore, !context.shell.run("git", ["-C", temp.projectRoot, "check-ignore", "-q", "--", temp.artifact], timeout: 15).succeeded {
                return false
            }
        } else if needsIgnore {
            return false
        }
        return !containsCheckout(temp.path)
    }

    /// A clone or worktree parked in a temp folder has tracked files of its own.
    private func containsCheckout(_ path: String) -> Bool {
        guard let enumerator = FileManager.default.enumerator(atPath: path) else { return true }
        while let entry = enumerator.nextObject() as? String {
            let name = (entry as NSString).lastPathComponent
            if name == ".git" { return true }
            if name == "node_modules" { enumerator.skipDescendants() }
        }
        return false
    }

    // MARK: - Dev servers

    /// A listening node process and the folder it runs in.
    struct DevServer {
        var directory: String
        /// MCP and Playwright helpers also listen, but serve nothing built here.
        var isHelper: Bool
    }

    private static let helperMarkers = [
        "node_modules/@playwright/", "node_modules/playwright", "playwright-mcp", "@playwright/mcp",
        "chrome-devtools-mcp", "@modelcontextprotocol/", "-mcp@", "-mcp/"
    ]

    /// Asked once per scan. Only node processes that listen on a TCP port
    /// count. When lsof fails, none count as running. Its exit status is no
    /// guide: it is 1 when either name matches nothing, so read the output.
    private func devServers(_ context: ScanContext) -> [DevServer] {
        // Next.js calls itself next-server, so match that name too.
        let listening = context.shell.run("lsof", ["-nP", "-a", "-c", "node", "-c", "next-", "-iTCP", "-sTCP:LISTEN", "-Fp"], timeout: 15)
        guard !listening.timedOut else { return [] }
        let pids = listening.stdout.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("p") }
            .map { String($0.dropFirst()) }
            .joined(separator: ",")
        guard !pids.isEmpty else { return [] }
        let cwds = context.shell.run("lsof", ["-a", "-p", pids, "-d", "cwd", "-Fpn"], timeout: 15)
        guard !cwds.timedOut else { return [] }
        // Without ps every listener counts.
        let helpers = Set(context.shell.run("ps", ["-o", "pid=,command=", "-p", pids], timeout: 15).stdout
            .split(whereSeparator: \.isNewline)
            .filter { line in Self.helperMarkers.contains { line.contains($0) } }
            .compactMap { $0.split(separator: " ").first.map(String.init) })

        var servers: [DevServer] = []
        var pid = ""
        for line in cwds.stdout.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p") {
                pid = String(line.dropFirst())
            } else if line.hasPrefix("n/") {
                servers.append(DevServer(directory: Self.resolved(String(line.dropFirst())), isHelper: helpers.contains(pid)))
            }
        }
        return servers
    }

    /// A server in the folder holding the cache or below it, or at the
    /// project root. A helper at the project root does not count.
    private static func isInUse(_ found: Found, by servers: [DevServer]) -> Bool {
        let directory = resolved(found.directory)
        let root = resolved(found.projectRoot)
        return servers.contains { server in
            if server.directory == root { return !server.isHelper }
            return server.directory == directory || server.directory.hasPrefix(directory + "/")
        }
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    // MARK: - Project state

    private func projectInfo(_ root: String, context: ScanContext, found: [Found]) -> ProjectInfo {
        if FileSystem.exists("\(root)/.git") {
            let log = context.shell.run("git", ["-C", root, "log", "-1", "--format=%ct"], timeout: 15)
            let status = context.shell.run("git", ["-C", root, "status", "--porcelain", "--untracked-files=no"], timeout: 30)
            let last = Double(log.stdout.trimmingCharacters(in: .whitespacesAndNewlines)).map { Date(timeIntervalSince1970: $0) }
            let dirty = status.succeeded && !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return ProjectInfo(lastActivity: last ?? FileSystem.modificationDate(root), dirty: dirty, isGit: true)
        }
        // Without git, the newest top-level entry that is not build output.
        let artifacts = Set(found.filter { $0.projectRoot == root }.map { ($0.path as NSString).lastPathComponent })
        let dates = FileSystem.children(of: root)
            .filter { !artifacts.contains($0) && $0 != ".DS_Store" }
            .compactMap { FileSystem.modificationDate("\(root)/\($0)") }
        return ProjectInfo(lastActivity: dates.max() ?? FileSystem.modificationDate(root), dirty: false, isGit: false)
    }

    private func isTracked(_ path: String, in root: String, git: Bool, context: ScanContext) -> Bool {
        guard git else { return false }
        let relative = String(path.dropFirst(root.count + 1))
        let result = context.shell.run("git", ["-C", root, "ls-files", "--", relative], timeout: 15)
        return result.succeeded && !result.stdout.isEmpty
    }

    // MARK: - Large files

    private func largeFiles(roots: [String], context: ScanContext) -> [CleanupItem] {
        let threshold = context.settings.largeFileBytes
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey,
                                      .contentModificationDateKey, .isPackageKey]
        let skip = ProjectRules.skipWhileWalking.union(Set(ProjectRules.all.flatMap(\.artifacts).filter { !$0.contains("*") && !$0.contains("/") }))
        var items: [CleanupItem] = []
        let paths = spotlightLargeFiles(roots: roots, threshold: threshold, context: context)
            ?? enumerateLargeFiles(roots: roots, threshold: threshold, keys: keys, skip: skip)

        for (path, root) in paths {
            guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: Set(keys)),
                  v.isRegularFile == true, v.isSymbolicLink != true,
                  let size = v.totalFileAllocatedSize, Int64(size) >= threshold else { continue }
            let segments = Set(path.split(separator: "/").map(String.init))
            if !segments.isDisjoint(with: ["node_modules", ".git", ".build", "DerivedData", "Pods"]) { continue }
            items.append(largeFileItem(path: path, root: root, size: Int64(size), modified: v.contentModificationDate, context: context))
        }
        return items
    }

    /// Spotlight answers in a fraction of a second where walking every file
    /// takes minutes. Returns nil when Spotlight is off for the volume, so
    /// the caller walks instead.
    private func spotlightLargeFiles(roots: [String], threshold: Int64, context: ScanContext) -> [(String, String)]? {
        let status = context.shell.run("/usr/bin/mdutil", ["-s", "/"], timeout: 10)
        guard status.succeeded, status.stdout.contains("Indexing enabled") else { return nil }
        var result: [(String, String)] = []
        for root in roots {
            let found = context.shell.run("/usr/bin/mdfind", ["-onlyin", root, "kMDItemFSSize > \(threshold)"], timeout: 30)
            guard found.succeeded else { return nil }
            result += found.stdout.split(whereSeparator: \.isNewline).map { (String($0), root) }
        }
        return result
    }

    private func enumerateLargeFiles(roots: [String], threshold: Int64, keys: [URLResourceKey], skip: Set<String>) -> [(String, String)] {
        var result: [(String, String)] = []
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: [],
                errorHandler: { _, _ in true }
            ) else { continue }

            for case let url as URL in enumerator {
                guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if v.isSymbolicLink == true { continue }
                if v.isDirectory == true {
                    if skip.contains(url.lastPathComponent) || v.isPackage == true { enumerator.skipDescendants() }
                    continue
                }
                guard v.isRegularFile == true, let size = v.totalFileAllocatedSize, Int64(size) >= threshold else { continue }
                result.append((url.path, root))
            }
        }
        return result
    }

    private func largeFileItem(path: String, root: String, size: Int64, modified: Date?, context: ScanContext) -> CleanupItem {
        let age = modified.map { Int(context.now.timeIntervalSince($0) / 86_400) }
        var detail = ByteFormat.string(size)
        if let age { detail += " · changed \(Self.ago(age))" }
        if let repo = gitRoot(of: path, stopAt: root) {
            let rel = String(path.dropFirst(repo.count + 1))
            if context.shell.run("git", ["-C", repo, "ls-files", "--error-unmatch", "--", rel], timeout: 10).succeeded {
                detail += " · tracked in git"
            }
        }
        detail += " · goes to the Trash"
        let relative = path.dropFirst(root.count + 1)
        let project = gitRoot(of: path, stopAt: root) ?? relative.split(separator: "/").first.map { "\(root)/\($0)" }
        return CleanupItem(
            id: "large:\(path)",
            category: .largeFiles,
            group: "Large files in your projects",
            title: context.tilde(path).replacingOccurrences(of: context.tilde(root) + "/", with: ""),
            detail: detail,
            path: path,
            size: size,
            risk: .careful,
            selectedByDefault: false,
            action: .trash([path]),
            project: project
        )
    }

    private func gitRoot(of path: String, stopAt root: String) -> String? {
        var dir = (path as NSString).deletingLastPathComponent
        while dir.count >= root.count {
            if FileSystem.exists("\(dir)/.git") { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// True when `path` is a kept project or lies inside one.
    static func isKept(_ path: String, _ kept: Set<String>) -> Bool {
        kept.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    static func ago(_ days: Int) -> String {
        switch days {
        case ..<1: return "today"
        case 1: return "yesterday"
        case ..<60: return "\(days) days ago"
        case ..<730: return "\(days / 30) months ago"
        default: return "\(days / 365) years ago"
        }
    }
}

func expandTilde(_ path: String, home: String) -> String {
    if path == "~" { return home }
    if path.hasPrefix("~/") { return home + path.dropFirst(1) }
    return path
}
