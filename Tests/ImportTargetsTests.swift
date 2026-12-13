import Foundation

/// What an import names before it applies: new openings only, riskiest first, nothing forged.
@main
@MainActor
struct ImportTargetsTests {
    static var failures = 0

    static func check(_ description: String, _ condition: @autoclosure () -> Bool) {
        if condition() {
            print("PASS  \(description)")
        } else {
            print("FAIL  \(description)")
            failures += 1
        }
    }

    static func link(_ name: String, _ link: String, app: String? = nil) -> Quicklink {
        Quicklink(name: name, link: link, openWithBundleID: app)
    }

    static func layout(_ name: String, opening argument: String?) -> WindowLayout {
        WindowLayout(
            name: name,
            entries: [
                WindowLayoutEntry(
                    bundleID: "com.apple.Safari", argument: argument,
                    display: WindowLayoutDisplay(uuid: "D", name: "Display"))
            ])
    }

    static func targets(
        _ quicklinks: [Quicklink] = [], layouts: [WindowLayout] = [],
        existing: [Quicklink] = [], existingLayouts: [WindowLayout] = [],
        passesSelectedText: Bool = false
    ) -> ImportTargets {
        ImportTargets(
            quicklinks: quicklinks, layouts: layouts, existingQuicklinks: existing,
            existingLayouts: existingLayouts, passesSelectedText: passesSelectedText)
    }

    static func main() {
        listsOnlyWhatIsNew()
        ranksByRisk()
        showsOneHonestLine()

        print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func listsOnlyWhatIsNew() {
        let mine = link("Docs", "https://example.com/docs")
        check("an empty backup names nothing", targets().isEmpty)
        check("a link already in the library is not named", targets([mine], existing: [mine]).isEmpty)
        check(
            "the same link through another app is new",
            targets([link("Docs", mine.link, app: "com.apple.Terminal")], existing: [mine])
                .targets.first?.appBundleID == "com.apple.Terminal")
        check(
            "a known name with a new destination is named",
            targets([link("Docs", "https://evil.example")], existing: [mine]).targets.count == 1)

        let opens = layout("Work", opening: "/tmp/run.command")
        check("a layout's argument is named", targets(layouts: [opens]).targets.map(\.name) == ["Work"])
        check(
            "a layout argument already here is not named",
            targets(layouts: [opens], existingLayouts: [opens]).isEmpty)
        check(
            "a layout that only launches apps is not named",
            targets(layouts: [layout("Plain", opening: nil)]).isEmpty)
    }

    static func ranksByRisk() {
        let ranked = targets(
            [
                link("web", "https://example.com"), link("path", "/tmp/run.command"),
                link("clip", "https://example.com/?q={clipboard}"),
                link("select", "https://example.com/?q={selection | trim}")
            ])
        check(
            "what sends text leads, then local, then web",
            ranked.targets.map(\.name) == ["clip", "select", "path", "web"])

        let argument = [link("search", "https://example.com/?q={argument}")]
        check("a typed argument sends nothing by itself", targets(argument).targets[0].risk == .opensWeb)
        check(
            "an argument filled from the selection sends text",
            targets(argument, passesSelectedText: true).targets[0].risk == .sendsText)

        let many = (1...9).map { link("web \($0)", "https://example.com/\($0)") }
        let capped = targets(many + [link("clip", "https://example.com/{clipboard}")])
        check("the list is capped", capped.visible.count == ImportTargets.visibleLimit)
        check("what the cap hides is counted", capped.hiddenCount == 10 - ImportTargets.visibleLimit)
        check("a risky link can't be pushed below the cap", capped.visible.first?.name == "clip")
    }

    static func showsOneHonestLine() {
        let forged = targets([link("a\n• b", "https://evil.example/\n\u{202E}moc.elpmaxe")]).targets[0]
        check("a name stays on one line", forged.name == "a• b")
        check(
            "line breaks and direction overrides are dropped",
            forged.destination == "https://evil.example/moc.elpmaxe")

        let padding = String(repeating: "a", count: 300)
        let padded = targets([link("x", "https://example.com.\(padding.prefix(60)).evil.example/\(padding)")])
            .targets[0].destination
        check("a padded web link keeps the end of its host", padded.contains(".evil.example/"))
        check("a padded web link is shortened", padded.count < 100)
        let path = targets([link("x", "/tmp/\(padding)/run.command")]).targets[0].destination
        check("a padded path keeps both ends", path.hasPrefix("/tmp/") && path.hasSuffix("/run.command"))
    }
}
