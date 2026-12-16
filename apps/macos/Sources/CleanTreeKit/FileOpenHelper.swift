import AppKit
import Foundation
import Observation

/// Workspace operations used by `FileOpenHelper`, injectable for tests.
@MainActor
public protocol WorkspaceActions: AnyObject {
    func activateFileViewerSelecting(_ urls: [URL])
    @discardableResult func open(_ url: URL) -> Bool
    func open(_ url: URL, withApplicationAt appURL: URL)
    func urlsForApplications(toOpen url: URL) -> [URL]
    func applicationExists(at url: URL) -> Bool
}

/// `NSWorkspace.shared` backed implementation.
@MainActor
public final class SystemWorkspaceActions: WorkspaceActions {
    public init() {}

    public func activateFileViewerSelecting(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @discardableResult
    public func open(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    public func open(_ url: URL, withApplicationAt appURL: URL) {
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: appURL,
            configuration: NSWorkspace.OpenConfiguration(),
            completionHandler: nil
        )
    }

    public func urlsForApplications(toOpen url: URL) -> [URL] {
        NSWorkspace.shared.urlsForApplications(toOpen: url)
    }

    public func applicationExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

/// One-click Reveal / Open / Open With actions, plus user-chosen default apps per file
/// extension or `NodeCategory`, persisted in `UserDefaults`.
@MainActor
@Observable
public final class FileOpenHelper {
    /// Keys are `ext:<lowercased extension>` or `category:<NodeCategory raw value>`;
    /// values are application bundle paths.
    public private(set) var preferredAppsByKey: [String: String]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let workspace: any WorkspaceActions

    public static let defaultsKey = "CleanTree.preferredAppsByKey"

    public init(defaults: UserDefaults = .standard, workspace: (any WorkspaceActions)? = nil) {
        self.defaults = defaults
        self.workspace = workspace ?? SystemWorkspaceActions()
        self.preferredAppsByKey = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }

    // MARK: Keys

    public nonisolated static func extensionKey(_ ext: String) -> String {
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : trimmed
        return "ext:" + bare.lowercased()
    }

    public nonisolated static func categoryKey(_ category: NodeCategory) -> String {
        "category:" + category.rawValue
    }

    /// Human-readable label for a stored key, e.g. `.mp4` or `Video Projects`.
    public nonisolated static func label(forKey key: String) -> String {
        if key.hasPrefix("ext:") { return "." + key.dropFirst(4) }
        if key.hasPrefix("category:"), let category = NodeCategory(rawValue: String(key.dropFirst(9))) {
            return category.displayName
        }
        return key
    }

    // MARK: Preferences

    public func setPreferredApp(_ appURL: URL?, forExtension ext: String) {
        setPreferredApp(appURL, forKey: Self.extensionKey(ext))
    }

    public func setPreferredApp(_ appURL: URL?, forCategory category: NodeCategory) {
        setPreferredApp(appURL, forKey: Self.categoryKey(category))
    }

    public func setPreferredApp(_ appURL: URL?, forKey key: String) {
        guard key != "ext:" else { return }
        if let appURL {
            preferredAppsByKey[key] = appURL.path
        } else {
            preferredAppsByKey[key] = nil
        }
        defaults.set(preferredAppsByKey, forKey: Self.defaultsKey)
    }

    public func removePreference(forKey key: String) {
        setPreferredApp(nil, forKey: key)
    }

    /// The custom app for `path`: extension override first, then category override (explicit or
    /// inferred from the extension). Overrides pointing at missing apps are ignored.
    public func preferredApplication(for path: String, category: NodeCategory? = nil) -> URL? {
        let ext = (path as NSString).pathExtension
        var keys: [String] = []
        if !ext.isEmpty { keys.append(Self.extensionKey(ext)) }
        if let category { keys.append(Self.categoryKey(category)) }
        if let inferred = Self.inferredCategory(forExtension: ext), inferred != category {
            keys.append(Self.categoryKey(inferred))
        }
        for key in keys {
            if let appPath = preferredAppsByKey[key] {
                let url = URL(fileURLWithPath: appPath)
                if workspace.applicationExists(at: url) { return url }
            }
        }
        return nil
    }

    // MARK: Actions

    public func revealInFinder(_ path: String) {
        workspace.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Opens with the user's override when present, otherwise the system default app.
    @discardableResult
    public func openWithDefaultApp(_ path: String, category: NodeCategory? = nil) -> Bool {
        let url = URL(fileURLWithPath: path)
        if let app = preferredApplication(for: path, category: category) {
            workspace.open(url, withApplicationAt: app)
            return true
        }
        return workspace.open(url)
    }

    public func availableApplications(for path: String) -> [URL] {
        var seen = Set<String>()
        return workspace.urlsForApplications(toOpen: URL(fileURLWithPath: path)).filter {
            seen.insert($0.standardizedFileURL.path).inserted
        }
    }

    public func open(_ path: String, withApplication appURL: URL) {
        workspace.open(URL(fileURLWithPath: path), withApplicationAt: appURL)
    }

    public nonisolated static func applicationName(_ appURL: URL) -> String {
        appURL.deletingPathExtension().lastPathComponent
    }

    // MARK: Category inference

    public nonisolated static func inferredCategory(forExtension ext: String) -> NodeCategory? {
        switch ext.lowercased() {
        case "swift", "rs", "js", "ts", "tsx", "jsx", "py", "go", "rb", "java", "kt", "c", "h", "cpp", "m", "json", "toml", "yaml", "yml":
            return .code
        case "prproj", "fcpbundle", "fcpxml", "drp", "aep":
            return .videoProject
        case "mp4", "mov", "m4v", "avi", "mkv", "mxf", "braw", "r3d", "jpg", "jpeg", "png", "heic", "tiff", "psd", "wav", "mp3", "aif", "aiff", "m4a":
            return .media
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "md", "rtf", "csv":
            return .documents
        case "zip", "tar", "gz", "tgz", "7z", "rar", "dmg", "pkg", "xz":
            return .archive
        default:
            return nil
        }
    }
}

extension NodeCategory {
    public var displayName: String {
        switch self {
        case .code: return "Code"
        case .worktree: return "Worktrees"
        case .regenerableCache: return "Regenerable Caches"
        case .videoProject: return "Video Projects"
        case .media: return "Media"
        case .documents: return "Documents"
        case .archive: return "Archives"
        case .agentData: return "Agent Data"
        case .system: return "System"
        case .other: return "Other"
        }
    }
}
