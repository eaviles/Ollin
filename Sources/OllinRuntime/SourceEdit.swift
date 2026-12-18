// Moving a shape by editing the file it was written in.
//
// A draw call remembers where it was written (`SourceSite`, captured through
// `#line`/`#column` default arguments). This is the other half: given that
// place and how far the shape moved on screen, find the numbers in the file
// and write the new ones.
//
// It is a scanner over the file's bytes, not a parser: the only thing it has
// to understand is where one call's arguments start and end, and whether an
// argument is a plain number. Every edit replaces the text of a number that is
// already there, so the author's spacing, comments, and line breaks all
// survive, and the file stays the file they wrote.
//
// Columns are UTF-8 byte offsets, which is what Swift reports, so the whole
// scan works in bytes and the text is rebuilt once at the end. A file with an
// accented comment above the call still edits at the right place.

import Foundation
import Ollin

/// Rewriting one draw call's coordinates in the source it was written in.
package enum SourceEdit {

    /// Why a shape could not be moved by editing the file.
    package enum Failure: Error, Equatable {
        /// Nothing that looks like a call is where the site says it is. The
        /// file has been edited since the frame was drawn.
        case callNotFound
        /// The call has fewer arguments than its shape needs.
        case missingArgument(index: Int)
        /// A coordinate is written as something other than a plain number, so
        /// there is no number to change. `argument` is what stands there
        /// (`width / 2`, `cx`, `p.x + 10`).
        case computed(argument: String)
        /// A point argument is not written as a plain `Vector2(x, y)`.
        case notAPoint(argument: String)
        /// Nothing on the line says how big the shape is.
        case nothingToSize
        /// Nothing on the line says which way the shape faces.
        case nothingToTurn
        /// The shape is already the first or the last one drawn in its block,
        /// so there is nothing to move it past.
        case alreadyAtTheEdge
        /// A statement standing between the two shapes that is not ink, so
        /// moving past it could change more than the order. `statement` is
        /// the line as the file writes it.
        case blockedBy(statement: String)
        /// The move would need to say what ink the shape was drawn with, and
        /// nothing in the block says. `statement` is the ink line between the
        /// two shapes that the move has to get past.
        case inkUnknown(statement: String)
        /// The call shares its line with something else, so the line cannot
        /// move as the shape's own. `line` is the text.
        case notAlone(line: String)
    }

    /// One coordinate as the file writes it.
    enum Coordinate: Equatable {
        /// A number, and where it stands.
        case number(Range<Int>, Literal)
        /// A bare name (`radius`, `cx`): a parameter's name, or any other variable.
        case name(String)
        /// A calculation (`width / 2`, `p.x + 10`), with its text.
        case expression(String)

        /// What stands there, for a message that names it.
        var text: String {
            switch self {
            case .number(_, let literal): return literal.text
            case .name(let name): return name
            case .expression(let text): return text
            }
        }
    }

    /// The file's text with the call at `line`/`column` moved by `delta`.
    ///
    /// `line` is 1-based and `column` is the call's opening parenthesis, in
    /// UTF-8 bytes from the start of that line: exactly what `#line` and
    /// `#column` report at the call site.
    ///
    /// A number written without a fraction stays without one (a shape placed
    /// at whole points keeps whole points, so a drag lands on the grid); one
    /// written with a fraction keeps as many digits as the author wrote.
    package static func moving(_ source: String, line: Int, column: Int,
                               move: SourceMove, by delta: Vector2) throws -> String {
        let bytes = Array(source.utf8)
        let places = try coordinates(bytes, at: line, column: column, move: move)
        // Every replacement is worked out against the original text first, then
        // applied back to front, so an earlier edit cannot shift a later range.
        var edits: [(Range<Int>, [UInt8])] = []
        for place in places {
            edits.append(try moved(place.x, by: delta.x))
            edits.append(try moved(place.y, by: delta.y))
        }
        return applying(edits, to: bytes)
    }

    /// The file's text with the call's size numbers multiplied by `factor`:
    /// `x` for the size across, `y` for the size down, and `x` alone for sizes
    /// that scale together.
    ///
    /// Only the size arguments change. The numbers that place the shape stay
    /// where they are, so it grows from wherever the call says it stands, and a
    /// corner radius or a count of sides is left as written.
    package static func resizing(_ source: String, line: Int, column: Int,
                                 move: SourceMove, by factor: Vector2) throws -> String {
        let bytes = Array(source.utf8)
        guard let open = openParen(in: bytes, line: line, column: column) else {
            throw Failure.callNotFound
        }
        let args = try arguments(in: bytes, openParen: open)
        func scale(_ indices: [Int], by amount: Double) throws -> [(Range<Int>, [UInt8])] {
            try indices.map { index in
                guard index < args.count else { throw Failure.missingArgument(index: index) }
                let range = args[index]
                guard let literal = literal(bytes, range) else {
                    throw Failure.computed(argument: String(decoding: bytes[range], as: UTF8.self))
                }
                // A size written whole never shrinks to nothing: at zero the
                // shape leaves the canvas and there is nothing left to grab.
                var scaled = literal.value * amount
                if literal.fractionDigits == nil, literal.value != 0, abs(scaled) < 1 {
                    scaled = literal.value < 0 ? -1 : 1
                }
                return (range, Array(rewritten(literal, to: scaled).utf8))
            }
        }
        var edits: [(Range<Int>, [UInt8])] = []
        switch move.size {
        case .none:
            throw Failure.nothingToSize
        case .uniform(let indices):
            edits += try scale(indices, by: factor.x)
        case .axes(let across, let down):
            edits += try scale(across, by: factor.x)
            edits += try scale(down, by: factor.y)
        }
        return applying(edits, to: bytes)
    }

    /// The file's text with the call turned by `angle` radians.
    ///
    /// A shape that carries its own angles (an arc's `start:` and `stop:`) has
    /// them moved by that much. A shape placed by two or more points has those
    /// points swung about their own middle, so a line turns where it lies
    /// rather than traveling. An angle is written to at least three decimals,
    /// because a whole radian is most of a quarter turn.
    package static func turning(_ source: String, line: Int, column: Int,
                                move: SourceMove, by angle: Double) throws -> String {
        let bytes = Array(source.utf8)
        guard let open = openParen(in: bytes, line: line, column: column) else {
            throw Failure.callNotFound
        }
        var edits: [(Range<Int>, [UInt8])] = []
        if !move.angles.isEmpty {
            let args = try arguments(in: bytes, openParen: open)
            for index in move.angles {
                guard index < args.count else { throw Failure.missingArgument(index: index) }
                let range = args[index]
                guard let literal = literal(bytes, range) else {
                    throw Failure.computed(argument: String(decoding: bytes[range], as: UTF8.self))
                }
                let digits = Swift.max(3, literal.fractionDigits ?? 0)
                edits.append((range, Array(written(literal.value + angle,
                                                   fractionDigits: digits).utf8)))
            }
        } else {
            guard move.pointCount >= 2 else { throw Failure.nothingToTurn }
            let places = try coordinates(bytes, at: line, column: column, move: move, allowsShift: false)
            var numbers: [(x: (Range<Int>, Literal), y: (Range<Int>, Literal))] = []
            for place in places {
                guard case .number(let xr, let xl) = place.x else {
                    throw Failure.computed(argument: place.x.text)
                }
                guard case .number(let yr, let yl) = place.y else {
                    throw Failure.computed(argument: place.y.text)
                }
                numbers.append(((xr, xl), (yr, yl)))
            }
            let count = Double(numbers.count)
            let middle = Vector2(numbers.reduce(0) { $0 + $1.x.1.value } / count,
                                 numbers.reduce(0) { $0 + $1.y.1.value } / count)
            let cosine = cos(angle), sine = sin(angle)
            for point in numbers {
                let dx = point.x.1.value - middle.x, dy = point.y.1.value - middle.y
                let turnedX = middle.x + dx * cosine - dy * sine
                let turnedY = middle.y + dx * sine + dy * cosine
                edits.append((point.x.0, Array(rewritten(point.x.1, to: turnedX).utf8)))
                edits.append((point.y.0, Array(rewritten(point.y.1, to: turnedY).utf8)))
            }
        }
        return applying(edits, to: bytes)
    }

    /// A move worked out coordinate by coordinate, so a host can write the
    /// numbers it can write and adjust a parameter for a coordinate that stands there
    /// as a parameter's name.
    package struct MovePlan: Equatable {
        /// The file with every coordinate that is a number already moved. The
        /// text unchanged when none of them is.
        package let text: String
        /// Coordinates written as a bare name, each with how far the drag moves
        /// it: `("cx", 13)`. Whether that name is a parameter is the host's question.
        package let names: [Named]
        /// What stands where a coordinate has to be, when it is neither a
        /// number nor a name. Nothing was written in that case.
        package let refused: String?

        package struct Named: Equatable {
            package let name: String
            package let delta: Double
            /// Whether it stands where the x coordinate goes, rather than the y.
            package let isAcross: Bool
        }
    }

    /// The same move as `moving(_:line:column:move:by:)`, reported argument by
    /// argument instead of refused whole.
    package static func planningMove(_ source: String, line: Int, column: Int,
                                     move: SourceMove, by delta: Vector2) throws -> MovePlan {
        let bytes = Array(source.utf8)
        let places = try coordinates(bytes, at: line, column: column, move: move)
        var edits: [(Range<Int>, [UInt8])] = []
        var names: [MovePlan.Named] = []
        for place in places {
            for (coordinate, step, isAcross) in [(place.x, delta.x, true), (place.y, delta.y, false)] {
                switch coordinate {
                case .number(let range, let literal):
                    edits.append((range, Array(rewritten(literal, to: literal.value + step).utf8)))
                case .name(let name):
                    names.append(MovePlan.Named(name: name, delta: step, isAcross: isAcross))
                case .expression(let text):
                    return MovePlan(text: source, names: [], refused: text)
                }
            }
        }
        return MovePlan(text: applying(edits, to: bytes), names: names, refused: nil)
    }

    /// The text with every replacement applied back to front, so an earlier
    /// edit cannot shift a later range.
    private static func applying(_ edits: [(Range<Int>, [UInt8])], to bytes: [UInt8]) -> String {
        var bytes = bytes
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            bytes.replaceSubrange(range, with: replacement)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The coordinates that place the call at `line`/`column`, in x, y pairs
    /// and in the order the call writes them.
    private static func coordinates(_ bytes: [UInt8], at line: Int, column: Int, move: SourceMove,
                                    allowsShift: Bool = true) throws -> [(x: Coordinate, y: Coordinate)] {
        guard let open = openParen(in: bytes, line: line, column: column) else {
            throw Failure.callNotFound
        }
        let args = try arguments(in: bytes, openParen: open)
        var places: [(x: Coordinate, y: Coordinate)] = []
        switch move.position {
        case .scalars(let indices):
            for pair in stride(from: 0, to: indices.count - 1, by: 2) {
                let x = indices[pair], y = indices[pair + 1]
                guard x < args.count else { throw Failure.missingArgument(index: x) }
                guard y < args.count else { throw Failure.missingArgument(index: y) }
                places.append((coordinate(bytes, args[x]), coordinate(bytes, args[y])))
            }
        case .points(let indices):
            for index in indices {
                guard index < args.count else { throw Failure.missingArgument(index: index) }
                let range = args[index]
                let text = String(decoding: bytes[range], as: UTF8.self)
                // The value has to be a `Vector2` written out with its own two
                // arguments, since there is nowhere else to put the numbers.
                // What follows it may shift the point (`+ offset`), since a
                // shift moves with the numbers; anything else done to it (a
                // scale, a member called on it) means the numbers are not where
                // the shape stands, and moving them would move it by something
                // else. A turn takes no shift either: it swings the points
                // about the middle of their numbers, which is the middle of
                // the shape only when the numbers are the points.
                guard text.hasPrefix("Vector2("),
                      let closeInner = closeParen(in: bytes, openParen: range.lowerBound + 7),
                      closeInner < range.upperBound,
                      isShiftOnly(bytes, (closeInner + 1) ..< range.upperBound, allowsShift: allowsShift),
                      areCoordinates(bytes, openParen: range.lowerBound + 7),
                      let inner = try? arguments(in: bytes, openParen: range.lowerBound + 7),
                      inner.count == 2 else {
                    throw Failure.notAPoint(argument: text)
                }
                places.append((coordinate(bytes, inner[0]), coordinate(bytes, inner[1])))
            }
        }
        return places
    }

    /// Whether what follows a point only adds to it or takes from it: nothing
    /// at all (a note aside), or something added or subtracted. The point is
    /// then one term of a sum, and whatever the other terms are, a product
    /// among them included, the sum moves as the point's numbers do. A point
    /// that is itself scaled, or has a member called on it, does not.
    private static func isShiftOnly(_ bytes: [UInt8], _ range: Range<Int>, allowsShift: Bool) -> Bool {
        // The first byte that is neither whitespace nor part of a comment.
        var index = range.lowerBound
        while index < range.upperBound {
            if isSpace(bytes[index]) { index += 1; continue }
            if bytes[index] == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = min(endOfComment(bytes, from: index), range.upperBound)
                continue
            }
            break
        }
        guard index < range.upperBound else { return true }
        guard allowsShift, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") else {
            return false
        }
        // A comparison or a choice after the sum makes the whole of it
        // something other than a point with something added.
        var depth = 0
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") { index = endOfString(bytes, from: index); continue }
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            case UInt8(ascii: "?"), UInt8(ascii: "="), UInt8(ascii: "<"), UInt8(ascii: ">"),
                 UInt8(ascii: "&"), UInt8(ascii: "|"):
                if depth == 0 { return false }
            default: break
            }
            index += 1
        }
        return true
    }

    /// Whether a point's two arguments are its x and its y: written bare, or
    /// labeled so. Any other pair of labels (`angle:length:`) builds the point
    /// from something else, and its numbers are not coordinates.
    private static func areCoordinates(_ bytes: [UInt8], openParen: Int) -> Bool {
        guard let raw = try? arguments(in: bytes, openParen: openParen, keepingLabels: true),
              raw.count == 2 else { return false }
        func label(_ range: Range<Int>) -> String? {
            let stripped = value(in: bytes, range)
            guard stripped.lowerBound > range.lowerBound else { return nil }
            var end = range.lowerBound
            while end < stripped.lowerBound, isNameByte(bytes[end]) { end += 1 }
            return String(decoding: bytes[range.lowerBound ..< end], as: UTF8.self)
        }
        let labels = (label(raw[0]), label(raw[1]))
        return labels == (nil, nil) || labels == ("x", "y")
    }

    /// What one coordinate is: a number, a bare name, or a calculation.
    private static func coordinate(_ bytes: [UInt8], _ range: Range<Int>) -> Coordinate {
        if let literal = literal(bytes, range) { return .number(range, literal) }
        let text = String(decoding: bytes[range], as: UTF8.self)
        return isName(bytes, range) ? .name(text) : .expression(text)
    }

    /// Whether the bytes are one plain name: `radius` yes, `p.x` and `-r` no.
    private static func isName(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        guard !range.isEmpty, !isDigit(bytes[range.lowerBound]) else { return false }
        return bytes[range].allSatisfy(isNameByte)
    }

    /// One coordinate moved by `step`, or a refusal naming what stands there.
    private static func moved(_ coordinate: Coordinate,
                              by step: Double) throws -> (Range<Int>, [UInt8]) {
        guard case .number(let range, let literal) = coordinate else {
            throw Failure.computed(argument: coordinate.text)
        }
        return (range, Array(rewritten(literal, to: literal.value + step).utf8))
    }

    // MARK: Finding the call

    /// The byte index of the call's `(`: the reported column, when a call
    /// stands there, and nothing otherwise.
    ///
    /// A place that no longer holds the call is a file that has changed since
    /// the frame was drawn, and there is no telling what stands there now. The
    /// first bracket along the line would be some other statement's, and its
    /// numbers are not this shape's to move, so nothing stands in for the
    /// column: the bracket has to be there, after a name, in code rather than
    /// in a comment or a string. A host that knows the text has changed
    /// refuses before this is asked; this is what is left when one does not.
    static func openParen(in bytes: [UInt8], line: Int, column: Int) -> Int? {
        guard line >= 1, column >= 1 else { return nil }
        var index = 0, current = 1
        while current < line, index < bytes.count {
            if bytes[index] == UInt8(ascii: "\n") { current += 1 }
            index += 1
        }
        guard current == line else { return nil }
        let lineStart = index
        var lineEnd = index
        while lineEnd < bytes.count, bytes[lineEnd] != UInt8(ascii: "\n") { lineEnd += 1 }
        let at = lineStart + column - 1
        guard at < lineEnd, bytes[at] == UInt8(ascii: "(") else { return nil }
        var name = at - 1
        while name >= lineStart, bytes[name] == UInt8(ascii: " ") || bytes[name] == UInt8(ascii: "\t") { name -= 1 }
        guard name >= lineStart, isNameByte(bytes[name]), isCode(bytes, at: at) else { return nil }
        return at
    }

    /// Whether the byte at `index` is code: outside every comment and every
    /// string the file holds before it. Read from the top of the file, since a
    /// block comment or a multi-line string may have opened anywhere above.
    static func isCode(_ bytes: [UInt8], at index: Int) -> Bool {
        var scan = 0
        while scan <= index, scan < bytes.count {
            let byte = bytes[scan]
            if byte == UInt8(ascii: "\"") {
                scan = endOfString(bytes, from: scan)
                if index < scan { return false }
                continue
            }
            if byte == UInt8(ascii: "/"), scan + 1 < bytes.count,
               bytes[scan + 1] == UInt8(ascii: "/") || bytes[scan + 1] == UInt8(ascii: "*") {
                scan = endOfComment(bytes, from: scan)
                if index < scan { return false }
                continue
            }
            scan += 1
        }
        return index < bytes.count
    }

    /// The byte ranges of each argument's *value*, in order, for the call whose
    /// `(` is at `openParen`. A label (`center:`) is not part of the value.
    static func arguments(in bytes: [UInt8], openParen: Int,
                          keepingLabels: Bool = false) throws -> [Range<Int>] {
        func narrowed(_ range: Range<Int>) -> Range<Int> {
            keepingLabels ? trim(bytes, range) : value(in: bytes, range)
        }
        var ranges: [Range<Int>] = []
        var depth = 0
        var start = openParen + 1
        var index = openParen
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\""):
                index = endOfString(bytes, from: index)
                continue
            case UInt8(ascii: "/") where index + 1 < bytes.count:
                if bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                    index = endOfComment(bytes, from: index)
                    continue
                }
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 {
                    if start < index { ranges.append(narrowed(start ..< index)) }
                    return ranges
                }
            case UInt8(ascii: ",") where depth == 1:
                ranges.append(narrowed(start ..< index))
                start = index + 1
            default:
                break
            }
            index += 1
        }
        throw Failure.callNotFound
    }

    /// One argument's range narrowed to its value: no surrounding whitespace,
    /// and no `label:` in front of it.
    static func value(in bytes: [UInt8], _ range: Range<Int>) -> Range<Int> {
        var trimmed = trim(bytes, range)
        // A label is a name followed by a colon, before anything else. A
        // ternary's colon is never first, so it cannot be mistaken for one.
        var scan = trimmed.lowerBound
        while scan < trimmed.upperBound, isNameByte(bytes[scan]) { scan += 1 }
        if scan > trimmed.lowerBound {
            var colon = scan
            while colon < trimmed.upperBound, isSpace(bytes[colon]) { colon += 1 }
            if colon < trimmed.upperBound, bytes[colon] == UInt8(ascii: ":") {
                trimmed = trim(bytes, (colon + 1) ..< trimmed.upperBound)
            }
        }
        return trimmed
    }

    private static func trim(_ bytes: [UInt8], _ range: Range<Int>) -> Range<Int> {
        var lower = range.lowerBound, upper = range.upperBound
        while lower < upper, isSpace(bytes[lower]) { lower += 1 }
        while upper > lower, isSpace(bytes[upper - 1]) { upper -= 1 }
        return lower ..< upper
    }

    static func isSpace(_ b: UInt8) -> Bool {
        b == UInt8(ascii: " ") || b == UInt8(ascii: "\n") || b == UInt8(ascii: "\t")
            || b == UInt8(ascii: "\r")
    }

    static func isDigit(_ b: UInt8) -> Bool {
        b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
    }

    static func isNameByte(_ b: UInt8) -> Bool {
        isDigit(b) || (b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= UInt8(ascii: "z")
            || b == UInt8(ascii: "_") || b >= 0x80
    }

    /// The index just past a string literal starting at `index` (a `"`), so a
    /// comma or a bracket inside a string is never read as code.
    ///
    /// Every form Swift writes one in: a plain literal, a multi-line one
    /// between its three quotes, and a raw one, which carries pounds before
    /// its quote and ends only at a quote followed by as many (so the quotes
    /// inside `#"a "b" c"#` are text). An interpolation is stepped over as the
    /// code it is, with the strings inside it read the same way, so a quote
    /// in `"\(names["k"])"` does not end the literal.
    static func endOfString(_ bytes: [UInt8], from index: Int) -> Int {
        stringEnd(bytes, from: index, nesting: 0).end
    }

    /// How deep a string inside an interpolation inside a string is followed.
    /// The depth is the file's to choose, so it is bounded: past it an
    /// interpolation is read as the plain text of its string.
    private static let maxStringNesting = 16

    /// Where the string literal that starts at `index` ends, and whether it
    /// was closed: by its own quotes and pounds, rather than by the end of
    /// its line or of the file. A literal that only happens to end on a quote
    /// (an escaped one) or on a pound is still open, which is why the answer
    /// is carried out of the scan and never read back off the last byte.
    static func stringEnd(_ bytes: [UInt8], from index: Int, nesting: Int = 0) -> (end: Int, closed: Bool) {
        let quote = UInt8(ascii: "\""), pound = UInt8(ascii: "#")
        var pounds = 0
        while index - pounds - 1 >= 0, bytes[index - pounds - 1] == pound { pounds += 1 }
        let tall = index + 2 < bytes.count && bytes[index + 1] == quote && bytes[index + 2] == quote
        /// Whether the literal's own count of pounds stands at `at`.
        func poundsStand(at: Int) -> Bool {
            guard at + pounds <= bytes.count else { return false }
            for offset in 0 ..< pounds where bytes[at + offset] != pound { return false }
            return true
        }
        var scan = index + (tall ? 3 : 1)
        while scan < bytes.count {
            let byte = bytes[scan]
            if byte == UInt8(ascii: "\\"), poundsStand(at: scan + 1) {
                // An escape is the backslash, the literal's pounds, and one
                // more byte, unless that byte opens an interpolation.
                let after = scan + 1 + pounds
                if after < bytes.count, bytes[after] == UInt8(ascii: "("), nesting < maxStringNesting {
                    let inner = interpolationEnd(bytes, from: after, nesting: nesting + 1, tall: tall)
                    // An interpolation never closed leaves the literal open,
                    // at the end of its line or of the file.
                    guard inner.closed else { return (inner.end, false) }
                    scan = inner.end
                } else {
                    scan = after + 1
                }
                continue
            }
            if byte == quote {
                if tall {
                    if scan + 2 < bytes.count, bytes[scan + 1] == quote, bytes[scan + 2] == quote,
                       poundsStand(at: scan + 3) {
                        return (scan + 3 + pounds, true)
                    }
                } else if poundsStand(at: scan + 1) {
                    return (scan + 1 + pounds, true)
                }
            }
            if byte == UInt8(ascii: "\n"), !tall { return (scan, false) }   // unterminated
            scan += 1
        }
        return (bytes.count, false)
    }

    /// Where the interpolation whose `(` is at `open` ends, and whether it
    /// closed. It is code, so a comment in it is stepped over like any other
    /// (a bracket in a comment opens nothing), and in a single-line literal it
    /// cannot cross the end of the line.
    private static func interpolationEnd(_ bytes: [UInt8], from open: Int, nesting: Int,
                                         tall: Bool) -> (end: Int, closed: Bool) {
        var scan = open, level = 0
        while scan < bytes.count {
            let byte = bytes[scan]
            if byte == UInt8(ascii: "\"") {
                let inner = stringEnd(bytes, from: scan, nesting: nesting)
                // In a single-line literal a string left open ends the line
                // and with it the interpolation; in a tall one it ends where
                // it ends, and the walk goes on.
                if !inner.closed, !tall || inner.end >= bytes.count { return (inner.end, false) }
                scan = max(inner.end, scan + 1)
                continue
            }
            if byte == UInt8(ascii: "/"), scan + 1 < bytes.count,
               bytes[scan + 1] == UInt8(ascii: "/") || bytes[scan + 1] == UInt8(ascii: "*") {
                let note = commentEnd(bytes, from: scan)
                guard note.closed else { return (note.end, false) }
                scan = note.end
                continue
            }
            if byte == UInt8(ascii: "\n"), !tall { return (scan, false) }
            if byte == UInt8(ascii: "(") {
                level += 1
            } else if byte == UInt8(ascii: ")") {
                level -= 1
                if level == 0 { return (scan + 1, true) }
            }
            scan += 1
        }
        return (bytes.count, false)
    }

    /// The place of the first string, comment, or bracket the text opens and
    /// never closes, or of a closing bracket nothing opened, and `nil` for a
    /// text where everything opened is closed.
    ///
    /// Every scan here finds the end of a thing by walking to what closes it.
    /// In a text with something left open (a buffer mid-edit, a file saved
    /// half typed) that walk runs on to the end of the file, and a
    /// replacement made over it would take everything after it away. A file
    /// that compiles has nothing left open, so this is what a rewrite asks
    /// before it trusts any range it found.
    static func firstUnclosed(_ bytes: [UInt8]) -> Int? {
        var open: [(byte: UInt8, at: Int)] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                let literal = stringEnd(bytes, from: index)
                guard literal.closed else { return index }
                index = literal.end
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < bytes.count,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                let note = commentEnd(bytes, from: index)
                guard note.closed else { return index }
                index = note.end
                continue
            }
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                open.append((byte, index))
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                let opener: UInt8 = byte == UInt8(ascii: ")") ? UInt8(ascii: "(")
                    : byte == UInt8(ascii: "]") ? UInt8(ascii: "[") : UInt8(ascii: "{")
                // A closer that does not match is closing something further
                // out, so what is left open is the bracket nearest in; one
                // with nothing open at all is itself the stray.
                guard let last = open.last else { return index }
                guard last.byte == opener else { return last.at }
                open.removeLast()
            default:
                break
            }
            index += 1
        }
        return open.last?.at
    }

    /// The index just past the number literal that starts at `index` (a
    /// digit), reading no further than `limit`: its digits and grouping, a
    /// fraction, and an exponent with its sign, in decimal or behind a `0x`,
    /// `0b`, or `0o`. The sign of `1e-3` is part of the number, which is what
    /// keeps it from reading as a subtraction.
    static func endOfNumber(_ bytes: [UInt8], from index: Int, limit: Int) -> Int {
        func isHex(_ b: UInt8) -> Bool {
            isDigit(b) || (b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= UInt8(ascii: "f")
        }
        var scan = index
        /// An exponent standing at `scan` behind `mark` (`e` or `p`), taken
        /// only when a digit follows its optional sign.
        func exponent(_ mark: Character) {
            guard scan < limit, (bytes[scan] | 0x20) == mark.asciiValue else { return }
            var digits = scan + 1
            if digits < limit, bytes[digits] == UInt8(ascii: "-") || bytes[digits] == UInt8(ascii: "+") {
                digits += 1
            }
            guard digits < limit, isDigit(bytes[digits]) else { return }
            scan = digits
            while scan < limit, isDigit(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
        }
        if bytes[scan] == UInt8(ascii: "0"), scan + 1 < limit {
            let radix = bytes[scan + 1] | 0x20
            if radix == UInt8(ascii: "x") {
                scan += 2
                while scan < limit, isHex(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
                if scan + 1 < limit, bytes[scan] == UInt8(ascii: "."), isHex(bytes[scan + 1]) {
                    scan += 1
                    while scan < limit, isHex(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
                }
                exponent("p")
                return scan
            }
            if radix == UInt8(ascii: "b") || radix == UInt8(ascii: "o") {
                scan += 2
                while scan < limit, isDigit(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
                return scan
            }
        }
        while scan < limit, isDigit(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
        if scan + 1 < limit, bytes[scan] == UInt8(ascii: "."), isDigit(bytes[scan + 1]) {
            scan += 1
            while scan < limit, isDigit(bytes[scan]) || bytes[scan] == UInt8(ascii: "_") { scan += 1 }
        }
        exponent("e")
        return scan
    }

    /// The index just past a comment starting at `index`. Block comments nest
    /// in Swift, so the depth is counted rather than the first `*/` taken.
    static func endOfComment(_ bytes: [UInt8], from index: Int) -> Int {
        commentEnd(bytes, from: index).end
    }

    /// Where the comment that starts at `index` ends, and whether it closed.
    /// A note to the end of its line always does; a note between slashes and
    /// stars does when every note opened inside it has closed and so has it.
    static func commentEnd(_ bytes: [UInt8], from index: Int) -> (end: Int, closed: Bool) {
        if bytes[index + 1] == UInt8(ascii: "/") {
            var scan = index + 2
            while scan < bytes.count, bytes[scan] != UInt8(ascii: "\n") { scan += 1 }
            return (scan, true)
        }
        var scan = index + 2, depth = 1
        while scan + 1 < bytes.count {
            if bytes[scan] == UInt8(ascii: "/"), bytes[scan + 1] == UInt8(ascii: "*") {
                depth += 1; scan += 2; continue
            }
            if bytes[scan] == UInt8(ascii: "*"), bytes[scan + 1] == UInt8(ascii: "/") {
                depth -= 1; scan += 2
                if depth == 0 { return (scan, true) }
                continue
            }
            scan += 1
        }
        return (bytes.count, false)
    }

    // MARK: Reading and writing one number

    /// A number written in the source: its value, and how the author wrote it.
    struct Literal: Equatable {
        let value: Double
        /// Digits after the point, or `nil` when it was written whole.
        let fractionDigits: Int?
        /// The number as the author typed it.
        let text: String
    }

    private static func literal(_ bytes: [UInt8], _ range: Range<Int>) -> Literal? {
        guard !range.isEmpty else { return nil }
        var scan = range.lowerBound
        if bytes[scan] == UInt8(ascii: "-") || bytes[scan] == UInt8(ascii: "+") { scan += 1 }
        var sawDigit = false, fraction: Int? = nil
        var counting = false, digitsAfterPoint = 0
        while scan < range.upperBound {
            let b = bytes[scan]
            if isDigit(b) {
                sawDigit = true
                if counting { digitsAfterPoint += 1 }
            } else if b == UInt8(ascii: ".") {
                guard !counting else { return nil }          // a second point
                counting = true
            } else if b == UInt8(ascii: "_") {
                // A grouped literal (`1_000`) reads fine; it loses its
                // grouping only when the number itself changes. An underscore
                // before any digit is the start of a name (`_40`), not of a
                // number.
                guard sawDigit else { return nil }
            } else {
                return nil                                   // an exponent, a name, an operator
            }
            scan += 1
        }
        guard sawDigit else { return nil }
        if counting { fraction = digitsAfterPoint }
        let text = String(decoding: bytes[range], as: UTF8.self).replacingOccurrences(of: "_", with: "")
        // A canvas is measured in points; a number past this is not a place
        // on one, and is left for the refusal to name rather than rewritten.
        guard let value = Double(text), abs(value) < 1e15 else { return nil }
        return Literal(value: value, fractionDigits: fraction,
                       text: String(decoding: bytes[range], as: UTF8.self))
    }

    /// `value`, written the way the author wrote the number it replaces: whole
    /// if theirs was whole, otherwise to the same number of decimals.
    private static func written(_ value: Double, like literal: Literal) -> String {
        let digits = literal.fractionDigits ?? 0
        // A canvas is measured in points, so a coordinate never reaches the
        // range where an Int conversion would trap; take the safe road anyway.
        guard value.isFinite, abs(value) < 1e15 else { return "0" }
        let text = String(format: "%.\(digits)f", value)
        // A turn leaves a coordinate a hair under zero (the sine of a half turn
        // is not quite nothing), and rounding that writes `-0`. Nobody types
        // that, so neither does this.
        if text.hasPrefix("-"), text.dropFirst().allSatisfy({ $0 == "0" || $0 == "." }) {
            return String(text.dropFirst())
        }
        return text
    }

    /// `value` standing where `literal` stood: the author's own text when the
    /// number it writes is the number already there (a drag too small to move
    /// a whole number, a `1_000` that stays a thousand), and the new number
    /// in the author's form otherwise.
    private static func rewritten(_ literal: Literal, to value: Double) -> String {
        let text = written(value, like: literal)
        return Double(text) == literal.value ? literal.text : text
    }

    /// The same rule, for a host that wants to show a number before writing it.
    package static func written(_ value: Double, fractionDigits: Int?) -> String {
        written(value, like: Literal(value: value, fractionDigits: fractionDigits, text: ""))
    }
}
