import Foundation

/// What a backup adds that opens something when used later, so the import can name it first.
struct ImportTargets: Equatable, Sendable {
    /// The dialog doesn't scroll, so the rest is counted rather than drawn.
    static let visibleLimit = 6
    private static let textLimit = 80

    /// In the order a reader should worry about them, which is the order they are listed in.
    enum Risk: Int, Comparable, Sendable {
        case sendsText
        case opensLocally
        case opensWeb

        static func < (lhs: Risk, rhs: Risk) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Target: Equatable, Sendable {
        let name: String
        let destination: String
        let appBundleID: String?
        let risk: Risk
    }

    let targets: [Target]

    var isEmpty: Bool { targets.isEmpty }
    var visible: ArraySlice<Target> { targets.prefix(Self.visibleLimit) }
    var hiddenCount: Int { max(0, targets.count - Self.visibleLimit) }

    /// `passesSelectedText` fills a first `{argument}` unasked, so such a link sends text too.
    init(
        quicklinks: [Quicklink], layouts: [WindowLayout],
        existingQuicklinks: [Quicklink], existingLayouts: [WindowLayout],
        passesSelectedText: Bool
    ) {
        let knownLinks = Set(existingQuicklinks.map { Opening($0.link, with: $0.openWithBundleID) })
        let knownArguments = Set(existingLayouts.flatMap(Self.openings).map(\.opening))

        let links = quicklinks.filter {
            !knownLinks.contains(Opening($0.link, with: $0.openWithBundleID))
        }.map { quicklink in
            Target(
                name: quicklink.name, link: quicklink.link, appBundleID: quicklink.openWithBundleID,
                sendsText: QuicklinkTemplate.readsUserText(
                    quicklink.link, passesSelectedText: passesSelectedText))
        }
        // A layout opens its argument as written, so a placeholder in one reads nothing.
        let arguments = layouts.flatMap(Self.openings).filter {
            !knownArguments.contains($0.opening)
        }.map {
            Target(
                name: $0.layout, link: $0.opening.link, appBundleID: $0.opening.appBundleID,
                sendsText: false)
        }
        // Offsets break ties, since `sorted` promises no stable order.
        targets = (links + arguments).enumerated()
            .sorted { ($0.element.risk, $0.offset) < ($1.element.risk, $1.offset) }
            .map(\.element)
    }

    private struct Opening: Hashable {
        let link: String
        let appBundleID: String?

        init(_ link: String, with appBundleID: String?) {
            self.link = link.trimmingCharacters(in: .whitespacesAndNewlines)
            self.appBundleID = appBundleID
        }
    }

    private static func openings(in layout: WindowLayout) -> [(layout: String, opening: Opening)] {
        WindowLayoutEntry.sanitized(layout.entries).compactMap { entry in
            entry.argument.map { (layout.name, Opening($0, with: entry.bundleID)) }
        }
    }

    /// One line, with nothing invisible in it, so a file can't forge a line of the dialog.
    fileprivate static func singleLine(_ text: String) -> String {
        let hidden = CharacterSet.controlCharacters.union(.newlines)
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !hidden.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
    }

    /// A long web link keeps its host, the part a padded link would push out of sight.
    fileprivate static func shortened(_ link: String, host: String?) -> String {
        guard link.count > textLimit else { return link }
        if let host { return String(host.suffix(textLimit)) + "/…" }
        return link.prefix(textLimit / 2) + "…" + link.suffix(textLimit / 2)
    }

    fileprivate static func shortened(name: String) -> String {
        name.count > textLimit / 2 ? name.prefix(textLimit / 2) + "…" : name
    }
}

extension ImportTargets.Target {
    fileprivate init(name: String, link: String, appBundleID: String?, sendsText: Bool) {
        let destination = QuicklinkDestination.detect(link)
        var host: String?
        var isWeb = false
        if case .web(let url)? = destination { (host, isWeb) = (url.host(), true) }
        self.init(
            name: ImportTargets.shortened(name: ImportTargets.singleLine(name)),
            destination: ImportTargets.shortened(ImportTargets.singleLine(link), host: host),
            appBundleID: appBundleID.map(ImportTargets.singleLine),
            risk: sendsText ? .sendsText : isWeb ? .opensWeb : .opensLocally)
    }
}
