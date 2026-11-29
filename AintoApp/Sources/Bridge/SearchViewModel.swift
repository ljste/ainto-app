import AppKit
import Foundation
import AintoCore

/// Fuzzy match score. Returns 0 if no match.
/// Higher = better match. Mirrors Rust's fuzzy_score logic.
func fuzzyScore(_ query: String, _ target: String) -> Int {
    let q = query.lowercased()
    let t = target.lowercased()
    if t == q { return 200 }
    if t.hasPrefix(q) { return 150 }
    // Word-boundary initials: "iw" → "Improve Writing" (I + W)
    if wordBoundaryMatch(q, target) { return 120 }
    if t.contains(q) { return 100 }
    if fuzzyMatch(q, t) { return 60 + Int(Double(q.count) / Double(t.count) * 40) }
    return 0
}

/// Check if query matches the first letter of each word or camelCase boundary.
/// "iw" matches "Improve Writing", "vsc" matches "Visual Studio Code"
func wordBoundaryMatch(_ query: String, _ target: String) -> Bool {
    let initials = extractWordBoundaries(target)
    let qChars = Array(query.lowercased())
    let iChars = initials.map { Character($0.lowercased()) }
    guard !qChars.isEmpty, !iChars.isEmpty else { return false }
    var qi = 0
    for ic in iChars {
        if qi < qChars.count && ic == qChars[qi] {
            qi += 1
        }
    }
    return qi == qChars.count
}

/// Extract first char + chars after space/hyphen + uppercase in camelCase.
func extractWordBoundaries(_ name: String) -> [Character] {
    var boundaries: [Character] = []
    let chars = Array(name)
    for (i, c) in chars.enumerated() {
        if i == 0 && c.isLetter {
            boundaries.append(c)
        } else if c.isUppercase && i > 0 && chars[i-1].isLowercase {
            boundaries.append(c)
        } else if i > 0 && (chars[i-1] == " " || chars[i-1] == "-" || chars[i-1] == "_") && c.isLetter {
            boundaries.append(c)
        }
    }
    return boundaries
}

/// Simple fuzzy match: query chars appear in order in target.
/// Returns true if all characters of query appear in target in order.
func fuzzyMatch(_ query: String, _ target: String) -> Bool {
    if query.isEmpty { return true }
    let q = query.lowercased()
    let t = target.lowercased()
    var qi = q.startIndex
    for tc in t {
        if tc == q[qi] {
            qi = q.index(after: qi)
            if qi == q.endIndex { return true }
        }
    }
    return false
}

/// Active page in the launcher.
enum LauncherPage: Equatable {
    case main
    case clipboard
    case snippets
}

/// An action available for a search result.
struct ActionItem: Identifiable {
    var id: String { title }
    let title: String
    let icon: String // SF Symbol name
    let shortcut: String? // e.g. "⌘ O" for display
    var keepPanel: Bool = false // true = don't hide panel after action (for navigation)
    let action: () -> Void
}

/// Search result model for the UI.
struct SearchResult {
    let title: String
    let subtitle: String
    var appPath: String? = nil
    let systemIcon: String? // fallback SF Symbol name
    var score: Int = 0 // higher = better match, used for unified sorting
    let action: () -> Void
    var actions: [ActionItem] = [] // Cmd+K to show
}

/// Clipboard entry decoded from Rust JSON.
struct ClipboardItem: Identifiable {
    let id: Int64
    let contentType: String // "text" | "image" | "file"
    let text: String?
    let filePath: String?
    let imageFilename: String?
    let hash: UInt64
    let sourceApp: String?
    let lastCopiedAt: Int64
    let copyCount: UInt32

    var displayTitle: String {
        switch contentType {
        case "image": return "Image"
        case "file":
            if let path = filePath {
                return (path as NSString).lastPathComponent
            }
            return "File"
        default:
            return text.map { Self.firstContentLine(of: $0) } ?? ""
        }
    }

    /// First line of actual content for the list: skips leading blank lines and
    /// indentation so the row shows real data instead of empty space. Scans only
    /// the leading whitespace plus that first line (capped) — never splits the
    /// whole string, which matters for very large clipboard entries.
    private static func firstContentLine(of text: String, maxChars: Int = 500) -> String {
        var start = text.startIndex
        while start < text.endIndex, text[start].isWhitespace {
            start = text.index(after: start)
        }
        guard start < text.endIndex else { return "" }
        var end = start
        var count = 0
        while end < text.endIndex, !text[end].isNewline, count < maxChars {
            end = text.index(after: end)
            count += 1
        }
        return String(text[start..<end])
    }

    var iconName: String {
        switch contentType {
        case "image": return "photo"
        case "file": return "doc.fill"
        default: return "doc.text"
        }
    }

    var contentTypeLabel: String {
        switch contentType {
        case "image": return "Image"
        case "file": return "File"
        default: return "Text"
        }
    }

    var date: Date {
        Date(timeIntervalSince1970: TimeInterval(lastCopiedAt))
    }

    var relativeTime: String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return "Just now" }
        if interval < 3600 { return "\(Int(interval / 60))m ago" }
        if interval < 86400 { return "\(Int(interval / 3600))h ago" }
        return "\(Int(interval / 86400))d ago"
    }


    /// Full image path on disk.
    var imagePath: String? {
        guard let filename = imageFilename else { return nil }
        guard !filename.contains("/"), !filename.contains("..") else { return nil }
        guard let cStr = rc_clipboard_image_dir() else { return nil }
        let dir = String(cString: cStr)
        rc_free_string(cStr)
        return (dir as NSString).appendingPathComponent(filename)
    }

    /// Load NSImage for display (file icon or image thumbnail).
    var displayImage: NSImage? {
        switch contentType {
        case "file":
            if let path = filePath {
                return NSWorkspace.shared.icon(forFile: path)
            }
            return nil
        case "image":
            if let path = imagePath {
                return NSImage(contentsOfFile: path)
            }
            return nil
        default:
            return nil
        }
    }
}

/// Snippet item model.
struct SnippetItem: Identifiable {
    var id: String
    var name: String
    var keyword: String
    var expansion: String

    static func new() -> SnippetItem {
        SnippetItem(id: UUID().uuidString, name: "", keyword: "", expansion: "")
    }
}

/// ViewModel managing search state and Rust FFI calls.
@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var results: [SearchResult] = []
    @Published var selectedIndex: Int = 0
    var onSelectQuery: (() -> Void)?
    var onPageChanged: (() -> Void)?
    @Published var page: LauncherPage = .main {
        didSet { if oldValue != page { onPageChanged?() } }
    }
    // Snippet state.
    // `snippetsLoaded` stays false until the file has been read successfully;
    // it guards saving so an unreadable file is never overwritten with an
    // empty list. Same pattern as `hasLoaded` in SettingsView.
    private var snippetsLoaded = false
    @Published var snippets: [SnippetItem] = []
    @Published var snippetSelectedIndex: Int = 0
    @Published var snippetFilter: String = ""
    @Published var isEditingSnippet = false
    @Published var editingSnippet: SnippetItem?

    // Clipboard state
    @Published var clipboardItems: [ClipboardItem] = []
    /// Not @Published — selection changes are handled directly by NSTableView
    /// to avoid triggering SwiftUI re-renders on every arrow key press.
    var clipboardSelectedIndex: Int = 0
    private let clipboardPageSize = 50
    private(set) var clipboardHasMore = true
    var clipboardFilter: String = "" {
        didSet {
            if clipboardFilter.isEmpty {
                clipboardFilterTask?.cancel()
                if !debouncedClipboardFilter.isEmpty {
                    debouncedClipboardFilter = ""
                    // Reload unfiltered from SQLite
                    loadClipboardItems()
                }
            } else {
                scheduleClipboardFilter()
            }
        }
    }
    @Published var clipboardTypeFilter: ClipboardTypeFilter = .all {
        didSet { rebuildFilteredClipboardItems() }
    }
    @Published var debouncedClipboardFilter: String = ""
    private var clipboardFilterTask: DispatchWorkItem?

    // Action panel
    @Published var showActionPanel = false

    /// Icon cache keyed by app path
    private let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 32
        return cache
    }()


    /// Callback to hide panel and paste to frontmost app (set by SearchPanel)
    var onPasteAndHide: (() -> Void)?

    /// Callback to move clipboard table selection (set by ClipboardTableView).
    /// Bypasses @Published to avoid SwiftUI re-render on every arrow key.
    var onClipboardSelectionMove: ((_ newIndex: Int) -> Void)?

    /// Callback to reload text expander snippets (set by AppDelegate)
    var onSnippetsChanged: (() -> Void)?

    /// Version of an available update the user hasn't acted on yet.
    @Published var pendingUpdateVersion: String? {
        didSet {
            // The "Update Ainto" result only exists in search results.
            if page == .main && !query.isEmpty {
                performSearch(query: query)
            }
        }
    }

    /// Callback to bring Sparkle's update alert to the front (set by AppDelegate)
    var onShowUpdate: (() -> Void)?

    var statusText: String {
        switch results.count {
        case 0: return "No results"
        case 1: return "1 result"
        default: return "\(results.count) results"
        }
    }

    func clearQuery() {
        query = ""
        performSearch(query: query)
    }

    func selectAll() {
        if page == .main { onSelectQuery?() }
        // Refresh default results if query is empty
        if query.isEmpty {
            results = buildDefaultResults()
        }
    }

    private var hasAppIndex = false
    private var isRefreshingApps = false

    /// Seed before accepting the first query, then refresh off the main thread on reopen.
    func refreshApps() {
        if !hasAppIndex {
            _ = rc_refresh_app_index()
            hasAppIndex = true
            return
        }
        guard !isRefreshingApps else { return }
        isRefreshingApps = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let changed = rc_refresh_app_index()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRefreshingApps = false
                guard changed, self.page == .main else { return }
                if self.query.isEmpty {
                    self.results = self.buildDefaultResults()
                } else {
                    self.performSearch(query: self.query)
                }
            }
        }
    }

    // MARK: - Navigation

    func goToSnippets() {
        page = .snippets
        snippetFilter = ""
        snippetSelectedIndex = 0
        isEditingSnippet = false
        editingSnippet = nil
        loadSnippets()
        focusFilterField()
    }

    func goToClipboard() {
        page = .clipboard
        clipboardFilter = ""
        debouncedClipboardFilter = ""
        clipboardSelectedIndex = 0
        loadClipboardItems()
        focusFilterField()
    }

    func goBack() {
        clipboardFilter = "" // didSet handles cancel + debouncedClipboardFilter
        page = .main
        focusFilterField(then: { [weak self] in self?.selectAll() })
    }

    // MARK: - Main search

    func performSearch(query: String) {
        guard !query.isEmpty else {
            results = buildDefaultResults()
            selectedIndex = 0
            return
        }

        // Search apps via Rust FFI
        var appResults: [SearchResult] = []

        if let cStr = rc_search_apps(query) {
            let jsonStr = String(cString: cStr)
            rc_free_string(cStr)

            if let data = jsonStr.data(using: .utf8),
               let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                appResults = entries.prefix(8).map { entry in
                    let name = entry["display_name"] as? String ?? ""
                    let path = entry["path"] as? String ?? ""
                    let ranking = entry["ranking"] as? Int ?? 0
                    var result = SearchResult(
                        title: name,
                        subtitle: "Application",
                        appPath: path,
                        systemIcon: "app.fill",
                        score: fuzzyScore(query, name) + ranking
                    ) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                        rc_update_ranking(path)
                    }
                    result.actions = Self.appActions(path: path)
                    return result
                }
            }
        }

        // Search snippets. Uses the in-memory copy — refreshed when the panel
        // opens and by the config watcher — so a keystroke never reads disk.
        let snippetResults: [SearchResult] = snippets
            .filter { fuzzyMatch(query, $0.name) || fuzzyMatch(query, $0.keyword) }
            .prefix(5)
            .map { snippet in
                let expansion = snippet.expansion
                return SearchResult(
                    title: snippet.name,
                    subtitle: "Snippet: \(snippet.keyword)",
                    systemIcon: "doc.text.fill"
                ) { [weak self] in
                    self?.expandAndPasteSnippet(expansion)
                }
            }

        // Built-in commands that fuzzy match
        var commandResults: [SearchResult] = []
        let q = query.lowercased()

        if fuzzyMatch(q, "snippets") {
            let r = SearchResult(
                title: "Snippets",
                subtitle: "Command",
                systemIcon: "text.quote",
                score: fuzzyScore(query, "Snippets") + commandRanking(for: "Snippets")
            ) { [weak self] in
                self?.incrementCommandRanking("Snippets")
                self?.goToSnippets()
            }
            commandResults.append(r)
        }

        if fuzzyMatch(q, "clipboard history") {
            let r = SearchResult(
                title: "Clipboard History",
                subtitle: "Command",
                systemIcon: "doc.on.clipboard",
                score: fuzzyScore(query, "Clipboard History") + commandRanking(for: "Clipboard History")
            ) { [weak self] in
                self?.incrementCommandRanking("Clipboard History")
                self?.goToClipboard()
            }
            commandResults.append(r)
        }

        if let version = pendingUpdateVersion, fuzzyMatch(q, "update ainto") {
            commandResults.append(SearchResult(
                title: "Update Ainto",
                subtitle: "Version \(version) is available",
                systemIcon: "arrow.up.circle",
                score: fuzzyScore(query, "Update Ainto")
            ) { [weak self] in
                self?.onShowUpdate?()
            })
        }

        var allResults = appResults + commandResults + snippetResults
        allResults.sort { $0.score > $1.score }
        results = Array(allResults.prefix(20))
        selectedIndex = 0
    }

    func moveSelection(by offset: Int) {
        switch page {
        case .clipboard:
            let count = filteredClipboardItems.count
            guard count > 0 else { return }
            clipboardSelectedIndex = max(0, min(clipboardSelectedIndex + offset, count - 1))
            onClipboardSelectionMove?(clipboardSelectedIndex)
        case .snippets:
            let count = filteredSnippets.count
            guard count > 0 else { return }
            snippetSelectedIndex = max(0, min(snippetSelectedIndex + offset, count - 1))
        case .main:
            guard !results.isEmpty else { return }
            selectedIndex = max(0, min(selectedIndex + offset, results.count - 1))
        }
    }

    func openSelected() {
        switch page {
        case .clipboard:
            pasteSelectedClipboardItem()
        case .snippets:
            expandSelectedSnippet()
        case .main:
            guard selectedIndex < results.count else { return }
            results[selectedIndex].action()
        }
    }

    // MARK: - Clipboard

    /// Reload clipboard items only if the clipboard page is currently visible.
    func reloadClipboardIfVisible() {
        guard page == .clipboard else { return }
        loadClipboardItems()
    }

    private func scheduleClipboardFilter() {
        clipboardFilterTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.debouncedClipboardFilter = self.clipboardFilter
            // Search via SQLite instead of in-memory filter
            self.clipboardItems = self.fetchClipboardItems(query: self.debouncedClipboardFilter, offset: 0)
            self.clipboardHasMore = self.clipboardItems.count >= self.clipboardPageSize
            self.clipboardSelectedIndex = 0
            self.rebuildFilteredClipboardItems()
        }
        clipboardFilterTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: task)
    }

    func loadClipboardItems() {
        clipboardItems = fetchClipboardItems(query: nil, offset: 0)
        clipboardHasMore = clipboardItems.count >= clipboardPageSize
        clipboardSelectedIndex = 0
        rebuildFilteredClipboardItems()
    }

    /// Load next page and append to existing items.
    func loadMoreClipboardItems() {
        guard clipboardHasMore else { return }
        let query = debouncedClipboardFilter.isEmpty ? nil : debouncedClipboardFilter
        let newItems = fetchClipboardItems(query: query, offset: clipboardItems.count)
        clipboardHasMore = newItems.count >= clipboardPageSize
        clipboardItems.append(contentsOf: newItems)
        rebuildFilteredClipboardItems()
    }

    /// Fetch clipboard items from Rust/SQLite with optional search query.
    private func fetchClipboardItems(query: String?, offset: Int) -> [ClipboardItem] {
        let cStr: UnsafePointer<CChar>?
        if let query, !query.isEmpty {
            cStr = rc_clipboard_search_paged(query, UInt64(clipboardPageSize), UInt64(offset))
        } else {
            cStr = rc_clipboard_get_recent_paged(UInt64(clipboardPageSize), UInt64(offset))
        }
        guard let cStr else { return [] }
        let jsonStr = String(cString: cStr)
        rc_free_string(cStr)

        guard let data = jsonStr.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }

        return entries.map { entry in
            ClipboardItem(
                id: entry["id"] as? Int64 ?? 0,
                contentType: entry["content_type"] as? String ?? "text",
                text: entry["text"] as? String,
                filePath: entry["file_path"] as? String,
                imageFilename: entry["image_filename"] as? String,
                hash: (entry["hash"] as? NSNumber)?.uint64Value ?? 0,
                sourceApp: entry["source_app"] as? String,
                lastCopiedAt: entry["last_copied_at"] as? Int64 ?? 0,
                copyCount: (entry["copy_count"] as? NSNumber)?.uint32Value ?? 0
            )
        }
    }

    /// Cached filtered result, recalculated only when filter inputs change,
    /// not on every SwiftUI body evaluation.
    @Published private(set) var filteredClipboardItems: [ClipboardItem] = []

    private func rebuildFilteredClipboardItems() {
        var items = clipboardItems

        // Apply type filter (in-memory, since SQLite doesn't know our type categories)
        switch clipboardTypeFilter {
        case .all: break
        case .text: items = items.filter { $0.contentType == "text" }
        case .images: items = items.filter { $0.contentType == "image" }
        case .files: items = items.filter { $0.contentType == "file" }
        }

        filteredClipboardItems = items
    }

    func pasteSelectedClipboardItem() {
        let items = filteredClipboardItems
        guard clipboardSelectedIndex < items.count else { return }
        let item = items[clipboardSelectedIndex]

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        switch item.contentType {
        case "text":
            if let text = item.text {
                pasteboard.setString(text, forType: .string)
            }
        case "file":
            if let path = item.filePath {
                let url = URL(fileURLWithPath: path) as NSURL
                pasteboard.writeObjects([url])
            }
        case "image":
            if let path = item.imagePath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                pasteboard.setData(data, forType: .png)
            }
        default:
            break
        }

        // Hide panel and paste into the previously focused app
        onPasteAndHide?()
    }

    func deleteClipboardItem(id: Int64) {
        let _ = rc_clipboard_delete(id)
        loadClipboardItems()
    }

    // MARK: - Snippets

    func loadSnippets() {
        // A later reload can fail after an earlier one succeeded. Close the
        // save gate before every attempt so stale in-memory data can never
        // overwrite a file that is currently unreadable.
        snippetsLoaded = false
        guard let cStr = rc_snippets_load() else { return }
        let jsonStr = String(cString: cStr)
        rc_free_string(cStr)

        guard let data = jsonStr.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

        snippets = entries.map { entry in
            SnippetItem(
                id: entry["id"] as? String ?? UUID().uuidString,
                name: entry["name"] as? String ?? "",
                keyword: entry["keyword"] as? String ?? "",
                expansion: entry["expansion"] as? String ?? ""
            )
        }
        snippetsLoaded = true
        snippetSelectedIndex = 0
    }

    func saveSnippets() {
        // Never write over a file we could not read.
        guard snippetsLoaded else { return }
        let jsonArray: [[String: Any]] = snippets.map { s in
            ["id": s.id, "name": s.name, "keyword": s.keyword, "expansion": s.expansion]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: jsonArray),
              let jsonStr = String(data: data, encoding: .utf8) else { return }
        let _ = rc_snippets_save(jsonStr)
        onSnippetsChanged?()
    }

    var filteredSnippets: [SnippetItem] {
        if snippetFilter.isEmpty { return snippets }
        let q = snippetFilter.lowercased()
        return snippets.filter {
            $0.name.lowercased().contains(q) || $0.keyword.lowercased().contains(q)
        }
    }

    func addSnippet() {
        editingSnippet = .new()
        isEditingSnippet = true
    }

    func editSelectedSnippet() {
        let items = filteredSnippets
        guard snippetSelectedIndex < items.count else { return }
        editingSnippet = items[snippetSelectedIndex]
        isEditingSnippet = true
    }

    func saveEditingSnippet() {
        guard let editing = editingSnippet else { return }
        if let idx = snippets.firstIndex(where: { $0.id == editing.id }) {
            snippets[idx] = editing
        } else {
            snippets.append(editing)
        }
        saveSnippets()
        isEditingSnippet = false
        editingSnippet = nil
        focusFilterField()
    }

    func cancelEditingSnippet() {
        isEditingSnippet = false
        editingSnippet = nil
        focusFilterField()
    }

    func deleteSnippet(id: String) {
        snippets.removeAll { $0.id == id }
        saveSnippets()
        if snippetSelectedIndex >= filteredSnippets.count {
            snippetSelectedIndex = max(0, filteredSnippets.count - 1)
        }
    }

    func expandSelectedSnippet() {
        let items = filteredSnippets
        guard snippetSelectedIndex < items.count else { return }
        expandAndPasteSnippet(items[snippetSelectedIndex].expansion)
    }

    /// Expand a snippet's placeholders, put the result on the pasteboard,
    /// and paste it into the frontmost app.
    private func expandAndPasteSnippet(_ expansion: String) {
        let clipboardText = NSPasteboard.general.string(forType: .string)
        guard let cStr = rc_snippet_expand(expansion, clipboardText) else { return }
        let expanded = String(cString: cStr)
        rc_free_string(cStr)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(expanded, forType: .string)
        onPasteAndHide?()
    }

    // MARK: - Action Panel

    /// Get actions for the currently selected result.
    var currentActions: [ActionItem] {
        switch page {
        case .main:
            guard selectedIndex < results.count else { return [] }
            return results[selectedIndex].actions
        default:
            return []
        }
    }

    /// App-specific actions.
    static func appActions(path: String) -> [ActionItem] {
        [
            ActionItem(title: "Open Application", icon: "arrow.up.forward.app", shortcut: "↵") {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            },
            ActionItem(title: "Show in Finder", icon: "folder", shortcut: nil) {
                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
            },
            ActionItem(title: "Show Info in Finder", icon: "info.circle", shortcut: nil) {
                let url = URL(fileURLWithPath: path)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                // Cmd+I after a short delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let source = CGEventSource(stateID: .combinedSessionState)
                    let iDown = CGEvent(keyboardEventSource: source, virtualKey: 0x22, keyDown: true)
                    iDown?.flags = .maskCommand
                    iDown?.post(tap: .cghidEventTap)
                    let iUp = CGEvent(keyboardEventSource: source, virtualKey: 0x22, keyDown: false)
                    iUp?.flags = .maskCommand
                    iUp?.post(tap: .cghidEventTap)
                }
            },
            ActionItem(title: "Copy Path", icon: "doc.on.doc", shortcut: nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            },
            ActionItem(title: "Copy Bundle ID", icon: "number", shortcut: nil) {
                if let bundle = Bundle(path: path), let id = bundle.bundleIdentifier {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(id, forType: .string)
                }
            },
        ]
    }

    // MARK: - Default Results

    /// Build results shown when search query is empty.
    private func buildDefaultResults() -> [SearchResult] {
        var results: [SearchResult] = []

        // Frequently used apps (top 5 by ranking)
        if let cStr = rc_get_top_apps(5) {
            let jsonStr = String(cString: cStr)
            rc_free_string(cStr)
            if let data = jsonStr.data(using: .utf8),
               let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for entry in entries {
                    let name = entry["display_name"] as? String ?? ""
                    let path = entry["path"] as? String ?? ""
                    var result = SearchResult(
                        title: name,
                        subtitle: "Application",
                        appPath: path,
                        systemIcon: "app.fill"
                    ) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                        rc_update_ranking(path)
                    }
                    result.actions = Self.appActions(path: path)
                    results.append(result)
                }
            }
        }

        // Built-in commands
        results.append(SearchResult(
            title: "Clipboard History",
            subtitle: "Command",
            systemIcon: "doc.on.clipboard"
        ) { [weak self] in self?.goToClipboard() })

        results.append(SearchResult(
            title: "Snippets",
            subtitle: "Command",
            systemIcon: "text.quote"
        ) { [weak self] in self?.goToSnippets() })

        return results
    }

    // MARK: - Command Ranking

    func incrementCommandRanking(_ name: String) {
        let key = "cmd:\(name)"
        let _ = rc_increment_ranking(key)
    }

    func commandRanking(for name: String) -> Int {
        let key = "cmd:\(name)"
        return Int(rc_get_ranking(key))
    }

    // MARK: - Focus

    /// Force focus on the first visible, editable text field.
    /// SwiftUI @FocusState doesn't work reliably with NSPanel + nonActivatingPanel,
    /// so we use AppKit directly. Retries up to 3 times with short delays to handle
    /// SwiftUI render lag (e.g. conditional view mounting or .disabled toggling).
    func focusFilterField(then completion: (() -> Void)? = nil) {
        func tryFocus(attempts: Int) {
            guard attempts > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if let window = NSApp.keyWindow,
                   let textField = Self.findTextField(in: window.contentView) {
                    window.makeFirstResponder(textField)
                    completion?()
                } else {
                    tryFocus(attempts: attempts - 1)
                }
            }
        }
        tryFocus(attempts: 3)
    }

    private static func findTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let tf = view as? NSTextField, tf.isEditable {
            return tf
        }
        for subview in view.subviews {
            if let found = findTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    // MARK: - Private

    func icon(for result: SearchResult) -> NSImage? {
        guard let path = result.appPath else {
            return NSImage(systemSymbolName: result.systemIcon ?? "app.fill", accessibilityDescription: nil)
        }
        if let cached = iconCache.object(forKey: path as NSString) {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 32, height: 32)
        iconCache.setObject(icon, forKey: path as NSString)
        return icon
    }
}
