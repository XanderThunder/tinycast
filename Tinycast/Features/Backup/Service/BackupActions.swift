import AppKit
import UniformTypeIdentifiers

extension UTType {
    /// Not per-channel: a UTI names an interchange format, so Dev must read stable's exports.
    static let tinycastBackup = UTType(exportedAs: "com.tinycast.backup")
}

@MainActor
enum BackupActions {
    struct RaycastOutcome {
        var summary: SettingsBackup.ApplySummary
        var quicklinksImported: Int
        /// Set when the library wouldn't open; the rest of the import still applied.
        var quicklinksError: String?
    }

    // MARK: - Tinycast native (own file panels; dialogs come from `AppCore`)

    /// The shared save panel; an accessory app must activate first or it opens behind.
    static func chooseSaveLocation(named base: String, type: UTType = .json) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        let ext = type.preferredFilenameExtension ?? "json"
        panel.nameFieldStringValue = "\(base)-\(dateStamp()).\(ext)"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func chooseJSONFile() -> URL? { chooseFile(ofType: .json) }

    static func chooseBackupFile() -> URL? { chooseFile(ofType: .tinycastBackup) }

    private static func chooseFile(ofType type: UTType) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    // MARK: - Tinycast backups

    /// Composes off-main, then seals, so the file IO never blocks the main actor.
    static func exportBackup(
        core: AppCore, categories: Set<BackupCategory>
    ) async throws
        -> BackupComposer.Result
    {
        guard let destination = chooseSaveLocation(named: "Tinycast", type: .tinycastBackup) else {
            throw CancellationError()
        }
        let plan = BackupComposer.plan(categories, from: core)
        return try await Task.detached(priority: .userInitiated) {
            let staging = try BackupStaging()
            defer { staging.discard() }
            let result = try BackupComposer.write(plan, into: staging.bundle)
            try BackupArchive.seal(directory: staging.root, into: destination)
            return result
        }.value
    }

    /// Opens the archive and reads its manifest, leaving staging for the caller to apply and discard.
    static func openBackup(at file: URL) async throws -> (BackupStaging, BackupManifest) {
        try await Task.detached(priority: .userInitiated) {
            let staging = try BackupStaging()
            do {
                try BackupArchive.open(file: file, into: staging.root)
                return (staging, try staging.bundle.readManifest())
            } catch {
                staging.discard()
                throw error
            }
        }.value
    }

    static func applyBackup(
        _ categories: Set<BackupCategory>, from staging: BackupStaging, to core: AppCore
    ) async -> BackupApplier.Summary? {
        let bundle = staging.bundle
        if categories.contains(.configuration),
            let data = try? Data(contentsOf: bundle.settingsURL),
            let backup = try? SettingsBackup(json: data)
        {
            guard await confirmImport(of: backup, core: core) else { return nil }
        }
        return await BackupApplier.apply(categories, from: bundle, to: core)
    }

    /// The launcher has no picker, so its commands take everything; the pane is where you choose.
    static func runExportCommand(core: AppCore) async {
        do {
            let result = try await exportBackup(core: core, categories: BackupCategory.all)
            await present(
                core: core, title: String(localized: "Backup Exported"), message: exportText(result),
                symbol: exportSymbol, tone: .success)
        } catch is CancellationError {
        } catch {
            await present(
                core: core, title: String(localized: "Export Failed"),
                message: error.localizedDescription, symbol: exportSymbol)
        }
    }

    static func runImportCommand(core: AppCore) async {
        guard let file = chooseBackupFile() else { return }
        do {
            let (staging, manifest) = try await openBackup(at: file)
            defer { staging.discard() }
            guard
                let summary = await applyBackup(manifest.categories, from: staging, to: core)
            else { return }
            await present(
                core: core, title: String(localized: "Backup Imported"),
                message: summaryText(summary), symbol: importSymbol, tone: .success)
        } catch {
            await present(
                core: core, title: String(localized: "Import Failed"),
                message: error.localizedDescription, symbol: importSymbol)
        }
    }

    // MARK: - Raycast (the pane owns the passphrase field + inline status)

    static func importRaycast(
        core: AppCore, file: URL, passphrase: String, options: RaycastImportOptions = .all
    ) async throws -> RaycastOutcome {
        // Off-main in an autoreleasepool, so the large JSON tree drains at once.
        let result = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try RaycastImportReader.read(file: file, passphrase: passphrase).selecting(options)
            }
        }.value
        // Reported, not thrown: it must not abort the rest of what was asked for.
        var quicklinksImported = 0
        var quicklinksError: String?
        if !result.quicklinks.isEmpty {
            if core.quicklinks.isAvailable {
                quicklinksImported =
                    core.quicklinkCoordinator.addImportedQuicklinks(result.quicklinks).count
                // Opening a link grants no permission class, so landing a library turns the switch on.
                if quicklinksImported > 0 { core.settings.quicklinksEnabled = true }
            } else {
                quicklinksError = QuicklinkError.storageUnavailable.errorDescription
            }
        }
        let summary = result.backup.apply(to: core)
        return RaycastOutcome(
            summary: summary, quicklinksImported: quicklinksImported,
            quicklinksError: quicklinksError)
    }

    /// Every Raycast channel (stable, beta, alpha, internal) shares this bundle-id prefix.
    static let raycastBundleIDPrefix = "com.raycast"

    static func isRaycastBundleID(_ id: String) -> Bool { id.hasPrefix(raycastBundleIDPrefix) }

    /// Quit any running Raycast so its hotkeys stop clashing; background helpers stay.
    static func quitRaycast() {
        for app in NSWorkspace.shared.runningApplications
        where app.bundleIdentifier.map(isRaycastBundleID) == true
            && app.activationPolicy != .prohibited
        {
            app.terminate()
        }
    }

    static func pickRaycastFile() -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Reads only the leading bytes, mapped, so a file is labelled before a passphrase is typed.
    static func isRaycastExport(_ file: URL) -> Bool {
        guard let raw = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        return RaycastDecoder.isExport(raw)
    }

    // MARK: - Helpers

    /// One sentence per category that actually moved, so an import is never silent.
    static func summaryText(_ summary: BackupApplier.Summary) -> String {
        var parts: [String] = []
        if let settings = summary.settings, let applied = appliedText(settings) {
            parts.append(applied)
        }
        var imported: [String] = []
        if summary.learning > 0 {
            imported.append(String(localized: "\(summary.learning) learning records"))
        }
        if !imported.isEmpty {
            parts.append(String(localized: "Imported \(imported.formatted(.list(type: .and)))."))
        }
        parts.append(contentsOf: summary.problems)
        return parts.isEmpty ? nothingImportedText : parts.joined(separator: " ")
    }

    static func exportText(_ result: BackupComposer.Result) -> String {
        let labels = BackupCategory.ordered(result.manifest.categories).map(\.descriptor.label)
        return labels.isEmpty
            ? String(localized: "Nothing was selected.")
            : String(localized: "Saved \(labels.formatted(.list(type: .and))).")
    }

    static let nothingImportedText = String(localized: "Nothing to import from this file.")

    /// Not everything an import applies settles in the running app, so say to relaunch.
    private static let restartAfterImportText = String(localized: "Quit and reopen Tinycast to finish.")

    static func raycastText(_ outcome: RaycastOutcome) -> String {
        var parts: [String] = []
        if let applied = appliedText(outcome.summary) { parts.append(applied) }
        if outcome.quicklinksImported > 0 {
            parts.append(String(localized: "Imported \(outcome.quicklinksImported) quicklinks."))
        }
        if let quicklinksError = outcome.quicklinksError {
            parts.append(String(localized: "Couldn’t import quicklinks: \(quicklinksError)"))
        }
        var message = parts.isEmpty ? nothingImportedText : parts.joined(separator: " ")
        if !parts.isEmpty { message += " \(restartAfterImportText)" }
        return message
    }

    /// nil when no settings applied, so a caller can compose one combined sentence.
    static func appliedText(_ s: SettingsBackup.ApplySummary) -> String? {
        var parts: [String] = []
        if s.settingsFields > 0 { parts.append(String(localized: "\(s.settingsFields) settings")) }
        if s.hotkeys > 0 { parts.append(String(localized: "\(s.hotkeys) shortcuts")) }
        if s.favorites > 0 { parts.append(String(localized: "\(s.favorites) favorites")) }
        if s.hiddenItems > 0 { parts.append(String(localized: "\(s.hiddenItems) hidden items")) }
        if s.aliases > 0 { parts.append(String(localized: "\(s.aliases) aliases")) }
        if s.customCommands > 0 {
            parts.append(String(localized: "\(s.customCommands) custom commands"))
        }
        if s.quicklinks > 0 { parts.append(String(localized: "\(s.quicklinks) quicklinks")) }
        if s.windowLayouts > 0 { parts.append(String(localized: "\(s.windowLayouts) window layouts")) }
        if s.windowRooms > 0 { parts.append(String(localized: "\(s.windowRooms) rooms")) }
        if s.customWindowSizes > 0 {
            parts.append(String(localized: "\(s.customWindowSizes) custom window sizes"))
        }
        guard !parts.isEmpty else { return nil }
        return String(localized: "Applied \(parts.formatted(.list(type: .and))).")
    }

    // MARK: - Settings file

    static var settingsFilePath: String {
        (AppPaths.settingsFile().path as NSString).abbreviatingWithTildeInPath
    }

    /// Turning the mirror on over a file that already exists asks which side wins.
    static func setSettingsFileEnabled(_ enabled: Bool, core: AppCore) async {
        guard enabled else { return core.stopSettingsFile() }
        guard FileManager.default.fileExists(atPath: AppPaths.settingsFile().path) else {
            return core.startSettingsFile(importing: false)
        }
        let choice = await core.choose(
            title: String(localized: "Import the existing settings file?"),
            message: String(
                localized: """
                    \(settingsFilePath) already exists. Import applies its settings here; Replace \
                    overwrites it with the current ones.
                    """),
            symbol: importSymbol,
            options: [
                DialogAction(title: String(localized: "Import")),
                DialogAction(title: String(localized: "Replace"), role: .destructive),
                DialogAction(title: String(localized: "Cancel"), role: .cancel)
            ],
            defaultIndex: 0)
        switch choice {
        case 0: core.startSettingsFile(importing: true)
        case 1: core.startSettingsFile(importing: false)
        default: break
        }
    }

    static func revealSettingsFile() {
        AppLauncher.showInFinder(AppPaths.settingsFile())
    }

    /// Asks once about everything in the file that can run or open something later.
    private static func confirmImport(of backup: SettingsBackup, core: AppCore) async -> Bool {
        let commands = backup.customCommands?.count ?? 0
        let shortcuts = backup.hotkeys?.customCommands?.count ?? 0
        let enablesShell =
            backup.settings?.customCommandsEnabled == true && !core.settings.customCommandsEnabled
        let targets = ImportTargets(
            quicklinks: backup.quicklinks ?? [], layouts: backup.windowLayouts ?? [],
            existingQuicklinks: core.quicklinks.quicklinks, existingLayouts: core.windowLayouts.layouts,
            passesSelectedText: backup.settings?.quicklinkPassesSelectedText
                ?? core.settings.quicklinkPassesSelectedText)

        var title: String?
        var paragraphs: [String] = []
        if commands > 0 || shortcuts > 0 {
            title = String(localized: "Import executable commands?")
            paragraphs.append(
                String(
                    localized: """
                        This backup contains \(commands) custom commands and \(shortcuts) global \
                        shortcuts. Custom commands can run arbitrary shell code.
                        """))
        } else if enablesShell {
            title = String(localized: "Turn on Custom Commands?")
            paragraphs.append(
                String(
                    localized: """
                        This backup turns on Custom Commands. The launcher can then run what you type \
                        as a shell command.
                        """))
        }
        if !targets.isEmpty {
            title = title ?? String(localized: "Import quicklinks and layouts?")
            paragraphs.append(targetsText(targets))
        }
        guard let title else { return true }
        paragraphs.append(String(localized: "Only import files you trust."))
        // Red glyph for a real warning, plain button: importing destroys nothing.
        return await core.confirm(
            title: title, message: paragraphs.joined(separator: "\n\n"), symbol: importSymbol,
            confirmTitle: String(localized: "Import"), confirmRole: .standard)
    }

    private static func targetsText(_ targets: ImportTargets) -> String {
        var lines = [String(localized: "It adds quicklinks and layouts that open:")]
        lines += targets.visible.map(targetLine)
        if targets.hiddenCount > 0 {
            lines.append(String(localized: "…and \(targets.hiddenCount) more"))
        }
        return lines.joined(separator: "\n")
    }

    private static func targetLine(_ target: ImportTargets.Target) -> String {
        var line = "• \(target.name): \(target.destination)"
        if let app = target.appBundleID { line += " (\(app))" }
        guard target.risk == .sendsText else { return line }
        return line + " " + String(localized: "— sends your clipboard or selected text")
    }

    private static func dateStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    /// Every import dialog carries the same glyph, so the flow reads as one thing.
    private static let importSymbol = "square.and.arrow.down"
    private static let exportSymbol = "square.and.arrow.up"

    private static func present(
        core: AppCore, title: String, message: String, symbol: String, tone: DialogTone = .danger
    ) async {
        await core.showNotice(title: title, message: message, symbol: symbol, tone: tone)
    }
}
