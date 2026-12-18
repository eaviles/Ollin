import Foundation
import os
import Synchronization

/// How a `@Param` eases into a new value instead of snapping to it. Pass one to a
/// parameter to soften *every* source that drives the parameter: a MIDI fader, an OSC
/// address, or a drag of the inspector slider all glide rather than jump.
///
/// ```swift
/// @Param(20...400, smoothing: .eased(0.3)) var radius = 120.0   // 0.3s glide
/// @Param(0...1, smoothing: .smoothed) var mix = 0.5             // adaptive 1€ filter
/// @Param(0...127) var snappy = 64.0                             // immediate (default)
/// ```
///
/// `.eased` glides to the target over a fixed time along an `Easing` curve:
/// crisp and predictable. `.smoothed` runs the value through a `OneEuroFilter`,
/// which stays steady while the parameter is still and opens up as it moves, the
/// better feel for a hand on live hardware. Smoothing applies to `Double`
/// parameters; the other kinds switch instantly.
public enum ParamSmoothing: Sendable {
    /// Glide to each new value over `duration` seconds, shaped by `curve`.
    case eased(duration: Double, curve: Easing)
    /// Denoise the value with a 1€ filter (Casiez, Roussel & Vogel): `minCutoff`
    /// sets the resting smoothness, `beta` how quickly it opens up as the value
    /// moves.
    case smoothed(minCutoff: Double, beta: Double)

    /// `.eased(0.3)`: a glide of `duration` seconds with a gentle ease-out.
    public static func eased(_ duration: Double, curve: Easing = .easeOut) -> ParamSmoothing {
        .eased(duration: duration, curve: curve)
    }

    /// The 1€ filter at its gentle defaults, a good start for a live parameter.
    public static var smoothed: ParamSmoothing { .smoothed(minCutoff: 1, beta: 0.007) }
}

// MARK: - Stored values

/// A parameter value in its host-persistable form. The live hosts record one per
/// tuned parameter (keyed by property name) and re-apply it across reloads, so the
/// payload is a small, codable value rather than the parameter's Swift type.
public enum ParamStored: Equatable, Sendable, Codable {
    /// A `Double` or `Int` parameter's value.
    case number(Double)
    /// A `Bool` parameter's value.
    case boolean(Bool)
    /// An enum parameter's selected case, by its case name.
    case option(String)
    /// A `Color` parameter's value, as sRGB components in `0...1`.
    case color(red: Double, green: Double, blue: Double, alpha: Double)
    /// A `Vector2` parameter's value.
    case vector(x: Double, y: Double)
    /// A `Vector3` parameter's value.
    case vector3(x: Double, y: Double, z: Double)
    /// A `Rectangle` parameter's value.
    case rectangle(x: Double, y: Double, width: Double, height: Double)
    /// An `Insets` parameter's value.
    case insets(top: Double, right: Double, bottom: Double, left: Double)
    /// A `ClosedRange<Double>` parameter's value.
    case range(lower: Double, upper: Double)
    /// A `String` parameter's value.
    case text(String)
    /// A `Palette` or `Ramp` parameter's value: its colors in order, each with
    /// the position it sits at, and the name of the space a ramp blends
    /// through (`nil` for a palette, whose colors are evenly spread and never
    /// blended).
    case colors(stops: [ParamColorStop], space: String?)
    /// A `ResponseCurve` parameter's value: the points it passes through, in
    /// order of `x`, each inside the unit square.
    case curve([Vector2])
    /// A list-of-numbers parameter's value (`[Double]` or `[Int]`), one number
    /// per bar, in order.
    case numbers([Double])

    /// The stored spelling of every case. `rectangle` travels as `"rect"`,
    /// the key takes, checkpoints, and the room's messages carry on the wire.
    enum CodingKeys: String, CodingKey {
        case number, boolean, option, color, vector, vector3
        case rectangle = "rect"
        case insets, range, text, colors, curve, numbers
    }
}

/// One color of a stored palette or ramp: where it sits in `0...1`, and its
/// sRGB components.
public struct ParamColorStop: Equatable, Sendable, Codable {
    public var position: Double
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(position: Double, red: Double, green: Double, blue: Double, alpha: Double) {
        self.position = position
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(position: Double, color: Color) {
        self.init(position: position, red: color.red, green: color.green,
                  blue: color.blue, alpha: color.alpha)
    }

    /// The stop's color.
    public var color: Color {
        Color(red: red, green: green, blue: blue, alpha: alpha)
    }
}

/// Positions for `count` colors spread evenly over `0...1`, which is how a
/// palette's colors sit (and how `Palette.ramp(in:)` places them).
private func evenPositions(_ count: Int) -> [Double] {
    guard count > 1 else { return count == 1 ? [0] : [] }
    return (0..<count).map { Double($0) / Double(count - 1) }
}

// MARK: - Controls

/// A type-erased description of the inspector control that edits a parameter:
/// which control kind to show, its metadata, and closures that read and write
/// the live value. The inspector switches on this to build the right row; the
/// closures are safe to call from the main thread while anything else drives
/// the same parameter.
public enum ParamControl {
    case slider(Slider)
    case stepper(Stepper)
    case toggle(Toggle)
    case menu(Menu)
    case colorWell(ColorWell)
    case vector(Vector)
    case vector3(Vector3Fields)
    case rectangle(RectangleFields)
    case insets(InsetsFields)
    case range(RangeFields)
    case text(TextBox)
    case swatches(Swatches)
    case graph(Graph)
    case bars(Bars)

    /// A `Double` parameter: a slider over `range`, optionally snapped to `step`.
    /// `style: .field` drops the track and leaves the scrubbable value field.
    public struct Slider: Sendable {
        public let range: ClosedRange<Double>
        public let step: Double?
        public let style: ParamNumericStyle
        public let read: @Sendable () -> Double
        public let write: @Sendable (Double) -> Void
        public init(range: ClosedRange<Double>, step: Double?,
                    style: ParamNumericStyle = .slider,
                    read: @escaping @Sendable () -> Double,
                    write: @escaping @Sendable (Double) -> Void) {
            self.range = range; self.step = step; self.style = style; self.read = read; self.write = write
        }
    }

    /// An `Int` parameter: a value field with increment/decrement, stepping by `step`.
    public struct Stepper: Sendable {
        public let range: ClosedRange<Int>
        public let step: Int
        public let read: @Sendable () -> Int
        public let write: @Sendable (Int) -> Void
        public init(range: ClosedRange<Int>, step: Int,
                    read: @escaping @Sendable () -> Int,
                    write: @escaping @Sendable (Int) -> Void) {
            self.range = range; self.step = step; self.read = read; self.write = write
        }
    }

    /// A `Bool` parameter: an on/off switch.
    public struct Toggle: Sendable {
        public let read: @Sendable () -> Bool
        public let write: @Sendable (Bool) -> Void
        public init(read: @escaping @Sendable () -> Bool,
                    write: @escaping @Sendable (Bool) -> Void) {
            self.read = read; self.write = write
        }
    }

    /// An enum parameter: a pop-up menu (or segmented control) over `options`,
    /// addressed by index. `groups` folds a long list into submenus; a host
    /// that shows a flat list reads `options` alone and loses nothing.
    public struct Menu: Sendable {
        public let options: [String]
        public let style: ParamMenuStyle
        /// The submenus the pop-up folds some of its options into, or none
        /// for a flat list. An option no group names stays on the menu's
        /// first level.
        public let groups: [Group]
        public let read: @Sendable () -> Int
        public let write: @Sendable (Int) -> Void
        public init(options: [String], style: ParamMenuStyle = .menu,
                    groups: [Group] = [],
                    read: @escaping @Sendable () -> Int,
                    write: @escaping @Sendable (Int) -> Void) {
            self.options = options; self.style = style; self.groups = groups
            self.read = read; self.write = write
        }

        /// One submenu: its title, and the options under it by their index
        /// in `options`.
        public struct Group: Sendable, Equatable {
            public let title: String
            public let indices: [Int]
            public init(title: String, indices: [Int]) {
                self.title = title; self.indices = indices
            }
        }

        /// One row of the menu's first level: an option on its own, or a
        /// submenu.
        package enum Row: Sendable, Equatable {
            case option(Int)
            case group(Group)
        }

        /// The first level as it reads top to bottom, in the order of
        /// `options`: an option no group names is a row where it stands, and
        /// a submenu is a row where its first option stood. Every option is
        /// reachable exactly once: an index outside `options` is dropped, an
        /// option two groups name stays with the first, and a group left
        /// with nothing is no row at all.
        package var rows: [Row] {
            var owner: [Int: Int] = [:]
            var kept: [[Int]] = Array(repeating: [], count: groups.count)
            for (g, group) in groups.enumerated() {
                for index in group.indices where options.indices.contains(index) && owner[index] == nil {
                    owner[index] = g
                    kept[g].append(index)
                }
            }
            var placed: Set<Int> = []
            var rows: [Row] = []
            for index in options.indices {
                guard let g = owner[index] else {
                    rows.append(.option(index))
                    continue
                }
                if placed.insert(g).inserted {
                    rows.append(.group(Group(title: groups[g].title, indices: kept[g])))
                }
            }
            return rows
        }

        /// What an option reads inside the submenu titled `title`: its name
        /// without the title's words where it ends or begins with them
        /// ("Ease In Out Cubic" under "Cubic" reads "Ease In Out"), and its
        /// whole name where that would leave nothing or the title is not
        /// part of it.
        package static func shortLabel(_ option: String, under title: String) -> String {
            let words = option.split(separator: " ")
            let drop = title.split(separator: " ")
            guard !drop.isEmpty, words.count > drop.count else { return option }
            func matches(_ slice: ArraySlice<Substring>) -> Bool {
                zip(slice, drop).allSatisfy { $0.lowercased() == $1.lowercased() }
            }
            if matches(words.suffix(drop.count)) {
                return words.dropLast(drop.count).joined(separator: " ")
            }
            if matches(words.prefix(drop.count)) {
                return words.dropFirst(drop.count).joined(separator: " ")
            }
            return option
        }
    }

    /// A `Color` parameter: a color well.
    public struct ColorWell: Sendable {
        public let read: @Sendable () -> Color
        public let write: @Sendable (Color) -> Void
        public init(read: @escaping @Sendable () -> Color,
                    write: @escaping @Sendable (Color) -> Void) {
            self.read = read; self.write = write
        }
    }

    /// A `Vector2` parameter: paired x/y value fields, each over its own range,
    /// optionally with an XY pad below (`style: .pad`).
    public struct Vector: Sendable {
        public let xRange: ClosedRange<Double>
        public let yRange: ClosedRange<Double>
        public let style: ParamVectorStyle
        public let read: @Sendable () -> Vector2
        public let write: @Sendable (Vector2) -> Void
        public init(xRange: ClosedRange<Double>, yRange: ClosedRange<Double>,
                    style: ParamVectorStyle = .fields,
                    read: @escaping @Sendable () -> Vector2,
                    write: @escaping @Sendable (Vector2) -> Void) {
            self.xRange = xRange; self.yRange = yRange; self.style = style
            self.read = read; self.write = write
        }
    }

    /// A `Vector3` parameter: x/y/z value fields, each over its own range.
    public struct Vector3Fields: Sendable {
        public let xRange: ClosedRange<Double>
        public let yRange: ClosedRange<Double>
        public let zRange: ClosedRange<Double>
        public let read: @Sendable () -> Vector3
        public let write: @Sendable (Vector3) -> Void
        public init(xRange: ClosedRange<Double>, yRange: ClosedRange<Double>,
                    zRange: ClosedRange<Double>,
                    read: @escaping @Sendable () -> Vector3,
                    write: @escaping @Sendable (Vector3) -> Void) {
            self.xRange = xRange; self.yRange = yRange; self.zRange = zRange
            self.read = read; self.write = write
        }
    }

    /// A `Rectangle` parameter: x/y/w/h value fields, each over its own range.
    public struct RectangleFields: Sendable {
        public let xRange: ClosedRange<Double>
        public let yRange: ClosedRange<Double>
        public let widthRange: ClosedRange<Double>
        public let heightRange: ClosedRange<Double>
        public let read: @Sendable () -> Rectangle
        public let write: @Sendable (Rectangle) -> Void
        public init(xRange: ClosedRange<Double>, yRange: ClosedRange<Double>,
                    widthRange: ClosedRange<Double>, heightRange: ClosedRange<Double>,
                    read: @escaping @Sendable () -> Rectangle,
                    write: @escaping @Sendable (Rectangle) -> Void) {
            self.xRange = xRange; self.yRange = yRange
            self.widthRange = widthRange; self.heightRange = heightRange
            self.read = read; self.write = write
        }
    }

    /// An `Insets` parameter: t/r/b/l value fields sharing one per-edge range.
    public struct InsetsFields: Sendable {
        public let edgeRange: ClosedRange<Double>
        public let read: @Sendable () -> Insets
        public let write: @Sendable (Insets) -> Void
        public init(edgeRange: ClosedRange<Double>,
                    read: @escaping @Sendable () -> Insets,
                    write: @escaping @Sendable (Insets) -> Void) {
            self.edgeRange = edgeRange; self.read = read; self.write = write
        }
    }

    /// A `ClosedRange<Double>` parameter: min/max value fields within `outer`, over
    /// a two-thumb slider by default (`style: .field` drops the track).
    public struct RangeFields: Sendable {
        public let outer: ClosedRange<Double>
        public let style: ParamNumericStyle
        public let read: @Sendable () -> ClosedRange<Double>
        public let write: @Sendable (ClosedRange<Double>) -> Void
        public init(outer: ClosedRange<Double>,
                    style: ParamNumericStyle = .slider,
                    read: @escaping @Sendable () -> ClosedRange<Double>,
                    write: @escaping @Sendable (ClosedRange<Double>) -> Void) {
            self.outer = outer; self.style = style; self.read = read; self.write = write
        }
    }

    /// A `String` parameter: a free text field.
    public struct TextBox: Sendable {
        public let read: @Sendable () -> String
        public let write: @Sendable (String) -> Void
        public init(read: @escaping @Sendable () -> String,
                    write: @escaping @Sendable (String) -> Void) {
            self.read = read; self.write = write
        }
    }

    /// A `Palette` or `Ramp` parameter: a strip of colors, each opened in a color
    /// well. Every color carries the position it sits at, so a ramp's stops
    /// can be moved along the band; a palette's colors are spread evenly and
    /// their positions only say where each block is drawn.
    public struct Swatches: Sendable {
        /// One color on the strip.
        public struct Stop: Equatable, Sendable {
            public var position: Double
            public var color: Color
            public init(position: Double, color: Color) {
                self.position = position
                self.color = color
            }
        }

        /// Whether the strip reads as blocks or as one blended band.
        public let style: ParamSwatchStyle
        /// How many colors the strip may hold; the add and remove buttons stop
        /// at its ends.
        public let count: ClosedRange<Int>
        /// What the value itself shows at `t`. The blended band draws this
        /// rather than a plain gradient between the stops, since a ramp blends
        /// through a space of its own choosing.
        public let sample: @Sendable (Double) -> Color
        public let read: @Sendable () -> [Stop]
        public let write: @Sendable ([Stop]) -> Void

        public init(style: ParamSwatchStyle, count: ClosedRange<Int>,
                    sample: @escaping @Sendable (Double) -> Color,
                    read: @escaping @Sendable () -> [Stop],
                    write: @escaping @Sendable ([Stop]) -> Void) {
            self.style = style; self.count = count; self.sample = sample
            self.read = read; self.write = write
        }
    }

    /// A `ResponseCurve` parameter: a small graph whose points drag, with
    /// buttons that add and take away a point.
    public struct Graph: Sendable {
        /// How many points the curve may hold; the add and remove buttons
        /// stop at its ends.
        public let count: ClosedRange<Int>
        /// The curve's own height at `x`. The graph draws this rather than a
        /// line of its own between the points, so the row shows the curve the
        /// sketch reads.
        public let sample: @Sendable (Double) -> Double
        public let read: @Sendable () -> [Vector2]
        public let write: @Sendable ([Vector2]) -> Void

        public init(count: ClosedRange<Int>,
                    sample: @escaping @Sendable (Double) -> Double,
                    read: @escaping @Sendable () -> [Vector2],
                    write: @escaping @Sendable ([Vector2]) -> Void) {
            self.count = count; self.sample = sample
            self.read = read; self.write = write
        }
    }

    /// A list of numbers: one bar per value, each over `range` and snapped to
    /// `step`. The number of bars is the list's, fixed by the declaration.
    public struct Bars: Sendable {
        public let range: ClosedRange<Double>
        public let step: Double?
        public let read: @Sendable () -> [Double]
        public let write: @Sendable ([Double]) -> Void

        public init(range: ClosedRange<Double>, step: Double?,
                    read: @escaping @Sendable () -> [Double],
                    write: @escaping @Sendable ([Double]) -> Void) {
            self.range = range; self.step = step; self.read = read; self.write = write
        }
    }
}

// MARK: - Value kinds

/// How a numeric parameter presents in the inspector.
public enum ParamNumericStyle: Sendable {
    /// A slider with the value field beside it (the default). For a
    /// `ClosedRange` parameter this is a two-thumb slider.
    case slider
    /// The value field alone: scrub or type, no track. The fit for a precise
    /// quantity or a range so wide a slider's resolution would be useless.
    case field
}

/// How a `Vector2` parameter presents in the inspector.
public enum ParamVectorStyle: Sendable {
    /// Paired x/y value fields (the default).
    case fields
    /// The x/y fields plus an XY pad: drag a dot in a square mapped to the
    /// two ranges. The fit for a position or direction tuned by feel.
    case pad
}

/// How an option (enum or named-choices) parameter presents in the inspector.
public enum ParamMenuStyle: Sendable {
    /// A pop-up menu (the default). Scales to any number of options.
    case menu
    /// A segmented control: every option visible at once. The fit for two to
    /// four short names; more than fits the row falls back to reading poorly,
    /// so prefer the menu for long case lists.
    case segmented
}

/// How a `Palette` or `Ramp` parameter presents in the inspector.
public enum ParamSwatchStyle: Sendable {
    /// Separate blocks of color, one per swatch: a `Palette`.
    case blocks
    /// One blended band with a handle per stop: a `Ramp`.
    case gradient
}

/// The constraint payload of a `Palette` or `Ramp` parameter: how many colors
/// the strip may hold, and how it reads.
public struct ParamSwatchConstraints: Sendable {
    public var count: ClosedRange<Int>
    public var style: ParamSwatchStyle
    public init(count: ClosedRange<Int>, style: ParamSwatchStyle) {
        self.count = count
        self.style = style
    }
}

/// The constraint payload of a `ResponseCurve` parameter: how many points the
/// curve may hold.
public struct ParamCurveConstraints: Sendable {
    public var count: ClosedRange<Int>
    public init(count: ClosedRange<Int>) {
        self.count = count
    }
}

/// The numeric constraint payload of a `Double` or `Int` parameter: the allowed
/// range, an optional step the value snaps to, and the presentation style.
public struct ParamNumericConstraints<Number: Comparable & Sendable>: Sendable {
    public var range: ClosedRange<Number>
    public var step: Number?
    public var style: ParamNumericStyle
    public init(range: ClosedRange<Number>, step: Number? = nil, style: ParamNumericStyle = .slider) {
        self.range = range
        self.step = step
        self.style = style
    }
}

/// A value a `@Param` can hold. Each kind carries its own constraint payload
/// (a numeric range, or nothing), knows how to clamp to it, round-trips through
/// `ParamStored` for host persistence, and describes the inspector control that
/// edits it. The built-in kinds cover the numbers, `Bool`, `Color`, the geometry
/// values, text, palettes and ramps, curves (`ResponseCurve`), lists of numbers,
/// and any enum conforming to `ParamOption`.
/// A type of your own conforms the same way and is wrapped through
/// `Param.init(wrappedValue:constraints:icon:group:)`, or the bare form when
/// its `Constraints` is `Void`.
public protocol ParamValue: Equatable, Sendable {
    associatedtype Constraints: Sendable
    static func clamped(_ value: Self, by constraints: Constraints) -> Self
    static func stored(_ value: Self) -> ParamStored
    static func restored(_ stored: ParamStored) -> Self?
    /// The value a payload restores over `current`, the value the parameter
    /// holds at the time. The default ignores `current`; a type whose payload
    /// carries less than the value (a `Tempo` persists its beats per minute,
    /// not its beats per bar) keeps the rest from `current`.
    static func restored(_ stored: ParamStored, keeping current: Self) -> Self?
    static func control(for param: Param<Self>) -> ParamControl
    /// The value as 64 bits, for a kind a read can take without the lock (a
    /// `Double`, an `Int`, a `Bool`), or `nil` for a kind that does not fit (a
    /// color, a vector, a palette, text), which reads through the lock. The
    /// default is `nil`; a type that answers must answer `value(fromBits:)` too.
    static func bits(of value: Self) -> UInt64?
    /// The value back from the bits `bits(of:)` gave, or `nil` for a kind that
    /// gives none.
    static func value(fromBits bits: UInt64) -> Self?
}

public extension ParamValue {
    static func restored(_ stored: ParamStored, keeping current: Self) -> Self? {
        restored(stored)
    }
    static func bits(of value: Self) -> UInt64? { nil }
    static func value(fromBits bits: UInt64) -> Self? { nil }
}

extension Double: ParamValue {
    public typealias Constraints = ParamNumericConstraints<Double>

    public static func clamped(_ value: Double, by constraints: Constraints) -> Double {
        var v = Swift.min(Swift.max(value, constraints.range.lowerBound), constraints.range.upperBound)
        if let step = constraints.step, step > 0 {
            // The mark as the decimal the range and the step name, so the
            // value held is the one a person would type for it.
            v = v.onGrid(of: step, from: constraints.range.lowerBound)
            v = Swift.min(v, constraints.range.upperBound)
        }
        return v
    }

    public static func stored(_ value: Double) -> ParamStored { .number(value) }

    public static func bits(of value: Double) -> UInt64? { value.bitPattern }
    public static func value(fromBits bits: UInt64) -> Double? { Double(bitPattern: bits) }

    public static func restored(_ stored: ParamStored) -> Double? {
        guard case .number(let v) = stored else { return nil }
        return v
    }

    public static func control(for param: Param<Double>) -> ParamControl {
        .slider(.init(range: param.constraints.range, step: param.constraints.step,
                      style: param.constraints.style,
                      read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Int: ParamValue {
    public typealias Constraints = ParamNumericConstraints<Int>

    public static func clamped(_ value: Int, by constraints: Constraints) -> Int {
        var v = Swift.min(Swift.max(value, constraints.range.lowerBound), constraints.range.upperBound)
        if let step = constraints.step, step > 1 {
            let lower = constraints.range.lowerBound
            v = lower + (v - lower + step / 2) / step * step
            v = Swift.min(v, constraints.range.upperBound)
        }
        return v
    }

    public static func stored(_ value: Int) -> ParamStored { .number(Double(value)) }

    public static func bits(of value: Int) -> UInt64? { UInt64(bitPattern: Int64(value)) }
    public static func value(fromBits bits: UInt64) -> Int? { Int(Int64(bitPattern: bits)) }

    public static func restored(_ stored: ParamStored) -> Int? {
        // A stored number arrives from a file or a wire, so one that is not
        // finite or does not fit in an `Int` restores nothing rather than trapping.
        guard case .number(let v) = stored else { return nil }
        return v.int(rounded: .toNearestOrAwayFromZero)
    }

    public static func control(for param: Param<Int>) -> ParamControl {
        .stepper(.init(range: param.constraints.range, step: param.constraints.step ?? 1,
                       read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Bool: ParamValue {
    public typealias Constraints = Void
    public static func clamped(_ value: Bool, by _: Void) -> Bool { value }
    public static func stored(_ value: Bool) -> ParamStored { .boolean(value) }

    public static func bits(of value: Bool) -> UInt64? { value ? 1 : 0 }
    public static func value(fromBits bits: UInt64) -> Bool? { bits != 0 }
    public static func restored(_ stored: ParamStored) -> Bool? {
        guard case .boolean(let v) = stored else { return nil }
        return v
    }
    public static func control(for param: Param<Bool>) -> ParamControl {
        .toggle(.init(read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Color: ParamValue {
    public typealias Constraints = Void
    public static func clamped(_ value: Color, by _: Void) -> Color { value }
    public static func stored(_ value: Color) -> ParamStored {
        .color(red: value.red, green: value.green, blue: value.blue, alpha: value.alpha)
    }
    public static func restored(_ stored: ParamStored) -> Color? {
        guard case .color(let r, let g, let b, let a) = stored else { return nil }
        return Color(red: r, green: g, blue: b, alpha: a)
    }
    public static func control(for param: Param<Color>) -> ParamControl {
        .colorWell(.init(read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

/// The per-axis constraint payload of a `Vector2` parameter.
public struct ParamVectorConstraints: Sendable {
    public var x: ClosedRange<Double>
    public var y: ClosedRange<Double>
    public var style: ParamVectorStyle
    public init(x: ClosedRange<Double>, y: ClosedRange<Double>,
                style: ParamVectorStyle = .fields) {
        self.x = x
        self.y = y
        self.style = style
    }
}

/// The per-axis constraint payload of a `Vector3` parameter.
public struct ParamVector3Constraints: Sendable {
    public var x: ClosedRange<Double>
    public var y: ClosedRange<Double>
    public var z: ClosedRange<Double>
    public init(x: ClosedRange<Double>, y: ClosedRange<Double>, z: ClosedRange<Double>) {
        self.x = x
        self.y = y
        self.z = z
    }
}

extension Vector3: ParamValue {
    public typealias Constraints = ParamVector3Constraints

    public static func clamped(_ value: Vector3, by constraints: Constraints) -> Vector3 {
        Vector3(Swift.min(Swift.max(value.x, constraints.x.lowerBound), constraints.x.upperBound),
                Swift.min(Swift.max(value.y, constraints.y.lowerBound), constraints.y.upperBound),
                Swift.min(Swift.max(value.z, constraints.z.lowerBound), constraints.z.upperBound))
    }

    public static func stored(_ value: Vector3) -> ParamStored {
        .vector3(x: value.x, y: value.y, z: value.z)
    }

    public static func restored(_ stored: ParamStored) -> Vector3? {
        guard case .vector3(let x, let y, let z) = stored else { return nil }
        return Vector3(x, y, z)
    }

    public static func control(for param: Param<Vector3>) -> ParamControl {
        .vector3(.init(xRange: param.constraints.x, yRange: param.constraints.y,
                       zRange: param.constraints.z,
                       read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Vector2: ParamValue {
    public typealias Constraints = ParamVectorConstraints

    public static func clamped(_ value: Vector2, by constraints: Constraints) -> Vector2 {
        Vector2(Swift.min(Swift.max(value.x, constraints.x.lowerBound), constraints.x.upperBound),
                Swift.min(Swift.max(value.y, constraints.y.lowerBound), constraints.y.upperBound))
    }

    public static func stored(_ value: Vector2) -> ParamStored { .vector(x: value.x, y: value.y) }

    public static func restored(_ stored: ParamStored) -> Vector2? {
        guard case .vector(let x, let y) = stored else { return nil }
        return Vector2(x, y)
    }

    public static func control(for param: Param<Vector2>) -> ParamControl {
        .vector(.init(xRange: param.constraints.x, yRange: param.constraints.y,
                      style: param.constraints.style,
                      read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

/// The per-field constraint payload of a `Rectangle` parameter.
public struct ParamRectangleConstraints: Sendable {
    public var x: ClosedRange<Double>
    public var y: ClosedRange<Double>
    public var width: ClosedRange<Double>
    public var height: ClosedRange<Double>
    public init(x: ClosedRange<Double>, y: ClosedRange<Double>,
                width: ClosedRange<Double>, height: ClosedRange<Double>) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

extension Rectangle: ParamValue {
    public typealias Constraints = ParamRectangleConstraints

    public static func clamped(_ value: Rectangle, by constraints: Constraints) -> Rectangle {
        func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double {
            Swift.min(Swift.max(v, range.lowerBound), range.upperBound)
        }
        return Rectangle(x: clamp(value.x, constraints.x), y: clamp(value.y, constraints.y),
                         width: clamp(value.width, constraints.width),
                         height: clamp(value.height, constraints.height))
    }

    public static func stored(_ value: Rectangle) -> ParamStored {
        .rectangle(x: value.x, y: value.y, width: value.width, height: value.height)
    }

    public static func restored(_ stored: ParamStored) -> Rectangle? {
        guard case .rectangle(let x, let y, let w, let h) = stored else { return nil }
        return Rectangle(x: x, y: y, width: w, height: h)
    }

    public static func control(for param: Param<Rectangle>) -> ParamControl {
        .rectangle(.init(xRange: param.constraints.x, yRange: param.constraints.y,
                         widthRange: param.constraints.width, heightRange: param.constraints.height,
                         read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Insets: ParamValue {
    public typealias Constraints = ClosedRange<Double>

    public static func clamped(_ value: Insets, by range: Constraints) -> Insets {
        func clamp(_ v: Double) -> Double {
            Swift.min(Swift.max(v, range.lowerBound), range.upperBound)
        }
        return Insets(top: clamp(value.top), right: clamp(value.right),
                      bottom: clamp(value.bottom), left: clamp(value.left))
    }

    public static func stored(_ value: Insets) -> ParamStored {
        .insets(top: value.top, right: value.right, bottom: value.bottom, left: value.left)
    }

    public static func restored(_ stored: ParamStored) -> Insets? {
        guard case .insets(let t, let r, let b, let l) = stored else { return nil }
        return Insets(top: t, right: r, bottom: b, left: l)
    }

    public static func control(for param: Param<Insets>) -> ParamControl {
        .insets(.init(edgeRange: param.constraints,
                      read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

/// The constraint payload of a `ClosedRange<Double>` parameter: the outer
/// bounds both ends stay inside, and the presentation style.
public struct ParamRangeConstraints: Sendable {
    public var outer: ClosedRange<Double>
    public var style: ParamNumericStyle
    public init(outer: ClosedRange<Double>, style: ParamNumericStyle = .slider) {
        self.outer = outer
        self.style = style
    }
}

extension ClosedRange: ParamValue where Bound == Double {
    public typealias Constraints = ParamRangeConstraints

    /// Both ends clamp into the outer bounds, and the pair stays ordered: a
    /// minimum pushed past the maximum drags the maximum along with it.
    public static func clamped(_ value: ClosedRange<Double>, by constraints: Constraints) -> ClosedRange<Double> {
        let outer = constraints.outer
        let lower = Swift.min(Swift.max(value.lowerBound, outer.lowerBound), outer.upperBound)
        let upper = Swift.min(Swift.max(value.upperBound, lower), outer.upperBound)
        return lower...upper
    }

    public static func stored(_ value: ClosedRange<Double>) -> ParamStored {
        .range(lower: value.lowerBound, upper: value.upperBound)
    }

    public static func restored(_ stored: ParamStored) -> ClosedRange<Double>? {
        guard case .range(let lower, let upper) = stored, lower <= upper else { return nil }
        return lower...upper
    }

    public static func control(for param: Param<ClosedRange<Double>>) -> ParamControl {
        .range(.init(outer: param.constraints.outer, style: param.constraints.style,
                     read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension String: ParamValue {
    public typealias Constraints = Void
    public static func clamped(_ value: String, by _: Void) -> String { value }
    public static func stored(_ value: String) -> ParamStored { .text(value) }
    public static func restored(_ stored: ParamStored) -> String? {
        guard case .text(let value) = stored else { return nil }
        return value
    }
    public static func control(for param: Param<String>) -> ParamControl {
        .text(.init(read: { param.wrappedValue }, write: { param.wrappedValue = $0 }))
    }
}

extension Palette: ParamValue {
    public typealias Constraints = ParamSwatchConstraints

    /// Colors past the upper bound are dropped from the end. A palette shorter
    /// than the lower bound is left as it is: there is no color to invent, and
    /// the bound is there to stop the row's remove button, not to pad a value
    /// the sketch set for itself.
    public static func clamped(_ value: Palette, by constraints: Constraints) -> Palette {
        guard value.count > constraints.count.upperBound else { return value }
        return Palette(Array(value.colors.prefix(constraints.count.upperBound)))
    }

    public static func stored(_ value: Palette) -> ParamStored {
        let positions = evenPositions(value.count)
        return .colors(stops: zip(positions, value.colors).map { ParamColorStop(position: $0, color: $1) },
                       space: nil)
    }

    public static func restored(_ stored: ParamStored) -> Palette? {
        guard case .colors(let stops, _) = stored else { return nil }
        return Palette(stops.map(\.color))
    }

    public static func control(for param: Param<Palette>) -> ParamControl {
        .swatches(.init(
            style: .blocks, count: param.constraints.count,
            sample: { param.wrappedValue.color(at: $0) },
            read: {
                let palette = param.wrappedValue
                return zip(evenPositions(palette.count), palette.colors)
                    .map { ParamControl.Swatches.Stop(position: $0, color: $1) }
            },
            write: { param.wrappedValue = Palette($0.map(\.color)) }))
    }
}

extension Ramp: ParamValue {
    public typealias Constraints = ParamSwatchConstraints

    /// Stops past the upper bound are dropped from the end, the same way a
    /// palette's colors are.
    public static func clamped(_ value: Ramp, by constraints: Constraints) -> Ramp {
        guard value.stops.count > constraints.count.upperBound else { return value }
        return Ramp(stops: value.stops.prefix(constraints.count.upperBound)
                        .map { (position: $0.position, color: $0.color) },
                    in: value.space)
    }

    public static func stored(_ value: Ramp) -> ParamStored {
        .colors(stops: value.stops.map { ParamColorStop(position: $0.position, color: $0.color) },
                space: value.space.paramName)
    }

    /// A palette's payload restores too (it carries no space), so a parameter that
    /// changed from one to the other keeps its colors.
    public static func restored(_ stored: ParamStored) -> Ramp? {
        guard case .colors(let stops, let space) = stored else { return nil }
        return Ramp(stops: stops.map { (position: $0.position, color: $0.color) },
                    in: space.flatMap(ColorSpace.init(paramName:)) ?? .oklab)
    }

    public static func control(for param: Param<Ramp>) -> ParamControl {
        .swatches(.init(
            style: .gradient, count: param.constraints.count,
            sample: { param.wrappedValue.color(at: $0) },
            read: {
                param.wrappedValue.stops.map {
                    ParamControl.Swatches.Stop(position: $0.position, color: $0.color)
                }
            },
            write: { stops in
                param.wrappedValue = Ramp(stops: stops.map { (position: $0.position, color: $0.color) },
                                          in: param.wrappedValue.space)
            }))
    }
}

// A curve is a graph in the inspector whose points drag. Its payload is the
// points, so a tuned curve restores as exactly the shape that was left.
extension ResponseCurve: ParamValue {
    public typealias Constraints = ParamCurveConstraints

    /// Points past the upper bound are dropped from the inside out, the last
    /// inner ones first, so the curve keeps both its ends. A curve with fewer
    /// points than the lower bound is left as it is: there is no point to
    /// invent, and the bound is there to stop the row's remove button.
    public static func clamped(_ value: ResponseCurve, by constraints: Constraints) -> ResponseCurve {
        let limit = Swift.max(constraints.count.upperBound, 1)
        guard value.points.count > limit else { return value }
        guard limit > 1, let last = value.points.last else {
            return ResponseCurve(points: Array(value.points.prefix(1)))
        }
        return ResponseCurve(points: Array(value.points.prefix(limit - 1)) + [last])
    }

    public static func stored(_ value: ResponseCurve) -> ParamStored { .curve(value.points) }

    public static func restored(_ stored: ParamStored) -> ResponseCurve? {
        guard case .curve(let points) = stored, !points.isEmpty else { return nil }
        return ResponseCurve(points: points)
    }

    public static func control(for param: Param<ResponseCurve>) -> ParamControl {
        .graph(.init(count: param.constraints.count,
                     sample: { param.wrappedValue($0) },
                     read: { param.wrappedValue.points },
                     write: { param.wrappedValue = ResponseCurve(points: $0) }))
    }
}

// A list of numbers is a row of bars, one per value. The control follows the
// type: a `[Double]` and an `[Int]` are both lists of numbers, so one
// conformance covers every element whose own constraints are a numeric range,
// and each value is clamped, snapped, and persisted the way its element is.
extension Array: ParamValue where Element: ParamValue & Comparable,
                                  Element.Constraints == ParamNumericConstraints<Element> {
    public typealias Constraints = ParamNumericConstraints<Element>

    public static func clamped(_ value: [Element], by constraints: Constraints) -> [Element] {
        value.map { Element.clamped($0, by: constraints) }
    }

    public static func stored(_ value: [Element]) -> ParamStored {
        .numbers(value.map { number(of: $0) })
    }

    public static func restored(_ stored: ParamStored) -> [Element]? {
        guard case .numbers(let values) = stored else { return nil }
        let elements = values.compactMap { Element.restored(.number($0)) }
        return elements.count == values.count ? elements : nil
    }

    /// The number of bars is the declaration's: a payload of more values
    /// restores the first ones, and a payload of fewer keeps the values the
    /// list already holds past its end, so a list lengthened in the source
    /// keeps the bars it was tuned to and gains the new ones as written.
    public static func restored(_ stored: ParamStored, keeping current: [Element]) -> [Element]? {
        guard let given = restored(stored) else { return nil }
        guard !current.isEmpty else { return given }
        return current.indices.map { $0 < given.count ? given[$0] : current[$0] }
    }

    public static func control(for param: Param<[Element]>) -> ParamControl {
        let constraints = param.constraints
        // A whole-number list steps by whole numbers whatever its declaration
        // says, the way an `Int` parameter's stepper does.
        let whole = Element.self is any BinaryInteger.Type
        let step = constraints.step.map { number(of: $0) }
        return .bars(.init(range: number(of: constraints.range.lowerBound)...number(of: constraints.range.upperBound),
                           step: whole ? Swift.max(step ?? 1, 1) : step,
                           read: { param.wrappedValue.map { number(of: $0) } },
                           write: { values in
                               let elements = values.compactMap { Element.restored(.number($0)) }
                               guard elements.count == values.count else { return }
                               param.wrappedValue = elements
                           }))
    }

    /// An element as the number its own payload carries.
    private static func number(of element: Element) -> Double {
        guard case .number(let value) = Element.stored(element) else { return 0 }
        return value
    }
}

private extension ColorSpace {
    /// The name a ramp parameter persists its blending space under. Stable: a
    /// renamed key forgets a tuned ramp's space.
    var paramName: String {
        switch self {
        case .rgb: "rgb"
        case .hsb: "hsb"
        case .oklab: "oklab"
        case .oklch: "oklch"
        case .okhsl: "okhsl"
        case .paint: "paint"
        }
    }

    init?(paramName: String) {
        switch paramName {
        case "rgb": self = .rgb
        case "hsb": self = .hsb
        case "oklab": self = .oklab
        case "oklch": self = .oklch
        case "okhsl": self = .okhsl
        case "paint": self = .paint
        default: return nil
        }
    }
}

/// An enum a `@Param` can hold: the inspector shows its cases as a pop-up menu.
/// Declare the enum `CaseIterable` and conform:
///
/// ```swift
/// enum Style: String, CaseIterable, ParamOption { case dots, rings, mesh }
/// @Param var style: Style = .dots
/// ```
///
/// The menu shows each case under `optionLabel`, which defaults to the
/// humanized case name (`linearBurn` reads "Linear Burn"); override it for
/// custom wording. Persistence keys on the case *name*, so renaming a case
/// forgets a tuned selection (reordering is safe).
public protocol ParamOption: ParamValue, CaseIterable where Constraints == ParamMenuStyle {
    /// The name the inspector menu shows for this case.
    var optionLabel: String { get }
}

public extension ParamOption {
    var optionLabel: String { ParamHandle.humanize(String(describing: self)) }

    static func clamped(_ value: Self, by _: ParamMenuStyle) -> Self { value }

    static func stored(_ value: Self) -> ParamStored { .option(String(describing: value)) }

    static func restored(_ stored: ParamStored) -> Self? {
        guard case .option(let name) = stored else { return nil }
        return allCases.first { String(describing: $0) == name }
    }

    static func control(for param: Param<Self>) -> ParamControl {
        let cases = Array(allCases)
        return .menu(.init(options: cases.map { $0.optionLabel }, style: param.constraints,
                           read: { cases.firstIndex(of: param.wrappedValue) ?? 0 },
                           write: { index in
                               guard cases.indices.contains(index) else { return }
                               param.wrappedValue = cases[index]
                           }))
    }
}

/// A catalog type a `@Param` can hold: not an enum, but a set of *named
/// choices* the inspector shows as a pop-up menu. The fit for a struct with a
/// fixed roster of built-ins. The type's `Equatable` lets the menu find the
/// current choice; a value that matches no choice reads as the first entry,
/// and persistence keys on the choice name.
///
/// ```swift
/// @Param var mood: LightingPreset = .standard   // a built-in conformer
/// ```
public protocol ParamChoices: ParamValue where Constraints == ParamMenuStyle {
    /// The menu's roster, in display order. Names are humanized for display
    /// ("goldenHour" reads "Golden Hour") and used as-is for persistence.
    static var paramChoices: [(name: String, value: Self)] { get }

    /// The submenus a long roster folds into: each a title and the names of
    /// the choices under it, as `paramChoices` spells them. A choice no group
    /// names stays on the menu's first level, and a name the roster does not
    /// hold is ignored. None by default, which is a flat menu; a roster of
    /// thirty reads better as ten rows of three.
    ///
    /// ```swift
    /// static var paramChoiceGroups: [(title: String, names: [String])] {
    ///     [("Metal", ["brushedMetal", "polishedMetal"]),
    ///      ("Glass", ["frostedGlass", "clearGlass"])]
    /// }
    /// ```
    static var paramChoiceGroups: [(title: String, names: [String])] { get }

    /// How a choice is written in code, for the choices whose name is not the
    /// member that holds them: the name, then what follows the type's dot. A
    /// save from the inspector writes the choice into the sketch as that
    /// member, and for a choice not listed here it writes the name itself, so
    /// name each choice after its static member where you can and list the
    /// rest. None by default.
    ///
    /// ```swift
    /// static var paramChoiceMembers: [String: String] {
    ///     ["dottedHalf": "half.dotted", "letter": "usLetter"]
    /// }
    /// ```
    static var paramChoiceMembers: [String: String] { get }
}

public extension ParamChoices {
    static var paramChoiceGroups: [(title: String, names: [String])] { [] }

    static var paramChoiceMembers: [String: String] { [:] }

    static func clamped(_ value: Self, by _: ParamMenuStyle) -> Self { value }

    static func stored(_ value: Self) -> ParamStored {
        .option(paramChoices.first { $0.value == value }?.name ?? paramChoices.first?.name ?? "")
    }

    static func restored(_ stored: ParamStored) -> Self? {
        guard case .option(let name) = stored else { return nil }
        return paramChoices.first { $0.name == name }?.value
    }

    static func control(for param: Param<Self>) -> ParamControl {
        let choices = paramChoices
        let groups = paramChoiceGroups.map { group in
            ParamControl.Menu.Group(
                title: group.title,
                indices: group.names.compactMap { name in choices.firstIndex { $0.name == name } })
        }
        return .menu(.init(options: choices.map { ParamHandle.humanize($0.name) },
                           style: param.constraints,
                           groups: groups,
                           read: {
                               let current = param.wrappedValue
                               return choices.firstIndex { $0.value == current } ?? 0
                           },
                           write: { index in
                               guard choices.indices.contains(index) else { return }
                               param.wrappedValue = choices[index].value
                           }))
    }
}

// MARK: Built-in options

// Ollin's own CaseIterable mode enums make natural parameters, so they conform out
// of the box: `@Param var blend: BlendMode = .normal` gets a menu for free.
extension BlendMode: ParamOption {}
extension StrokeCap: ParamOption {}
extension StrokeJoin: ParamOption {}
extension StrokeUnits: ParamOption {}
extension Colormap: ParamOption {}
extension Turmite.Preset: ParamOption {}
extension RenderQuality: ParamOption {}
extension WFCSymmetry: ParamOption {}
extension RenderingIntent: ParamOption {}

// The curated-preset structs join through the named-choices tier. The
// parameterized Material helpers (`.glass(...)`, `.metal(...)`, `.skin(radius:)`)
// stay off the menu: a menu needs fixed values, so pick the nearest built-in
// and adjust the parameters from there.
extension Material: ParamChoices {
    public static var paramChoices: [(name: String, value: Material)] {
        [("matte", .matte), ("clay", .clay), ("rubber", .rubber),
         ("plastic", .plastic), ("ceramic", .ceramic), ("glossy", .glossy),
         ("polished", .polished), ("toon", .toon), ("gooch", .gooch),
         ("iridescent", .iridescent), ("soapBubble", .soapBubble),
         ("oilSlick", .oilSlick), ("beetle", .beetle), ("glitter", .glitter),
         ("sequin", .sequin), ("velvet", .velvet), ("jade", .jade), ("wax", .wax),
         ("brushedMetal", .brushedMetal), ("polishedMetal", .polishedMetal),
         ("smoothPlastic", .smoothPlastic), ("roughPlastic", .roughPlastic),
         ("frostedGlass", .frostedGlass), ("clearGlass", .clearGlass),
         ("gummy", .gummy), ("lacquer", .lacquer),
         ("satin", .satin), ("felt", .felt),
         ("anodized", .anodized), ("oilOnWater", .oilOnWater), ("nacre", .nacre)]
    }
}

extension LightingPreset: ParamChoices {
    public static var paramChoices: [(name: String, value: LightingPreset)] {
        [("standard", .standard), ("threePoint", .threePoint), ("goldenHour", .goldenHour),
         ("noir", .noir), ("studio", .studio), ("moonlight", .moonlight)]
    }
}

// The shaping curves join the same tier: each built-in carries its own name,
// which is what lets the menu find the current one and persist it. A curve
// built from a closure is not on the menu, so the row reads as the first
// entry, and a reload restores that rather than the closure.
extension Easing: ParamChoices {
    public static var paramChoices: [(name: String, value: Easing)] { Easing.all }

    /// The thirty curves that come in threes (in, out, in and out) fold into
    /// one submenu per family, so the menu's first level is twelve rows:
    /// linear, the ten families, and smoothstep.
    public static var paramChoiceGroups: [(title: String, names: [String])] {
        Easing.families.map { family in
            (family, ["easeIn" + family, "easeOut" + family, "easeInOut" + family])
        }
    }
}

// MARK: - Tempo and note length

// A tempo is a slider in beats per minute. Its payload is a plain number, so
// every consumer of a payload (the web page's controls, the room, the remote
// inspector, the write-back into the sketch) treats it as one; the beats per
// bar live only in the declaration, which is why a restore keeps them from the
// value already held.
extension Tempo: ParamValue {
    public typealias Constraints = ParamNumericConstraints<Double>

    public static func clamped(_ value: Tempo, by constraints: Constraints) -> Tempo {
        Tempo(Double.clamped(value.beatsPerMinute, by: constraints), beatsPerBar: value.beatsPerBar)
    }

    public static func stored(_ value: Tempo) -> ParamStored { .number(value.beatsPerMinute) }

    public static func restored(_ stored: ParamStored) -> Tempo? {
        guard case .number(let v) = stored else { return nil }
        return Tempo(v)
    }

    public static func restored(_ stored: ParamStored, keeping current: Tempo) -> Tempo? {
        guard case .number(let v) = stored else { return nil }
        return Tempo(v, beatsPerBar: current.beatsPerBar)
    }

    public static func control(for param: Param<Tempo>) -> ParamControl {
        .slider(.init(range: param.constraints.range, step: param.constraints.step,
                      style: param.constraints.style,
                      read: { param.wrappedValue.beatsPerMinute },
                      write: { param.wrappedValue = Tempo($0, beatsPerBar: param.wrappedValue.beatsPerBar) }))
    }
}

// A note length is a menu of the lengths a stave names, long to short. A
// length off the menu (`NoteLength(beats: 1.1)`) reads as the first entry,
// the ParamChoices rule.
extension NoteLength: ParamChoices {
    public static var paramChoices: [(name: String, value: NoteLength)] {
        [("whole", .whole), ("dottedHalf", .half.dotted), ("half", .half),
         ("dottedQuarter", .quarter.dotted), ("quarter", .quarter),
         ("dottedEighth", .eighth.dotted), ("eighth", .eighth),
         ("eighthTriplet", .eighth.triplet), ("sixteenth", .sixteenth)]
    }

    /// The dotted lengths and the triplet are reached through the length they
    /// are made from, which is how a save writes them.
    public static var paramChoiceMembers: [String: String] {
        ["dottedHalf": "half.dotted", "dottedQuarter": "quarter.dotted",
         "dottedEighth": "eighth.dotted", "eighthTriplet": "eighth.triplet"]
    }
}

// A frame rate is a menu of the rates a file is written at, slow to fast. The
// broadcast rates are exact fractions, so each choice is named by how the rate
// is said rather than by a spelling of its own: the name is the menu's label
// and its persistence key at once, and a rate off the menu (`FrameRate(90)`)
// reads as the first entry, the ParamChoices rule.
extension FrameRate: ParamChoices {
    public static var paramChoices: [(name: String, value: FrameRate)] {
        [(FrameRate.ntscFilm.description, .ntscFilm),
         (FrameRate.film.description, .film),
         (FrameRate.pal.description, .pal),
         (FrameRate.ntsc.description, .ntsc),
         (FrameRate(30).description, 30),
         (FrameRate(50).description, 50),
         (FrameRate.ntscDouble.description, .ntscDouble),
         (FrameRate(60).description, 60),
         (FrameRate(120).description, 120)]
    }
}

// A sheet is a menu of the named sizes, largest first, standing tall. The US
// sizes go by their bare names, which is what a menu row should read and what
// `PaperSize(named:)` already answers to; turning one is the sketch's own
// `landscape`, so the menu stays one row per sheet.
extension PaperSize: ParamChoices {
    public static var paramChoices: [(name: String, value: PaperSize)] {
        [("a0", .a0), ("a1", .a1), ("a2", .a2), ("a3", .a3),
         ("a4", .a4), ("a5", .a5), ("a6", .a6),
         ("letter", .usLetter), ("legal", .usLegal), ("tabloid", .usTabloid)]
    }

    /// The US sizes read by their bare names on the menu and are written by
    /// the members that hold them.
    public static var paramChoiceMembers: [String: String] {
        ["letter": "usLetter", "legal": "usLegal", "tabloid": "usTabloid"]
    }
}

// MARK: - The wrapper

/// The inspector section a parameter belongs to. A plain string literal names an
/// always-open section, so `group: "Rings"` reads as it always has; `.folded`
/// names one that starts closed behind a disclosure row, for the parameters worth
/// having but not worth a first glance:
///
/// ```swift
/// @Param(0...1, group: "Rings") var wobble = 0.4              // open card
/// @Param(0...8, group: .folded("Advanced")) var jitter = 2.0  // starts closed
/// ```
///
/// One `.folded` member folds the whole group. Opening or closing it in the
/// inspector is remembered per sketch, so it stays how you left it. The
/// default (unnamed) group cannot fold.
public struct ParamGroup: Equatable, Sendable, ExpressibleByStringLiteral {
    /// The section name shown as the card's header.
    public let name: String
    /// Whether the section starts closed behind a disclosure row.
    public let isFolded: Bool

    /// An always-open section named `name`.
    public init(_ name: String) {
        self.name = name
        self.isFolded = false
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    /// A section that starts closed behind a disclosure row.
    public static func folded(_ name: String) -> ParamGroup {
        ParamGroup(name: name, isFolded: true)
    }

    private init(name: String, isFolded: Bool) {
        self.name = name
        self.isFolded = isFolded
    }
}

/// A tunable parameter the live host surfaces as an inspector control. Declare
/// it on a sketch and read it like a normal property; the live host discovers
/// it, shows the control that matches its type, and persists its value across
/// reloads.
///
/// ```swift
/// final class Pulse: Sketch {
///     @Param(0...200) var radius = 120.0                // slider, label "Radius"
///     @Param("Speed", 0.1...4) var rate = 1.0           // slider, explicit label
///     @Param(1...12) var rings = 5                      // Int: stepper
///     @Param var filled = true                          // Bool: toggle
///     @Param var tint: Color = .purple                  // Color: color well
///     @Param var style: Style = .dots                   // ParamOption enum: menu
///     @Param(x: 0...1080, y: 0...1080)
///     var center = Vector2(540, 540)                    // Vector2: x/y fields
/// }
/// ```
///
/// Every form takes an optional `icon:` (an SF Symbol name shown leading the
/// row), `group:` (a section name; the inspector renders each group as its
/// own titled card, in declaration order), and `help:` (a sentence about the
/// parameter, which the inspector shows when the pointer rests on the row's
/// label, `--list-params` prints under the row, and an exported web page sets
/// as the label's tooltip). `group: .folded("Advanced")` makes a section that
/// starts closed behind a disclosure row (see `ParamGroup`):
///
/// ```swift
/// @Param(0...1, icon: "circle.dashed", group: "Shape") var wobble = 0.4
/// @Param(0...8, group: .folded("Advanced")) var jitter = 2.0
/// @Param(0...0.5, step: 0.001, group: "Plate",
///        help: "The clock the modes wander by, in turns a second.") var clock = 0.045
/// ```
///
/// A numeric value is always clamped to its range (and snapped to `step:` when
/// given). Pass a label to override the one derived from the property name.
///
/// The value is safe to read and write from any thread: the live inspector
/// drives it from the main thread, and an external control source (a hardware
/// fader, a networked message) may drive the same parameter from its own thread, so
/// the storage is guarded by a lock and the type is `Sendable`.
@propertyWrapper
public final class Param<Value: ParamValue>: @unchecked Sendable, FrameAdvancing {
    /// The value plus its glide state, kept together behind one lock. The glide
    /// fields only move for a smoothed `Double` parameter.
    private struct Storage: Sendable {
        var current: Value                   // the (possibly gliding) value reads return
        var target: Value                    // what `current` is easing toward
        var declared: Value                  // what the `@Param` line gives (`declaredValue`)
        var easeStart: Double                // `current` when the target was last set (`.eased`)
        var easeElapsed: Double              // seconds into the current `.eased` glide
        var filter: OneEuroFilter<Double>?   // `.smoothed` state, nil otherwise
    }
    private let storage: OSAllocatedUnfairLock<Storage>
    /// The current value's bits, for a kind that fits in 64 of them (`ParamValue.bits(of:)`),
    /// stored by every writer right after it moves `current` and loaded by the read
    /// without the lock. A snapshot of one whole value, so a read sees the value before
    /// a write or the value after it, never a torn one, from any thread. `hasFastBits`
    /// says whether the kind answers; the others read through the lock.
    @usableFromInline let fastBits = Atomic<UInt64>(0)
    @usableFromInline let hasFastBits: Bool

    /// The show-rule, type-erased over its source parameter, or `nil` while the row
    /// always shows. Behind its own lock: `setup()` writes it once, and the
    /// inspector reads it on the main thread while the value lock stays busy.
    private let showRule = OSAllocatedUnfairLock<Held<(@Sendable () -> Bool)?>>(initialState: Held(nil))

    /// The value kind's constraint payload: the range and optional step for a
    /// numeric parameter, `Void` for the kinds that need none.
    public let constraints: Value.Constraints
    /// An explicit display label, or `nil` to derive one from the property name.
    public let label: String?
    /// An SF Symbol name the inspector shows leading the row, or `nil` for none.
    public let icon: String?
    /// The inspector section this parameter belongs to, or `nil` for the default group.
    public let group: String?
    /// Whether this parameter's group starts closed behind a disclosure row
    /// (`group: .folded("…")`). One folded member folds the whole group.
    public let groupIsFolded: Bool
    /// A sentence about the parameter (what it is, its unit, where its value
    /// came from), or `nil` for none. The inspector shows it when the pointer
    /// rests on the row's label, `--list-params` prints it under the row, and
    /// an exported web page sets it as the label's tooltip.
    public let help: String?
    /// How the value eases into changes, or `nil` for an immediate snap.
    /// Only the `Double` initializers offer smoothing.
    public let smoothing: ParamSmoothing?

    /// The value the declaration gives, clamped like any other. `reset()` puts
    /// the parameter back to it. It is taken when the parameter is made, and
    /// it follows the line from there: a live host that writes the parameter's
    /// value into its `@Param` line moves this to that value, with no rebuild,
    /// and moves it back when that save is undone.
    public var declaredValue: Value { storage.withLock { $0.declared } }

    /// The current value (the gliding one when smoothed); assigning sets a new
    /// target the value eases toward (or snaps to, with no smoothing).
    ///
    /// For a number, an integer, or a switch the read is one atomic load of the
    /// value's bits, which every writer stores right after moving the value under
    /// the lock; a color, a vector, a palette, or text reads through the lock. Every
    /// writer stores the value already clamped (and snapped to `step:`), so the
    /// getter never clamps. The getter is inlinable so a sketch compiles the fast
    /// path for its own value type: left generic across the module boundary, a
    /// read cost about 40 ns on an M2 however it was stored (through the lock and
    /// the clamp, or through the atomic alone), where a stored property reads in
    /// under one, so a loop reading parameters per vertex paid it every time and
    /// the pages said to read parameters into locals first.
    public var wrappedValue: Value {
        @inlinable get {
            if hasFastBits, let value = Value.value(fromBits: fastBits.load(ordering: .relaxed)) {
                return value
            }
            return lockedValue()
        }
        set { retarget(newValue) }
    }

    /// The value through the lock, for a kind with no bits of its own.
    @usableFromInline func lockedValue() -> Value {
        storage.withLock { $0.current }
    }

    /// Publish `current`'s bits for the lock-free read. Called by every writer with
    /// the value it just stored, inside the lock, so the bits never run ahead of
    /// the state or behind it.
    private func publish(_ value: Value) {
        if hasFastBits, let bits = Value.bits(of: value) {
            fastBits.store(bits, ordering: .relaxed)
        }
    }

    /// The parameter itself, via `$radius`, handy for passing it around.
    public var projectedValue: Param<Value> { self }

    init(_ value: Value, label: String?, constraints: Value.Constraints,
         smoothing: ParamSmoothing?, icon: String?, group: ParamGroup?, help: String?) {
        self.constraints = constraints
        self.label = label
        self.icon = icon
        self.group = group?.name
        self.groupIsFolded = group?.isFolded ?? false
        self.help = help
        self.smoothing = smoothing
        let v = Value.clamped(value, by: constraints)
        self.hasFastBits = Value.bits(of: v) != nil
        var filter: OneEuroFilter<Double>?
        if case .smoothed(let minCutoff, let beta) = smoothing {
            var f = OneEuroFilter<Double>(minCutoff: minCutoff, beta: beta)
            f.jump(to: (v as? Double) ?? 0)
            filter = f
        }
        self.storage = OSAllocatedUnfairLock(initialState: Storage(
            current: v, target: v, declared: v, easeStart: (v as? Double) ?? 0,
            easeElapsed: .greatestFiniteMagnitude, filter: filter))
        publish(v)
    }

    /// Jump straight to `value` with no glide (both the value and the target), and
    /// reseat any filter so it continues from there. Used for direct restores,
    /// like the live host re-applying a tuned value across a reload, where
    /// animating in from the default would be wrong.
    public func jump(to value: Value) {
        let v = Value.clamped(value, by: constraints)
        storage.withLock { state in
            state.current = v
            state.target = v
            state.easeStart = (v as? Double) ?? 0
            state.easeElapsed = .greatestFiniteMagnitude   // at rest
            state.filter?.jump(to: (v as? Double) ?? 0)
            publish(v)
        }
    }

    /// Put the parameter back to `declaredValue`, the value its `@Param` line
    /// gave it, with no glide: a smoothed parameter jumps, as it does on a
    /// restore, rather than easing in from wherever it was. A host that keeps a
    /// tuned value for the next reload is not told by this call; a sketch
    /// resets its own parameters through `resetParameters(named:)`, which is.
    public func reset() {
        jump(to: declaredValue)
    }

    /// Show this parameter's inspector row only while `rule` passes for `other`'s
    /// current value. While the rule fails, the row leaves the inspector, and a
    /// group whose rows are all hidden drops its whole card. The value itself is
    /// untouched: a hidden parameter still holds, persists, and restores its value,
    /// and any OSC/MIDI binding keeps driving it.
    ///
    /// Set the rule in `setup()`, reaching both parameters through `$`:
    ///
    /// ```swift
    /// override func setup() {
    ///     $toonBands.show(when: $shading) { $0 == .toon }
    ///     $ior.show(when: $transmission) { $0 > 0 }
    /// }
    /// ```
    ///
    /// The rule captures the other parameter, never the sketch, so a live reload
    /// swaps both out together. Calling this again replaces the rule.
    public func show<Other: ParamValue>(when other: Param<Other>,
                                        _ rule: @escaping @Sendable (Other) -> Bool) {
        showRule.withLock { $0.value = { rule(other.wrappedValue) } }
    }

    /// Whether the inspector should show this parameter's row right now: `true`
    /// unless a `show(when:_:)` rule is set and currently fails.
    public var isShown: Bool {
        guard let rule = showRule.withLock({ $0.value }) else { return true }
        return rule()
    }

    /// Set a new target. With no smoothing the value snaps; otherwise it begins
    /// gliding from wherever it is now. Assigning the value it's already heading
    /// for is a no-op, so it's safe to drive every frame (a parameter repeating its
    /// last position won't restart the glide).
    private func retarget(_ value: Value) {
        let v = Value.clamped(value, by: constraints)
        storage.withLock { state in
            guard v != state.target else { return }
            state.target = v
            if smoothing == nil {
                state.current = v
                publish(v)
            } else {
                state.easeStart = (state.current as? Double) ?? 0
                state.easeElapsed = 0
            }
        }
    }

    /// Step the glide one frame. A no-op for un-smoothed params. Called by the
    /// sketch each frame, the same pass that advances `@Eased` / `@Smoothed`.
    /// Smoothing is only offered by the `Double` initializers, so a smoothed
    /// parameter always holds a `Double` and the casts below can't fail.
    package func advance(by dt: Double) {
        guard let smoothing else { return }
        storage.withLock { state in
            guard let target = state.target as? Double else { return }
            switch smoothing {
            case .eased(let duration, let curve):
                guard duration > 0, state.easeElapsed < duration else {
                    state.current = state.target
                    publish(state.target)
                    return
                }
                state.easeElapsed += dt
                let t = Swift.min(state.easeElapsed / duration, 1)
                let value = state.easeStart + (target - state.easeStart) * curve(t)
                // Stored clamped, like every other write: a curve that overshoots
                // stays in range, and a stepped parameter reads snapped mid-glide.
                if let v = value as? Value {
                    state.current = Value.clamped(v, by: constraints)
                    publish(state.current)
                }
            case .smoothed:
                if var filter = state.filter {
                    let value = filter.filter(target, deltaTime: dt)
                    state.filter = filter
                    if let v = value as? Value {
                        state.current = Value.clamped(v, by: constraints)
                        publish(state.current)
                    }
                }
            }
        }
    }
}

// MARK: Per-kind initializers

public extension Param where Value == Double {
    /// A `Double` parameter over `range`, optionally snapped to `step`. The default
    /// presentation is a slider; `style: .field` keeps just the value field.
    convenience init(wrappedValue: Double, _ range: ClosedRange<Double>, step: Double? = nil,
                     style: ParamNumericStyle = .slider, smoothing: ParamSmoothing? = nil,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(range: range, step: step, style: style),
                  smoothing: smoothing, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Double, _ label: String, _ range: ClosedRange<Double>,
                     step: Double? = nil, style: ParamNumericStyle = .slider,
                     smoothing: ParamSmoothing? = nil,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(range: range, step: step, style: style),
                  smoothing: smoothing, icon: icon, group: group, help: help)
    }

    /// The allowed range; the value is clamped to it. (The mapping target for
    /// OSC and MIDI bindings.)
    var range: ClosedRange<Double> { constraints.range }
}

public extension Param where Value == Tempo {
    /// A `Tempo` parameter over `range`, in beats per minute: a slider, or a
    /// value field with `style: .field`. The beats per bar stay what the
    /// declaration gave them through every move, reload, and binding.
    convenience init(wrappedValue: Tempo, _ range: ClosedRange<Double>, step: Double? = nil,
                     style: ParamNumericStyle = .slider,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(range: range, step: step, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Tempo, _ label: String, _ range: ClosedRange<Double>,
                     step: Double? = nil, style: ParamNumericStyle = .slider,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(range: range, step: step, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    /// The allowed range in beats per minute; the value is clamped to it. (The
    /// mapping target for OSC and MIDI bindings.)
    var range: ClosedRange<Double> { constraints.range }
}

public extension Param where Value == Int {
    /// An `Int` stepper over `range`, stepping by `step` (default 1).
    convenience init(wrappedValue: Int, _ range: ClosedRange<Int>, step: Int? = nil,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Int, _ label: String, _ range: ClosedRange<Int>,
                     step: Int? = nil, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    /// The allowed range; the value is clamped to it.
    var range: ClosedRange<Int> { constraints.range }
}

public extension Param where Value == Bool {
    /// A `Bool` toggle.
    convenience init(wrappedValue: Bool, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Bool, _ label: String, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Color {
    /// A `Color` well.
    convenience init(wrappedValue: Color, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Color, _ label: String, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Vector2 {
    /// A `Vector2` point: paired x/y fields, each clamped to its own range.
    /// `style: .pad` adds a draggable XY pad under the fields.
    convenience init(wrappedValue: Vector2, x: ClosedRange<Double>, y: ClosedRange<Double>,
                     style: ParamVectorStyle = .fields,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(x: x, y: y, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Vector2, _ label: String,
                     x: ClosedRange<Double>, y: ClosedRange<Double>,
                     style: ParamVectorStyle = .fields,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(x: x, y: y, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Vector3 {
    /// A `Vector3` point: x/y/z fields, each clamped to its own range.
    convenience init(wrappedValue: Vector3, x: ClosedRange<Double>, y: ClosedRange<Double>,
                     z: ClosedRange<Double>, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(x: x, y: y, z: z),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Vector3, _ label: String,
                     x: ClosedRange<Double>, y: ClosedRange<Double>, z: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(x: x, y: y, z: z),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value: ParamOption {
    /// An enum menu over the type's cases; `style: .segmented` shows every
    /// case at once (best for two to four short names).
    convenience init(wrappedValue: Value, style: ParamMenuStyle = .menu,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: style, smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Value, _ label: String, style: ParamMenuStyle = .menu,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: style, smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value: ParamChoices {
    /// A menu over the type's named choices; `style: .segmented` shows every
    /// choice at once (best for two to four short names).
    convenience init(wrappedValue: Value, style: ParamMenuStyle = .menu,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: style, smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Value, _ label: String, style: ParamMenuStyle = .menu,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: style, smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Rectangle {
    /// A `Rectangle` region: x/y/w/h fields, each clamped to its own range.
    convenience init(wrappedValue: Rectangle, x: ClosedRange<Double>, y: ClosedRange<Double>,
                     width: ClosedRange<Double>, height: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil,
                  constraints: .init(x: x, y: y, width: width, height: height),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Rectangle, _ label: String,
                     x: ClosedRange<Double>, y: ClosedRange<Double>,
                     width: ClosedRange<Double>, height: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label,
                  constraints: .init(x: x, y: y, width: width, height: height),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Insets {
    /// Per-edge insets: t/r/b/l fields, each clamped to the one shared range.
    convenience init(wrappedValue: Insets, _ range: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: range,
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Insets, _ label: String, _ range: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: range,
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == ClosedRange<Double> {
    /// A min/max pair, both ends kept ordered and inside `outer`, edited on a
    /// two-thumb slider (`style: .field` keeps just the paired fields).
    convenience init(wrappedValue: ClosedRange<Double>, in outer: ClosedRange<Double>,
                     style: ParamNumericStyle = .slider,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(outer: outer, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: ClosedRange<Double>, _ label: String,
                     in outer: ClosedRange<Double>, style: ParamNumericStyle = .slider,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(outer: outer, style: style),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Palette {
    /// A palette of colors: a strip of blocks, each opened in its own color
    /// well. `count:` bounds how many the strip holds, which is where the
    /// row's add and remove buttons stop.
    convenience init(wrappedValue: Palette, count: ClosedRange<Int> = 1...12,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(count: count, style: .blocks),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Palette, _ label: String, count: ClosedRange<Int> = 1...12,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(count: count, style: .blocks),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == Ramp {
    /// A gradient: one blended band with a handle per stop, each opened in its
    /// own color well and dragged along the band. The ramp keeps the space it
    /// blends through; only its stops are edited here.
    convenience init(wrappedValue: Ramp, count: ClosedRange<Int> = 2...8,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(count: count, style: .gradient),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Ramp, _ label: String, count: ClosedRange<Int> = 2...8,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(count: count, style: .gradient),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == ResponseCurve {
    /// A curve shaped by its points: a small graph whose points drag, read by
    /// the sketch as a function from 0 to 1 (`falloff(t)`). `count:` bounds how
    /// many points the curve holds, which is where the row's add and remove
    /// buttons stop.
    convenience init(wrappedValue: ResponseCurve, count: ClosedRange<Int> = 2...12,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(count: count),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: ResponseCurve, _ label: String, count: ClosedRange<Int> = 2...12,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(count: count),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == [Double] {
    /// A list of numbers, edited as a row of bars: every value is held to
    /// `range` and snapped to `step` when one is given. The list's length is
    /// the number of bars, fixed by the declaration.
    ///
    /// ```swift
    /// @Param(0...1) var accents = [1, 0.2, 0.6, 0.2, 0.9, 0.2, 0.5, 0.1]
    /// ```
    convenience init(wrappedValue: [Double], _ range: ClosedRange<Double>, step: Double? = nil,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: [Double], _ label: String, _ range: ClosedRange<Double>,
                     step: Double? = nil, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == [Int] {
    /// A list of whole numbers, edited as a row of bars that land on whole
    /// steps: a step pattern of notes, counts, or choices by index.
    ///
    /// ```swift
    /// @Param(0...12) var notes = [0, 3, 7, 10, 12, 10, 7, 3]
    /// ```
    convenience init(wrappedValue: [Int], _ range: ClosedRange<Int>, step: Int? = nil,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: [Int], _ label: String, _ range: ClosedRange<Int>,
                     step: Int? = nil, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: .init(range: range, step: step),
                  smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value == String {
    /// A free text field.
    convenience init(wrappedValue: String, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: String, _ label: String, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }
}

// MARK: A kind of your own

public extension Param {
    /// A parameter of a type of your own, wrapped with the constraints its
    /// `ParamValue` conformance names. This is the primitive every kind stands
    /// on: the built-in kinds put a shorter spelling over it (`@Param(0...1)`
    /// for a `Double`), and a conformance of yours can do the same in an
    /// extension of `Param` where `Value` is your type.
    ///
    /// ```swift
    /// @Param(constraints: .init(range: 0...1)) var veil = Opacity(0.5)
    /// @Param("Fade", constraints: .init(range: 0...1, step: 0.25)) var fade = Opacity(1)
    /// ```
    ///
    /// Smoothing stays with `Double`; a type of your own snaps.
    convenience init(wrappedValue: Value, constraints: Value.Constraints,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: constraints, smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Value, _ label: String, constraints: Value.Constraints,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: constraints, smoothing: nil, icon: icon, group: group, help: help)
    }
}

public extension Param where Value.Constraints == Void {
    /// A parameter of a type of your own that needs no constraints, so the
    /// declaration is the bare `@Param var caption = Caption("hello")`.
    convenience init(wrappedValue: Value, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: nil, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }

    convenience init(wrappedValue: Value, _ label: String, icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue, label: label, constraints: (), smoothing: nil, icon: icon, group: group, help: help)
    }
}

// MARK: - Discovery

/// The type-erased face of a `Param`, whatever its value kind: the display
/// metadata, the inspector control, and the persistence round-trip. The live
/// hosts drive parameters entirely through this.
public protocol AnyParam: AnyObject, Sendable {
    /// An explicit display label, or `nil` to derive one from the property name.
    var label: String? { get }
    /// An SF Symbol name shown leading the inspector row, or `nil` for none.
    var icon: String? { get }
    /// The inspector section this parameter belongs to, or `nil` for the default group.
    var group: String? { get }
    /// Whether this parameter's group starts closed behind a disclosure row.
    var groupIsFolded: Bool { get }
    /// A sentence about the parameter, shown when the pointer rests on its
    /// inspector label, or `nil` for none.
    var help: String? { get }
    /// The inspector control that edits this parameter (metadata + live get/set).
    var control: ParamControl { get }
    /// Whether the inspector should show this parameter's row right now: `true`
    /// unless a show-rule (`Param.show(when:_:)`) is set and currently fails.
    var isShown: Bool { get }
    /// The current value in its host-persistable form.
    var stored: ParamStored { get }
    /// Jump straight to a persisted value with no glide, and say whether it
    /// was taken: a payload of the wrong kind is ignored and answers `false`.
    /// Used by the hosts to re-apply tuned values on reload.
    @discardableResult
    func restore(_ stored: ParamStored) -> Bool
    /// Put the parameter back to the value its declaration gave, with no glide.
    func reset()
}

extension Param: AnyParam {
    public var control: ParamControl { Value.control(for: self) }
    public var stored: ParamStored { Value.stored(wrappedValue) }
    @discardableResult
    public func restore(_ stored: ParamStored) -> Bool {
        guard let value = Value.restored(stored, keeping: wrappedValue) else { return false }
        jump(to: value)
        return true
    }
}

/// How a named choice is written in a sketch's source: the member that holds
/// it, as it follows the type's dot (`rings`, `quarter.dotted`), or the fact
/// that it has no name in code at all (a value off its menu, an enum that
/// describes itself in words of its own).
package enum ParamChoiceMember: Equatable, Sendable {
    case path(String)
    case unnamed
}

/// What a save into a sketch's source asks of a parameter beyond its payload:
/// the payload its declaration gave, so a call around a literal can be checked
/// to hold what it is given, and how its choice is written when it is one. A
/// separate, package protocol, since it serves the live hosts and no sketch.
package protocol ParamSourceSpelling {
    /// The declared value in its persistable form.
    var declaredStored: ParamStored { get }
    /// How the current choice is written, or `nil` when the payload says it.
    var choiceMember: ParamChoiceMember? { get }
    /// The value's own type, as Swift names it: `Double`, `Color`, `Tint`.
    var valueTypeName: String { get }
    /// The value the parameter is set to, in its persistable form: where a
    /// glide is heading rather than where it has got to. It is what a save
    /// writes and what a reload carries, since a smoothed parameter read
    /// mid-glide holds a value nobody chose.
    var targetStored: ParamStored { get }
    /// Move the declared value to `stored`, because the `@Param` line now
    /// says it: a save wrote it there. The value itself does not move.
    /// `false`, with nothing changed, for a payload of another kind.
    @discardableResult
    func redeclare(_ stored: ParamStored) -> Bool
}

extension Param: ParamSourceSpelling {
    package var declaredStored: ParamStored { Value.stored(declaredValue) }

    package var targetStored: ParamStored { Value.stored(storage.withLock { $0.target }) }

    @discardableResult
    package func redeclare(_ stored: ParamStored) -> Bool {
        // A list's payload is the whole list, at its own length: the line
        // was written with every item of it, so that is what it declares,
        // longer or shorter than before. Any other payload is read against
        // the declaration it replaces, for what it does not carry itself (a
        // tempo's beats per bar are the line's, whatever the sketch has set
        // them to since).
        let value: Value
        if case .numbers = stored, let whole = Value.restored(stored) {
            value = whole
        } else if let kept = Value.restored(stored, keeping: declaredValue) {
            value = kept
        } else {
            return false
        }
        let declared = Value.clamped(value, by: constraints)
        storage.withLock { $0.declared = declared }
        return true
    }

    package var valueTypeName: String { String(describing: Value.self) }

    package var choiceMember: ParamChoiceMember? {
        if let choices = Value.self as? any ParamChoices.Type {
            return choices.member(holding: wrappedValue)
        }
        // An enum's payload is its case name unless the enum describes itself,
        // and then the payload is that description and no name in code.
        if Value.self is any ParamOption.Type, Value.self is any CustomStringConvertible.Type {
            return .unnamed
        }
        return nil
    }
}

extension ParamChoices {
    /// The member that holds `value`: the roster's name for it, or the
    /// spelling `paramChoiceMembers` gives that name. A value the roster does
    /// not hold has none, whatever the menu shows in its place.
    package static func member(holding value: Any) -> ParamChoiceMember {
        guard let value = value as? Self,
              let name = paramChoices.first(where: { $0.value == value })?.name else { return .unnamed }
        return .path(paramChoiceMembers[name] ?? name)
    }
}

/// A discovered `@Param` on a sketch: its persistence key (the property name),
/// the parameter itself (type-erased), and its display metadata. The live host
/// builds one inspector row per handle.
public struct ParamHandle: Identifiable {
    /// The property name, a stable key for persisting the value across reloads.
    public let name: String
    public let param: any AnyParam
    public var id: String { name }
    public var label: String { param.label ?? ParamHandle.humanize(name) }
    public var icon: String? { param.icon }
    public var group: String? { param.group }
    /// Whether this parameter's group starts closed behind a disclosure row.
    public var groupIsFolded: Bool { param.groupIsFolded }
    /// A sentence about the parameter, or `nil` for none (see `Param.help`).
    public var help: String? { param.help }
    public var control: ParamControl { param.control }
    /// Whether the row belongs in the inspector right now (see `Param.show(when:_:)`).
    public var isShown: Bool { param.isShown }

    /// "radius" -> "Radius", "noiseScale" -> "Noise Scale".
    static func humanize(_ name: String) -> String {
        var words: [String] = []
        var current = ""
        for character in name {
            if character.isUppercase, !current.isEmpty {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

public extension Sketch {
    /// The `@Param` parameters declared on this sketch, discovered via reflection
    /// (walking the class hierarchy). The live host uses this to build the
    /// inspector; most sketches never call it directly.
    func parameters() -> [ParamHandle] {
        var handles: [ParamHandle] = []
        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror {
            for child in current.children {
                guard let param = child.value as? any AnyParam, let storageName = child.label else { continue }
                // Property-wrapper storage is named `_radius`; strip the underscore.
                let name = storageName.hasPrefix("_") ? String(storageName.dropFirst()) : storageName
                handles.append(ParamHandle(name: name, param: param))
            }
            mirror = current.superclassMirror
        }
        return handles
    }

    /// Put parameters back to the values their `@Param` lines declare: the ones
    /// in `names`, or every parameter when none are given. Each jumps with no
    /// glide, as a restore does. Nothing else moves: `setup()` does not run
    /// again, and the clock, the seed, and the canvas carry on, so a value that
    /// only `setup()` read keeps what `setup()` built from it. A track on the
    /// timeline still wins its parameter on the next frame. A live host is told
    /// which parameters went back (`parametersReset`), so a value it kept as
    /// tuned steps aside and the file's value wins the next reload.
    func resetParameters(named names: [String]? = nil) {
        var reset: [String] = []
        for handle in parameters() where names?.contains(handle.name) ?? true {
            handle.param.reset()
            reset.append(handle.name)
        }
        parametersReset?(reset)
    }
}
