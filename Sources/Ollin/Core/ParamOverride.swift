import Foundation

// Parameter values carried into a run from the command line. Every export already
// writes the `@Param` values it rendered with into its recipe; this is the way
// back in, so a value read off a recipe (or found in the inspector, or written
// down in a note) re-renders without editing the sketch.

/// One parameter value named on the command line: `--param radius=140`. The flag
/// repeats, so a run carries as many as it needs.
///
/// The text is read against the parameter's own kind, so a color, a vector, a menu
/// choice and a swatch strip arrive as readily as a number, and the value lands
/// through the same restore path the hosts use to carry a tuned parameter across a
/// reload. A value the parameter cannot hold, past its range or off its step,
/// is refused by name rather than landed on its neighbor, since a run that
/// rendered a value it was not asked for would be wrong in a way nothing shows.
///
/// It lands before the canvas is sized and before `setup()`, and again after
/// `setup()`: a `canvasSize` that reads a parameter is sized by the run's value,
/// what `setup()` builds from a parameter reads it, a value given here wins over
/// the sketch's own `setup()`, and the export recipe (written once the sketch has
/// run) names the value the frame was really drawn with.
struct ParamOverride: Equatable, Sendable {
    /// The `@Param` property name, spelled as it is in Swift (`radius`, not `Radius`).
    let name: String
    /// The value as typed: everything after the first `=`.
    let text: String
}

/// What reading a flag or a value came to: the thing itself, or a line saying
/// what went wrong. A plain result rather than a thrown error, because every
/// caller here reports the line and carries on to the next parameter.
enum ParamRead<Value> {
    case value(Value)
    case problem(String)
}

// MARK: - Reading the flags

extension ParamOverride {

    static let usage = "usage: --param <name>=<value>, repeatable (--param radius=140 --param tint=#FF0066)"

    /// Every `--param name=value` in `args`, in the order given, so a parameter named
    /// twice ends on the last value. A flag with no `=` is a usage error, which
    /// is where a swept parameter's bare name lands, so the message points at the
    /// sheet's own flag.
    static func parse(_ args: [String]) -> ParamRead<[ParamOverride]> {
        var found: [ParamOverride] = []
        var hint = usage
        if args.contains("--export-sweep") {
            hint += "\nthe parameter a sheet sweeps is named with --sweep-param"
        }
        var i = 0
        while i < args.count {
            guard args[i] == "--param" else { i += 1; continue }
            guard i + 1 < args.count else { return .problem(hint) }
            let entry = args[i + 1]
            guard let mark = entry.firstIndex(of: "="), mark != entry.startIndex else {
                return .problem("--param \(entry): a value needs a name and an =\n" + hint)
            }
            found.append(ParamOverride(name: String(entry[..<mark]),
                                       text: String(entry[entry.index(after: mark)...])))
            i += 2
        }
        return .value(found)
    }
}

// MARK: - Reading a value against its parameter

extension ParamOverride {

    /// Read `text` as a value of the same kind as `current`, which is the parameter's
    /// value right now. Returns the payload to restore, or a line saying what
    /// the kind expects. A menu choice is not read here: it needs the parameter's own
    /// list of choices, which only its control carries.
    static func stored(_ text: String, like current: ParamStored) -> ParamRead<ParamStored> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch current {
        case .number:
            guard let value = Double(trimmed), value.isFinite else {
                return .problem("expected a number, like 140 or 0.35")
            }
            return .value(.number(value))
        case .boolean:
            guard let value = boolean(trimmed) else {
                return .problem("expected true or false (yes, no, on, off, 1 and 0 also read)")
            }
            return .value(.boolean(value))
        case .option:
            return .problem("expected one of the parameter's choices")
        case .color:
            guard let color = color(trimmed) else {
                return .problem("expected a hex color like #FF0066, or numbers from 0 to 1 like 1,0.4,0")
            }
            return .value(Color.stored(color))
        case .vector:
            guard let n = numbers(trimmed, count: 2) else {
                return .problem("expected two numbers, like 540,540")
            }
            return .value(.vector(x: n[0], y: n[1]))
        case .vector3:
            guard let n = numbers(trimmed, count: 3) else {
                return .problem("expected three numbers, like 0,120,0")
            }
            return .value(.vector3(x: n[0], y: n[1], z: n[2]))
        case .rectangle:
            guard let n = numbers(trimmed, count: 4) else {
                return .problem("expected four numbers, x,y,width,height, like 40,40,200,120")
            }
            return .value(.rectangle(x: n[0], y: n[1], width: n[2], height: n[3]))
        case .insets:
            // One number sets every edge, the way a margin usually reads.
            if let n = numbers(trimmed, count: 1) {
                return .value(.insets(top: n[0], right: n[0], bottom: n[0], left: n[0]))
            }
            guard let n = numbers(trimmed, count: 4) else {
                return .problem("expected one number for every edge, or four: top,right,bottom,left")
            }
            return .value(.insets(top: n[0], right: n[1], bottom: n[2], left: n[3]))
        case .range:
            guard let (lower, upper) = range(trimmed) else {
                return .problem("expected two numbers, like 0.2...0.8 or 0.2,0.8")
            }
            return .value(.range(lower: lower, upper: upper))
        case .text:
            // A text parameter keeps what was typed, spaces included.
            return .value(.text(text))
        case .colors(_, let space):
            guard let stops = stops(trimmed) else {
                return .problem("expected hex colors, like #FFF,#F06,#036"
                                + " (a stop can name its place: #FFF@0,#036@0.75)")
            }
            // The parameter keeps the space it mixes in; only the colors move.
            return .value(.colors(stops: stops, space: space))
        case .curve:
            guard let points = curvePoints(trimmed) else {
                return .problem("expected heights from 0 to 1, each at its place: 1@0,0.7@0.4,0@1"
                                + " (heights given no place are spread evenly: 1,0.7,0)")
            }
            return .value(.curve(points))
        case .numbers(let current):
            let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let values = parts.compactMap(Double.init).filter(\.isFinite)
            guard !parts.isEmpty, values.count == parts.count else {
                return .problem("expected \(current.count) numbers separated by commas, like 1,0.2,0.6,0.2")
            }
            return .value(.numbers(values))
        }
    }

    /// A curve's points as heights at places, `1@0,0.7@0.4,0@1`, the way a
    /// color strip names its stops. Heights given no place are spread evenly
    /// across `0...1`.
    private static func curvePoints(_ text: String) -> [Vector2]? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var given: [(place: Double?, height: Double)] = []
        for part in parts {
            var body = part
            var place: Double?
            if let mark = part.lastIndex(of: "@") {
                guard let value = Double(part[part.index(after: mark)...]
                    .trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
                place = value
                body = String(part[..<mark]).trimmingCharacters(in: .whitespaces)
            }
            guard let height = Double(body), height.isFinite else { return nil }
            given.append((place, height))
        }
        let even = given.count > 1
            ? (0 ..< given.count).map { Double($0) / Double(given.count - 1) }
            : [0]
        return given.enumerated().map { Vector2($1.place ?? even[$0], $1.height) }
    }

    private static func boolean(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: return nil
        }
    }

    /// Exactly `count` numbers, separated by commas.
    private static func numbers(_ text: String, count: Int) -> [Double]? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == count else { return nil }
        let values = parts.compactMap(Double.init)
        guard values.count == count, values.allSatisfy(\.isFinite) else { return nil }
        return values
    }

    private static func color(_ text: String) -> Color? {
        if let color = Color(hex: text) { return color }
        guard let n = numbers(text, count: 3) ?? numbers(text, count: 4) else { return nil }
        return Color(red: n[0], green: n[1], blue: n[2], alpha: n.count > 3 ? n[3] : 1)
    }

    /// `0.2...0.8` or `0.2,0.8`, either way round: the smaller number is the
    /// lower end, so a range written backwards still lands.
    private static func range(_ text: String) -> (Double, Double)? {
        var pair = numbers(text, count: 2)
        if pair == nil, let mark = text.range(of: "...") {
            let lower = Double(text[..<mark.lowerBound].trimmingCharacters(in: .whitespaces))
            let upper = Double(text[mark.upperBound...].trimmingCharacters(in: .whitespaces))
            if let lower, let upper, lower.isFinite, upper.isFinite { pair = [lower, upper] }
        }
        guard let pair else { return nil }
        return (Swift.min(pair[0], pair[1]), Swift.max(pair[0], pair[1]))
    }

    /// A list of hex colors, each free to name its place with `@`. Colors given
    /// no place are spread evenly, the way a palette's are.
    private static func stops(_ text: String) -> [ParamColorStop]? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var given: [(place: Double?, color: Color)] = []
        for part in parts {
            var body = part
            var place: Double?
            if let mark = part.lastIndex(of: "@") {
                guard let value = Double(part[part.index(after: mark)...]
                    .trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
                place = value
                body = String(part[..<mark]).trimmingCharacters(in: .whitespaces)
            }
            guard let color = Color(hex: body) else { return nil }
            given.append((place, color))
        }
        let even = given.count > 1
            ? (0 ..< given.count).map { Double($0) / Double(given.count - 1) }
            : [0]
        return given.enumerated().map {
            ParamColorStop(position: $1.place ?? even[$0], color: $1.color)
        }
    }
}

// MARK: - Applying them

extension ParamOverride {

    /// Apply every override to `sketch`, and return a line for each one that
    /// could not be applied. Nothing is silently skipped: a run that asked for a
    /// value it did not get would render a frame the recipe then describes
    /// wrongly, so the caller stops instead.
    @MainActor
    static func apply(_ overrides: [ParamOverride], to sketch: Sketch) -> [String] {
        guard !overrides.isEmpty else { return [] }
        let handles = sketch.parameters()
        var problems: [String] = []
        for override in overrides {
            guard let handle = handles.first(where: { $0.name == override.name }) else {
                let available = handles.map(\.name).sorted().joined(separator: ", ")
                problems.append("no @Param named '\(override.name)'; this sketch has: "
                                + (available.isEmpty ? "none" : available))
                continue
            }
            // A menu choice is matched against the parameter's own list of choices,
            // which is what the control carries; every other kind reads its text
            // against the value the parameter holds now.
            if case .option = handle.param.stored {
                if let problem = choose(override, on: handle) { problems.append(problem) }
                continue
            }
            switch stored(override.text, like: handle.param.stored) {
            case .value(let payload):
                // Restoring clamps to the range and snaps to the step, the way
                // a hand on the row would; a flag is a request, so a value that
                // lands anywhere but where it asked is refused, with the value
                // it would have been and what the parameter takes. Read back in
                // the listing's spelling, so a color's eight-bit landing and a
                // number's shortest exact form compare as a person reads them.
                let before = handle.param.stored
                handle.param.restore(payload)
                let landed = handle.param.stored
                if !landedWhereAsked(landed, payload) {
                    handle.param.restore(before)
                    let takes = ParamListing.accepts(handle.control)
                    problems.append("--param \(override.name)=\(override.text): not a value this parameter holds, "
                                    + "and \(ParamListing.value(of: landed)) is the nearest"
                                    + (takes.isEmpty ? "" : "; it takes \(takes)"))
                }
            case .problem(let reason):
                problems.append("--param \(override.name)=\(override.text): \(reason)")
            }
        }
        return problems
    }

    /// Whether a parameter landed on the value it was asked for.
    ///
    /// A number counts as itself within a few rounding units. A step's mark
    /// has two spellings, the decimal it names and the sum that finds it
    /// (1.5 and 1.5000000000000002 for the 140th hundredth above 0.1), and a
    /// listing or a recipe written while a parameter held the sum carries the
    /// long one; both ask for the same mark. A value between two marks is
    /// whole steps away from either, so it is still refused. Every other kind
    /// compares in the listing's spelling.
    private static func landedWhereAsked(_ landed: ParamStored, _ asked: ParamStored) -> Bool {
        func near(_ a: Double, _ b: Double) -> Bool {
            a == b || abs(a - b) <= 4 * Swift.max(a.ulp, b.ulp)
        }
        switch (landed, asked) {
        case (.number(let a), .number(let b)):
            return near(a, b)
        case (.numbers(let a), .numbers(let b)):
            return a.count == b.count && zip(a, b).allSatisfy(near)
        default:
            return ParamListing.value(of: landed) == ParamListing.value(of: asked)
        }
    }

    @MainActor
    private static func choose(_ override: ParamOverride, on handle: ParamHandle) -> String? {
        guard case .menu(let menu) = handle.control else {
            return "--param \(override.name)=\(override.text): this parameter takes a named choice,"
                + " and it offers no list to match against"
        }
        // The choice's own name first, exactly: it is what the listing and a
        // recipe print, and what the menu calls the choice may be another word
        // (a case `loud` shown as "Bright"). Restoring a name the parameter
        // does not hold changes nothing.
        let named = ParamStored.option(override.text.trimmingCharacters(in: .whitespaces))
        let before = handle.param.stored
        handle.param.restore(named)
        if handle.param.stored == named { return nil }
        // A type that answers a name it does not know with a choice of its
        // own has moved the parameter; a flag that is about to be refused
        // must leave it where it was.
        if handle.param.stored != before { handle.param.restore(before) }
        // Then what the menu shows, exactly, and then loosely. Two choices a
        // loose spelling fits alike are not guessed between.
        let typed = override.text.trimmingCharacters(in: .whitespaces)
        if let index = menu.options.firstIndex(of: typed) {
            menu.write(index)
            return nil
        }
        let wanted = folded(override.text)
        let fits = menu.options.indices.filter { folded(menu.options[$0]) == wanted }
        guard let index = fits.first else {
            return "--param \(override.name)=\(override.text): expected one of: "
                + menu.options.joined(separator: ", ")
        }
        guard fits.count == 1 else {
            return "--param \(override.name)=\(override.text): fits more than one choice ("
                + fits.map { menu.options[$0] }.joined(separator: ", ") + "); spell the one you mean exactly"
        }
        menu.write(index)
        return nil
    }

    /// Choices match loosely, so `easeOut`, `ease-out` and `"Ease Out"` all find
    /// the same one.
    private static func folded(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

// MARK: - The command line, and the seam every drive goes through

extension OllinApp {

    /// The parameter values this run was started with (`--param name=value`), read
    /// once while the command line is parsed and applied to every sketch a drive
    /// makes: each tile of a contact sheet gets them, not only the first.
    static var paramOverrides: [ParamOverride] = []

    /// The cue sheet this run was given (`--cues <file>`) and the cue it should
    /// start at (`--cue <name>`), applied around `setup()` like `--param` and
    /// just before it, so an export renders a look that was saved rather than
    /// typed in, and a `--param` beside it adjusts that look.
    static var cueSheetPath: String?
    static var startingCue: String?

    /// Read `--cues <file>` and `--cue <name>`. Without `--cues`, the cue is
    /// looked for in the sheet the sketch already carries (a live host's
    /// sibling file, or one `setup()` loads). A sheet that cannot be read
    /// stops the run here.
    static func readCueFlags(_ args: [String]) {
        func value(after flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        cueSheetPath = value(after: "--cues")
        startingCue = value(after: "--cue")
        if let cueSheetPath, (try? CueSheet.load(from: cueSheetPath)) == nil {
            FileHandle.standardError.write(Data("Ollin: could not read the cue sheet at \(cueSheetPath)\n".utf8))
            exit(1)
        }
    }

    /// Read the `--param` flags, and stop the run when one cannot be read at
    /// all. Called at the top of `handleCommandLine`, so the windowed path picks
    /// them up too.
    static func readParamOverrides(_ args: [String]) {
        switch ParamOverride.parse(args) {
        case .value(let overrides):
            paramOverrides = overrides
        case .problem(let message):
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
    }
}

extension Sketch {

    /// Run `setup()` between two applications of the run's `--cue` and whatever
    /// `--param name=value` set: once before, so anything `setup()` builds from a parameter (a count
    /// of things, an extension registered behind a switch) reads the value the
    /// run was given, and once after, so a `setup()` that assigns the parameter
    /// itself does not undo it and the value reaches the export recipe, which
    /// is written once the sketch has run. Every drive calls this rather than
    /// `setup()` directly.
    ///
    /// A value that cannot be applied stops the run rather than rendering
    /// something nobody asked for, and so does a `setup()` that throws: the
    /// error is the drive's own, named to whoever asked for the frame.
    func runSetup() throws {
        applyCommandLineValues()
        drawer.beginRun()
        try setup()
        applyCommandLineParams()
    }

    /// The canvas this run draws on: `canvasSize`, read with the run's `--param`
    /// values already on the sketch, so a `canvasSize` that reads a parameter
    /// (`frame == .photo ? .photo1080 : .vertical1080`) is sized by the value the
    /// run was given rather than the declared default. Every drive reads this
    /// rather than `canvasSize` before its `runSetup()`, which applies the values
    /// again; applying twice is harmless. A value that cannot be applied stops
    /// the run here, before a canvas is sized on it.
    func canvasSizeForRun() -> CanvasSize {
        applyCommandLineValues()
        return canvasSize
    }

    /// The cue and the `--param` values, for the pass before `setup()`: a value
    /// that cannot be applied stops the run here, before anything is built on
    /// it. A cue the sheet does not hold yet is no failure here, since the sheet
    /// may be the one `setup()` loads; the pass after it says so.
    func applyCommandLineValues() {
        applyStartingCue()
        stopOnProblems(ParamOverride.apply(OllinApp.paramOverrides, to: self))
    }

    /// Apply this run's cue and its `--param` values after `setup()`, for a
    /// caller that runs `setup()` itself because something else has to happen
    /// in between (the window path restores a saved checkpoint there).
    func applyCommandLineParams() {
        var problems: [String] = []
        if !applyStartingCue(), let name = OllinApp.startingCue {
            problems.append("no cue named \"\(name)\"; the sheet holds "
                            + (cueSheet.cues.isEmpty ? "none" : cueSheet.cues.map(\.name).joined(separator: ", ")))
        }
        problems += ParamOverride.apply(OllinApp.paramOverrides, to: self)
        stopOnProblems(problems)
    }

    /// Carry the cue sheet named on the command line and call the cue named
    /// with it. The cue lands before `--param` in both passes, so a value given
    /// by hand wins over the saved look it adjusts. False when a cue is named
    /// and the sheet holds none by that name. The sheet itself was read once
    /// already, when the flags were, and a sheet that could not be read
    /// stopped the run there.
    @discardableResult
    private func applyStartingCue() -> Bool {
        if let path = OllinApp.cueSheetPath, let sheet = try? CueSheet.load(from: path) {
            cueSheet = sheet
        }
        guard let name = OllinApp.startingCue else { return true }
        return cue(name)
    }

    private func stopOnProblems(_ problems: [String]) {
        guard problems.isEmpty else {
            for problem in problems {
                FileHandle.standardError.write(Data(("Ollin: " + problem + "\n").utf8))
            }
            exit(1)
        }
    }
}
