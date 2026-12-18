import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Within the Ollin module the bare name `Color` is the framework's own color
// value type, so the explicit color declarations below say `SwiftUI.Color`.
// (Contextual `.white`/`.purple`/… still resolve against those typed positions,
// so they need no qualification.)

// The inspector surface shared by the live host's sidebar and the standalone
// "Show FPS" detached panel: a monitor card (identity · clock · stats) and a
// parameter list. Built once here so the docked sidebar and the floating panel
// render the same thing and can never drift. Colors follow the system
// appearance — no in-app theme switch — so semantic colors and `Material` do
// the light/dark work automatically; the few literal tokens below are the
// designed accents (the clock readout, the status colors).

// MARK: - Status

/// The lifecycle state shown as a small dot-and-label chip. The live host maps
/// its watcher state onto the first three; the detached panel (no watcher) uses
/// `.running`.
public enum InspectorStatus: Equatable, Sendable {
    /// Nothing is in flight: the host watches its file, or waits for the
    /// next evaluation.
    case watching
    /// A compile the host waits on is running.
    case compiling
    /// The code is on stage as a plain build and its optimized build is
    /// still compiling (two-speed evaluation): a compile is running, but
    /// nothing is being waited for.
    case optimizing
    /// The plain build stays on stage for good: the optimized build of the
    /// same text failed to compile or did not load, which the host said on
    /// standard error. The sketch runs the same code, slower.
    case plainBuild
    /// The last evaluation did not compile or load; the sketch before it
    /// keeps running.
    case error
    /// The sketch's `setup()` threw, and the sketch is held on it.
    case setupFailed
    /// A user shader does not compile; the sketch runs without it.
    case shaderError
    case running

    var label: String {
        switch self {
        case .watching: return "Watching"
        case .compiling: return "Compiling…"   // the transient states take the ellipsis
        case .optimizing: return "Optimizing…"
        case .plainBuild: return "Plain build"
        case .error: return "Compile error"
        case .setupFailed: return "setup() failed"
        case .shaderError: return "Shader error"
        case .running: return "Running"
        }
    }

    var tint: SwiftUI.Color {
        switch self {
        case .watching, .running: return OllinInspector.green
        case .compiling, .optimizing, .plainBuild: return OllinInspector.amber
        case .error, .setupFailed, .shaderError: return OllinInspector.red
        }
    }

    /// The chip's text color: muted for the steady states, tinted for the
    /// alerts. Optimizing and the kept plain build are muted: the sketch is
    /// already on stage, and only the dot says a compile is still running,
    /// or that the one on stage is the slower build.
    var labelColor: SwiftUI.Color {
        switch self {
        case .watching, .running, .optimizing, .plainBuild: return .secondary
        case .compiling: return OllinInspector.amber
        case .error, .setupFailed, .shaderError: return OllinInspector.red
        }
    }

    var pulses: Bool { self == .compiling || self == .optimizing }
}

// MARK: - Tokens & helpers

extension View {
    /// A click on the bare surface of an inspector ends whatever typing is going
    /// on in it: the seed box, a value pill, the caption field.
    ///
    /// AppKit leaves a text field first responder until another one takes over,
    /// so without this a field clicked once holds the keyboard until a second
    /// field is clicked. A control under the click still wins (a button runs,
    /// a field takes the focus); only a click on nothing reaches this.
    public func endsTypingOnBackgroundTap() -> some View {
        #if os(macOS)
        contentShape(SwiftUI.Rectangle())
            .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
        #else
        self
        #endif
    }
}

/// Design tokens that aren't covered by semantic colors, plus the timecode
/// formatter. Resolved per `ColorScheme` so the card matches the spec in both
/// appearances.
public enum OllinInspector {
    // The status colors are the system semantics (AppKit dynamic colors), so
    // they adapt per appearance: dark resolves to the values the design speced
    // (#30D158 / #FF9F0A-ish / #FF453A) and light gets the correct, less
    // fluorescent variants — hard-coding the dark hexes had light mode showing
    // dark-palette neon.
    #if os(macOS)
    public static let green = SwiftUI.Color(nsColor: .systemGreen)
    public static let amber = SwiftUI.Color(nsColor: .systemOrange)
    public static let red = SwiftUI.Color(nsColor: .systemRed)
    #else
    public static let green = SwiftUI.Color(uiColor: .systemGreen)
    public static let amber = SwiftUI.Color(uiColor: .systemOrange)
    public static let red = SwiftUI.Color(uiColor: .systemRed)
    #endif

    /// The brand accent: the slider tint, the frame counter, the ring spinner,
    /// the `@Param` mention in the empty state. One token so they can't drift.
    public static let accent = SwiftUI.Color.purple

    /// The inspector surface width — the live host's docked sidebar and the
    /// detached panel share it, keeping the two a true 1:1.
    public static let sidebarWidth: CGFloat = 296

    /// Shared opacity for the host chrome's frosted tints — the live host's sidebar
    /// scrim and reload toast, and the standalone stats panel — so they read as one
    /// translucency. The tint's alpha over the material blur: higher is more opaque.
    public static let chromeTintOpacity: Double = 0.55

    /// The title-bar gradient from the design tokens (dark `#2B2B2D`→`#262628`,
    /// light `#E6E6E8`→`#EDEDEF`).
    public static func titleBarGradient(for scheme: ColorScheme) -> LinearGradient {
        let top: SwiftUI.Color, bottom: SwiftUI.Color
        if scheme == .dark {
            top = SwiftUI.Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255)
            bottom = SwiftUI.Color(red: 0x26 / 255, green: 0x26 / 255, blue: 0x28 / 255)
        } else {
            top = SwiftUI.Color(red: 0xE6 / 255, green: 0xE6 / 255, blue: 0xE8 / 255)
            bottom = SwiftUI.Color(red: 0xED / 255, green: 0xED / 255, blue: 0xEF / 255)
        }
        return LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom)
    }

    /// The hairline separator color from the design tokens (`--sep`): dark
    /// `rgba(255,255,255,0.085)`, light `rgba(0,0,0,0.09)`. The card-internal
    /// rules use it; exposed so the live host draws the same window-chrome
    /// hairlines (under the title bar, at the sidebar's edge).
    public static func separator(for scheme: ColorScheme) -> SwiftUI.Color {
        Palette.resolve(scheme).separator
    }

    /// `HH:MM:SS.x` — the clock hero. Tenths match the ~4 Hz stats refresh.
    public static func timecode(_ seconds: Double) -> String {
        let s = max(0, seconds)
        let h = Int(s) / 3600
        let m = (Int(s) / 60) % 60
        let sec = Int(s) % 60
        let tenths = Int((s - floor(s)) * 10)
        return String(format: "%02d:%02d:%02d.%d", h, m, sec, tenths)
    }

    /// The card colors for one appearance, so a host's own card sits beside
    /// the shipped ones without restating them.
    public struct Palette {
        public let cardFill: SwiftUI.Color
        public let cardStroke: SwiftUI.Color
        public let fieldFill: SwiftUI.Color
        public let fieldStroke: SwiftUI.Color
        public let separator: SwiftUI.Color
        public let textTertiary: SwiftUI.Color
        public let readout: SwiftUI.Color

        public static func resolve(_ scheme: ColorScheme) -> Palette {
            if scheme == .dark {
                return Palette(
                    cardFill: .white.opacity(0.055),
                    cardStroke: .white.opacity(0.07),
                    fieldFill: .white.opacity(0.08),
                    fieldStroke: .white.opacity(0.10),
                    separator: .white.opacity(0.085),
                    textTertiary: .white.opacity(0.34),
                    readout: SwiftUI.Color(red: 0xE8 / 255, green: 0xE2 / 255, blue: 0xF2 / 255))
            } else {
                return Palette(
                    cardFill: .white,
                    cardStroke: .black.opacity(0.07),
                    fieldFill: .black.opacity(0.045),
                    fieldStroke: .black.opacity(0.10),
                    separator: .black.opacity(0.09),
                    textTertiary: .black.opacity(0.32),
                    readout: SwiftUI.Color(red: 0x3A / 255, green: 0x2B / 255, blue: 0x4A / 255))
            }
        }
    }
}

/// A thin 0.5pt rule in the card's separator color.
struct Hairline: View {
    let palette: OllinInspector.Palette
    var axis: Axis = .horizontal
    var body: some View {
        SwiftUI.Rectangle()
            .fill(palette.separator)
            .frame(width: axis == .vertical ? 0.5 : nil,
                   height: axis == .horizontal ? 0.5 : nil)
    }
}

// MARK: - Status chip

/// A dot-and-label status chip (`● Watching`). Used in the live host's toolbar
/// and the detached panel's header. The compiling pulse is driven by the symbol-effect
/// system (`isActive:` starts and stops it per state change), so it works on
/// every compile — a hand-rolled `repeatForever` keyed on local state only
/// fired the first time, leaving later compiles a static dimmed dot.
public struct StatusChip: View {
    let status: InspectorStatus

    public init(status: InspectorStatus) { self.status = status }

    public var body: some View {
        HStack(spacing: 6) {
            SwiftUI.Image(systemName: "circle.fill")
                .font(.system(size: 7))
                .foregroundStyle(status.tint)
                .shadow(color: status.tint.opacity(0.6), radius: 3.5)
                .symbolEffect(.pulse, options: .repeating, isActive: status.pulses)
            Text(status.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(status.labelColor)
        }
    }
}

// MARK: - Monitor card

/// Identity for the card header: the source filename and its folder. The folder
/// is optional (its line is dropped when nil), as is the leading `icon`: pass
/// `nil` to omit it (e.g. the standalone panel names the app, not a file).
///
/// `Equatable` so the card's identity block, factored into its own view, is
/// skipped by SwiftUI on every `FrameStats` tick that leaves the identity
/// unchanged (the common case between sketch reloads).
public struct MonitorIdentity: Equatable {
    var name: String
    var folder: String?
    var icon: String?
    public init(name: String, folder: String? = nil, icon: String? = "doc") {
        self.name = name
        self.folder = folder
        self.icon = icon
    }
}

/// The centerpiece: a card of stacked tiers, an identity row (filename · path,
/// with a Frame counter cell on the right; just the one cell, a second squeezed
/// the identity block illegibly), the big centered timecode clock, one cell
/// grid (FPS · Canvas · a cell per drawing path in use · Draws · Passes ·
/// Batches, filling rows four at a time), and the CPU/GPU cost bars. Cells
/// carry facts, the bars carry time, and no number appears in two places.
/// Driven by a live `FrameStats`, so it updates a few times a second as the
/// sketch runs.
///
/// Each tier is its own `View` so a tick only re-renders the readouts that
/// changed: the static identity block stays put while the clock and strip
/// advance, instead of the whole card re-evaluating behind one boundary.
public struct MonitorCardView: View {
    let identity: MonitorIdentity
    let stats: FrameStats
    let reloads: Int?
    let clockSize: CGFloat

    @SwiftUI.Environment(\.colorScheme) private var scheme

    /// `reloads` is the host's hot-swap count; the live hosts pass it and get
    /// a Reloads cell in the grid, the standalone panel and the gallery have
    /// no such number and leave it nil (no cell).
    public init(identity: MonitorIdentity, stats: FrameStats, reloads: Int? = nil,
                clockSize: CGFloat = 30) {
        self.identity = identity
        self.stats = stats
        self.reloads = reloads
        self.clockSize = clockSize
    }

    private var palette: OllinInspector.Palette { .resolve(scheme) }

    public var body: some View {
        VStack(spacing: 0) {
            MonitorIdentityRow(identity: identity, frameCount: stats.frameCount)
            Hairline(palette: palette)
            MonitorClockRow(time: stats.time, clockSize: clockSize)
            Hairline(palette: palette)
            MonitorStatStrip(stats: stats, reloads: reloads)
            Hairline(palette: palette)
            MonitorCostRow(stats: stats)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// The static identity block: icon · filename over the optional folder line, with
/// the (often truncated) path shown in full on hover. Its own view so the live
/// `FrameStats` tick re-renders the readouts around it without redrawing this;
/// `MonitorIdentity` is `Equatable`, so SwiftUI skips it when it hasn't changed.
private struct IdentityBlock: View {
    let identity: MonitorIdentity

    @SwiftUI.Environment(\.colorScheme) private var scheme
    private var palette: OllinInspector.Palette { .resolve(scheme) }

    /// The full path, shown as a tooltip on the (often truncated) block.
    private var fullPath: String {
        if let folder = identity.folder { return "\(folder)/\(identity.name)" }
        return identity.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let icon = identity.icon {
                    SwiftUI.Image(systemName: icon)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textTertiary)
                }
                Text(identity.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            if let folder = identity.folder {
                Text(folder)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 9)
        .padding(.leading, 13)
        .padding(.trailing, 12)   // keep the path off the Frame-cell separator
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(fullPath)           // hover the truncated path to see it in full
    }
}

/// The card's top tier: the static `IdentityBlock` beside a live Frame counter
/// cell. Only the frame count ticks, so the identity block is left alone.
private struct MonitorIdentityRow: View {
    let identity: MonitorIdentity
    let frameCount: Int

    @SwiftUI.Environment(\.colorScheme) private var scheme
    private var palette: OllinInspector.Palette { .resolve(scheme) }

    var body: some View {
        HStack(spacing: 0) {
            IdentityBlock(identity: identity)

            HStack(spacing: 0) {
                Hairline(palette: palette, axis: .vertical)
                MonitorCell(value: "\(frameCount)", label: "Frame",
                            valueColor: OllinInspector.accent, palette: palette)
                    // A width floor so the identity row doesn't shift each time
                    // the running frame count gains a digit.
                    .frame(minWidth: 56)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A centered value-over-label cell (a monospaced readout above tiny caps),
/// used for the header's Frame counter.
private struct MonitorCell: View {
    let value: String
    let label: String
    let valueColor: SwiftUI.Color
    let palette: OllinInspector.Palette

    var body: some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(valueColor)
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.3)
                .textCase(.uppercase)
                .foregroundStyle(palette.textTertiary)
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
    }
}

/// The big centered timecode clock.
private struct MonitorClockRow: View {
    let time: Double
    let clockSize: CGFloat

    @SwiftUI.Environment(\.colorScheme) private var scheme
    private var palette: OllinInspector.Palette { .resolve(scheme) }

    var body: some View {
        Text(OllinInspector.timecode(time))
            .font(.system(size: clockSize, weight: .medium, design: .monospaced))
            .tracking(0.5)
            .foregroundStyle(palette.readout)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }
}

/// The cell grid: FPS and Canvas, one cell per drawing path the sketch uses
/// (SDF instances, triangle vertices, point splats, GPU particles), then the
/// Draws · Passes · Batches counts, each its own value-over-label cell so no
/// readout joins several numbers and truncates. Cells fill hairline-separated
/// rows four at a time, the last row taking the remainder (eight cells run
/// 4+4, seven run 4+3), so a path-heavy sketch grows a row rather than
/// squeezing. A path's cell stays once it has appeared: a simulation whose
/// particle count dips to zero for a frame must not reshuffle the grid. The
/// set clears when the frame counter restarts (a reload).
///
/// Every cell ticks with the live `FrameStats`, so it reads the object directly
/// rather than threading scalars through; per-property observation still
/// re-renders only on a change. No time appears here: milliseconds belong to
/// the cost bars below, so a number is never shown twice.
private struct MonitorStatStrip: View {
    let stats: FrameStats
    let reloads: Int?

    @SwiftUI.Environment(\.colorScheme) private var scheme
    private var palette: OllinInspector.Palette { .resolve(scheme) }

    /// The drawing paths whose cells have earned a place this run (see above).
    @State private var seenPaths: Set<GeometryPath> = []

    private enum GeometryPath: CaseIterable {
        case sdf, tri, pts, particles
    }

    private var canvasLabel: String {
        let w = Int(stats.canvasWidth.rounded()), h = Int(stats.canvasHeight.rounded())
        guard w > 0, h > 0 else { return noReadingYet }
        return w == h ? "\(w)²" : "\(w)×\(h)"
    }

    private func count(of path: GeometryPath) -> Int {
        switch path {
        case .sdf: stats.sdfCount
        case .tri: stats.vertexCount
        case .pts: stats.pointCount
        case .particles: stats.particleCount
        }
    }

    private func cell(for path: GeometryPath) -> FactCell {
        func detail(_ n: Int, _ one: String, _ many: String) -> String {
            (n == 1 ? "1 \(one)" : "\(n) \(many)") + " this frame."
        }
        let n = count(of: path)
        return switch path {
        case .sdf:
            FactCell(value: compactCount(n, hasData: stats.hasData), label: "SDF",
                     detail: detail(n, "instanced SDF shape", "instanced SDF shapes"))
        case .tri:
            FactCell(value: compactCount(n, hasData: stats.hasData), label: "Tri",
                     detail: detail(n, "tessellated triangle vertex", "tessellated triangle vertices"))
        case .pts:
            FactCell(value: compactCount(n, hasData: stats.hasData), label: "Pts",
                     detail: detail(n, "3D point-cloud splat", "3D point-cloud splats"))
        case .particles:
            FactCell(value: compactCount(n, hasData: stats.hasData), label: "Particles",
                     detail: detail(n, "GPU particle", "GPU particles"))
        }
    }

    private var drawDetail: String {
        let p = stats.profile
        var parts: [String] = []
        func add(_ n: Int, _ name: String) { if n > 0 { parts.append("\(n) \(name)") } }
        add(p.sdfInstances, "instanced SDF shapes")
        add(p.triangleVertices, "fill vertices")
        add(p.fringeVertices, "stroke vertices")
        add(p.meshVertices, "mesh vertices")
        add(p.glyphVertices, "glyph vertices")
        add(p.imageVertices, "image vertices")
        add(p.fieldQuads, "SDF fields")
        add(p.pointSplats, "point splats")
        add(p.particles, "particles")
        add(p.clipVertices, "clip vertices")
        add(p.computeDispatches, "compute dispatches")
        let body = parts.isEmpty ? "nothing" : parts.joined(separator: ", ")
        return "\(p.drawCalls) draw calls carrying \(body)."
    }

    private var passDetail: String {
        "\(stats.profile.passes) render passes: the canvas and the present, plus every "
            + "effects layer, filter, shadow map, and probe bake the frame asked for."
    }

    private var batchDetail: String {
        "\(stats.profile.batches) recorded runs. A run breaks whenever the pipeline, blend mode, "
            + "texture, or clip level changes, so many runs against few shapes means state is "
            + "changing per shape."
    }

    /// One submitted-work cell. The label follows the count into the singular,
    /// so a frame with one of something does not read "1 draws".
    private func countCell(_ count: Int, _ one: String, _ many: String,
                           detail: String) -> FactCell {
        FactCell(value: compactCount(count, hasData: stats.hasData),
                 label: count == 1 ? one : many, detail: detail)
    }

    /// The grid's cells for this tick: the two fixed facts, the active paths in
    /// a fixed order, then the three counts. With no path yet, one placeholder
    /// Geometry cell keeps the grid from reading as though the sketch draws
    /// nothing.
    private var cells: [FactCell] {
        var cells = [
            FactCell(value: stats.hasData ? String(format: "%.0f", stats.fps) : noReadingYet,
                     label: "FPS", valueColor: OllinInspector.green),
            FactCell(value: canvasLabel, label: "Canvas"),
        ]
        let active = GeometryPath.allCases.filter { seenPaths.contains($0) || count(of: $0) > 0 }
        if active.isEmpty {
            cells.append(FactCell(
                value: stats.hasData ? "0" : noReadingYet, label: "Geometry",
                detail: "Geometry this frame: nothing yet on any drawing path "
                    + "(SDF shapes, triangle vertices, point-cloud splats, GPU particles)."))
        } else {
            cells.append(contentsOf: active.map(cell(for:)))
        }
        cells.append(countCell(stats.profile.drawCalls, "Draw", "Draws", detail: drawDetail))
        cells.append(countCell(stats.profile.passes, "Pass", "Passes", detail: passDetail))
        cells.append(countCell(stats.profile.batches, "Batch", "Batches", detail: batchDetail))
        if let reloads {
            cells.append(FactCell(
                value: "\(reloads)", label: reloads == 1 ? "Reload" : "Reloads",
                detail: reloads == 1
                    ? "1 hot code swap since this session opened."
                    : "\(reloads) hot code swaps since this session opened."))
        }
        return cells
    }

    /// The cells filled into rows of four, the last row taking the remainder
    /// (eight cells run 4+4, seven run 4+3), each row sharing its width equally.
    private var rows: [[FactCell]] {
        let cells = cells
        return stride(from: 0, to: cells.count, by: 4).map {
            Array(cells[$0 ..< min($0 + 4, cells.count)])
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            let rows = rows
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Hairline(palette: palette) }
                HStack(spacing: 0) {
                    ForEach(row) { cell in
                        if cell.id != row.first?.id {
                            Hairline(palette: palette, axis: .vertical)
                        }
                        MonitorFactCell(cell: cell, palette: palette)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = stats.gpuNotice {
                Hairline(palette: palette)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SwiftUI.Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(OllinInspector.amber)
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
        }
        .onChange(of: stats.frameCount) { previous, current in
            if current < previous { seenPaths.removeAll() }
            let active = GeometryPath.allCases.filter { count(of: $0) > 0 }
            if !seenPaths.isSuperset(of: active) { seenPaths.formUnion(active) }
        }
    }
}

/// A count shortened past a thousand (31k, 1M) so a busy frame keeps its cell.
private func compactCount(_ n: Int, hasData: Bool) -> String {
    guard hasData else { return noReadingYet }
    if n >= 1_000_000 { return "\(n / 1_000_000)M" }
    if n >= 1_000 { return "\(n / 1_000)k" }
    return "\(n)"
}

/// One fact for the cell rows: a value over its label, an optional accent
/// color, and an optional hover explanation. Identified by the label, which is
/// unique across the card.
private struct FactCell: Identifiable {
    let value: String
    let label: String
    var valueColor: SwiftUI.Color = .primary
    var detail: String?
    var id: String { label }
}

/// The shared cell: a monospaced value over tiny caps, evenly sharing its row
/// (`maxWidth: .infinity`, even padding) so a short value doesn't strand in an
/// oversized column. Both the fact strip and the counts row are built from it.
private struct MonitorFactCell: View {
    let cell: FactCell
    let palette: OllinInspector.Palette

    var body: some View {
        let content = VStack(spacing: 3) {
            Text(cell.value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(cell.valueColor)
            Text(cell.label)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.3)
                .textCase(.uppercase)
                .foregroundStyle(palette.textTertiary)
        }
        .lineLimit(1)
        // Shrink rather than clip when a value outgrows its column;
        // no fixedSize here, or the scale factor can never engage.
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity)
        if let detail = cell.detail {
            content.help(detail)
        } else {
            content
        }
    }
}

// MARK: - Cost row

/// The "no reading yet" placeholder the card already shows before the first
/// frame. Spelled as an escape so the source carries no em dash while the UI
/// keeps the glyph the rest of the card uses.
private let noReadingYet = "\u{2014}"

/// The profiler tier of the card: two bars answering "which side is the frame
/// waiting on". This is the one place milliseconds appear on the card, so the
/// cell grid above never repeats a number the bars already carry.
///
/// The bars are drawn against the same scale, the frame's own period, so their
/// lengths can be compared by eye: the longer one is the bottleneck, and a short
/// pair means the sketch has headroom. They are deliberately *not* stacked into
/// one bar, since the CPU builds frame N while the GPU is still drawing N-1, and
/// a stack would read as though the two times added up.
private struct MonitorCostRow: View {
    let stats: FrameStats

    @SwiftUI.Environment(\.colorScheme) private var scheme
    private var palette: OllinInspector.Palette { .resolve(scheme) }

    /// The frame period the bars are scaled against. It never rounds below the
    /// numbers it has to hold, so a bar cannot overflow its track.
    private var budgetMS: Double {
        let period = stats.fps > 0 ? 1000 / stats.fps : 16.7
        return max(period, stats.profile.cpuMS, stats.profile.gpuMS, 1)
    }

    private func ms(_ value: Double) -> String {
        stats.hasData ? String(format: "%.1f", value) : noReadingYet
    }

    private var cpuDetail: String {
        let p = stats.profile
        return String(format: """
            CPU: %.2f ms drawing (your sketch, including tessellation) \
            + %.2f ms encoding the GPU commands.
            Waiting for the display: %.2f ms, which is headroom rather than work.
            """, p.cpuDrawMS, p.cpuEncodeMS, p.waitMS)
    }

    private var gpuDetail: String {
        String(format: """
            GPU: %.2f ms of a %.1f ms frame. Measured from the device's own \
            timestamps, one frame behind, so it lags a sudden change by a frame.
            """, stats.profile.gpuMS, budgetMS)
    }

    var body: some View {
        VStack(spacing: 7) {
            costBar(icon: "cpu", value: stats.profile.cpuMS,
                    tint: OllinInspector.accent, label: "CPU")
                .help(cpuDetail)
            costBar(icon: "memorychip", value: stats.profile.gpuMS,
                    tint: OllinInspector.green, label: "GPU")
                .help(gpuDetail)
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 10)
    }

    /// One labeled bar: icon and name, a track filled to the share of the frame
    /// this side took, and the number in milliseconds.
    private func costBar(icon: String, value: Double,
                         tint: SwiftUI.Color, label: String) -> some View {
        HStack(spacing: 6) {
            SwiftUI.Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(palette.textTertiary)
                .frame(width: 13)
                .accessibilityHidden(true)
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.3)
                .foregroundStyle(palette.textTertiary)
                .frame(width: 24, alignment: .leading)
            GeometryReader { geo in
                let fraction = stats.hasData ? min(1, max(0, value / budgetMS)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.fieldFill)
                    Capsule().fill(tint).frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 5)
            Text(ms(value))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(width: 30, alignment: .trailing)
            Text("ms")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.textTertiary)
        }
    }

}

// MARK: - Parameters

/// What the parameters list offers under its cards: writing the parameters the user
/// turned back into the `@Param` lines that declared them, so a good set
/// outlives the run instead of being typed back by hand.
///
/// A host supplies it, since only a host knows which file the sketch was
/// compiled from and whether it may be written to; a surface without one (the
/// detached panel, the examples gallery) simply shows no button.
public struct ParamSaveAction {
    /// What the button reads, naming where the values land
    /// ("Save parameters to Sketch.swift").
    public let title: String
    /// A number the host changes when what its last save said has stopped
    /// being so by some route the list cannot see (the save was undone in
    /// the host's own editor, or redone). The sentence under the button goes
    /// when it changes; a host with no such route leaves it at zero.
    public let revision: Int
    /// Write them, and hand back the one line to show underneath (what landed,
    /// and the first parameter that could not), or `nil` to say nothing. It runs on
    /// the main thread, where the button is pressed and the parameters are read.
    public let perform: @MainActor () -> String?

    public init(title: String, revision: Int = 0, perform: @escaping @MainActor () -> String?) {
        self.title = title
        self.revision = revision
        self.perform = perform
    }
}

/// What the parameters list offers for putting values back: which rows were
/// turned in this run (they show a mark beside their name), and the call that
/// puts some of them, or every parameter, back to the values their `@Param`
/// lines declare. A host supplies it, since only a host keeps the tuned set
/// across reloads; a surface without one (the detached panel, the examples
/// gallery) shows no marks and offers no reset.
public struct ParamResetAction {
    /// The names of the parameters turned in this run.
    public let tuned: Set<String>
    /// Put these parameters back, or every parameter for `nil`. It runs on the
    /// main thread, where the rows are read.
    public let perform: @MainActor ([String]?) -> Void

    public init(tuned: Set<String>, perform: @escaping @MainActor ([String]?) -> Void) {
        self.tuned = tuned
        self.perform = perform
    }
}

/// What a folded group remembers: whether a sketch's disclosure section was
/// left open. Only a group the user has toggled writes a key, so an untouched
/// one keeps its declared start (closed). Package-visible so tests can drive
/// it with their own defaults suite instead of the standard one.
package enum ParamFoldMemory {
    package nonisolated static func key(sketch: String, group: String) -> String {
        "OllinInspector.foldedGroup.\(sketch).\(group)"
    }

    /// What the sketch remembers for `group`, or `nil` while it was never toggled.
    package nonisolated static func isOpen(sketch: String, group: String,
                                           defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: key(sketch: sketch, group: group)) as? Bool
    }

    package nonisolated static func setOpen(_ open: Bool, sketch: String, group: String,
                                            defaults: UserDefaults = .standard) {
        defaults.set(open, forKey: key(sketch: sketch, group: group))
    }
}

/// The parameter groups: for each group a header over a card of control rows,
/// or an empty state when the sketch declares no `@Param` parameters. The control in
/// each row follows the parameter's type (slider, stepper, toggle, menu, color
/// well); `@Param(group:)` names a section, and parameters without one lead under
/// the default "Parameters" header. A group declared `.folded` renders as a
/// disclosure section that starts closed; opening it is remembered under
/// `sketchName`, so it stays how it was left. `onChange` reports edits (as the
/// param's persistable `ParamStored`) so a host can carry them across reloads;
/// the row writes the value into the live `Param` regardless, so a standalone
/// panel can leave it a no-op and still tune live.
public struct ParametersListView: View {
    let parameters: [ParamHandle]
    let onChange: (String, ParamStored) -> Void
    let save: ParamSaveAction?
    let reset: ParamResetAction?
    /// The identity folded-group state is remembered under (the name the host's
    /// monitor card shows), or `nil` to remember nothing between runs.
    let sketchName: String?

    @SwiftUI.Environment(\.colorScheme) private var scheme
    @SwiftUI.Environment(\.undoManager) private var undoManager

    /// What the rows' edits and the resets are written down in, so the
    /// window's Undo puts a value back (`ParamUndoJournal`).
    @State private var journal = ParamUndoJournal()

    /// The rows whose show-rule currently fails, seeded at init and re-polled by
    /// the body's task, so a rule flipping mid-run moves the list.
    @State private var hiddenIDs: Set<String>
    /// The folded groups currently open. Seeded from what the sketch remembers,
    /// and re-seeded when a reload or a host switch hands the view new parameters.
    @State private var openFoldedGroups: Set<String>
    /// What the last save said, kept until a value is turned by hand or put
    /// back: a refusal names the parameter it could not write, which is worth
    /// reading twice, but once a value moves the sentence describes values
    /// that are no longer the ones showing.
    @State private var saveNote = ParamSaveNote()

    public init(parameters: [ParamHandle],
                sketchName: String? = nil,
                onChange: @escaping (String, ParamStored) -> Void = { _, _ in },
                save: ParamSaveAction? = nil,
                reset: ParamResetAction? = nil) {
        self.parameters = parameters
        self.sketchName = sketchName
        self.onChange = onChange
        self.save = save
        self.reset = reset
        _hiddenIDs = State(initialValue: Self.hiddenIDs(in: parameters))
        _openFoldedGroups = State(initialValue: Self.rememberedOpenGroups(in: parameters, sketch: sketchName))
    }

    private var palette: OllinInspector.Palette { .resolve(scheme) }

    /// The host's reset, which also takes the save's sentence away and is
    /// written down as one undo step, wherever it is pressed from (a row's
    /// mark or menu, a group card, the footer).
    private var noteClearingReset: ParamResetAction? {
        reset.map { reset in
            ParamResetAction(tuned: reset.tuned) { names in
                saveNote.changed()
                journal.resetting(names) { reset.perform(names) }
            }
        }
    }

    /// Hand the journal this pass's parameters, host, and undo manager. Done
    /// on every pass of the body, so an undo long after the edit reads the
    /// parameters a reload brought and the host's present turned set.
    ///
    /// What the journal is handed holds the save's sentence and the host's
    /// two calls, never this view: the view holds the journal, and a journal
    /// that held the view back would outlive the list, its steps still on
    /// the window's undo manager with nothing left to undo into.
    private func briefJournal() {
        let note = $saveNote
        let onChange = onChange
        // The reset as the journal runs it while undoing: the save's
        // sentence goes, and nothing is written down a second time.
        let reset = reset.map { reset in
            ParamResetAction(tuned: reset.tuned) { names in
                note.wrappedValue.changed()
                reset.perform(names)
            }
        }
        journal.adopt(parameters: parameters, sketch: sketchName,
                      onChange: { name, stored in
                          note.wrappedValue.changed()
                          onChange(name, stored)
                      },
                      reset: reset, undoManager: undoManager)
    }

    /// The ids of the rows whose `show(when:_:)` rule currently fails.
    package nonisolated static func hiddenIDs(in parameters: [ParamHandle]) -> Set<String> {
        Set(parameters.lazy.filter { !$0.isShown }.map(\.id))
    }

    /// The handles split into sections with the hidden rows left out: the
    /// ungrouped parameters first (under the default header), then each named group
    /// in order of first declaration. A group whose rows are all hidden drops
    /// its whole card. A section is folded when any of its rows declares
    /// `group: .folded(…)`; the default group never folds. Package-visible so
    /// tests can drive the split without a view.
    package nonisolated static func visibleSections(of parameters: [ParamHandle], hiding hidden: Set<String>)
        -> [(title: String, handles: [ParamHandle], isFolded: Bool)] {
        var order: [String?] = []
        var byGroup: [String?: [ParamHandle]] = [:]
        for handle in parameters where !hidden.contains(handle.id) {
            if byGroup[handle.group] == nil { order.append(handle.group) }
            byGroup[handle.group, default: []].append(handle)
        }
        if let i = order.firstIndex(of: nil), i != 0 {
            order.remove(at: i)
            order.insert(nil, at: 0)
        }
        return order.map { key in
            let handles = byGroup[key]!
            let isFolded = key != nil && handles.contains { $0.groupIsFolded }
            return (key ?? "Parameters", handles, isFolded)
        }
    }

    /// The folded groups this sketch remembers leaving open. An untouched group
    /// keeps its declared start (closed); with no `sketch` nothing is remembered.
    /// Package-visible so tests can drive it with their own defaults suite.
    package nonisolated static func rememberedOpenGroups(in parameters: [ParamHandle], sketch: String?,
                                                         defaults: UserDefaults = .standard) -> Set<String> {
        guard let sketch else { return [] }
        var open: Set<String> = []
        for handle in parameters where handle.groupIsFolded {
            guard let group = handle.group, !open.contains(group) else { continue }
            if ParamFoldMemory.isOpen(sketch: sketch, group: group, defaults: defaults) == true {
                open.insert(group)
            }
        }
        return open
    }

    private var sections: [(title: String, handles: [ParamHandle], isFolded: Bool)] {
        Self.visibleSections(of: parameters, hiding: hiddenIDs)
    }

    public var body: some View {
        let _ = briefJournal()
        if parameters.isEmpty {
            section(title: "Parameters") { emptyState }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(sections, id: \.title) { group in
                    let tuned = tunedNames(in: group.handles)
                    if group.isFolded {
                        foldedSection(title: group.title, tuned: tuned) { card(for: group.handles) }
                    } else {
                        section(title: group.title, tuned: tuned) { card(for: group.handles) }
                    }
                }
                if save != nil || reset != nil { footer }
            }
            .environment(\.paramReset, noteClearingReset)
            // The host says its last save no longer stands as the sentence
            // tells it (undone in its editor, or redone).
            .onChange(of: save?.revision) { saveNote.changed() }
            // The visibility poll, on the rows' own 100ms sync-pull cadence.
            // Keyed on the handle identities so a reload's fresh params restart
            // it (the old task would keep reading the swapped-out sketch's parameters).
            .task(id: parameters.map { ObjectIdentifier($0.param) }) {
                // Fresh parameters mean a fresh sketch (a reload, or a host switching
                // sketches in place), so the folded state re-reads what that
                // sketch remembers rather than carrying the old one's over.
                openFoldedGroups = Self.rememberedOpenGroups(in: parameters, sketch: sketchName)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    let hidden = Self.hiddenIDs(in: parameters)
                    if hidden != hiddenIDs { hiddenIDs = hidden }
                    journal.observe()
                }
            }
            #if os(macOS)
            // Where the list's column is, so the Colors panel a color row
            // opens is moved off it.
            .background(ColorPanelAnchor())
            #endif
        }
    }

    /// The names in `handles` the host records as turned, in card order, or
    /// none where no host keeps that record.
    private func tunedNames(in handles: [ParamHandle]) -> [String] {
        guard let reset else { return [] }
        return handles.map(\.name).filter(reset.tuned.contains)
    }

    private func section(title: String, tuned: [String] = [],
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.4)
                    .textCase(.uppercase)
                    .foregroundStyle(palette.textTertiary)
                Spacer(minLength: 0)
                groupReset(tuned)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 7)

            content()
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    /// A folded group's section: the same header as a button with a chevron,
    /// the card under it only while open. Toggling remembers per sketch.
    private func foldedSection(title: String, tuned: [String] = [],
                               @ViewBuilder content: () -> some View) -> some View {
        let isOpen = openFoldedGroups.contains(title)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    toggleFoldedGroup(title)
                } label: {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.4)
                            .textCase(.uppercase)
                        SwiftUI.Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(palette.textTertiary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                groupReset(tuned)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, isOpen ? 7 : 0)

            if isOpen {
                content()
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
    }

    private func toggleFoldedGroup(_ title: String) {
        let opensNow = !openFoldedGroups.contains(title)
        withAnimation(.easeOut(duration: 0.15)) {
            if opensNow {
                openFoldedGroups.insert(title)
            } else {
                openFoldedGroups.remove(title)
            }
        }
        if let sketchName {
            ParamFoldMemory.setOpen(opensNow, sketch: sketchName, group: title)
        }
    }

    private func card(for handles: [ParamHandle]) -> some View {
        // If any row in the card carries an icon, every row reserves the icon
        // gutter so the labels stay aligned down the card.
        let gutter = handles.contains { $0.icon != nil }
        return VStack(spacing: 0) {
            ForEach(Array(handles.enumerated()), id: \.element.id) { index, handle in
                if index > 0 { Hairline(palette: palette) }
                ParamRow(handle: handle, palette: palette, iconGutter: gutter,
                         onChange: { stored in
                             saveNote.changed()
                             // Before the host hears of it: whether the row
                             // was already turned is part of what undo
                             // puts back.
                             journal.edited(handle.name, to: stored,
                                            wasTuned: reset?.tuned.contains(handle.name) ?? true)
                             onChange(handle.name, stored)
                         })
                    .environment(\.paramTyping) { journal.hold(handle.name, $0) }
                    .id(ObjectIdentifier(handle.param))   // reset state on reload
            }
        }
    }

    /// A group card's own reset, shown once one of its rows is turned: the
    /// header's trailing word, in the accent the tuned marks use, so the eye
    /// reads it as the marks' sum. Nothing where no row is turned, so an
    /// untouched card keeps its plain header.
    @ViewBuilder private func groupReset(_ tuned: [String]) -> some View {
        if reset != nil, !tuned.isEmpty {
            Button("Reset") { noteClearingReset?.perform(tuned) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(OllinInspector.accent)
                .help("Put this group's turned parameters back to the values their @Param lines declare.")
        }
    }

    /// The actions under the cards: put the values you turned into the sketch
    /// that declared them, and put every parameter back to what it declares.
    /// What a save says afterwards names each parameter it could not write,
    /// and stays until a value is turned or put back, since after that it
    /// describes values that are no longer the ones showing. It is a footer at the
    /// end of the list: a rule sets it apart from the parameters above (it
    /// acts on all of them and is not one), the system's own push buttons sit
    /// centered under it, and it scrolls with the list rather than pinning,
    /// so a sketch with one parameter does not pay for it. A full-width
    /// accent box read louder than the rows it serves, plain text did not read
    /// as a button at all, and a tinted band behind the button read as one
    /// more card.
    private var footer: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                if let save {
                    Button(save.title) {
                        saveNote.saved(save.perform())
                    }
                    .help("Write the parameters you changed into the @Param lines they were declared on.")
                }
                if reset != nil {
                    Button("Reset all") {
                        noteClearingReset?.perform(nil)
                    }
                    .help("Put every parameter back to the value its @Param line declares. The sketch keeps running, with no reload and no setup().")
                }
            }
            .buttonStyle(.bordered)

            if let text = saveNote.text {
                Text(text)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .padding(.horizontal, 12)
        .overlay(alignment: .top) { Hairline(palette: palette) }
    }

    private var emptyState: some View {
        VStack(spacing: 9) {
            SwiftUI.Image(systemName: "slider.horizontal.3")
                .font(.system(size: 17))
                .foregroundStyle(palette.textTertiary)
                .frame(width: 34, height: 34)
                .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text("No parameters")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Add \(Text("@Param").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(OllinInspector.accent)) properties to your sketch to tune them live.")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 200)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
    }
}

/// One parameter row, dispatched on the control kind the value type implies.
private struct ParamRow: View {
    let handle: ParamHandle
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @SwiftUI.Environment(\.paramReset) private var reset

    /// The row offers a Reset in its context menu wherever a host can put a
    /// value back; the keyframe diamond keeps its own menu, since the nearer
    /// one wins under the pointer.
    var body: some View {
        if let reset {
            control.contextMenu {
                Button("Reset") { reset.perform([handle.name]) }
            }
        } else {
            control
        }
    }

    @ViewBuilder private var control: some View {
        switch handle.control {
        case .slider(let control):
            SliderParamRow(handle: handle, control: control, palette: palette,
                           iconGutter: iconGutter, onChange: onChange)
        case .stepper(let control):
            StepperParamRow(handle: handle, control: control, palette: palette,
                            iconGutter: iconGutter, onChange: onChange)
        case .toggle(let control):
            ToggleParamRow(handle: handle, control: control, palette: palette,
                           iconGutter: iconGutter, onChange: onChange)
        case .menu(let control):
            MenuParamRow(handle: handle, control: control, palette: palette,
                         iconGutter: iconGutter, onChange: onChange)
        case .colorWell(let control):
            ColorParamRow(handle: handle, control: control, palette: palette,
                          iconGutter: iconGutter, onChange: onChange)
        case .vector(let control):
            VectorParamRow(handle: handle, control: control, palette: palette,
                           iconGutter: iconGutter, onChange: onChange)
        case .vector3(let control):
            Vector3ParamRow(handle: handle, control: control, palette: palette,
                            iconGutter: iconGutter, onChange: onChange)
        case .rectangle(let control):
            RectangleParamRow(handle: handle, control: control, palette: palette,
                              iconGutter: iconGutter, onChange: onChange)
        case .insets(let control):
            InsetsParamRow(handle: handle, control: control, palette: palette,
                           iconGutter: iconGutter, onChange: onChange)
        case .range(let control):
            RangeParamRow(handle: handle, control: control, palette: palette,
                          iconGutter: iconGutter, onChange: onChange)
        case .text(let control):
            TextParamRow(handle: handle, control: control, palette: palette,
                         iconGutter: iconGutter, onChange: onChange)
        case .swatches(let control):
            SwatchesParamRow(handle: handle, control: control, palette: palette,
                             iconGutter: iconGutter, onChange: onChange)
        case .graph(let control):
            CurveParamRow(handle: handle, control: control, palette: palette,
                          iconGutter: iconGutter, onChange: onChange)
        case .bars(let control):
            BarsParamRow(handle: handle, control: control, palette: palette,
                         iconGutter: iconGutter, onChange: onChange)
        }
    }
}

/// Where a new color lands on a swatch strip, and which one the row selects
/// after: the far end of a palette (taking the color already there, since a
/// palette's blocks say nothing about where a new one belongs), or the middle
/// of a ramp's widest gap, taking the color the band already shows there so the
/// picture does not jump when a stop is added.
func swatchStripAdding(to stops: [ParamControl.Swatches.Stop], blocks: Bool,
                       sample: (Double) -> Color)
    -> (stops: [ParamControl.Swatches.Stop], selected: Int) {
    var stops = stops
    if blocks {
        stops.append(.init(position: 1, color: stops.last?.color ?? .white))
        return (stops, stops.count - 1)
    }
    // The middle of the widest gap, and the color the band shows there. The
    // sampled color has sixteen digits a channel as it comes, and lands on
    // the picked grid, as a stop colored by hand does.
    let place = middleOfTheWidestGap(between: stops.map(\.position))
    let sampled = sample(place)
    let color = Color(red: ParamNumberText.picked(sampled.red), green: ParamNumberText.picked(sampled.green),
                      blue: ParamNumberText.picked(sampled.blue), alpha: ParamNumberText.picked(sampled.alpha))
    let index = stops.firstIndex { $0.position > place } ?? stops.count
    stops.insert(.init(position: place, color: color), at: index)
    return (stops, index)
}

/// The bridge between a sketch's `Color` and SwiftUI's, both ways, through
/// sRGB. Shared by the color well and the swatch strip.
private func swiftUIColor(_ color: Color) -> SwiftUI.Color {
    SwiftUI.Color(.sRGB, red: color.red, green: color.green, blue: color.blue,
                  opacity: color.alpha)
}

/// A color chosen in the system's picker, as the parameter holds it. Each
/// channel lands on the picked-color grid (`ParamNumberText.picked`), the way
/// a dragged number lands on its own: the panel hands over sixteen digits a
/// channel, the sketch would hold all of them, and a save writes the number
/// held.
private func ollinColor(_ color: SwiftUI.Color) -> Color? {
    #if os(macOS)
    guard let converted = NSColor(color).usingColorSpace(.sRGB) else { return nil }
    return Color(red: ParamNumberText.picked(converted.redComponent),
                 green: ParamNumberText.picked(converted.greenComponent),
                 blue: ParamNumberText.picked(converted.blueComponent),
                 alpha: ParamNumberText.picked(converted.alphaComponent))
    #else
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
    return Color(red: ParamNumberText.picked(Double(r)), green: ParamNumberText.picked(Double(g)),
                 blue: ParamNumberText.picked(Double(b)), alpha: ParamNumberText.picked(Double(a)))
    #endif
}

/// The leading label of a row: the optional SF Symbol icon (or its reserved
/// gutter, so labels align down a card that mixes both) and the display name.
private struct ParamRowLabel: View {
    let handle: ParamHandle
    let palette: OllinInspector.Palette
    let iconGutter: Bool

    @SwiftUI.Environment(\.paramReset) private var reset

    /// What resting the pointer on the name shows: the sketch's `help:` when
    /// it gave one, under the whole name when the name may be trimmed (a long
    /// label can still be cut beside a control that cannot give way); the
    /// whole name alone when it may be trimmed; nothing otherwise.
    private var tooltip: String {
        let mayBeTrimmed = handle.label.count > 12
        switch (handle.help, mayBeTrimmed) {
        case (let help?, true): return handle.label + "\n" + help
        case (let help?, false): return help
        case (nil, true): return handle.label
        case (nil, false): return ""
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            if let icon = handle.icon {
                SwiftUI.Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textTertiary)
                    .frame(width: 18)
            } else if iconGutter {
                SwiftUI.Color.clear.frame(width: 18, height: 1)
            }
            Text(handle.label)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .help(tooltip)
            // The tuned mark: a dot in the accent after the name, only on a
            // row the host recorded as turned, and a click puts the value
            // back. A dot rather than a glyph, so it reads as a state (the
            // way an unsaved document's does) and not as one more control.
            if let reset, reset.tuned.contains(handle.name) {
                Button {
                    reset.perform([handle.name])
                } label: {
                    SwiftUI.Circle()
                        .fill(OllinInspector.accent)
                        .frame(width: 5, height: 5)
                        .frame(width: 14, height: 14)
                        .contentShape(SwiftUI.Rectangle())
                }
                .buttonStyle(.plain)
                .help("Turned in this run. Click to put it back to the value its @Param line declares.")
                .accessibilityLabel("Put \(handle.label) back")
            }
        }
    }
}

/// The timeline a host carries, when it carries one. Injected by the live
/// host so every parameter row grows its keyframe diamond; everywhere else it is
/// `nil` and the rows show nothing (the gallery is a showcase, and hosts
/// without a transport have no playhead to key against).
private struct AutomationTimelineKey: EnvironmentKey {
    static let defaultValue: TimelineModel? = nil
}

extension EnvironmentValues {
    package var automationTimeline: TimelineModel? {
        get { self[AutomationTimelineKey.self] }
        set { self[AutomationTimelineKey.self] = newValue }
    }
}

/// The reset action a host carries, when it carries one: which rows were
/// turned and the call that puts them back. Injected by the parameters list
/// so every row's label can show the mark and every row's menu can offer the
/// reset without each row kind threading it through; `nil` wherever a surface
/// keeps no tuned record (the gallery, the detached panel), where rows show
/// nothing. Computed rather than stored, since the action holds a closure.
private struct ParamResetKey: EnvironmentKey {
    static var defaultValue: ParamResetAction? { nil }
}

/// What a field tells its row's undo step: `true` when it takes its first
/// key, `false` when it commits. A field writes the parameter as it is typed
/// in, and this is what keeps a number typed slowly one step. Set per row,
/// so a field never needs to know whose it is.
private struct ParamTypingKey: EnvironmentKey {
    static var defaultValue: (@MainActor (Bool) -> Void)? { nil }
}

extension EnvironmentValues {
    var paramReset: ParamResetAction? {
        get { self[ParamResetKey.self] }
        set { self[ParamResetKey.self] = newValue }
    }

    fileprivate var paramTyping: (@MainActor (Bool) -> Void)? {
        get { self[ParamTypingKey.self] }
        set { self[ParamTypingKey.self] = newValue }
    }
}

/// The per-parameter keyframe affordance: hollow when nothing drives the parameter, the
/// accent diamond when a track does. A click places a key at the playhead
/// with the value the parameter holds (on a key already there, it re-keys a
/// changed value and takes an unchanged key away), so the loop is: scrub,
/// adjust the parameter, click the diamond. It sits at the trailing edge of
/// every row, so the marks make one column down the inspector whatever the
/// width of the control beside them. Hidden wherever no timeline is injected,
/// and, with the panel closed, on every parameter nothing drives yet, so the
/// marks come with the panel rather than crowding every sketch's rows.
struct KeyframeDiamond: View {
    let handle: ParamHandle
    let palette: OllinInspector.Palette

    @SwiftUI.Environment(\.automationTimeline) private var timeline

    var body: some View {
        if let timeline, timeline.showsMark(for: handle.name) {
            // The playhead, the edit counter, and the automation version are
            // what re-render this on a scrub, an edit, or a track the sketch
            // wrote itself; the automation itself is not observable.
            let _ = timeline.editCount
            let _ = timeline.playhead
            let _ = timeline.automationVersion
            let hasTrack = timeline.hasTrack(named: handle.name)
            let onKey = timeline.hasKeyAtPlayhead(named: handle.name)
            let ruled = timeline.rule(param: handle.name) != nil
            let takesRule = TimelineModel.takesRule(handle)
            Button {
                timeline.toggleKey(param: handle.name)
            } label: {
                // A rule shows the function mark rather than a diamond, so the
                // eye can tell a parameter worked out from one written down.
                SwiftUI.Image(systemName: ruled ? "function" : hasTrack ? "diamond.fill" : "diamond")
                    .font(.system(size: ruled ? 9.5 : 8.5, weight: .semibold))
                    .foregroundStyle(hasTrack ? OllinInspector.accent : palette.textTertiary)
                    .frame(width: 22, height: 22)
                    .background(onKey ? OllinInspector.accent.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(SwiftUI.Rectangle())
            }
            .buttonStyle(.plain)
            // The 22pt target carries ~7pt of padding around the 8.5pt glyph;
            // taking it back on both sides leaves the row's own spacing as the
            // gap to the control and puts the glyph's own edge on the row's
            // trailing edge, where the controls end, so the row keeps the
            // margin it had before the mark joined it. Tied to the frame
            // above and to `KeyframeDiamondGap`: change one, change all.
            .padding(.horizontal, -7)
            .help(ruled
                  ? "A rule drives this parameter: edit it in the row, or right-click to remove it"
                  : onKey
                  ? "On a key: click to take it away, or to re-key it with the value you set"
                  : hasTrack
                  ? "Place a key at the playhead holding this value"
                  : takesRule
                  ? "Start a track with a key at the playhead, or right-click to write a rule"
                  : "Start a track with a key at the playhead")
            .contextMenu {
                if ruled {
                    Button("Remove Rule") { timeline.removeRule(param: handle.name) }
                } else if hasTrack {
                    Button("Remove Track") { timeline.removeTrack(named: handle.name) }
                } else if takesRule {
                    Button("Write a Rule") { timeline.beginRule(param: handle.name) }
                }
            }
        }
    }
}

/// The width a diamond takes at the end of a row, for a second line of fields
/// to end under the first. Nothing wherever the diamond itself is nothing.
struct KeyframeDiamondGap: View {
    let handle: ParamHandle

    @SwiftUI.Environment(\.automationTimeline) private var timeline

    var body: some View {
        if let timeline {
            let _ = timeline.editCount
            let _ = timeline.automationVersion
            if timeline.showsMark(for: handle.name) {
                SwiftUI.Color.clear.frame(width: 8, height: 1)
            }
        }
    }
}

/// An editable mono value pill that also *scrubs*: drag horizontally across it
/// to change the value (hold Option for a fine adjust, Shift to step on round
/// marks), or click once to type, and then the up and down arrows step it (with
/// the same two keys). How far each of those goes is `ParamStepping`'s. The
/// pill shows the resize cursor so the drag invites itself.
///
/// Typing follows `ParamNumberEdit`: the text is the typist's until Return,
/// Tab, or a click away commits it (clamped to `range`), and Escape puts the
/// starting value back. The pill reads the value with its trailing zeros taken
/// off (`ParamNumberText.display`), and a scrub lands on the drag's grid, so
/// what it leaves reads as a person would have typed it.
///
/// While the field is being scrubbed or has keyboard focus it flips
/// `isInteracting` so the owning row parks its sync pull.
private struct ScrubbableField: View {
    @Binding var value: Double
    /// The range, the step, and how far a drag or an arrow moves the value.
    let stepping: ParamStepping
    @Binding var isInteracting: Bool
    let palette: OllinInspector.Palette
    /// A tiny leading tag inside the pill (the "x"/"y" of a vector field).
    var prefix: String? = nil
    /// Whether a typed value inside `range` may show before the commit. The
    /// min/max pair turns down one that would cross its other end, which would
    /// otherwise move a field nobody is typing in.
    var previews: (Double) -> Bool = { _ in true }

    /// The value under the pointer when the scrub began; nil while not scrubbing.
    @State private var scrubBase: Double?
    @State private var edit = ParamNumberEdit()
    @FocusState private var isTyping: Bool
    @SwiftUI.Environment(\.paramTyping) private var typing

    var body: some View {
        let pill = HStack(spacing: 4) {
            if let prefix {
                Text(prefix)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    // Pinned, or the paired-pill row's tight HStack compresses
                    // this (the only flexible child) to zero width and the tag
                    // silently vanishes; the fields hold their floor either way.
                    .fixedSize()
            }
            TextField("", text: typedText)
                .textFieldStyle(.plain)
                .focused($isTyping)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 12, design: .monospaced))
                .autocorrectionDisabled()
                // Hug the number (don't stretch across the row) so the pill is
                // compact and content-sized, matching the design's value field.
                .fixedSize(horizontal: true, vertical: false)
                // A floor so short values stay ~uniform; the prefixed (paired)
                // pills take a smaller one since the tag shares their row.
                .frame(minWidth: prefix == nil ? 42 : 34, alignment: .trailing)
                // Return commits and keeps the keys, so the next value can be
                // typed straight over the last.
                .onSubmit(commit)
                // The arrows step the value from whatever the box holds, a
                // number half typed included, and keep the keys.
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    nudge(press.key == .upArrow ? 1 : -1, pace: Self.pace(press.modifiers))
                    return .handled
                }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
        .overlay { scrubSurface }
        .onChange(of: isTyping) { _, typing in
            // Losing the keys (Tab, a click away) commits, as Return does.
            if !typing { commit() }
            isInteracting = typing || scrubBase != nil
        }
        #if os(macOS)
        return pill.onExitCommand {
            if let original = edit.cancel() { value = original }
            typing?(false)
            isTyping = false
        }
        #else
        return pill
        #endif
    }

    /// The field's text: the value, read plainly, until a key is typed, and
    /// from then until the commit, exactly what was typed. A number that reads
    /// and sits in range goes to the value as it is typed, so the canvas
    /// follows; the clamp and step the row applies to it never come back here.
    private var typedText: Binding<String> {
        Binding(
            get: { edit.text(for: value) },
            set: { text in
                // The field hands back the text it already shows as it takes
                // or gives up the keys; only a real edit starts a draft.
                guard text != edit.text(for: value) else { return }
                // From the first key to the commit is one undo step.
                typing?(true)
                if let shown = edit.type(text, over: value, in: stepping.range, accepts: previews) { value = shown }
            })
    }

    private func commit() {
        if let committed = edit.commit(in: stepping.range) { value = committed }
        typing?(false)
    }

    /// An arrow: what was typed so far is committed first, so "12" and an up
    /// arrow is the next mark past 12.
    private func nudge(_ direction: Int, pace: ParamStepping.Pace) {
        let start = edit.commit(in: stepping.range) ?? value
        typing?(false)
        value = stepping.nudged(start, by: direction, pace: pace)
    }

    /// Option refines, Shift takes round marks; Option wins when both are held.
    private static func pace(_ modifiers: EventModifiers) -> ParamStepping.Pace {
        modifiers.contains(.option) ? .fine : modifiers.contains(.shift) ? .coarse : .plain
    }

    /// The transparent layer that owns the drag. It sits over the text field
    /// until the field has focus, so a plain click falls through to typing (the
    /// tap gesture hands focus over) while any horizontal drag scrubs.
    ///
    /// It stays in the tree while the field is being typed in, switched off
    /// rather than removed: a view taken out from under the pointer never gets
    /// to put the cursor it set back, and the resize cursor then followed the
    /// pointer around the whole screen until another view set its own.
    private var scrubSurface: some View {
        SwiftUI.Color.clear
            .contentShape(SwiftUI.Rectangle())
            // The cursor shape is a desk affordance: there is no pointer to
            // change on glass.
            #if os(macOS)
            .pointerStyle(isTyping ? nil : .columnResize)
            #endif
            .allowsHitTesting(!isTyping)
            .onTapGesture { isTyping = true }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        if scrubBase == nil {
                            scrubBase = value
                            isInteracting = true
                        }
                        guard let base = scrubBase else { return }
                        // Option refines the drag, Shift steps it on round
                        // marks. A finger carries no modifier, so a touch drag
                        // runs at the plain rate.
                        #if os(macOS)
                        let flags = NSEvent.modifierFlags
                        let pace: ParamStepping.Pace = flags.contains(.option) ? .fine
                            : flags.contains(.shift) ? .coarse : .plain
                        #else
                        let pace = ParamStepping.Pace.plain
                        #endif
                        value = stepping.dragged(from: base, points: drag.translation.width, pace: pace)
                    }
                    .onEnded { _ in
                        scrubBase = nil
                        isInteracting = isTyping
                    }
            )
    }
}

/// The XY pad: a square area mapped to a `Vector2` param's two ranges, with
/// the top-left corner at both lower bounds (matching the canvas's top-left
/// origin). Drag anywhere and the dot jumps to the pointer; a crosshair tracks
/// the dot so its alignment reads against the pad edges.
private struct ParamXYPad: View {
    @Binding var x: Double
    @Binding var y: Double
    let xRange: ClosedRange<Double>
    let yRange: ClosedRange<Double>
    @Binding var isInteracting: Bool
    let palette: OllinInspector.Palette

    private static let dotRadius: CGFloat = 6
    /// The dot's travel keeps this far off every edge, so it never clips.
    private static let inset: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            let dot = dotPosition(in: geo.size)
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.fieldFill)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5)
                // The crosshair through the dot, clipped to the pad.
                SwiftUI.Path { path in
                    path.move(to: CGPoint(x: dot.x, y: 0))
                    path.addLine(to: CGPoint(x: dot.x, y: geo.size.height))
                    path.move(to: CGPoint(x: 0, y: dot.y))
                    path.addLine(to: CGPoint(x: geo.size.width, y: dot.y))
                }
                .stroke(palette.separator, lineWidth: 1)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                SwiftUI.Circle()
                    .fill(OllinInspector.accent)
                    .overlay(SwiftUI.Circle().strokeBorder(SwiftUI.Color.white.opacity(0.85), lineWidth: 1))
                    .frame(width: Self.dotRadius * 2, height: Self.dotRadius * 2)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .position(dot)
            }
            .contentShape(SwiftUI.Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isInteracting = true
                        setValue(for: drag.location, in: geo.size)
                    }
                    .onEnded { _ in isInteracting = false }
            )
        }
        .frame(height: 116)
    }

    private func travel(_ size: CGSize) -> CGSize {
        CGSize(width: max(size.width - Self.inset * 2, 1),
               height: max(size.height - Self.inset * 2, 1))
    }

    private func dotPosition(in size: CGSize) -> CGPoint {
        let area = travel(size)
        let tx = (x - xRange.lowerBound) / max(xRange.upperBound - xRange.lowerBound, .ulpOfOne)
        let ty = (y - yRange.lowerBound) / max(yRange.upperBound - yRange.lowerBound, .ulpOfOne)
        return CGPoint(x: Self.inset + CGFloat(tx) * area.width,
                       y: Self.inset + CGFloat(ty) * area.height)
    }

    private func setValue(for location: CGPoint, in size: CGSize) {
        let area = travel(size)
        let tx = Double((location.x - Self.inset) / area.width)
        let ty = Double((location.y - Self.inset) / area.height)
        x = Self.value(at: tx, in: xRange, points: area.width)
        y = Self.value(at: ty, in: yRange, points: area.height)
    }

    /// The value a fraction `t` of the pad's travel stands for, on the grid a
    /// point of that travel covers.
    private static func value(at t: Double, in range: ClosedRange<Double>, points: CGFloat) -> Double {
        let span = range.upperBound - range.lowerBound
        let raw = range.lowerBound + Swift.min(Swift.max(t, 0), 1) * span
        return ParamNumberText.dragged(raw, perPoint: span / Double(points), in: range)
    }
}

/// The two-thumb slider: a track over the outer bounds with a tinted span
/// between the min and max thumbs. A drag grabs the nearest thumb and keeps it
/// for the whole gesture, stopping at the other thumb rather than crossing it.
private struct ParamRangeSlider: View {
    @Binding var lower: Double
    @Binding var upper: Double
    let outer: ClosedRange<Double>
    @Binding var isInteracting: Bool
    let palette: OllinInspector.Palette

    private enum Thumb { case lower, upper }
    /// The thumb grabbed at the start of the current drag, held so a fast drag
    /// past the other thumb never swaps hands mid-gesture.
    @State private var activeThumb: Thumb?

    private static let thumbRadius: CGFloat = 6.5
    private static let trackHeight: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let lowerX = position(of: lower, width: width)
            let upperX = position(of: upper, width: width)
            let midY = geo.size.height / 2
            ZStack {
                Capsule()
                    .fill(palette.fieldFill)
                    .overlay(Capsule().strokeBorder(palette.fieldStroke, lineWidth: 0.5))
                    .frame(height: Self.trackHeight)
                Capsule()
                    .fill(OllinInspector.accent)
                    .frame(width: max(upperX - lowerX, Self.trackHeight), height: Self.trackHeight)
                    .position(x: (lowerX + upperX) / 2, y: midY)
                thumb.position(x: lowerX, y: midY)
                thumb.position(x: upperX, y: midY)
            }
            .contentShape(SwiftUI.Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isInteracting = true
                        if activeThumb == nil {
                            activeThumb = abs(drag.startLocation.x - lowerX) <=
                                abs(drag.startLocation.x - upperX) ? .lower : .upper
                        }
                        let value = self.value(at: drag.location.x, width: width)
                        switch activeThumb {
                        case .lower: lower = Swift.min(value, upper)
                        case .upper: upper = Swift.max(value, lower)
                        case nil: break
                        }
                    }
                    .onEnded { _ in
                        activeThumb = nil
                        isInteracting = false
                    }
            )
        }
        .frame(height: 20)
    }

    private var thumb: some View {
        SwiftUI.Circle()
            .fill(SwiftUI.Color.white)
            .frame(width: Self.thumbRadius * 2, height: Self.thumbRadius * 2)
            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
    }

    private func position(of value: Double, width: CGFloat) -> CGFloat {
        let span = max(outer.upperBound - outer.lowerBound, .ulpOfOne)
        let travel = width - Self.thumbRadius * 2
        return Self.thumbRadius + CGFloat((value - outer.lowerBound) / span) * travel
    }

    /// The value under `x`, on the grid a point of the track covers.
    private func value(at x: CGFloat, width: CGFloat) -> Double {
        let travel = max(width - Self.thumbRadius * 2, 1)
        let t = Double((x - Self.thumbRadius) / travel)
        let span = outer.upperBound - outer.lowerBound
        let raw = outer.lowerBound + Swift.min(Swift.max(t, 0), 1) * span
        return ParamNumberText.dragged(raw, perPoint: span / Double(travel), in: outer)
    }
}

/// A labeled slider: icon + label and the scrubbable value pill on top, a thin
/// tinted slider below. Local state drives smooth dragging and the readout; a
/// user edit is written into the live `Param` and reported to `onChange`.
///
/// The row is not the param's only writer (a MIDI/OSC binding, a smoothing
/// glide, or the sketch itself may drive the same parameter) so it also *follows*:
/// a ~10 Hz pull (the stats cadence) reflects the live value back into the
/// thumb and pill, paused while the user is dragging, scrubbing, or typing.
private struct SliderParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Slider
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var value: Double
    /// The last value this row knows the param to hold: seeded at init, updated
    /// by every sync pull and user edit. `onChange(of: value)` compares against
    /// it to tell a sync echo (skip) from a real user edit (write + record).
    @State private var lastKnown: Double
    /// True while the slider thumb is held; parks the sync pull.
    @State private var isDragging = false
    /// True while the value pill is scrubbed or typed in; parks the sync pull.
    @State private var isEditingField = false

    @SwiftUI.Environment(\.automationTimeline) private var timeline

    init(handle: ParamHandle, control: ParamControl.Slider, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _value = State(initialValue: current)
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        layout
        .onChange(of: value) { _, newValue in
            guard newValue != lastKnown else { return }   // the sync pull's own echo
            // A typed value can land outside the range (the slider and scrub
            // can't); the param also snaps to any step. Write, then read back
            // the value the param actually holds, so the pill, the param, and
            // the host's persisted record all agree.
            control.write(newValue)
            let actual = control.read()
            if actual != newValue { value = actual }
            lastKnown = actual
            onChange(.number(actual))
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isDragging, !isEditingField else { continue }
                let live = control.read()
                if live != value {
                    lastKnown = live
                    value = live
                }
            }
        }
    }

    /// `.slider` is the two-line row (label + pill over the track); `.field`
    /// drops the track and reads as a single-line control row.
    @ViewBuilder private var layout: some View {
        if control.style == .field {
            ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
                valueField
            }
        } else {
            let ruled = isRuled(handle, timeline)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                    Spacer()
                    valueField
                        .disabled(ruled)
                        .opacity(ruled ? 0.45 : 1)
                    KeyframeDiamond(handle: handle, palette: palette)
                }
                slider
                    .controlSize(.small)
                    .tint(OllinInspector.accent)
                    // The native slider carries internal vertical inset; trim it so the
                    // track-to-separator gap matches the pill's top gap (balanced row).
                    // The -3 is tied to AppKit's private metrics; re-verify the row
                    // spacing on each macOS major.
                    .padding(.vertical, -3)
                    // Under a rule the value is worked out every frame, so the
                    // slider follows and a drag would be undone before it showed.
                    .disabled(ruled)
                    .opacity(ruled ? 0.45 : 1)
                RuleLine(handle: handle, palette: palette)
            }
            .padding(.horizontal, 12)
            .padding(.top, 11)
            .padding(.bottom, 11)
        }
    }

    private var stepping: ParamStepping { ParamStepping(range: control.range, step: control.step) }

    /// Value change per point of drag: the scrub's rate, and the grid an
    /// unstepped slider lands on (a sidebar track is about that many points long).
    private var perPoint: Double { stepping.perPoint }

    private var valueField: some View {
        ScrubbableField(value: $value, stepping: stepping, isInteracting: $isEditingField, palette: palette)
    }

    @ViewBuilder private var slider: some View {
        if let step = control.step, step > 0 {
            Slider(value: $value, in: control.range, step: step) { isDragging = $0 }
        } else {
            // Unstepped, a slider hands back whatever its pixel works out to
            // (2.4027931415929205); on the drag's grid it hands back 2.4.
            Slider(value: Binding(
                get: { value },
                set: { value = ParamNumberText.dragged($0, perPoint: perPoint, in: control.range) }),
                   in: control.range) { isDragging = $0 }
        }
    }
}

/// Shared chrome for the single-line rows (stepper, toggle, menu, color): the
/// leading label, a spacer, and the trailing control.
private struct ControlRow<Control: View>: View {
    let handle: ParamHandle
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    /// Whether the label is laid out before the control, so a control that
    /// can shrink (a menu) gives way rather than trimming the label to "Spa…".
    /// Off for controls of a fixed width, which could not give way and would
    /// be pushed out of the row instead.
    var labelWins = false
    @ViewBuilder let control: () -> Control

    @SwiftUI.Environment(\.automationTimeline) private var timeline

    var body: some View {
        let ruled = isRuled(handle, timeline)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                    .layoutPriority(labelWins ? 1 : 0)
                // A floor on the gap so a wide control never crowds the label.
                Spacer(minLength: 16)
                control()
                    .disabled(ruled)
                    .opacity(ruled ? 0.45 : 1)
                KeyframeDiamond(handle: handle, palette: palette)
            }
            .frame(minHeight: 22)
            RuleLine(handle: handle, palette: palette)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 38)
    }
}

/// Whether a rule drives `handle` right now. Read through the timeline's edit
/// counter, so a rule written or removed re-renders the row that asks.
@MainActor
private func isRuled(_ handle: ParamHandle, _ timeline: TimelineModel?) -> Bool {
    guard let timeline else { return false }
    _ = timeline.editCount
    _ = timeline.automationVersion
    return timeline.rule(param: handle.name) != nil
}

/// The rule under a parameter's row: the formula driving it, editable where the
/// parameter is set. Shown only where a timeline is injected and the parameter
/// either has a rule or was opened for one from the diamond's menu; every other
/// row is untouched. Return writes the rule and the file; an emptied field takes
/// the rule away; Escape puts the running rule back. A rule that cannot be read
/// is left in the field with a caret under the character it went wrong at and
/// the reason beneath, and the rule that was running keeps running.
private struct RuleLine: View {
    let handle: ParamHandle
    let palette: OllinInspector.Palette

    @SwiftUI.Environment(\.automationTimeline) private var timeline
    @State private var text = ""
    @State private var error: FormulaError?
    /// The rule the field was last set from, so an outside change (a reload,
    /// the sketch's own `drive`) refreshes the text and a draft is left alone.
    @State private var installed: String?
    @FocusState private var isFocused: Bool

    private static let font = Font.system(size: 11.5, design: .monospaced)

    var body: some View {
        if let timeline, TimelineModel.takesRule(handle) {
            let _ = timeline.editCount
            let _ = timeline.automationVersion
            let rule = timeline.rule(param: handle.name)
            let writing = timeline.writingRule == handle.name
            if rule != nil || writing {
                field(timeline, rule: rule, writing: writing)
            }
        }
    }

    private func field(_ timeline: TimelineModel, rule: String?, writing: Bool) -> some View {
        let field = fieldBody(timeline, rule: rule, writing: writing)
        #if os(macOS)
        return field.onExitCommand {
            // Escape puts the running rule back; the blur that follows
            // commits it, which is a no-op.
            text = installed ?? ""
            error = nil
            isFocused = false
        }
        #else
        return field
        #endif
    }

    private func fieldBody(_ timeline: TimelineModel, rule: String?, writing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                mark
                TextField("a rule, such as 190 + sin(time * tau / 6) * 80", text: $text)
                    .textFieldStyle(.plain)
                    .font(Self.font)
                    .focused($isFocused)
                    .autocorrectionDisabled()
                    .onSubmit { commit(timeline) }
                    // A rule longer than the row clips at rest; hovering
                    // shows the whole of it.
                    .help(text.count > 24 ? text : "")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(error == nil ? palette.fieldStroke : OllinInspector.red.opacity(0.7),
                              lineWidth: error == nil ? 0.5 : 1))
            if let error {
                // The caret sits in the field's own column grid: the same mark
                // (unseen), the same padding, the same monospaced face, so it
                // lands under the character the parser counted to.
                HStack(spacing: 6) {
                    mark.opacity(0)
                    Text(String(repeating: " ", count: max(0, error.offset)) + "^")
                        .font(Self.font)
                        .foregroundStyle(OllinInspector.red)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.top, -2)
                Text(error.message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(OllinInspector.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 8)
            }
        }
        .onChange(of: rule, initial: true) { _, rule in
            // The running rule changed under the field (written here, or from
            // outside): show it, and drop a draft that no longer applies.
            guard rule != installed else { return }
            installed = rule
            text = rule ?? ""
            error = nil
        }
        .onAppear {
            // Opened from the menu with nothing written yet: take the keys.
            guard writing, rule == nil else { return }
            Task { @MainActor in isFocused = true }
        }
        .onChange(of: isFocused) { _, focused in
            // A value pill commits when it is left, and so does a rule.
            if !focused { commit(timeline) }
        }
    }

    private var mark: some View {
        SwiftUI.Image(systemName: "function")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(OllinInspector.accent)
            .frame(width: 12)
    }

    private func commit(_ timeline: TimelineModel) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            error = nil
            if installed == nil {
                // Nothing was ever written: the field closes rather than
                // removing a rule that does not exist.
                if timeline.writingRule == handle.name { timeline.writingRule = nil }
            } else {
                timeline.removeRule(param: handle.name)
            }
            return
        }
        guard trimmed != installed else {
            error = nil
            return
        }
        error = timeline.setRule(param: handle.name, trimmed)
        if error == nil {
            installed = trimmed
            text = trimmed
        }
    }
}

/// An `Int` row: a scrubbable value cell between minus/plus buttons.
private struct StepperParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Stepper
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var value: Double
    @State private var lastKnown: Double
    @State private var isEditingField = false

    init(handle: ParamHandle, control: ParamControl.Stepper, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = Double(control.read())
        _value = State(initialValue: current)
        _lastKnown = State(initialValue: current)
    }

    private var stepping: ParamStepping {
        ParamStepping(range: Double(control.range.lowerBound)...Double(control.range.upperBound),
                      step: Double(control.step))
    }

    var body: some View {
        ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
            HStack(spacing: 2) {
                stepButton("minus", direction: -1, disabled: Int(value) <= control.range.lowerBound)
                ScrubbableField(value: $value, stepping: stepping,
                                isInteracting: $isEditingField, palette: palette)
                stepButton("plus", direction: 1, disabled: Int(value) >= control.range.upperBound)
            }
        }
        .onChange(of: value) { _, newValue in
            guard newValue != lastKnown else { return }
            control.write(Int(newValue.rounded()))
            let actual = Double(control.read())
            if actual != newValue { value = actual }
            lastKnown = actual
            onChange(.number(actual))
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isEditingField else { continue }
                let live = Double(control.read())
                if live != value {
                    lastKnown = live
                    value = live
                }
            }
        }
    }

    /// A step down or up. Held, it repeats at the system's key-repeat pace.
    private func stepButton(_ symbol: String, direction: Int, disabled: Bool) -> some View {
        Button {
            value = stepping.nudged(value, by: direction, pace: .plain)
        } label: {
            SwiftUI.Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(disabled ? palette.textTertiary : .secondary)
                .frame(width: 20, height: 20)
                .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .disabled(disabled)
    }
}

/// A `Bool` row: an on/off switch.
private struct ToggleParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Toggle
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var isOn: Bool

    init(handle: ParamHandle, control: ParamControl.Toggle, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        _isOn = State(initialValue: control.read())
    }

    var body: some View {
        ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(OllinInspector.accent)
        }
        .onChange(of: isOn) { _, newValue in
            guard newValue != control.read() else { return }
            control.write(newValue)
            onChange(.boolean(newValue))
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                let live = control.read()
                if live != isOn { isOn = live }
            }
        }
    }
}

/// An enum row: a pop-up menu over the type's cases.
private struct MenuParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Menu
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var selection: Int

    init(handle: ParamHandle, control: ParamControl.Menu, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        _selection = State(initialValue: control.read())
    }

    var body: some View {
        layout
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                let live = control.read()
                if live != selection { selection = live }
            }
        }
    }

    /// The pick is pushed synchronously inside the binding write, not from an
    /// `onChange`: menu tracking blocks the main queue, so poll ticks queue up
    /// while the menu is open, and one landing between the state write and a
    /// deferred `onChange` reads the still-old param and snaps the pick back.
    private var pushingSelection: Binding<Int> {
        Binding(
            get: { selection },
            set: { newValue in
                selection = newValue
                guard newValue != control.read() else { return }
                control.write(newValue)
                // Report what the param now holds (the case name, not the index).
                onChange(handle.param.stored)
            })
    }

    /// `.menu` is a single-line row with a pop-up. `.segmented` stays on one
    /// line while the segments fit beside the label (the label pinned so it
    /// can't silently truncate), else wraps to a full-width control below it,
    /// and when even that is wider than the panel (five long names) it falls
    /// back to the menu row, since a segmented control never shrinks below
    /// its names and would run off the panel's edge, unreachable.
    @ViewBuilder private var layout: some View {
        if control.style == .segmented {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                        .fixedSize()
                    Spacer(minLength: 16)
                    basePicker.pickerStyle(.segmented).fixedSize()
                    KeyframeDiamond(handle: handle, palette: palette)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 38)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                        Spacer(minLength: 8)
                        // Nothing else on this line: the picker is below, and
                        // the diamond keeps the trailing edge every other row's
                        // diamond sits on.
                        KeyframeDiamond(handle: handle, palette: palette)
                    }
                    // Fixed to its names on purpose: a segmented control
                    // asked to be narrower than them draws them clipped and
                    // still reports its own width, so this child only fits
                    // when the names do, and ViewThatFits moves on otherwise.
                    basePicker.pickerStyle(.segmented).fixedSize()
                }
                // Pinned leading: ViewThatFits centers a child narrower than
                // the row, which would strand the label off the label column.
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 38)
                menuRow
            }
        } else {
            menuRow
        }
    }

    /// The menu sizes itself to its widest option, which on a long list
    /// crowded the label out of its own row. It shrinks instead: the label
    /// lays out first, and the menu takes what is left between a floor and a
    /// cap, trimming its title if it must (the menu still opens to the full
    /// names).
    private var menuRow: some View {
        ControlRow(handle: handle, palette: palette, iconGutter: iconGutter, labelWins: true) {
            Group {
                if control.groups.isEmpty {
                    basePicker.pickerStyle(.menu)
                } else {
                    groupedMenu
                }
            }
            .frame(minWidth: 84, maxWidth: 170, alignment: .trailing)
        }
    }

    /// A roster folded into submenus: the first level is the options no
    /// group names and one row per group, so thirty-two curves read as twelve
    /// rows. The closed control shows the pick's whole name, and inside a
    /// submenu each option drops the group's own word ("Ease In Out" under
    /// "Cubic"). The pick is checked where it stands, and so is the submenu
    /// that holds it.
    @ViewBuilder private var groupedMenu: some View {
        #if os(macOS)
        GroupedMenuButton(options: control.options, rows: control.rows, selection: selection,
                          choose: { pushingSelection.wrappedValue = $0 })
            .controlSize(.small)
        #else
        Menu {
            ForEach(Array(control.rows.enumerated()), id: \.offset) { _, row in
                switch row {
                case .option(let index):
                    choice(index, named: control.options[index])
                case .group(let group):
                    Menu(group.title) {
                        ForEach(group.indices, id: \.self) { index in
                            choice(index, named: ParamControl.Menu.shortLabel(control.options[index],
                                                                              under: group.title))
                        }
                    }
                }
            }
        } label: {
            Text(control.options.indices.contains(selection) ? control.options[selection] : "")
        }
        .controlSize(.small)
        #endif
    }

    #if !os(macOS)
    /// One option of the grouped menu: checked while it is the pick, and
    /// picking it goes through the same synchronous write the flat menu uses.
    private func choice(_ index: Int, named name: String) -> some View {
        Toggle(name, isOn: Binding(
            get: { selection == index },
            set: { isOn in if isOn { pushingSelection.wrappedValue = index } }))
    }
    #endif

    private var basePicker: some View {
        Picker("", selection: pushingSelection) {
            ForEach(Array(control.options.enumerated()), id: \.offset) { index, name in
                Text(name).tag(index)
            }
        }
        .labelsHidden()
        .controlSize(.small)
    }
}

#if os(macOS)
/// The grouped menu as the system's own pop-up button, so it reads as the
/// flat menu beside it does. SwiftUI's menu builds its items only while it is
/// open, which leaves nothing to check the pick in and nothing a test can
/// read; this one holds a real menu the whole time, so the pick and the
/// submenu that holds it stay checked.
///
/// A pop-up shows its selected item closed, and only an item of the first
/// level can be that, while the pick is usually inside a submenu. So the
/// menu's first item is a hidden one that carries the pick's whole name and
/// is always the selected one.
private struct GroupedMenuButton: NSViewRepresentable {
    let options: [String]
    let rows: [ParamControl.Menu.Row]
    let selection: Int
    let choose: (Int) -> Void

    final class Coordinator: NSObject {
        var choose: (Int) -> Void = { _ in }
        var built: (options: [String], rows: [ParamControl.Menu.Row])?

        @objc func pick(_ sender: NSMenuItem) { choose(sender.tag) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.cell?.lineBreakMode = .byTruncatingTail
        // The row decides the width; a long name trims rather than pushing
        // the label out.
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.choose = choose
        if coordinator.built?.options != options || coordinator.built?.rows != rows {
            button.menu = menu(target: coordinator)
            coordinator.built = (options, rows)
        }
        button.isEnabled = context.environment.isEnabled
        // The size the row asks for, which SwiftUI would otherwise set to
        // its own default over anything chosen when the button was made.
        let size: NSControl.ControlSize
        switch context.environment.controlSize {
        case .mini: size = .mini
        case .small: size = .small
        case .large, .extraLarge: size = .large
        default: size = .regular
        }
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: size))
        if button.controlSize != size || button.font != font {
            button.controlSize = size
            button.font = font
            button.invalidateIntrinsicContentSize()
        }
        guard let menu = button.menu else { return }
        // The hidden first item is what the closed control shows.
        menu.items.first?.title = options.indices.contains(selection) ? options[selection] : ""
        button.select(menu.items.first)
        for item in menu.items.dropFirst() {
            if let submenu = item.submenu {
                var holdsPick = false
                for leaf in submenu.items {
                    leaf.state = leaf.tag == selection ? .on : .off
                    holdsPick = holdsPick || leaf.tag == selection
                }
                item.state = holdsPick ? .on : .off
            } else {
                item.state = item.tag == selection ? .on : .off
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let ideal = nsView.intrinsicContentSize
        return CGSize(width: min(ideal.width, proposal.width ?? ideal.width), height: ideal.height)
    }

    private func menu(target: Coordinator) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let shown = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        shown.isHidden = true
        menu.addItem(shown)
        func leaf(_ index: Int, _ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(Coordinator.pick(_:)), keyEquivalent: "")
            item.target = target
            item.tag = index
            return item
        }
        for row in rows {
            switch row {
            case .option(let index):
                menu.addItem(leaf(index, options[index]))
            case .group(let group):
                let parent = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: group.title)
                submenu.autoenablesItems = false
                for index in group.indices {
                    submenu.addItem(leaf(index, ParamControl.Menu.shortLabel(options[index], under: group.title)))
                }
                parent.submenu = submenu
                menu.addItem(parent)
            }
        }
        return menu
    }
}
#endif

/// A `Color` row: the native color well (its panel includes the eyedropper).
private struct ColorParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.ColorWell
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var color: SwiftUI.Color
    /// What the param held when this row last wrote or pulled, so the sync pull
    /// can tell an external change from round-trip drift in the bridge.
    @State private var lastKnown: Color

    init(handle: ParamHandle, control: ParamControl.ColorWell, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _color = State(initialValue: swiftUIColor(current))
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
            ColorPicker("", selection: $color, supportsOpacity: true)
                .labelsHidden()
                .controlSize(.small)
        }
        .onChange(of: color) { _, newValue in
            guard let value = ollinColor(newValue) else { return }
            guard value != lastKnown else { return }
            control.write(value)
            lastKnown = value
            onChange(handle.param.stored)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    color = swiftUIColor(live)
                }
            }
        }
    }
}

/// A `Vector2` row: paired x/y scrubbable fields, each over its own range.
private struct VectorParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Vector
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var x: Double
    @State private var y: Double
    @State private var lastKnown: Vector2
    @State private var isEditingX = false
    @State private var isEditingY = false

    init(handle: ParamHandle, control: ParamControl.Vector, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _x = State(initialValue: current.x)
        _y = State(initialValue: current.y)
        _lastKnown = State(initialValue: current)
    }

    /// True while the XY pad is being dragged; parks the sync pull.
    @State private var isPadding = false

    var body: some View {
        layout
        .onChange(of: x) { _, _ in push() }
        .onChange(of: y) { _, _ in push() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isEditingX, !isEditingY, !isPadding else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    x = live.x
                    y = live.y
                }
            }
        }
    }

    /// `.fields` is the single-line pair; `.pad` stacks the drag pad under it.
    @ViewBuilder private var layout: some View {
        if control.style == .pad {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                    Spacer(minLength: 16)
                    fields
                    KeyframeDiamond(handle: handle, palette: palette)
                }
                ParamXYPad(x: $x, y: $y, xRange: control.xRange, yRange: control.yRange,
                           isInteracting: $isPadding, palette: palette)
            }
            .padding(.horizontal, 12)
            .padding(.top, 11)
            .padding(.bottom, 11)
        } else {
            ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
                fields
            }
        }
    }

    private var fields: some View {
        HStack(spacing: 6) {
            ScrubbableField(
                value: $x,
                stepping: ParamStepping(range: control.xRange),
                isInteracting: $isEditingX, palette: palette, prefix: "x")
            ScrubbableField(
                value: $y,
                stepping: ParamStepping(range: control.yRange),
                isInteracting: $isEditingY, palette: palette, prefix: "y")
        }
    }

    /// Write the edited pair through the param, read back what it actually
    /// holds (clamped per axis), and reflect + report that.
    private func push() {
        let candidate = Vector2(x, y)
        guard candidate != lastKnown else { return }   // the sync pull's own echo
        control.write(candidate)
        let actual = control.read()
        if actual.x != x { x = actual.x }
        if actual.y != y { y = actual.y }
        lastKnown = actual
        onChange(.vector(x: actual.x, y: actual.y))
    }
}

/// A `Vector3` row: x/y/z scrubbable fields on their own line under the label
/// (three pills don't fit beside it at the sidebar width).
private struct Vector3ParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Vector3Fields
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var x: Double
    @State private var y: Double
    @State private var z: Double
    @State private var lastKnown: Vector3
    @State private var isEditingX = false
    @State private var isEditingY = false
    @State private var isEditingZ = false

    init(handle: ParamHandle, control: ParamControl.Vector3Fields, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _x = State(initialValue: current.x)
        _y = State(initialValue: current.y)
        _z = State(initialValue: current.z)
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        // The first field pair shares the label's line (no orphaned label with
        // dead space beside it); the remainder sits right-aligned below.
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 16)
                ScrubbableField(
                    value: $x,
                    stepping: ParamStepping(range: control.xRange),
                    isInteracting: $isEditingX, palette: palette, prefix: "x")
                ScrubbableField(
                    value: $y,
                    stepping: ParamStepping(range: control.yRange),
                    isInteracting: $isEditingY, palette: palette, prefix: "y")
                KeyframeDiamond(handle: handle, palette: palette)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ScrubbableField(
                    value: $z,
                    stepping: ParamStepping(range: control.zRange),
                    isInteracting: $isEditingZ, palette: palette, prefix: "z")
                KeyframeDiamondGap(handle: handle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 11)
        .onChange(of: x) { _, _ in push() }
        .onChange(of: y) { _, _ in push() }
        .onChange(of: z) { _, _ in push() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isEditingX, !isEditingY, !isEditingZ else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    x = live.x
                    y = live.y
                    z = live.z
                }
            }
        }
    }

    /// Write the edited triple through the param, read back what it actually
    /// holds (clamped per axis), and reflect + report that.
    private func push() {
        let candidate = Vector3(x, y, z)
        guard candidate != lastKnown else { return }   // the sync pull's own echo
        control.write(candidate)
        let actual = control.read()
        if actual.x != x { x = actual.x }
        if actual.y != y { y = actual.y }
        if actual.z != z { z = actual.z }
        lastKnown = actual
        onChange(.vector3(x: actual.x, y: actual.y, z: actual.z))
    }
}

/// A `Rectangle` row: x/y and w/h scrubbable field pairs on their own lines
/// under the label.
private struct RectangleParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.RectangleFields
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var x: Double
    @State private var y: Double
    @State private var w: Double
    @State private var h: Double
    @State private var lastKnown: Rectangle
    @State private var editing = [false, false, false, false]

    init(handle: ParamHandle, control: ParamControl.RectangleFields, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _x = State(initialValue: current.x)
        _y = State(initialValue: current.y)
        _w = State(initialValue: current.width)
        _h = State(initialValue: current.height)
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        // x/y share the label's line, w/h sit right-aligned below (no orphaned
        // label line with dead space beside it).
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 16)
                field($x, range: control.xRange, editing: 0, prefix: "x")
                field($y, range: control.yRange, editing: 1, prefix: "y")
                KeyframeDiamond(handle: handle, palette: palette)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                field($w, range: control.widthRange, editing: 2, prefix: "w")
                field($h, range: control.heightRange, editing: 3, prefix: "h")
                KeyframeDiamondGap(handle: handle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 11)
        .onChange(of: x) { _, _ in push() }
        .onChange(of: y) { _, _ in push() }
        .onChange(of: w) { _, _ in push() }
        .onChange(of: h) { _, _ in push() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !editing.contains(true) else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    x = live.x
                    y = live.y
                    w = live.width
                    h = live.height
                }
            }
        }
    }

    private func field(_ value: Binding<Double>, range: ClosedRange<Double>,
                       editing index: Int, prefix: String) -> some View {
        ScrubbableField(
            value: value,
            stepping: ParamStepping(range: range),
            isInteracting: $editing[index], palette: palette, prefix: prefix)
    }

    /// Write the edited region through the param, read back what it actually
    /// holds (clamped per field), and reflect + report that.
    private func push() {
        let candidate = Rectangle(x: x, y: y, width: w, height: h)
        guard candidate != lastKnown else { return }   // the sync pull's own echo
        control.write(candidate)
        let actual = control.read()
        if actual.x != x { x = actual.x }
        if actual.y != y { y = actual.y }
        if actual.width != w { w = actual.width }
        if actual.height != h { h = actual.height }
        lastKnown = actual
        onChange(.rectangle(x: actual.x, y: actual.y, width: actual.width, height: actual.height))
    }
}

/// An `Insets` row: t/r and b/l scrubbable field pairs on their own lines
/// under the label, all sharing the one per-edge range.
private struct InsetsParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.InsetsFields
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var top: Double
    @State private var right: Double
    @State private var bottom: Double
    @State private var left: Double
    @State private var lastKnown: Insets
    @State private var editing = [false, false, false, false]

    init(handle: ParamHandle, control: ParamControl.InsetsFields, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _top = State(initialValue: current.top)
        _right = State(initialValue: current.right)
        _bottom = State(initialValue: current.bottom)
        _left = State(initialValue: current.left)
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        // t/r share the label's line, b/l sit right-aligned below (no orphaned
        // label line with dead space beside it).
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 16)
                field($top, editing: 0, prefix: "t")
                field($right, editing: 1, prefix: "r")
                KeyframeDiamond(handle: handle, palette: palette)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                field($bottom, editing: 2, prefix: "b")
                field($left, editing: 3, prefix: "l")
                KeyframeDiamondGap(handle: handle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 11)
        .onChange(of: top) { _, _ in push() }
        .onChange(of: right) { _, _ in push() }
        .onChange(of: bottom) { _, _ in push() }
        .onChange(of: left) { _, _ in push() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !editing.contains(true) else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    top = live.top
                    right = live.right
                    bottom = live.bottom
                    left = live.left
                }
            }
        }
    }

    private func field(_ value: Binding<Double>, editing index: Int, prefix: String) -> some View {
        ScrubbableField(
            value: value,
            stepping: ParamStepping(range: control.edgeRange),
            isInteracting: $editing[index], palette: palette, prefix: prefix)
    }

    /// Write the edited insets through the param, read back what it actually
    /// holds (clamped per edge), and reflect + report that.
    private func push() {
        let candidate = Insets(top: top, right: right, bottom: bottom, left: left)
        guard candidate != lastKnown else { return }   // the sync pull's own echo
        control.write(candidate)
        let actual = control.read()
        if actual.top != top { top = actual.top }
        if actual.right != right { right = actual.right }
        if actual.bottom != bottom { bottom = actual.bottom }
        if actual.left != left { left = actual.left }
        lastKnown = actual
        onChange(.insets(top: actual.top, right: actual.right,
                         bottom: actual.bottom, left: actual.left))
    }
}

/// A `ClosedRange<Double>` row: paired min/max scrubbable fields. The pair
/// stays ordered: an end dragged or typed past the other pushes it along, and
/// a number being typed shows before the commit only while it keeps the order
/// (a first "9" of "90" in the maximum would otherwise drag the minimum down).
private struct RangeParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.RangeFields
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var lower: Double
    @State private var upper: Double
    @State private var lastKnown: ClosedRange<Double>
    @State private var isEditingLower = false
    @State private var isEditingUpper = false

    init(handle: ParamHandle, control: ParamControl.RangeFields, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _lower = State(initialValue: current.lowerBound)
        _upper = State(initialValue: current.upperBound)
        _lastKnown = State(initialValue: current)
    }

    /// True while a slider thumb is held; parks the sync pull.
    @State private var isSliding = false

    var body: some View {
        layout
        .onChange(of: lower) { _, _ in push(edited: .lower) }
        .onChange(of: upper) { _, _ in push(edited: .upper) }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isEditingLower, !isEditingUpper, !isSliding else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    lower = live.lowerBound
                    upper = live.upperBound
                }
            }
        }
    }

    /// `.slider` (the default) is the two-line row: fields over the two-thumb
    /// track; `.field` keeps just the single-line pair.
    @ViewBuilder private var layout: some View {
        if control.style == .field {
            ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
                fields
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                    Spacer(minLength: 16)
                    fields
                    KeyframeDiamond(handle: handle, palette: palette)
                }
                ParamRangeSlider(lower: $lower, upper: $upper, outer: control.outer,
                                 isInteracting: $isSliding, palette: palette)
            }
            .padding(.horizontal, 12)
            .padding(.top, 11)
            .padding(.bottom, 11)
        }
    }

    private var fields: some View {
        HStack(spacing: 6) {
            ScrubbableField(
                value: $lower,
                stepping: ParamStepping(range: control.outer),
                isInteracting: $isEditingLower, palette: palette, prefix: "min",
                previews: { $0 <= upper })
            ScrubbableField(
                value: $upper,
                stepping: ParamStepping(range: control.outer),
                isInteracting: $isEditingUpper, palette: palette, prefix: "max",
                previews: { $0 >= lower })
        }
    }

    /// Write the edited pair through the param, read back the ordered, clamped
    /// pair it actually holds, and reflect + report that. The end that was set
    /// keeps its place, and the other moves to meet it if it was crossed.
    private func push(edited: ParamRangeEnd) {
        guard lower != lastKnown.lowerBound || upper != lastKnown.upperBound else { return }
        control.write(edited.ordered(lower: lower, upper: upper))
        let actual = control.read()
        if actual.lowerBound != lower { lower = actual.lowerBound }
        if actual.upperBound != upper { upper = actual.upperBound }
        lastKnown = actual
        onChange(.range(lower: actual.lowerBound, upper: actual.upperBound))
    }
}

/// A `String` row: a free text field in the pill chrome. No scrubbing here;
/// the field commits on return or focus loss.
private struct TextParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.TextBox
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var text: String
    @FocusState private var isTyping: Bool
    @SwiftUI.Environment(\.paramTyping) private var typing

    init(handle: ParamHandle, control: ParamControl.TextBox, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        _text = State(initialValue: control.read())
    }

    var body: some View {
        ControlRow(handle: handle, palette: palette, iconGutter: iconGutter) {
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .focused($isTyping)
                .onSubmit { typing?(false) }
                .multilineTextAlignment(.trailing)
                .font(.system(size: 12))
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .trailing)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
        }
        .onChange(of: text) { _, newValue in
            guard newValue != control.read() else { return }
            // A word typed is one undo step, from its first key until the
            // field gives up the keys or Return is pressed.
            if isTyping { typing?(true) }
            control.write(newValue)
            onChange(.text(newValue))
        }
        .onChange(of: isTyping) { _, isTyping in
            if !isTyping { typing?(false) }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isTyping else { continue }
                let live = control.read()
                if live != text { text = live }
            }
        }
    }
}

/// A `Palette` or `Ramp` row: the strip of colors on its own line under the
/// label, with the selected color's well and the add/remove buttons beside the
/// label. A palette reads as separate blocks; a ramp reads as one blended band
/// (drawn by asking the ramp itself for the color at each step, so the band is
/// the blend the sketch draws, whatever space it mixes in) with a draggable
/// handle per stop.
private struct SwatchesParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Swatches
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var stops: [ParamControl.Swatches.Stop]
    /// What the param held when this row last wrote or pulled, so the sync pull
    /// can tell an external change from this row's own echo.
    @State private var lastKnown: [ParamControl.Swatches.Stop]
    @State private var selected: Int
    /// True while a handle is being dragged; parks the sync pull.
    @State private var isDragging = false

    private static let stripHeight: CGFloat = 24
    private static let handleSize: CGFloat = 13
    /// How far a handle's travel stays off each end, so it never clips.
    private static let handleInset: CGFloat = 8
    private static let bandSamples = 32

    init(handle: ParamHandle, control: ParamControl.Swatches, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _stops = State(initialValue: current)
        _lastKnown = State(initialValue: current)
        _selected = State(initialValue: 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 12)
                if stops.indices.contains(selected) {
                    ColorPicker("", selection: selectedColor, supportsOpacity: true)
                        .labelsHidden()
                        .controlSize(.small)
                }
                countButton("minus", disabled: stops.count <= control.count.lowerBound) { removeSelected() }
                countButton("plus", disabled: stops.count >= control.count.upperBound) { addStop() }
                KeyframeDiamond(handle: handle, palette: palette)
            }
            strip
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !isDragging else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    stops = live
                    selected = Swift.min(selected, Swift.max(live.count - 1, 0))
                }
            }
        }
    }

    // MARK: The strip

    @ViewBuilder private var strip: some View {
        if stops.isEmpty {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.fieldFill)
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
                .frame(height: Self.stripHeight)
        } else if control.style == .blocks {
            HStack(spacing: 3) {
                ForEach(Array(stops.enumerated()), id: \.offset) { index, stop in
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(swiftUIColor(stop.color))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(index == selected ? OllinInspector.accent : palette.fieldStroke,
                                          lineWidth: index == selected ? 2 : 0.5))
                        .frame(maxWidth: .infinity)
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .onTapGesture { selected = index }
                }
            }
            .frame(height: Self.stripHeight)
        } else {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(LinearGradient(stops: bandStops, startPoint: .leading, endPoint: .trailing))
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.fieldStroke, lineWidth: 0.5)
                    ForEach(Array(stops.enumerated()), id: \.offset) { index, stop in
                        handleView(index: index, stop: stop)
                            .position(x: handleX(stop.position, in: geo.size.width),
                                      y: Self.stripHeight / 2)
                            .gesture(dragGesture(index: index, width: geo.size.width))
                    }
                }
            }
            .coordinateSpace(name: "swatchStrip")
            .frame(height: Self.stripHeight)
        }
    }

    /// The band, sampled from the value itself rather than interpolated between
    /// the stops: the ramp decides how two colors meet.
    private var bandStops: [SwiftUI.Gradient.Stop] {
        (0..<Self.bandSamples).map { step in
            let t = Double(step) / Double(Self.bandSamples - 1)
            return SwiftUI.Gradient.Stop(color: swiftUIColor(control.sample(t)), location: t)
        }
    }

    private func handleView(index: Int, stop: ParamControl.Swatches.Stop) -> some View {
        SwiftUI.Circle()
            .fill(swiftUIColor(stop.color))
            .overlay(SwiftUI.Circle()
                .strokeBorder(index == selected ? OllinInspector.accent : SwiftUI.Color.white.opacity(0.9),
                              lineWidth: index == selected ? 2.5 : 1.5))
            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
            .frame(width: Self.handleSize, height: Self.handleSize)
            .contentShape(SwiftUI.Circle())
    }

    private func handleX(_ position: Double, in width: CGFloat) -> CGFloat {
        let travel = Swift.max(width - Self.handleInset * 2, 1)
        return Self.handleInset + CGFloat(Swift.min(Swift.max(position, 0), 1)) * travel
    }

    /// A stop drags along the band but never past its neighbors, so the order
    /// the strip shows is the order the ramp holds and the dragged index stays
    /// the dragged index. It also stops a whole handle short of each neighbor:
    /// two stops on the same spot draw as one, and the one underneath can
    /// neither be seen nor grabbed back.
    private func dragGesture(index: Int, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("swatchStrip"))
            .onChanged { drag in
                isDragging = true
                selected = index
                guard stops.indices.contains(index) else { return }
                let travel = Swift.max(width - Self.handleInset * 2, 1)
                let quantum = ParamNumberText.dragQuantum(perPoint: 1 / Double(travel))
                // On the drag's grid, like every dragged value: a place on a
                // strip three hundred points long is a division with sixteen
                // digits otherwise.
                let raw = ParamNumberText.dragged(Double((drag.location.x - Self.handleInset) / travel),
                                                  perPoint: 1 / Double(travel), in: 0...1)
                let previous = index > 0 ? stops[index - 1].position : 0
                let next = index < stops.count - 1 ? stops[index + 1].position : 1
                let gap = Double(Self.handleSize / travel)
                // Stops already packed tighter than a handle (from a file, or a
                // very narrow strip) keep the plain neighbor clamp.
                let moved: Double
                if let room = ParamNumberText.room(above: index > 0 ? previous + gap : 0,
                                                   below: index < stops.count - 1 ? next - gap : 1,
                                                   quantum: quantum) {
                    moved = Swift.min(Swift.max(raw, room.lowerBound), room.upperBound)
                } else {
                    moved = Swift.min(Swift.max(raw, previous), next)
                }
                guard moved != stops[index].position else { return }
                stops[index].position = moved
                push()
            }
            .onEnded { _ in isDragging = false }
    }

    // MARK: Editing

    private var selectedColor: Binding<SwiftUI.Color> {
        Binding(
            get: {
                guard stops.indices.contains(selected) else { return .clear }
                return swiftUIColor(stops[selected].color)
            },
            set: { newValue in
                guard stops.indices.contains(selected), let value = ollinColor(newValue) else { return }
                guard value != stops[selected].color else { return }
                stops[selected].color = value
                push()
            })
    }

    private func addStop() {
        guard stops.count < control.count.upperBound else { return }
        let added = swatchStripAdding(to: stops, blocks: control.style == .blocks,
                                      sample: control.sample)
        stops = added.stops
        selected = added.selected
        push()
    }

    private func removeSelected() {
        guard stops.count > control.count.lowerBound, stops.indices.contains(selected) else { return }
        stops.remove(at: selected)
        selected = Swift.min(selected, Swift.max(stops.count - 1, 0))
        push()
    }

    /// Write the edited strip through the param, read back what it actually
    /// holds, and reflect + report that.
    private func push() {
        guard stops != lastKnown else { return }
        control.write(stops)
        let actual = control.read()
        if actual != stops { stops = actual }
        lastKnown = actual
        selected = Swift.min(selected, Swift.max(actual.count - 1, 0))
        onChange(handle.param.stored)
    }

    private func countButton(_ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SwiftUI.Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(disabled ? palette.textTertiary : .secondary)
                .frame(width: 20, height: 20)
                .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - Curve and bars

/// Where the add button puts a new point on a curve, and which point the row
/// selects after: the middle of the widest gap between two points, on the
/// curve itself (its height there), so the curve does not move when a point
/// is added. A curve that does not reach an end gains its point in the gap to
/// that end when that gap is the widest.
func curveGraphAdding(to points: [Vector2], sample: (Double) -> Double) -> (points: [Vector2], selected: Int) {
    // The middle of the widest gap and the curve's height there, both as a
    // hand would have left them: on short values.
    let x = middleOfTheWidestGap(between: points.map(\.x))
    return curveGraphInserting(at: x, into: points) {
        ParamNumberText.quantized(sample($0), quantum: ParamNumberText.placeQuantum)
    }
}

/// The middle of the widest gap between `places` (sorted, in `0...1`, the
/// two ends of the span counting as neighbors), on a short value. The middle
/// of a gap is a long number as often as not (0.1 and 0.7 meet at
/// 0.39999999999999997), so it lands on a thousandth when one stands
/// strictly between the two neighbors, and stays the true middle in a gap too
/// narrow to hold one.
func middleOfTheWidestGap(between places: [Double]) -> Double {
    var widest = (gap: -1.0, low: 0.0, high: 1.0)
    var previous = 0.0
    for place in places {
        if place - previous > widest.gap { widest = (place - previous, previous, place) }
        previous = place
    }
    if 1 - previous > widest.gap { widest = (1 - previous, previous, 1) }
    let middle = (widest.low + widest.high) / 2
    let rounded = ParamNumberText.quantized(middle, quantum: ParamNumberText.placeQuantum)
    return rounded > widest.low && rounded < widest.high ? rounded : middle
}

/// A point added at `x`, on the curve (its height there), and its index. A
/// point already standing at that `x` is selected instead, since a curve has
/// one height at each place.
func curveGraphInserting(at x: Double, into points: [Vector2],
                         sample: (Double) -> Double) -> (points: [Vector2], selected: Int) {
    let x = Swift.min(Swift.max(x, 0), 1)
    if let same = points.firstIndex(where: { $0.x == x }) { return (points, same) }
    var points = points
    let index = points.firstIndex { $0.x > x } ?? points.count
    points.insert(Vector2(x, Swift.min(Swift.max(sample(x), 0), 1)), at: index)
    return (points, index)
}

/// Point `index` moved toward `target`: its height held to `0...1`, and its
/// place held between its neighbors and `gap` short of each, so the order the
/// graph shows is the order the curve holds and the dragged index stays the
/// dragged index. Neighbors already closer than that keep the plain clamp.
func curveGraphMoving(_ points: [Vector2], index: Int, to target: Vector2, gap: Double,
                      quantum: Double? = nil) -> [Vector2] {
    guard points.indices.contains(index) else { return points }
    let previous = index > 0 ? points[index - 1].x : 0
    let next = index < points.count - 1 ? points[index + 1].x : 1
    // With the drag's `quantum`, the room between the neighbors ends on its
    // grid, so a point pushed against a neighbor stops on a short value
    // rather than on the neighbor's place plus a division.
    let x: Double
    if let room = ParamNumberText.room(above: index > 0 ? previous + gap : 0,
                                       below: index < points.count - 1 ? next - gap : 1,
                                       quantum: quantum) {
        x = Swift.min(Swift.max(target.x, room.lowerBound), room.upperBound)
    } else {
        x = Swift.min(Swift.max(target.x, previous), next)
    }
    var points = points
    points[index] = Vector2(x, Swift.min(Swift.max(target.y, 0), 1))
    return points
}

/// A drag across a row of bars, from bar `from` at `fromValue` to bar `to` at
/// `toValue`: every bar between the two takes its share of the way, so a
/// quick stroke that skips bars between two frames still paints them.
func barsPainting(_ values: [Double], from: Int, fromValue: Double, to: Int, toValue: Double,
                  quantum: Double? = nil) -> [Double] {
    var values = values
    guard values.indices.contains(to) else { return values }
    let start = values.indices.contains(from) ? from : to
    let span = to - start
    if span == 0 {
        values[to] = toValue
        return values
    }
    let direction = span > 0 ? 1 : -1
    for (offset, index) in stride(from: start, through: to, by: direction).enumerated() {
        // The two ends are the values the pointer left, as they are: one
        // may be the range's own end, which is on no grid.
        if offset == 0 || offset == abs(span) {
            values[index] = offset == 0 ? fromValue : toValue
            continue
        }
        let t = Double(offset) / Double(abs(span))
        let share = fromValue + (toValue - fromValue) * t
        // A bar between the two ends takes a share of the way, which is a
        // third or a seventh with every digit; on the stroke's own grid it
        // is the value the stroke would have left had it stopped there.
        values[index] = quantum.map { ParamNumberText.quantized(share, quantum: $0) } ?? share
    }
    return values
}

/// A `ResponseCurve` row: the name with the selected point's place and height
/// beside it and the buttons that add and take away a point, over a small
/// graph of the curve whose points drag. A press away from every point adds
/// one there, on the curve, and goes on dragging it.
private struct CurveParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Graph
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var points: [Vector2]
    /// What the param held when this row last wrote or pulled, so the sync pull
    /// can tell an external change from this row's own echo.
    @State private var lastKnown: [Vector2]
    @State private var selected: Int
    /// The point a drag holds, chosen when it starts and kept to its end.
    @State private var dragging: Int?
    @State private var isEditingField = false

    private static let graphHeight: CGFloat = 84
    private static let pointSize: CGFloat = 11
    /// How far the points' travel stays off each edge, so a point never clips.
    private static let inset: CGFloat = 7
    /// How near a press must land to a point to take it rather than add one.
    private static let reach: CGFloat = 9
    private static let samples = 96

    init(handle: ParamHandle, control: ParamControl.Graph, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _points = State(initialValue: current)
        _lastKnown = State(initialValue: current)
        _selected = State(initialValue: 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 8)
                if points.indices.contains(selected) {
                    ScrubbableField(value: coordinate(place: true), stepping: ParamStepping(range: placeRange),
                                    isInteracting: $isEditingField, palette: palette, prefix: "in")
                    ScrubbableField(value: coordinate(place: false), stepping: ParamStepping(range: 0...1),
                                    isInteracting: $isEditingField, palette: palette, prefix: "out")
                }
                countButton("minus", disabled: points.count <= control.count.lowerBound) { removeSelected() }
                countButton("plus", disabled: points.count >= control.count.upperBound) { addPoint() }
                KeyframeDiamond(handle: handle, palette: palette)
            }
            graph
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard dragging == nil, !isEditingField else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    points = live
                    selected = Swift.min(selected, Swift.max(live.count - 1, 0))
                }
            }
        }
    }

    // MARK: The graph

    private var graph: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.fieldFill)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5)
                SwiftUI.Path { path in
                    for q in [0.25, 0.5, 0.75] {
                        path.move(to: place(Vector2(q, 0), in: size))
                        path.addLine(to: place(Vector2(q, 1), in: size))
                        path.move(to: place(Vector2(0, q), in: size))
                        path.addLine(to: place(Vector2(1, q), in: size))
                    }
                }
                .stroke(palette.separator, lineWidth: 0.5)
                SwiftUI.Path { path in
                    path.move(to: place(Vector2(0, 0), in: size))
                    for (x, y) in curveSamples { path.addLine(to: place(Vector2(x, y), in: size)) }
                    path.addLine(to: place(Vector2(1, 0), in: size))
                    path.closeSubpath()
                }
                .fill(OllinInspector.accent.opacity(0.14))
                SwiftUI.Path { path in
                    for (index, sample) in curveSamples.enumerated() {
                        let point = place(Vector2(sample.x, sample.y), in: size)
                        if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                }
                .stroke(OllinInspector.accent, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    let isSelected = index == selected
                    SwiftUI.Circle()
                        .fill(isSelected ? OllinInspector.accent : SwiftUI.Color.white)
                        .overlay(SwiftUI.Circle()
                            .strokeBorder(isSelected ? SwiftUI.Color.white : OllinInspector.accent,
                                          lineWidth: isSelected ? 2 : 1.5))
                        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                        .frame(width: Self.pointSize, height: Self.pointSize)
                        .position(place(point, in: size))
                }
            }
            .contentShape(SwiftUI.Rectangle())
            .gesture(dragGesture(in: size))
        }
        .frame(height: Self.graphHeight)
    }

    /// The curve as the sketch reads it, sampled across the graph: asked of
    /// the value itself, so the row draws exactly what `falloff(t)` returns.
    private var curveSamples: [(x: Double, y: Double)] {
        (0...Self.samples).map { step in
            let x = Double(step) / Double(Self.samples)
            return (x, control.sample(x))
        }
    }

    private func travel(_ size: CGSize) -> CGSize {
        CGSize(width: Swift.max(size.width - Self.inset * 2, 1),
               height: Swift.max(size.height - Self.inset * 2, 1))
    }

    private func place(_ point: Vector2, in size: CGSize) -> CGPoint {
        let area = travel(size)
        return CGPoint(x: Self.inset + CGFloat(point.x) * area.width,
                       y: Self.inset + CGFloat(1 - point.y) * area.height)
    }

    private func value(at location: CGPoint, in size: CGSize) -> Vector2 {
        let area = travel(size)
        let x = Double((location.x - Self.inset) / area.width)
        let y = 1 - Double((location.y - Self.inset) / area.height)
        return Vector2(ParamNumberText.dragged(x, perPoint: 1 / Double(area.width), in: 0...1),
                       ParamNumberText.dragged(y, perPoint: 1 / Double(area.height), in: 0...1))
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if dragging == nil {
                    let nearest = points.indices.min { a, b in
                        distance(place(points[a], in: size), drag.startLocation)
                            < distance(place(points[b], in: size), drag.startLocation)
                    }
                    if let nearest, distance(place(points[nearest], in: size), drag.startLocation) <= Self.reach {
                        dragging = nearest
                    } else if points.count < control.count.upperBound {
                        let added = curveGraphInserting(at: value(at: drag.startLocation, in: size).x,
                                                        into: points, sample: control.sample)
                        points = added.points
                        dragging = added.selected
                    } else {
                        return
                    }
                    selected = dragging ?? selected
                }
                guard let index = dragging else { return }
                let gap = Double(Self.pointSize / travel(size).width)
                points = curveGraphMoving(points, index: index, to: value(at: drag.location, in: size), gap: gap,
                                          quantum: ParamNumberText.dragQuantum(
                                              perPoint: 1 / Double(travel(size).width)))
                push()
            }
            .onEnded { _ in dragging = nil }
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    // MARK: Editing

    /// Where the selected point may be placed: between its neighbors.
    private var placeRange: ClosedRange<Double> {
        guard points.indices.contains(selected) else { return 0...1 }
        let low = selected > 0 ? points[selected - 1].x : 0
        let high = selected < points.count - 1 ? points[selected + 1].x : 1
        return low <= high ? low...high : 0...1
    }

    /// The selected point's place (`place: true`) or height, as the pill
    /// edits it.
    private func coordinate(place: Bool) -> Binding<Double> {
        Binding(
            get: {
                guard points.indices.contains(selected) else { return 0 }
                return place ? points[selected].x : points[selected].y
            },
            set: { newValue in
                guard points.indices.contains(selected) else { return }
                let current = points[selected]
                let target = place ? Vector2(newValue, current.y) : Vector2(current.x, newValue)
                // A place typed onto a neighbor's stops just short of it: on
                // the same place the curve would keep only one of the two.
                points = curveGraphMoving(points, index: selected, to: target, gap: 0.001)
                push()
            })
    }

    private func addPoint() {
        guard points.count < control.count.upperBound else { return }
        let added = curveGraphAdding(to: points, sample: control.sample)
        points = added.points
        selected = added.selected
        push()
    }

    private func removeSelected() {
        guard points.count > control.count.lowerBound, points.indices.contains(selected) else { return }
        points.remove(at: selected)
        selected = Swift.min(selected, Swift.max(points.count - 1, 0))
        push()
    }

    /// Write the edited curve through the param, read back what it actually
    /// holds, and reflect and report that.
    private func push() {
        guard points != lastKnown else { return }
        control.write(points)
        let actual = control.read()
        if actual != points { points = actual }
        lastKnown = actual
        selected = Swift.min(selected, Swift.max(actual.count - 1, 0))
        onChange(handle.param.stored)
    }

    private func countButton(_ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SwiftUI.Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(disabled ? palette.textTertiary : .secondary)
                .frame(width: 20, height: 20)
                .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.fieldStroke, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

/// A list-of-numbers row: the name with the selected bar's number and value
/// beside it, over one bar per value. A drag across the bars paints them, each
/// bar taking the height under the pointer, and a range that crosses zero
/// grows its bars up and down from the zero line.
private struct BarsParamRow: View {
    let handle: ParamHandle
    let control: ParamControl.Bars
    let palette: OllinInspector.Palette
    let iconGutter: Bool
    let onChange: (ParamStored) -> Void

    @State private var values: [Double]
    @State private var lastKnown: [Double]
    @State private var selected = 0
    /// The bar and value the drag last painted, so the next move fills the
    /// bars between; nil while no drag is under way.
    @State private var lastPainted: (index: Int, value: Double)?
    @State private var isEditingField = false

    private static let stripHeight: CGFloat = 52
    private static let spacing: CGFloat = 2.5

    init(handle: ParamHandle, control: ParamControl.Bars, palette: OllinInspector.Palette,
         iconGutter: Bool, onChange: @escaping (ParamStored) -> Void) {
        self.handle = handle
        self.control = control
        self.palette = palette
        self.iconGutter = iconGutter
        self.onChange = onChange
        let current = control.read()
        _values = State(initialValue: current)
        _lastKnown = State(initialValue: current)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ParamRowLabel(handle: handle, palette: palette, iconGutter: iconGutter)
                Spacer(minLength: 8)
                if values.indices.contains(selected) {
                    ScrubbableField(value: selectedValue,
                                    stepping: ParamStepping(range: control.range, step: control.step),
                                    isInteracting: $isEditingField, palette: palette,
                                    prefix: "\(selected + 1)")
                }
                KeyframeDiamond(handle: handle, palette: palette)
            }
            strip
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard lastPainted == nil, !isEditingField else { continue }
                let live = control.read()
                if live != lastKnown {
                    lastKnown = live
                    values = live
                    selected = Swift.min(selected, Swift.max(live.count - 1, 0))
                }
            }
        }
    }

    // MARK: The bars

    private var strip: some View {
        GeometryReader { geo in
            let size = geo.size
            let zero = zeroFraction
            HStack(alignment: .bottom, spacing: Self.spacing) {
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    let level = fraction(value)
                    let top = Swift.max(level, zero)
                    let height = Swift.max(abs(level - zero) * Double(size.height), 2)
                    ZStack(alignment: .top) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(palette.fieldFill)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(index == selected ? OllinInspector.accent : OllinInspector.accent.opacity(0.55))
                            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(SwiftUI.Color.white.opacity(index == selected ? 0.85 : 0),
                                              lineWidth: 1.25))
                            .frame(height: CGFloat(height))
                            .offset(y: CGFloat(1 - top) * size.height)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                }
            }
            .contentShape(SwiftUI.Rectangle())
            .gesture(paintGesture(in: size))
        }
        .frame(height: Self.stripHeight)
        .overlay(alignment: .bottom) { beatMarks.offset(y: 6) }
        .padding(.bottom, showsBeats ? 6 : 0)
    }

    /// Whether the row counts in fours: a pattern of 8, 12, 16 bars or more.
    private var showsBeats: Bool { values.count >= 8 && values.count % 4 == 0 }

    /// A small mark under every fourth bar, so a long pattern reads in beats.
    @ViewBuilder private var beatMarks: some View {
        if showsBeats {
            GeometryReader { geo in
                let width = (geo.size.width - Self.spacing * CGFloat(values.count - 1)) / CGFloat(values.count)
                ForEach(Array(stride(from: 0, to: values.count, by: 4)), id: \.self) { index in
                    SwiftUI.Rectangle()
                        .fill(palette.textTertiary)
                        .frame(width: 1, height: 3)
                        .position(x: CGFloat(index) * (width + Self.spacing) + 0.5, y: 1.5)
                }
            }
            .frame(height: 3)
        }
    }

    /// Where a value sits on the bar's height, 0 at the bottom of the range.
    private func fraction(_ value: Double) -> Double {
        let span = control.range.upperBound - control.range.lowerBound
        guard span > 0 else { return 0 }
        return Swift.min(Swift.max((value - control.range.lowerBound) / span, 0), 1)
    }

    /// The line bars grow from: zero when the range holds it, else its bottom.
    private var zeroFraction: Double {
        control.range.contains(0) ? fraction(0) : 0
    }

    private func paintGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard !values.isEmpty, size.width > 0, size.height > 0 else { return }
                let slot = size.width / CGFloat(values.count)
                let index = Swift.min(Swift.max(Int(drag.location.x / slot), 0), values.count - 1)
                let span = control.range.upperBound - control.range.lowerBound
                let raw = control.range.lowerBound + (1 - Double(drag.location.y / size.height)) * span
                let value = snapped(ParamNumberText.dragged(raw, perPoint: span / Double(size.height),
                                                            in: control.range))
                let from = lastPainted ?? (index, value)
                values = barsPainting(values, from: from.index, fromValue: from.value,
                                      to: index, toValue: value,
                                      quantum: ParamNumberText.dragQuantum(
                                          perPoint: span / Double(size.height))).map(snapped)
                lastPainted = (index, value)
                selected = index
                push()
            }
            .onEnded { _ in lastPainted = nil }
    }

    /// A value on the row's step, when it has one.
    private func snapped(_ value: Double) -> Double {
        guard let step = control.step, step > 0 else { return value }
        let lower = control.range.lowerBound
        let stepped = value.onGrid(of: step, from: lower)
        return Swift.min(Swift.max(stepped, lower), control.range.upperBound)
    }

    // MARK: Editing

    private var selectedValue: Binding<Double> {
        Binding(
            get: { values.indices.contains(selected) ? values[selected] : 0 },
            set: { newValue in
                guard values.indices.contains(selected) else { return }
                values[selected] = newValue
                push()
            })
    }

    /// Write the edited list through the param, read back what it actually
    /// holds (clamped and snapped per value), and reflect and report that.
    private func push() {
        guard values != lastKnown else { return }
        control.write(values)
        let actual = control.read()
        if actual != values { values = actual }
        lastKnown = actual
        onChange(handle.param.stored)
    }
}
