import SwiftUI

extension EnvironmentValues {
    /// True when the welcome backdrop should hold still: the system's Reduce Motion or Umbra's
    /// "Disable animation" preference. Set by the backdrop; the background views read this one.
    @Entry var welcomeReduceMotion = false
}

/// What animates behind the welcome page.
enum IDEWelcomeBackground: String, CaseIterable, Identifiable {
    case starfield
    case deepSpace
    case gradientWaves
    case moltenMetal
    case galaxy
    case liquidChrome
    case evilEye
    case pixelSnow
    case particles
    case dotField
    case aeroShards
    case balatro
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .starfield: "Starfield"
        case .deepSpace: "Deep Space"
        case .gradientWaves: "Gradient Waves"
        case .moltenMetal: "Molten Metal"
        case .galaxy: "Galaxy"
        case .liquidChrome: "Liquid Chrome"
        case .evilEye: "Evil Eye"
        case .pixelSnow: "Pixel Snow"
        case .particles: "Particles"
        case .dotField: "Dot Field"
        case .aeroShards: "Aero Shards"
        case .balatro: "Balatro"
        case .none: "None"
        }
    }

    /// Built-in Umbra backgrounds vs React Bits ports.
    var isReactBits: Bool {
        switch self {
        case .gradientWaves, .moltenMetal, .galaxy, .liquidChrome, .evilEye,
             .pixelSnow, .particles, .dotField, .aeroShards:
            true
        case .starfield, .deepSpace, .balatro, .none:
            false
        }
    }
}

/// The welcome page's own colours. Every animated backdrop is drawn for a dark surface (light stars, glowing
/// shaders), so under a light scheme the page keeps the dark palette while one is showing.
enum IDEWelcomePalette {
    static func scheme(for background: IDEWelcomeBackground, under current: IDEUIColorScheme) -> IDEUIColorScheme {
        background == .none || current.isDark ? current : IDEUmbraUIColorScheme.shared
    }

    @MainActor private static var current: IDEUIColorScheme {
        scheme(for: IDEPreferences.shared.welcomeBackground, under: IDEAppearance.scheme)
    }

    @MainActor static var foreground: Color { Color(hex: current.foreground) }
    @MainActor static var muted: Color { Color(hex: current.muted) }
    @MainActor static var accent: Color { Color(hex: current.accent) }
    @MainActor static var surface: Color { Color(hex: current.editor) }
}

struct IDEWelcomeView: View {
    @Environment(IDEWorkspace.self) private var workspace
    @State private var parallax = IDEWelcomeParallax()
    @State private var minHeight: CGFloat?

    var body: some View {
        // The content cannot shrink, so without a scroll view a short editor area (terminal open)
        // would grow the whole root layout past the window instead of clipping.
        ScrollView(.vertical) {
            content
                .frame(minHeight: minHeight)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { minHeight = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): parallax.pointer = location
            case .ended: parallax.pointer = nil
            }
        }
        .background {
            IDEWelcomeBackdrop(
                kind: workspace.preferences.welcomeBackground,
                parallax: parallax,
                animationDisabled: workspace.preferences.welcomeAnimationDisabled || IDEACPUITestLaunch.pausesMotion
            )
        }
    }

    @ViewBuilder private var content: some View {
        if workspace.hasOpenProject {
            IDEWelcomeProjectContent()
        } else {
            startContent
        }
    }

    private var startContent: some View {
        HStack(spacing: 0) {
            Spacer(minLength: IDEAppearance.Spacing.xxl)

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xl) {
                Spacer().frame(height: IDEAppearance.Spacing.xl)
                IDEWelcomeBrandHeader()
                IDEWelcomeActionList(
                    openFile: workspace.openFile,
                    openFolder: workspace.openFolder,
                    cloneRepository: { workspace.promptClone() },
                    cloneFromGitHub: workspace.browseGitHub,
                    newFile: workspace.newFile,
                    newProject: workspace.showNewProject,
                    openAIMode: { workspace.mode.showAIMode() }
                )
                if !workspace.recents.projects.isEmpty || !workspace.recents.files.isEmpty {
                    HStack(alignment: .top, spacing: IDEAppearance.Spacing.xl) {
                        if !workspace.recents.projects.isEmpty {
                            IDEWelcomeRecentProjectsSection(
                                urls: Array(workspace.recents.projects.prefix(8)),
                                onOpen: workspace.recents.openProject,
                                onRemove: workspace.recents.removeProject
                            )
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        if !workspace.recents.files.isEmpty {
                            IDEWelcomeRecentFilesSection(
                                urls: Array(workspace.recents.files.prefix(8)),
                                onOpen: workspace.recents.openFile,
                                onRemove: workspace.recents.removeFile
                            )
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                }
                IDEWelcomeShortcutsGrid()
            }
            .frame(maxWidth: IDEAppearance.Spacing.welcomeMaxWidth, alignment: .leading)

            Spacer(minLength: IDEAppearance.Spacing.xxl)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct IDEWelcomeBrandHeader: View {
    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Label {
                Text("Umbra")
                    .font(IDEAppearance.Typography.brandTitle)
                    .foregroundStyle(IDEWelcomePalette.foreground)
            } icon: {
                IDEWelcomeMark()
            }
            .labelStyle(.titleAndIcon)
        }
    }
}

/// Umbra's mark (`umbra.png`) beside the welcome title. `Bundle.module` holds it under SwiftPM and
/// `Bundle.main` in the Xcode target; the old symbol stays as the fallback if neither has it.
/// Shared with AI mode's Chat greeting.
struct IDEWelcomeMark: View {
    var size: CGFloat = 40
    private static let image: NSImage? = {
        var bundles = [Bundle.main]
        #if SWIFT_PACKAGE
        bundles.append(Bundle.module)
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "umbra", withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
        }
        return nil
    }()

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "text.alignleft")
                .font(.title2)
                .foregroundStyle(IDEWelcomePalette.accent)
        }
    }
}

/// The welcome page of a window that already has a project: the Explorer is beside it, so it
/// leads with the project and what to do next in it, not with how to open one.
private struct IDEWelcomeProjectContent: View {
    @Environment(IDEWorkspace.self) private var workspace

    private var rootURL: URL? { workspace.project.rootURL }

    /// Recent files that live inside this project.
    private var projectFiles: [URL] {
        guard let rootURL else { return [] }
        return IDEProjectRecentFiles.files(in: rootURL, from: workspace.recents.files, limit: 8)
    }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: IDEAppearance.Spacing.xxl)

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xl) {
                Spacer().frame(height: IDEAppearance.Spacing.xl)
                if let rootURL {
                    IDEWelcomeProjectHeader(url: rootURL, branch: workspace.gitStatus.currentBranch)
                }
                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                    IDEWelcomeActionRow(title: "Go to File…", systemImage: "magnifyingglass", menu: .goToFile,
                                        action: workspace.palette.showQuickOpen)
                    IDEWelcomeActionRow(title: "Find in Files…", systemImage: "text.magnifyingglass", menu: .findInFiles,
                                        action: workspace.showFindInFiles)
                    IDEWelcomeActionRow(title: "New File", systemImage: "doc.badge.plus", menu: .newFile, action: workspace.newFile)
                    IDEWelcomeActionRow(title: "Open Terminal", systemImage: "terminal", menu: .toggleTerminal,
                                        action: workspace.terminal.showTerminal)
                    IDEWelcomeActionRow(title: "AI Mode", systemImage: "bubbles.and.sparkles", menu: .aiMode,
                                        action: { workspace.mode.showAIMode(tab: .code) })
                }
                if !projectFiles.isEmpty {
                    VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
                        Text("Recent in This Project")
                            .font(IDEAppearance.Typography.sectionHeader)
                            .foregroundStyle(IDEWelcomePalette.muted)
                            .textCase(.uppercase)
                        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                            ForEach(projectFiles, id: \.path) { url in
                                IDEWelcomeRecentRow(
                                    title: url.lastPathComponent,
                                    systemImage: "doc.text",
                                    path: url.path,
                                    onOpen: { workspace.recents.openFile(url) },
                                    onRemove: { workspace.recents.removeFile(url) }
                                )
                            }
                        }
                    }
                }
                IDEWelcomeShortcutsGrid()
            }
            .frame(maxWidth: IDEAppearance.Spacing.welcomeMaxWidth, alignment: .leading)

            Spacer(minLength: IDEAppearance.Spacing.xxl)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct IDEWelcomeProjectHeader: View {
    let url: URL
    let branch: String?

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Label {
                Text(url.lastPathComponent)
                    .font(IDEAppearance.Typography.brandTitle)
                    .foregroundStyle(IDEWelcomePalette.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "folder.fill")
                    .font(.title2)
                    .foregroundStyle(IDEWelcomePalette.accent)
            }
            .labelStyle(.titleAndIcon)

            HStack(spacing: IDEAppearance.Spacing.sm) {
                if let branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .labelStyle(.titleAndIcon)
                }
                Text((url.path as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(IDEWelcomePalette.muted)
        }
    }
}

private struct IDEWelcomeActionList: View {
    let openFile: () -> Void
    let openFolder: () -> Void
    let cloneRepository: () -> Void
    let cloneFromGitHub: () -> Void
    let newFile: () -> Void
    let newProject: () -> Void
    let openAIMode: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            IDEWelcomeActionRow(title: "Open Folder…", systemImage: "folder", menu: .openFolder, action: openFolder)
            IDEWelcomeActionRow(title: "Open File…", systemImage: "doc", menu: .openFile, action: openFile)
            IDEWelcomeActionRow(title: "Clone Repository…", systemImage: "arrow.down.circle", action: cloneRepository)
            IDEWelcomeActionRow(title: "Clone from GitHub…", systemImage: "arrow.down.circle.dotted", action: cloneFromGitHub)
            IDEWelcomeActionRow(title: "New Project…", systemImage: "shippingbox", action: newProject)
            IDEWelcomeActionRow(title: "New File", systemImage: "doc.badge.plus", menu: .newFile, action: newFile)
            IDEWelcomeActionRow(title: "AI Mode", systemImage: "bubbles.and.sparkles", menu: .aiMode, action: openAIMode)
        }
    }
}

private struct IDEWelcomeActionRow: View {
    let title: String
    let systemImage: String
    var shortcut: String?
    let action: () -> Void

    @State private var isHovering = false

    init(title: String, systemImage: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.action = action
    }

    /// A row that is also a menu item shows the key that item has in the current keymap.
    init(title: String, systemImage: String, menu command: IDEMenuCommand, action: @escaping () -> Void) {
        self.init(
            title: title, systemImage: systemImage,
            shortcut: IDEMenuShortcuts.displayString(for: command), action: action
        )
    }

    /// Translucent so the welcome backdrop shows through, tinted with the foreground color so it
    /// stays visible on any scheme.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: IDEAppearance.Radius.card, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: IDEAppearance.Spacing.md) {
                IDEWelcomeRowLabel(title: title, systemImage: systemImage)
                    .font(IDEAppearance.Typography.body)
                    .foregroundStyle(IDEWelcomePalette.foreground)
                Spacer(minLength: 0)
                if let shortcut {
                    Text(shortcut)
                        .font(IDEAppearance.Typography.monoCaption)
                        .foregroundStyle(IDEWelcomePalette.muted)
                }
            }
            .padding(.horizontal, IDEAppearance.Spacing.md)
            .padding(.vertical, IDEAppearance.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(IDEWelcomePalette.foreground.opacity(isHovering ? 0.14 : 0.08), in: shape)
            .overlay(shape.strokeBorder(IDEWelcomePalette.foreground.opacity(0.12), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityHint(shortcut.map { "Keyboard shortcut \($0)" } ?? "")
    }
}

/// Icon and title of a welcome row. SF Symbols differ in width and height, and `Label` follows them: the
/// titles started at four different places and the New File row was taller. The icon gets a fixed slot.
private struct IDEWelcomeRowLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.sm) {
            Image(systemName: systemImage)
                .frame(width: IDEAppearance.IconSize.welcomeRowSlot, height: 0)
                .accessibilityHidden(true)
            Text(title)
        }
    }
}

private struct IDEWelcomeRecentProjectsSection: View {
    let urls: [URL]
    let onOpen: (URL) -> Void
    let onRemove: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text("Recent Projects")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEWelcomePalette.muted)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                ForEach(urls, id: \.path) { url in
                    IDEWelcomeRecentRow(
                        title: url.lastPathComponent,
                        systemImage: "folder",
                        path: url.path,
                        onOpen: { onOpen(url) },
                        onRemove: { onRemove(url) }
                    )
                }
            }
        }
    }
}

private struct IDEWelcomeRecentFilesSection: View {
    let urls: [URL]
    let onOpen: (URL) -> Void
    let onRemove: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text("Recent Files")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEWelcomePalette.muted)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                ForEach(urls, id: \.path) { url in
                    IDEWelcomeRecentRow(
                        title: url.lastPathComponent,
                        systemImage: "doc.text",
                        path: url.path,
                        onOpen: { onOpen(url) },
                        onRemove: { onRemove(url) }
                    )
                }
            }
        }
    }
}

private struct IDEWelcomeRecentRow: View {
    let title: String
    let systemImage: String
    let path: String
    let onOpen: () -> Void
    let onRemove: () -> Void

    @State private var isHovering = false

    private let removeButtonSide: CGFloat = 14

    var body: some View {
        HStack(spacing: IDEAppearance.Spacing.xs) {
            Button(action: onOpen) {
                IDEWelcomeRowLabel(title: title, systemImage: systemImage)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(IDEWelcomeLinkButtonStyle())

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: IDEAppearance.IconSize.closeGlyph, weight: .bold))
                    .foregroundStyle(
                        isHovering ? IDEWelcomePalette.foreground : IDEWelcomePalette.muted
                    )
                    .frame(width: removeButtonSide, height: removeButtonSide)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovering ? 1 : 0)
            .accessibilityLabel("Remove \(title) from recents")
        }
        .onHover { isHovering = $0 }
        .help(path)
    }
}

private struct IDEWelcomeShortcutsGrid: View {
    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.sm) {
            Text("Shortcuts")
                .font(IDEAppearance.Typography.sectionHeader)
                .foregroundStyle(IDEWelcomePalette.muted)
                .textCase(.uppercase)

            LazyVGrid(
                columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                alignment: .leading,
                spacing: IDEAppearance.Spacing.xs
            ) {
                IDEWelcomeShortcutCell(command: .goToFile, action: "Go to File")
                IDEWelcomeShortcutCell(command: .commandPalette, action: "Command Palette")
                IDEWelcomeShortcutCell(command: .goToLine, action: "Go to Line")
                IDEWelcomeShortcutCell(command: .goToSymbol, action: "Go to Symbol")
                IDEWelcomeShortcutCell(command: .find, action: "Find")
                IDEWelcomeShortcutCell(command: .findInFiles, action: "Find in Files")
            }
        }
    }
}

/// One line of the shortcut list. A command with no key in this keymap is left out.
private struct IDEWelcomeShortcutCell: View {
    let command: IDEMenuCommand
    let action: String

    var body: some View {
        if let keys = IDEMenuShortcuts.displayString(for: command) {
            HStack(spacing: IDEAppearance.Spacing.sm) {
                Text(keys)
                    .font(IDEAppearance.Typography.monoCaption)
                    .foregroundStyle(IDEWelcomePalette.muted)
                    .frame(minWidth: 40, alignment: .leading)
                Text(action)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEWelcomePalette.muted)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct IDEWelcomeLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(
                configuration.isPressed
                    ? IDEWelcomePalette.accent
                    : IDEWelcomePalette.foreground
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, IDEAppearance.Spacing.tight)
            .contentShape(Rectangle())
    }
}

/// Pointer position for the welcome backdrops' parallax. A plain reference rather than
/// observed state: the backdrops redraw every frame anyway, so a mouse move shouldn't
/// invalidate the welcome view's body.
@MainActor
final class IDEWelcomeParallax {
    /// Pointer location in the welcome view, `nil` once it leaves.
    var pointer: CGPoint?
    /// Eased pointer position, -1...1 per axis from the center.
    private(set) var current = CGVector.zero
    private var lastTime: Double?

    /// Moves `current` toward the pointer, frame-rate independently.
    func advance(to time: Double, in size: CGSize) -> CGVector {
        var target = CGVector.zero
        if let pointer, size.width > 0, size.height > 0 {
            target.dx = min(max(pointer.x / size.width * 2 - 1, -1), 1)
            target.dy = min(max(pointer.y / size.height * 2 - 1, -1), 1)
        }
        let dt = lastTime.map { min(max(time - $0, 0), 0.1) } ?? 0
        lastTime = time
        let blend = 1 - exp(-dt * 4)
        current.dx += (target.dx - current.dx) * blend
        current.dy += (target.dy - current.dy) * blend
        return current
    }
}

/// Twinkling, slowly drifting starfield behind the welcome page. A Canvas port of a
/// three-layer fragment shader (small dots, medium and big four-point sparkles), with
/// stars laid out once per size instead of hashed per pixel, so a frame costs a few
/// hundred fills. Layers shift away from the pointer by depth (parallax). Holds still
/// under Reduce Motion and while the window isn't active.
struct IDEWelcomeStarfield: View {
    let parallax: IDEWelcomeParallax
    @Environment(\.welcomeReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var stars: [Star] = []

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { timeline in
            Canvas { context, size in
                let time = isPaused ? 0 : timeline.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 3600)
                let tilt = isPaused ? .zero : parallax.advance(to: time, in: size)
                Self.draw(stars, in: &context, size: size, time: time, tilt: tilt)
            }
        }
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            stars = Self.makeStars(in: size)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var isPaused: Bool {
        reduceMotion || controlActiveState == .inactive
    }

    struct Star {
        enum Kind { case small, medium, big }

        let kind: Kind
        let position: CGPoint
        /// Random in 0...1; drives brightness and twinkle phase.
        let seed: Double
    }

    private static let drift = CGVector(dx: 10, dy: 3.5)
    /// Margin wrapped stars travel through, so big sparkles don't pop at the edges.
    private static let wrapMargin: CGFloat = 40

    private static func rand(_ x: Double, _ y: Double) -> Double {
        let value = sin(x * 12.9898 + y * 78.233) * 43758.5453123
        return value - value.rounded(.down)
    }

    static func makeStars(in size: CGSize) -> [Star] {
        guard size.width > 0, size.height > 0 else { return [] }
        var stars: [Star] = []
        func scatter(_ kind: Star.Kind, cell: CGFloat, amount: Double) {
            let columns = Int((size.width / cell).rounded(.up))
            let rows = Int((size.height / cell).rounded(.up))
            for row in 0..<rows {
                for column in 0..<columns {
                    let value = rand(Double(column), Double(row) + cell)
                    guard value > 1 - amount else { continue }
                    let seed = (value - (1 - amount)) / amount
                    let jitter = CGPoint(
                        x: rand(Double(row), Double(column) * 3.1) * 0.6 + 0.2,
                        y: rand(Double(column) * 7.3, Double(row)) * 0.6 + 0.2
                    )
                    stars.append(Star(
                        kind: kind,
                        position: CGPoint(x: (CGFloat(column) + jitter.x) * cell, y: (CGFloat(row) + jitter.y) * cell),
                        seed: seed
                    ))
                }
            }
        }
        scatter(.small, cell: 9, amount: 0.09)
        scatter(.medium, cell: 20, amount: 0.01)
        scatter(.big, cell: 100, amount: 0.02)
        return stars
    }

    static func draw(_ stars: [Star], in context: inout GraphicsContext, size: CGSize, time: Double, tilt: CGVector) {
        context.blendMode = .plusLighter
        let width = size.width + wrapMargin * 2
        let height = size.height + wrapMargin * 2
        for star in stars {
            // Nearer (bigger) layers drift faster, like the shader's per-layer slow factors.
            let slow: Double
            let depth: CGFloat
            switch star.kind {
            case .small: slow = 8; depth = 4
            case .medium: slow = 6; depth = 10
            case .big: slow = 2; depth = 24
            }
            let x = (star.position.x + wrapMargin + drift.dx * time / slow - tilt.dx * depth).truncatingRemainder(dividingBy: width)
            let y = (star.position.y + wrapMargin + drift.dy * time / slow - tilt.dy * depth).truncatingRemainder(dividingBy: height)
            let center = CGPoint(x: x - wrapMargin, y: y - wrapMargin)

            switch star.kind {
            case .small:
                let brightness = star.seed * (0.85 * sin(time * star.seed * 5 + 720 * star.seed) + 0.95)
                let opacity = min(max(brightness, 0), 1) * 0.8
                guard opacity > 0.02 else { continue }
                let side: CGFloat = star.seed > 0.85 ? 1.5 : 1
                context.fill(
                    Path(CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)),
                    with: .color(.white.opacity(opacity))
                )
            case .medium, .big:
                let twinkle = 0.9 + 0.2 * sin(time * 8 + star.seed * 45)
                let radius: CGFloat = star.kind == .big ? 14 : 6
                drawSparkle(in: &context, at: center, radius: radius * twinkle, intensity: twinkle * twinkle - 0.25)
            }
        }
    }

    /// A four-point star with concave sides, the shape the shader's `1 / (|dx| * |dy|)`
    /// falloff draws, plus a small glowing core.
    private static func drawSparkle(in context: inout GraphicsContext, at center: CGPoint, radius: CGFloat, intensity: Double) {
        let pinch = radius * 0.08
        var path = Path()
        path.move(to: CGPoint(x: center.x, y: center.y - radius))
        path.addQuadCurve(to: CGPoint(x: center.x + radius, y: center.y), control: CGPoint(x: center.x + pinch, y: center.y - pinch))
        path.addQuadCurve(to: CGPoint(x: center.x, y: center.y + radius), control: CGPoint(x: center.x + pinch, y: center.y + pinch))
        path.addQuadCurve(to: CGPoint(x: center.x - radius, y: center.y), control: CGPoint(x: center.x - pinch, y: center.y + pinch))
        path.addQuadCurve(to: CGPoint(x: center.x, y: center.y - radius), control: CGPoint(x: center.x - pinch, y: center.y - pinch))
        path.closeSubpath()
        let glow = Gradient(colors: [.white.opacity(intensity), .white.opacity(intensity * 0.35), .clear])
        context.fill(path, with: .radialGradient(glow, center: center, startRadius: 0, endRadius: radius))

        let core = radius * 0.22
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - core, y: center.y - core, width: core * 2, height: core * 2)),
            with: .radialGradient(
                Gradient(colors: [.white.opacity(intensity), .clear]),
                center: center, startRadius: 0, endRadius: core
            )
        )
    }
}

#Preview {
    IDEWelcomeView()
        .environment(IDEWorkspace())
        .preferredColorScheme(IDEAppearance.preferredColorScheme)
}
