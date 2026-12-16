import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - Built-in themes

/// Client-side copies of the daemon's built-in packs (`crates/core/src/theme.rs`), so the UI is
/// themed before the daemon answers `themes.list`.
public enum BuiltInThemes {
    // Palette order: accent, surface, surface_secondary, code, worktree, regenerable, video,
    // media, duplicates, documents, agent_data, system, other, synced, warning, danger,
    // git_branch, dock_accent.
    static func palette(_ c: [String]) -> ThemePalette {
        precondition(c.count == 18)
        return ThemePalette(
            accent: c[0], surface: c[1], surfaceSecondary: c[2], code: c[3], worktree: c[4],
            regenerable: c[5], video: c[6], media: c[7], duplicates: c[8], documents: c[9],
            agentData: c[10], system: c[11], other: c[12], synced: c[13], warning: c[14],
            danger: c[15], gitBranch: c[16], dockAccent: c[17]
        )
    }

    static func copy(_ c: [String]) -> ThemeCopy {
        precondition(c.count == 13)
        return ThemeCopy(
            complexitySimple: c[0], complexityExplorer: c[1], complexityAdvanced: c[2],
            verbScan: c[3], verbCleanBloat: c[4], verbDedup: c[5], verbPruneWorktree: c[6],
            verbOffload: c[7], verbWake: c[8], verbEject: c[9], verbTravelSync: c[10],
            verbForkit: c[11], collectorTitle: c[12]
        )
    }

    static func icons(_ c: [String]) -> ThemeIcons {
        precondition(c.count == 12)
        let s = c.map { "sf:" + $0 }
        return ThemeIcons(
            app: s[0], scan: s[1], rake: s[2], sweep: s[3], prune: s[4], dock: s[5],
            travel: s[6], gitTree: s[7], video: s[8], awake: s[9], forkit: s[10], collector: s[11]
        )
    }

    public static let clean = ThemePack(
        schemaVersion: 1,
        id: "clean",
        name: "Clean",
        author: "CleanTree",
        version: "1.0.0",
        license: "MIT OR Apache-2.0",
        description: "Calm, familiar colors in the style of macOS Storage settings, with plain-language labels.",
        builtIn: true,
        bundleDir: nil,
        light: palette([
            "#007AFF", "#FFFFFF", "#F2F2F7", "#007AFF", "#5856D6", "#FFCC00", "#FF2D55", "#AF52DE", "#FF9500",
            "#34C759", "#5AC8FA", "#8E8E93", "#C7C7CC", "#34C759", "#FF9500", "#FF3B30", "#30B0C7", "#007AFF",
        ]),
        dark: palette([
            "#0A84FF", "#1C1C1E", "#2C2C2E", "#0A84FF", "#5E5CE6", "#FFD60A", "#FF375F", "#BF5AF2", "#FF9F0A",
            "#30D158", "#64D2FF", "#98989D", "#48484A", "#30D158", "#FF9F0A", "#FF453A", "#40C8E0", "#0A84FF",
        ]),
        copy: copy([
            "Simple", "Explorer", "Advanced", "Scan", "Clean Up", "Remove Duplicates", "Remove Worktree",
            "Move to External Drive", "Bring Back", "Prepare to Eject", "Sync Travel Copy",
            "Clone from GitHub", "Review Queue",
        ]),
        icons: icons([
            "internaldrive", "magnifyingglass", "doc.on.doc", "trash", "scissors", "externaldrive",
            "airplane", "arrow.triangle.branch", "film", "bolt.fill", "square.and.arrow.down", "tray.full",
        ])
    )

    public static let orchard = ThemePack(
        schemaVersion: 1,
        id: "orchard",
        name: "Orchard",
        author: "CleanTree",
        version: "1.0.0",
        license: "MIT OR Apache-2.0",
        description: "Forest greens, bark, autumn leaves and a harbor-blue dock. Tend your repos like an orchard.",
        builtIn: true,
        bundleDir: nil,
        light: palette([
            "#2DA44E", "#FBF8F1", "#F1EADB", "#2F6B3A", "#6B8E23", "#D9A21B", "#C2410C", "#8C5A3C", "#E07A2F",
            "#5F8D4E", "#3B7A78", "#7A6F64", "#B5A894", "#2DA44E", "#D97706", "#B42318", "#216E39", "#2F5D8A",
        ]),
        dark: palette([
            "#3FB950", "#161B14", "#1F261C", "#57A773", "#9BC25B", "#E8B931", "#F07A3E", "#B07D5B", "#F59E5B",
            "#7FB069", "#5FB3AE", "#8B8178", "#4A4A3F", "#3FB950", "#F0A030", "#F85149", "#56D364", "#58A6D6",
        ]),
        copy: copy([
            "Simple", "Explorer", "Full Chaos", "Survey the Orchard", "Sweep Fallen Leaves", "Rake Duplicates",
            "Prune Branches", "Dock to SSD", "Sail Home", "Cast Off", "Pack a Travel Sapling",
            "ForkIt onto a Drive", "Leaf Basket",
        ]),
        icons: icons([
            "tree.fill", "binoculars.fill", "leaf.arrow.triangle.circlepath", "leaf.fill", "scissors",
            "ferry.fill", "sailboat.fill", "tree", "film.stack", "sun.max.fill", "fork.knife.circle.fill",
            "basket.fill",
        ])
    )

    public static let all: [ThemePack] = [clean, orchard]
}

// MARK: - Icons

/// Which theme icon slot to resolve.
public enum ThemeIconSlot: String, CaseIterable, Sendable {
    case app, scan, rake, sweep, prune, dock, travel, gitTree, video, awake, forkit, collector

    public func value(in icons: ThemeIcons) -> String {
        switch self {
        case .app: return icons.app
        case .scan: return icons.scan
        case .rake: return icons.rake
        case .sweep: return icons.sweep
        case .prune: return icons.prune
        case .dock: return icons.dock
        case .travel: return icons.travel
        case .gitTree: return icons.gitTree
        case .video: return icons.video
        case .awake: return icons.awake
        case .forkit: return icons.forkit
        case .collector: return icons.collector
        }
    }

    /// SF Symbol used when an asset icon is missing or unreadable.
    public var fallbackSymbol: String {
        switch self {
        case .app: return "internaldrive"
        case .scan: return "magnifyingglass"
        case .rake: return "doc.on.doc"
        case .sweep: return "trash"
        case .prune: return "scissors"
        case .dock: return "externaldrive"
        case .travel: return "airplane"
        case .gitTree: return "arrow.triangle.branch"
        case .video: return "film"
        case .awake: return "bolt.fill"
        case .forkit: return "square.and.arrow.down"
        case .collector: return "tray.full"
        }
    }
}

/// A parsed `ThemeIcons` value.
public enum ThemeIconSource: Sendable, Hashable {
    case sfSymbol(String)
    /// A bundled SVG/PNG. `fileURL` is nil when the file is missing or the path is unsafe.
    case asset(fileURL: URL?, fallbackSymbol: String)

    /// Parses `sf:<symbol>` or `asset:icons/<file>.svg|png` relative to `bundleDir`.
    public static func parse(
        _ raw: String,
        bundleDir: String?,
        fallbackSymbol: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> ThemeIconSource {
        if raw.hasPrefix("sf:") {
            let symbol = String(raw.dropFirst(3))
            let valid = !symbol.isEmpty && symbol.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }
            return .sfSymbol(valid ? symbol : fallbackSymbol)
        }
        if raw.hasPrefix("asset:icons/") {
            let file = String(raw.dropFirst("asset:icons/".count))
            let lower = file.lowercased()
            let safeName = !file.isEmpty && !file.hasPrefix(".") && !file.contains("/") && !file.contains("..")
                && file.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
            guard safeName, lower.hasSuffix(".svg") || lower.hasSuffix(".png"), let bundleDir else {
                return .asset(fileURL: nil, fallbackSymbol: fallbackSymbol)
            }
            let url = URL(fileURLWithPath: bundleDir, isDirectory: true)
                .appendingPathComponent("icons", isDirectory: true)
                .appendingPathComponent(file)
            return .asset(fileURL: fileExists(url.path) ? url : nil, fallbackSymbol: fallbackSymbol)
        }
        return .sfSymbol(fallbackSymbol)
    }

    /// The symbol to draw when no asset image is available.
    public var symbolName: String {
        switch self {
        case .sfSymbol(let name): return name
        case .asset(_, let fallback): return fallback
        }
    }
}

/// Light or dark palette selection, tracked from SwiftUI's `colorScheme`.
public enum ThemeAppearance: String, Sendable, Hashable {
    case light, dark

    public init(_ scheme: ColorScheme) {
        self = scheme == .dark ? .dark : .light
    }
}

// MARK: - Theme manager

@MainActor
@Observable
public final class ThemeManager {
    public private(set) var themes: [ThemePack]
    public private(set) var activeThemeId: String
    public var appearance: ThemeAppearance = .light
    public private(set) var lastImportedTheme: ThemePack?

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var imageCache: [URL: NSImage] = [:]

    public static let activeThemeKey = "CleanTree.activeThemeId"

    public init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        self.themes = BuiltInThemes.all
        let stored = defaults?.string(forKey: Self.activeThemeKey)
        self.activeThemeId = BuiltInThemes.all.contains { $0.id == stored } ? stored! : BuiltInThemes.clean.id
        // A stored custom theme id is restored once the daemon lists it.
        self.pendingRestoreId = stored
    }

    @ObservationIgnored private var pendingRestoreId: String?

    // MARK: Active theme

    public var activeTheme: ThemePack {
        themes.first { $0.id == activeThemeId } ?? BuiltInThemes.clean
    }

    public var copy: ThemeCopy { activeTheme.copy }

    public var palette: ThemePalette {
        appearance == .dark ? activeTheme.dark : activeTheme.light
    }

    public var builtInThemes: [ThemePack] { themes.filter(\.builtIn) }
    public var customThemes: [ThemePack] { themes.filter { !$0.builtIn } }

    public func selectTheme(id: String) {
        guard themes.contains(where: { $0.id == id }) else { return }
        activeThemeId = id
        pendingRestoreId = nil
        defaults?.set(id, forKey: Self.activeThemeKey)
    }

    /// Merges the daemon's `themes.list`: daemon copies replace built-ins of the same id, custom
    /// packs are appended, and built-ins are always present.
    public func merge(daemonThemes: [ThemePack]) {
        var merged = BuiltInThemes.all
        for theme in daemonThemes {
            if let index = merged.firstIndex(where: { $0.id == theme.id }) {
                merged[index] = theme
            } else {
                merged.append(theme)
            }
        }
        themes = merged
        imageCache.removeAll()
        if let pending = pendingRestoreId, merged.contains(where: { $0.id == pending }) {
            activeThemeId = pending
            pendingRestoreId = nil
        } else if !merged.contains(where: { $0.id == activeThemeId }) {
            activeThemeId = BuiltInThemes.clean.id
        }
    }

    public func refresh(using client: DaemonClient) async throws {
        let listed = try await client.themesList()
        merge(daemonThemes: listed)
    }

    /// Imports a `.zip` pack through `themes.import_zip`, then activates it.
    @discardableResult
    public func importZip(at url: URL, using client: DaemonClient) async throws -> ThemePack {
        let pack = try await client.themesImportZip(path: url.path)
        let listed = (try? await client.themesList()) ?? (themes.filter { $0.id != pack.id } + [pack])
        merge(daemonThemes: listed)
        if !themes.contains(where: { $0.id == pack.id }) {
            merge(daemonThemes: themes + [pack])
        }
        lastImportedTheme = pack
        selectTheme(id: pack.id)
        return pack
    }

    // MARK: Copy

    public func complexityLabel(for level: ComplexityLevel) -> String {
        switch level {
        case .simple: return copy.complexitySimple
        case .explorer: return copy.complexityExplorer
        case .advanced: return copy.complexityAdvanced
        }
    }

    // MARK: Icons

    public func iconSource(_ slot: ThemeIconSlot, in theme: ThemePack? = nil) -> ThemeIconSource {
        let pack = theme ?? activeTheme
        return ThemeIconSource.parse(slot.value(in: pack.icons), bundleDir: pack.bundleDir, fallbackSymbol: slot.fallbackSymbol)
    }

    /// Loads (and caches) a bundled SVG/PNG via `NSImage(contentsOfFile:)`.
    public func image(for source: ThemeIconSource) -> NSImage? {
        guard case .asset(let url?, _) = source else { return nil }
        if let cached = imageCache[url] { return cached }
        guard let image = NSImage(contentsOfFile: url.path) else { return nil }
        image.isTemplate = url.pathExtension.lowercased() == "svg"
        imageCache[url] = image
        return image
    }

    // MARK: Colors

    public func color(_ keyPath: KeyPath<ThemePalette, String>) -> Color {
        Color(themeHex: palette[keyPath: keyPath])
    }

    public var accentColor: Color { color(\.accent) }

    public func categoryColor(_ category: NodeCategory) -> Color {
        color(Self.paletteKey(for: category))
    }

    public nonisolated static func paletteKey(for category: NodeCategory) -> KeyPath<ThemePalette, String> {
        switch category {
        case .code: return \.code
        case .worktree: return \.worktree
        case .regenerableCache: return \.regenerable
        case .videoProject: return \.video
        case .media: return \.media
        case .documents: return \.documents
        case .archive: return \.duplicates
        case .agentData: return \.agentData
        case .system: return \.system
        case .other: return \.other
        }
    }
}

// MARK: - Shared SwiftUI helpers

extension Color {
    /// Parses `#RRGGBB` (or `RRGGBB`); invalid strings yield gray.
    public init(themeHex hex: String) {
        if let rgb = ThemeColorParser.rgb(hex) {
            self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1)
        } else {
            self.init(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 1)
        }
    }
}

public enum ThemeColorParser {
    public static func rgb(_ hex: String) -> (red: Double, green: Double, blue: Double)? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }
}

/// Renders a theme icon slot: bundled asset if available, else the SF Symbol.
public struct ThemedIcon: View {
    @Environment(ThemeManager.self) private var themeManager
    private let slot: ThemeIconSlot
    private let theme: ThemePack?

    public init(_ slot: ThemeIconSlot, theme: ThemePack? = nil) {
        self.slot = slot
        self.theme = theme
    }

    public var body: some View {
        let source = themeManager.iconSource(slot, in: theme)
        if let image = themeManager.image(for: source) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: source.symbolName)
        }
    }
}

/// Byte formatting shared by every view.
public enum ByteText {
    public static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    public static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// GB with one decimal for hero numbers, e.g. "12.4 GB".
    public static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }
}
