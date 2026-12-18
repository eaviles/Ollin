// Putting the parameters you adjusted back where they were declared.
//
// A tuned value lives in the running process, and quitting drops it, so a good
// set is typed back into the sketch by hand. This writes it instead: for each
// parameter the user moved, find its `@Param` declaration and replace the value
// standing after the `=`.
//
// It is the scanner `SourceEdit` uses, pointed at a property's default rather
// than a call's arguments. Every edit replaces text that is already there, so
// the attribute, the range, the label, the spacing, and a trailing comment all
// survive, and the file stays the file its author wrote. The destination is the
// source, never a preset file beside it: the sketch is the artifact.
//
// One promise sits over every rule below: a file that compiled before a save
// compiles after it, and holds the value the sketch held. So a value is
// written only where the scanner can see the whole of what stands there and
// knows the new text means the same kind of thing, and anything else is
// refused in a sentence that names it. A `Double` whose default is written
// whole may be a `Double` only by the range beside it, so a fractional value
// keeps its point (`86.0`, never `86`); a `ClosedRange` writes both ends with a
// point for the same reason, and with room around its dots when the upper end
// is negative, since Swift reads `...-` as one operator.
//
// Offsets are UTF-8 bytes, which is what Swift reports, so an accented comment
// above a declaration cannot move the edit.

import Foundation
import Ollin

/// Writing tuned `@Param` values into the declarations they came from.
package enum ParamWrite {

    /// Why one parameter's value could not be written down.
    package enum Reason: Error, Equatable {
        /// No `@Param` property of that name stands in this file. The parameter is
        /// declared somewhere else, in a base class or another file.
        case notDeclared
        /// Two `@Param` properties in this file carry the name, or two
        /// parameters of the sketch do, so there is no way to tell which one
        /// the value belongs to.
        case ambiguous
        /// The declaration carries no plain value to replace.
        case noDefault
        /// The default is worked out rather than written down, so there is no
        /// literal to change. `text` is what stands there (`width / 3`).
        case computed(String)
        /// The value has no name in code, so it cannot be written as one: a
        /// choice off its menu, or one whose name is not an identifier.
        case unnamed(String)
        /// The default is a call around more than one plain value, so the tuned
        /// value has no one place to go inside it. `text` is what stands there
        /// (`Tempo(120, beatsPerBar: 3)`).
        case wrapped(String)
        /// An `@Param` on this line of the file is written in a way the scanner
        /// cannot read, so it cannot tell which declaration is which, and
        /// nothing in the file is written.
        case unreadable(line: Int)
        /// What stands there is another kind of value than the one the sketch
        /// holds (a switch where the sketch holds a number): the text has
        /// changed since the sketch was built.
        case otherKind(String)
        /// The default is a value of a type of the author's own, and the
        /// payload can only be written as the framework's type, which would
        /// change what the property is.
        case ownType(String)
        /// The default is a call around one literal that does not hold what it
        /// is given (`Percent(50)` holding a half), so the value has no known
        /// spelling inside it.
        case converted(String)
        /// The value is not a number at all.
        case notFinite
        /// The text opens a string, a comment, or a bracket on this line and
        /// never closes it, so there is no telling where anything in it ends,
        /// and nothing in the file is written.
        case unfinished(line: Int)
        /// The declaration is not the one the sketch was built from: its type,
        /// its range, or its wording has changed in the text since, so what the
        /// sketch holds may not be what the new line means.
        case changed
    }

    /// One parameter that could not be written, and why.
    package struct Refusal: Equatable {
        package let name: String
        package let reason: Reason
    }

    /// One stretch of the text a pass replaced: where it stood, in UTF-8
    /// bytes of the text handed in, and how many bytes stand there now.
    package struct Replaced: Equatable, Sendable {
        package let range: Range<Int>
        package let length: Int

        package init(range: Range<Int>, length: Int) {
            self.range = range; self.length = length
        }
    }

    /// What one pass over the file did: the new text, the parameters written into
    /// it, and the ones refused with their reason.
    package struct Result {
        package let text: String
        package let written: [String]
        package let refused: [Refusal]
        /// Every stretch replaced, in the order it stands in the text. It is
        /// what lets a host carry a place in the old text over to the new one
        /// (`SourceShift`).
        package let edits: [Replaced]

        package init(text: String, written: [String], refused: [Refusal], edits: [Replaced] = []) {
            self.text = text; self.written = written; self.refused = refused; self.edits = edits
        }
    }

    /// One parameter to write: its name, what it holds, and what the sketch
    /// knows about it that the text does not say.
    package struct Value: Equatable, Sendable {
        package let name: String
        package let stored: ParamStored
        /// The payload the declaration gave, when the sketch can say. A call
        /// around a literal is trusted only when the literal is that payload.
        package let declared: ParamStored?
        /// How a named choice is written in code, when the sketch can say.
        package let member: ParamChoiceMember?
        /// The property's own type as Swift names it (`Double`, `Color`,
        /// `Tint`), when the sketch can say. It is what tells a type of the
        /// author's own from the framework's, where the text alone may not.
        package let typeName: String?

        package init(name: String, stored: ParamStored, declared: ParamStored? = nil,
                     member: ParamChoiceMember? = nil, typeName: String? = nil) {
            self.name = name; self.stored = stored; self.declared = declared
            self.member = member; self.typeName = typeName
        }

        /// A running parameter, with everything it can say about itself.
        @MainActor
        package init(_ handle: ParamHandle) {
            let spelling = handle.param as? any ParamSourceSpelling
            // Where the parameter is set to, never where a glide has got to.
            self.init(name: handle.name, stored: spelling?.targetStored ?? handle.param.stored,
                      declared: spelling?.declaredStored, member: spelling?.choiceMember,
                      typeName: spelling?.valueTypeName)
        }
    }

    /// Every `@Param` declaration in `text` by name, each as the bytes it is
    /// written in, from the `@` of its attribute to the end of its value. A
    /// name declared twice has two. `nil` for a text with a string, a comment,
    /// or a bracket left open, where no declaration's end can be trusted.
    package static func declarations(in text: String) -> [String: [[UInt8]]]? {
        spans(in: text).map { found in found.bytes }
    }

    /// The same declarations with where each one stands, in UTF-8 bytes.
    package static func spans(in text: String) -> (bytes: [String: [[UInt8]]], ranges: [String: [Range<Int>]])? {
        let bytes = Array(text.utf8)
        guard SourceEdit.firstUnclosed(bytes) == nil else { return nil }
        var written: [String: [[UInt8]]] = [:]
        var ranges: [String: [Range<Int>]] = [:]
        for declaration in paramDeclarations(in: bytes).found {
            written[declaration.name, default: []].append(Array(bytes[declaration.span]))
            ranges[declaration.name, default: []].append(declaration.span)
        }
        return (written, ranges)
    }

    /// `source` with each named parameter's declared default replaced by `stored`.
    ///
    /// A parameter that cannot be written leaves the text alone and comes back in
    /// `refused`, so a set that is half writable still lands, and nothing is
    /// dropped in silence.
    package static func writing(_ source: String,
                                values: [(name: String, stored: ParamStored)]) -> Result {
        writing(source, values: values.map { Value(name: $0.name, stored: $0.stored) })
    }

    /// `built` is the text the running sketch was compiled from, when the host
    /// has it. A value is then written only into a declaration that reads
    /// there as it reads here, byte for byte: one retyped, given another
    /// range, or reworded since holds something the sketch's value may not
    /// mean, and no reading of the new text can say whether it does.
    package static func writing(_ source: String, values: [Value], built: String? = nil) -> Result {
        var bytes = Array(source.utf8)
        // Every replacement is worked out against the original text, then
        // applied back to front, so an earlier edit cannot shift a later range.
        var edits: [(name: String, range: Range<Int>, text: [UInt8])] = []
        var written: [String] = []
        var refused: [Refusal] = []
        // A string, a comment, or a bracket left open (a buffer mid-edit)
        // leaves no telling where anything after it ends: a range found past
        // it could run to the end of the file, and writing over it would take
        // the rest of the sketch away. A file that compiles has none.
        if let open = SourceEdit.firstUnclosed(bytes) {
            let reason = Reason.unfinished(line: line(of: open, in: bytes))
            var named: Set<String> = []
            for value in values where named.insert(value.name).inserted {
                refused.append(Refusal(name: value.name, reason: reason))
            }
            return Result(text: source, written: [], refused: refused)
        }
        let scan = paramDeclarations(in: bytes)
        // Every declaration as the sketch was built from it, by name.
        var builtFrom: [String: [[UInt8]]]?
        if let built {
            let before = Array(built.utf8)
            var known: [String: [[UInt8]]] = [:]
            if SourceEdit.firstUnclosed(before) == nil {
                for declaration in paramDeclarations(in: before).found {
                    known[declaration.name, default: []].append(Array(before[declaration.span]))
                }
            }
            builtFrom = known
        }
        var asked: [String: Int] = [:]
        for value in values { asked[value.name, default: 0] += 1 }
        var saidTwice: Set<String> = []
        for value in values {
            // Two parameters of one name (a parent's and a child's private
            // `same`) have no one value, and must never become two edits of
            // one place.
            guard asked[value.name] == 1 else {
                if saidTwice.insert(value.name).inserted {
                    refused.append(Refusal(name: value.name, reason: .ambiguous))
                }
                continue
            }
            // An `@Param` the scanner could not read may be the very one this
            // value belongs to, and then any other of its name is the wrong
            // place. Nothing is written while one stands unread.
            if let unread = scan.unread.first {
                refused.append(Refusal(name: value.name,
                                       reason: .unreadable(line: line(of: unread, in: bytes))))
                continue
            }
            let sites = scan.found.filter { $0.name == value.name }
            guard let site = sites.first else {
                refused.append(Refusal(name: value.name, reason: .notDeclared))
                continue
            }
            guard sites.count == 1 else {
                refused.append(Refusal(name: value.name, reason: .ambiguous))
                continue
            }
            if let builtFrom {
                guard let before = builtFrom[value.name], before.count == 1,
                      before[0] == Array(bytes[site.span]) else {
                    refused.append(Refusal(name: value.name, reason: .changed))
                    continue
                }
            }
            guard let whole = site.defaultValue else {
                refused.append(Refusal(name: value.name, reason: .noDefault))
                continue
            }
            // Brackets around a value are spacing: what stands inside them is
            // what is read and replaced, and they stay where they were.
            let range = peeled(bytes, whole)
            guard isWrittenDown(bytes, range) else {
                refused.append(Refusal(name: value.name, reason: .computed(said(bytes, range))))
                continue
            }
            switch replacement(for: value, in: bytes, range, annotation: site.annotation,
                               isAsBuilt: builtFrom != nil) {
            case .success(let parts):
                edits += parts.map { (value.name, $0.0, Array($0.1.utf8)) }
                written.append(value.name)
            case .failure(let reason):
                refused.append(Refusal(name: value.name, reason: reason))
            }
        }
        // No two edits may touch. Each default is its own stretch of the file
        // by construction; were two ever to meet, the later name is refused
        // rather than written over the earlier.
        var kept: [(name: String, range: Range<Int>, text: [UInt8])] = []
        var crowded: Set<String> = []
        for edit in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if let last = kept.last, edit.range.lowerBound < last.range.upperBound, edit.name != last.name {
                crowded.insert(edit.name)
            } else {
                kept.append(edit)
            }
        }
        if !crowded.isEmpty {
            kept.removeAll { crowded.contains($0.name) }
            written.removeAll { crowded.contains($0) }
            refused += crowded.sorted().map { Refusal(name: $0, reason: .ambiguous) }
        }
        for edit in kept.reversed() {
            bytes.replaceSubrange(edit.range, with: edit.text)
        }
        return Result(text: String(decoding: bytes, as: UTF8.self),
                      written: written, refused: refused,
                      edits: kept.map { Replaced(range: $0.range, length: $0.text.count) })
    }

    // MARK: What to say about it

    /// Why one parameter stayed where it was, in one sentence. Each one names the
    /// thing standing where a value would have to go, because that is the only
    /// way to see what to do about it.
    package static func sentence(for refusal: Refusal, in file: String) -> String {
        switch refusal.reason {
        case .notDeclared:
            return "\(file) does not declare \(refusal.name)."
        case .ambiguous:
            return "Two parameters are named \(refusal.name) in \(file), so this cannot tell them apart."
        case .noDefault:
            return "\(refusal.name) has no value written after its name, so there is nothing to replace."
        case .computed(let text):
            return "\(refusal.name) is set to \(text), so there is no value to replace."
        case .unnamed(let text):
            return "\(refusal.name) is set to \(text), which has no name to write down."
        case .wrapped(let text):
            return "\(refusal.name) is set to \(text), and the value has no one place to go inside it."
        case .unreadable(let line):
            return "\(file):\(line) has an @Param this could not read, so nothing was written. "
                + "Write it as @Param(…) var name = value."
        case .otherKind(let text):
            return "\(refusal.name) is set to \(text) in \(file), which is not the kind of value "
                + "the sketch holds for it. The text has changed since the sketch was built."
        case .ownType(let text):
            return "\(refusal.name) is set to \(text), a type of your own, and the value has no way "
                + "to be written as one."
        case .converted(let text):
            return "\(refusal.name) is set to \(text), and there is no telling from it what that call "
                + "does to the value it is given, so nothing is written inside it."
        case .notFinite:
            return "\(refusal.name) holds a value that is not a number, so there is nothing to write."
        case .unfinished(let line):
            return "\(file):\(line) has a string, a comment, or a bracket with no match, "
                + "so there is no telling where anything ends and nothing was written."
        case .changed:
            return "\(refusal.name) is declared another way in \(file) than when the sketch was built, "
                + "so the value the sketch holds may not be what the new line means. "
                + "Save again once the sketch has been rebuilt from it."
        }
    }

    /// What a host shows after a save: what landed on the first line, then one
    /// line for every parameter that did not, each with its reason.
    package static func summary(of result: Result, in file: String) -> String {
        var lines: [String]
        switch result.written.count {
        case 0: lines = ["Nothing was written into \(file)."]
        case 1: lines = ["Saved 1 value into \(file)."]
        default: lines = ["Saved \(result.written.count) values into \(file)."]
        }
        for refusal in result.refused {
            let sentence = Self.sentence(for: refusal, in: file)
            if !lines.contains(sentence) { lines.append(sentence) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Finding a declaration

    /// One `@Param` property found in the file: its name, the byte range of
    /// the value written after its `=`, and the type written after its colon
    /// when one is.
    private struct Declaration {
        let name: String
        let defaultValue: Range<Int>?
        let annotation: String?
        /// The whole of it, from the `@` of its attribute to the end of its
        /// value, or of its name when it has none.
        let span: Range<Int>
    }

    /// The words a property may carry between its attributes and `var`.
    /// `@Param` itself rules out the ones that could not carry a value (`let`,
    /// `func`).
    private static let modifiers: Set<String> = ["private", "fileprivate", "internal", "package",
                                                 "public", "open", "final", "static", "class",
                                                 "lazy", "weak", "unowned", "nonisolated"]

    /// Every `@Param` property the file declares, in the order they stand, and
    /// the place of every `@Param` attribute that could not be read through to
    /// a `var` and a name.
    ///
    /// The walk runs forward from each `@Param` attribute rather than back from
    /// each `var`, because forward is where the scanner can skip a string or a
    /// comment safely. Between the attribute and the name there may be its own
    /// parentheses (`@Param(0...200, group: "Shape")`), further attributes
    /// (`@Saved`, `@available(…)`), and any number of modifiers, some with
    /// brackets of their own (`private(set)`), so all are stepped over. What is
    /// left unread is reported rather than passed by: a declaration this missed
    /// is a declaration another of its name could be taken for.
    private static func paramDeclarations(in bytes: [UInt8]) -> (found: [Declaration], unread: [Int]) {
        var found: [Declaration] = []
        var unread: [Int] = []
        for token in nameTokens(in: bytes) {
            guard text(bytes, token) == "Param", isAttribute(bytes, token) else { continue }
            var index = skip(bytes, from: token.upperBound)
            if index < bytes.count, bytes[index] == UInt8(ascii: "<") {
                // The wrapper's type spelled out, `@Param<Double>`.
                var level = 0
                while index < bytes.count {
                    if bytes[index] == UInt8(ascii: "<") { level += 1 }
                    if bytes[index] == UInt8(ascii: ">") { level -= 1 }
                    index += 1
                    if level == 0 { break }
                }
                index = skip(bytes, from: index)
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "(") {
                index = skip(bytes, from: endOfGroup(bytes, from: index))
            }
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "@") {
                    var end = index + 1
                    while end < bytes.count,
                          SourceEdit.isNameByte(bytes[end]) || bytes[end] == UInt8(ascii: ".") { end += 1 }
                    guard end > index + 1 else { break }
                    index = skip(bytes, from: end)
                } else if let word = nameToken(bytes, at: index), modifiers.contains(text(bytes, word)) {
                    index = skip(bytes, from: word.upperBound)
                } else {
                    break
                }
                if index < bytes.count, bytes[index] == UInt8(ascii: "(") {
                    index = skip(bytes, from: endOfGroup(bytes, from: index))
                }
            }
            guard let word = nameToken(bytes, at: index), text(bytes, word) == "var" else {
                unread.append(token.lowerBound)
                continue
            }
            index = skip(bytes, from: word.upperBound)
            let name: String
            let nameEnd: Int
            if index < bytes.count, bytes[index] == UInt8(ascii: "`") {
                // A name that is also a keyword stands between backticks.
                var end = index + 1
                while end < bytes.count, SourceEdit.isNameByte(bytes[end]) { end += 1 }
                guard end > index + 1, end < bytes.count, bytes[end] == UInt8(ascii: "`") else {
                    unread.append(token.lowerBound)
                    continue
                }
                name = text(bytes, (index + 1) ..< end)
                nameEnd = end + 1
            } else if let token = nameToken(bytes, at: index) {
                name = text(bytes, token)
                nameEnd = token.upperBound
            } else {
                unread.append(token.lowerBound)
                continue
            }
            let value = defaultValue(bytes, after: nameEnd)
            var start = token.lowerBound
            while start > 0, bytes[start - 1] != UInt8(ascii: "@") { start -= 1 }
            found.append(Declaration(name: name, defaultValue: value.range, annotation: value.annotation,
                                     span: max(start - 1, 0) ..< (value.range?.upperBound ?? nameEnd)))
        }
        return (found, unread)
    }

    /// Whether the `Param` at `token` is an attribute: `@Param`, or the same
    /// reached through its module, `@Ollin.Param`.
    private static func isAttribute(_ bytes: [UInt8], _ token: Range<Int>) -> Bool {
        var back = token.lowerBound - 1
        while back >= 0, SourceEdit.isSpace(bytes[back]) { back -= 1 }
        guard back >= 0 else { return false }
        if bytes[back] == UInt8(ascii: "@") { return true }
        guard bytes[back] == UInt8(ascii: ".") else { return false }
        back -= 1
        let end = back
        while back >= 0, SourceEdit.isNameByte(bytes[back]) { back -= 1 }
        return back < end && back >= 0 && bytes[back] == UInt8(ascii: "@")
    }

    /// The byte range of the value written after the declaration's `=`, or
    /// `nil` when the declaration carries none, and the type written between
    /// its colon and that `=`.
    ///
    /// The search for the `=` stops at the end of the line and at a `;` on
    /// purpose: a property with no default would otherwise reach forward and
    /// take the next statement's value as its own.
    private static func defaultValue(_ bytes: [UInt8],
                                     after nameEnd: Int) -> (range: Range<Int>?, annotation: String?) {
        var index = nameEnd
        var depth = 0
        var colon: Int?
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") { index = SourceEdit.endOfString(bytes, from: index); continue }
            if byte == UInt8(ascii: "/"), index + 1 < bytes.count,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = SourceEdit.endOfComment(bytes, from: index)
                continue
            }
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"):
                if depth == 0 { return (nil, nil) }           // a bracket this never opened
                depth -= 1
            case UInt8(ascii: "{") where depth == 0:
                return (nil, nil)                             // a computed property
            case UInt8(ascii: "}") where depth == 0:
                return (nil, nil)                             // the end of the type it stands in
            case UInt8(ascii: "\n") where depth == 0:
                return (nil, nil)                             // no default on this line
            case UInt8(ascii: ";") where depth == 0:
                return (nil, nil)                             // the next statement's is not its own
            case UInt8(ascii: ":") where depth == 0 && colon == nil:
                colon = index
            case UInt8(ascii: "="):
                // `==` and the operators ending in `=` are not an assignment.
                let next = index + 1 < bytes.count ? bytes[index + 1] : 0
                let previous = bytes[index - 1]
                if depth == 0, next != UInt8(ascii: "="), previous != UInt8(ascii: "="),
                   previous != UInt8(ascii: "!"), previous != UInt8(ascii: "<"),
                   previous != UInt8(ascii: ">") {
                    let annotation = colon.map { said(bytes, ($0 + 1) ..< index) }
                    return (expression(bytes, from: index + 1), annotation)
                }
            default:
                break
            }
            index += 1
        }
        return (nil, nil)
    }

    /// The range of the value that starts after an `=`: the whole of it, and
    /// nothing after it.
    ///
    /// A value may begin on the line after its `=`. It ends at the end of a
    /// line, a `;`, or a comment, unless it goes on past them, as a chain of
    /// members does (`Color.red⏎.withAlpha(0.5)`) and arithmetic may
    /// (`20.0 /* diameter */ / 2`): the part before the break is not the value,
    /// and replacing it alone would leave the rest to apply to the new one.
    /// Anything still open (a call, an array) is carried across the line breaks
    /// inside it. Observers after a value (`= 3 { didSet { … } }`) are not
    /// part of it.
    private static func expression(_ bytes: [UInt8], from start: Int) -> Range<Int>? {
        let begin = skip(bytes, from: start)
        guard begin < bytes.count, bytes[begin] != UInt8(ascii: "@"),
              bytes[begin] != UInt8(ascii: "}"), bytes[begin] != UInt8(ascii: ";") else { return nil }
        var index = begin
        var end = begin                 // one past the last byte that is part of the value
        var depth = 0
        scan: while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index = SourceEdit.endOfString(bytes, from: index)
                end = index
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < bytes.count,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                let past = SourceEdit.endOfComment(bytes, from: index)
                // A note to the end of the line ends the value, unless the
                // value goes on below it. A note between slashes and stars
                // ends nothing: whatever follows it on the line is still the
                // value, and the line's own end decides.
                let toEndOfLine = bytes[index + 1] == UInt8(ascii: "/")
                if depth == 0, toEndOfLine, !goesOn(bytes, after: past) { break scan }
                index = past
                continue
            }
            switch byte {
            case UInt8(ascii: "{") where depth == 0 && index > begin && opensObservers(bytes, at: index):
                break scan
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                if depth == 0 { break scan }                  // a bracket this never opened
                depth -= 1
            case UInt8(ascii: "\n"):
                // The line's end ends the value, unless the value is carried
                // over it: by what the next line opens with, or by an operator
                // this one closes on (the dots of a range among them).
                let trails = end > begin && (continuing.contains(bytes[end - 1]) || bytes[end - 1] == UInt8(ascii: "."))
                if depth == 0, !trails, !goesOn(bytes, after: index + 1) { break scan }
            case UInt8(ascii: ";"):
                if depth == 0 { break scan }
            default:
                break
            }
            if !SourceEdit.isSpace(byte) { end = index + 1 }
            index += 1
        }
        return begin < end ? begin ..< end : nil
    }

    /// The bytes that carry a value on past a line break or a comment when
    /// they stand first on what follows.
    private static let continuing: Set<UInt8> = Set("+-*/%&|^<>?".utf8)

    /// Whether the value standing before `index` goes on in what follows it:
    /// the next thing that is neither whitespace nor a comment is a member
    /// reached by a leading dot, or an operator.
    private static func goesOn(_ bytes: [UInt8], after index: Int) -> Bool {
        let next = skip(bytes, from: index)
        guard next < bytes.count else { return false }
        if bytes[next] == UInt8(ascii: ".") {
            guard next + 1 < bytes.count else { return false }
            // A member reached by a leading dot, or the dots of a range.
            return bytes[next + 1] == UInt8(ascii: ".")
                || SourceEdit.isNameByte(bytes[next + 1]) && !SourceEdit.isDigit(bytes[next + 1])
        }
        return continuing.contains(bytes[next])
    }

    /// Whether the `{` at `index` opens a property's observers rather than a
    /// closure handed to the value before it.
    private static func opensObservers(_ bytes: [UInt8], at index: Int) -> Bool {
        guard let word = nameToken(bytes, at: skip(bytes, from: index + 1)) else { return false }
        return ["didSet", "willSet"].contains(text(bytes, word))
    }

    // MARK: Is it written down, or worked out?

    /// Whether the value in `range` is written down rather than worked out.
    ///
    /// Two rules, and both are about not throwing away what the author wrote.
    /// A name belongs to a written value when it follows a dot (`.purple`),
    /// labels an argument (`red:`), or is a type reaching for one of its own
    /// (`Vector2(`, `Insets.all`); any other name is one the sketch works out
    /// as it runs. And a sum standing on its own (`600.0 / 2`, `margin * 2`) is
    /// arithmetic the author meant, not a value, even when every part of it is
    /// a number.
    private static func isWrittenDown(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        guard !carriesArithmetic(bytes, range), !interpolates(bytes, range),
              !holdsBlock(bytes, range) else { return false }
        for token in nameTokens(in: bytes, within: range) {
            let word = text(bytes, token)
            if word == "true" || word == "false" || word == "nil" { continue }
            var before = token.lowerBound - 1
            while before >= range.lowerBound, SourceEdit.isSpace(bytes[before]) { before -= 1 }
            if before >= range.lowerBound, bytes[before] == UInt8(ascii: ".") { continue }
            var after = token.upperBound
            while after < range.upperBound, SourceEdit.isSpace(bytes[after]) { after += 1 }
            let next = after < range.upperBound ? bytes[after] : 0
            if next == UInt8(ascii: ":") { continue }         // an argument label
            let isType = word.first.map { $0.isUppercase } ?? false
            if isType, next == UInt8(ascii: "(") || next == UInt8(ascii: ".") { continue }
            return false
        }
        return true
    }

    /// Whether `range` holds a block of code, `{ … }`: a value made by running
    /// one (a closure called on the spot, a call handed a closure) is worked
    /// out, whatever stands inside the block. Observers after a value are not
    /// in its range, so a brace found here is never theirs.
    private static func holdsBlock(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") { index = SourceEdit.endOfString(bytes, from: index); continue }
            if byte == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = SourceEdit.endOfComment(bytes, from: index)
                continue
            }
            if byte == UInt8(ascii: "{") { return true }
            index += 1
        }
        return false
    }

    /// Whether a string in `range` has a value worked into it, `"Frame \(n)"`:
    /// such text is worked out as the sketch runs, and the text the sketch
    /// holds now is one result of it, not what the author wrote.
    private static func interpolates(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        var index = range.lowerBound
        while index < range.upperBound {
            if bytes[index] == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = SourceEdit.endOfComment(bytes, from: index)
                continue
            }
            guard bytes[index] == UInt8(ascii: "\"") else { index += 1; continue }
            var pounds = 0
            while index - pounds - 1 >= range.lowerBound, bytes[index - pounds - 1] == UInt8(ascii: "#") { pounds += 1 }
            let end = min(SourceEdit.endOfString(bytes, from: index), range.upperBound)
            var scan = index + 1
            while scan + pounds + 1 < end {
                if bytes[scan] == UInt8(ascii: "\\") {
                    let after = scan + 1 + pounds
                    if bytes[(scan + 1) ..< after].allSatisfy({ $0 == UInt8(ascii: "#") }) {
                        if bytes[after] == UInt8(ascii: "(") { return true }
                        scan = after + 1          // an escape of any other kind
                        continue
                    }
                }
                scan += 1
            }
            index = max(end, index + 1)
        }
        return false
    }

    /// The value in `range` without the brackets around it, when brackets are
    /// all that stand around it: `(600.0 / 2)` is `600.0 / 2`, and
    /// `((3))` is `3`.
    private static func peeled(_ bytes: [UInt8], _ range: Range<Int>) -> Range<Int> {
        var inner = range
        while inner.count >= 2, bytes[inner.lowerBound] == UInt8(ascii: "("),
              SourceEdit.closeParen(in: bytes, openParen: inner.lowerBound) == inner.upperBound - 1,
              let parts = try? SourceEdit.arguments(in: bytes, openParen: inner.lowerBound, keepingLabels: true),
              parts.count == 1 {
            let next = bare(bytes, (inner.lowerBound + 1) ..< (inner.upperBound - 1))
            guard !next.isEmpty, next != inner else { break }
            inner = next
        }
        return inner
    }

    /// Whether an operator stands between two values in `range`, outside any
    /// brackets. A sign before a number is part of the number, and so is the
    /// sign of an exponent (`1e-3`), so neither counts: what tells a minus that
    /// subtracts from one that signs is whether a value stands before it.
    private static func carriesArithmetic(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        var index = range.lowerBound
        var depth = 0
        var afterValue = false
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index = SourceEdit.endOfString(bytes, from: index)
                afterValue = true
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = SourceEdit.endOfComment(bytes, from: index)
                continue
            }
            if SourceEdit.isSpace(byte) { index += 1; continue }
            if SourceEdit.isDigit(byte) {
                index = SourceEdit.endOfNumber(bytes, from: index, limit: range.upperBound)
                afterValue = true
                continue
            }
            if SourceEdit.isNameByte(byte) {
                while index < range.upperBound, SourceEdit.isNameByte(bytes[index]) { index += 1 }
                afterValue = true
                continue
            }
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                afterValue = false
            case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= 1
                afterValue = true
            case UInt8(ascii: "*"), UInt8(ascii: "/"), UInt8(ascii: "%"), UInt8(ascii: "?"):
                if depth == 0 { return true }
                afterValue = false
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                if depth == 0, afterValue { return true }
                afterValue = false
            default:
                afterValue = false
            }
            index += 1
        }
        return false
    }

    // MARK: Writing one value down

    /// One piece of text to put over a range of the file.
    private typealias Edit = (Range<Int>, String)

    /// The edits that put `value` where the default in `range` stands, or why
    /// it cannot be written.
    private static func replacement(for value: Value, in bytes: [UInt8], _ range: Range<Int>,
                                    annotation: String?, isAsBuilt: Bool) -> Swift.Result<[Edit], Reason> {
        let existing = said(bytes, range)
        /// The text over the whole default. A text that opens with a minus,
        /// put right against the `=` before it, would join it into an operator
        /// Swift goes looking for (`=-`), so it takes brackets there.
        func whole(_ text: String) -> [Edit] {
            let lead = range.lowerBound > 0 ? bytes[range.lowerBound - 1] : UInt8(ascii: " ")
            let joins = text.hasPrefix("-") && !SourceEdit.isSpace(lead)
                && !SourceEdit.isNameByte(lead) && lead != UInt8(ascii: "(") && lead != UInt8(ascii: "[")
            return [(range, joins ? "(" + text + ")" : text)]
        }
        /// Why a value of one of the framework's `types` cannot stand here,
        /// or `nil` when it can.
        ///
        /// The text is asked first, since it may have been retyped since the
        /// sketch was built: a type written after the colon that is not one of
        /// these, or a bare number, switch, or text where no type is written
        /// (its type is then the literal's), is another kind of thing than the
        /// sketch holds. Then the sketch says what the property is, when it
        /// can; without it a call the default opens with has to (`Tint(.red)`;
        /// a member like `Brand.primary` says nothing, since a namespace of
        /// colors reads the same as a type of colors). A property of another
        /// type is one of the author's own, and the framework's call over it
        /// would change what the property is.
        func misfit(_ types: Set<String>) -> Reason? {
            let held = value.typeName.flatMap(typeHead)
            // A declaration known to be the one the sketch was built from
            // needs no second-guessing: whatever it says of its kind compiled
            // into the sketch that holds this value (`@Param<Insets>` with a
            // plain `20`). Without that, the text may have been retyped.
            if !isAsBuilt {
                if let written = annotation.flatMap(typeHead), !types.contains(written) {
                    return held.map(types.contains) == true ? .otherKind(existing) : .ownType(existing)
                }
                if annotation == nil, isScalarLiteral(existing) { return .otherKind(existing) }
            }
            if let held { return types.contains(held) ? nil : .ownType(existing) }
            if let call = leadingCall(of: existing), !types.contains(call) { return .ownType(existing) }
            return nil
        }

        switch value.stored {
        case .number, .boolean, .text:
            // A default of a type of your own is a call around one literal,
            // `Opacity(0.5)` or `.init(0.5)`, and what its payload writes is the
            // bare literal. Put over the whole call that leaves `= 0.75`, which
            // compiles only for a type that takes a literal, so the wrapper stays
            // and the literal inside it moves. A call around anything else has no
            // one place for the value, and a call that does not hold the literal
            // it is given (`Percent(50)`) has no known spelling for it either.
            if let wrapper = wrapper(around: existing) {
                guard let literal = wrapper.literal else { return .failure(.wrapped(existing)) }
                // The standard conversions keep what they are given, whatever a
                // range then does to it. Of any other call one thing is known,
                // the literal it was given and the value that came of it; where
                // those differ the call changes its number, and where both are
                // zero they say nothing, since a call that halves and one that
                // keeps agree there.
                if !conversions.contains(wrapper.name), let declared = value.declared {
                    guard holds(literal, declared) else { return .failure(.converted(existing)) }
                    if case .number(let number) = declared, number == 0 { return .failure(.converted(existing)) }
                }
                return scalar(value.stored, existing: literal, isInt: false)
                    .map { [(range, wrapper.open + $0 + wrapper.close)] }
            }
            return scalar(value.stored, existing: existing, isInt: value.typeName == "Int").map(whole)
        case .option(let name):
            let path: String
            switch value.member {
            case .unnamed?: return .failure(.unnamed("a choice with no name in code"))
            case .path(let member)?: path = member
            case nil: path = name
            }
            guard isMemberPath(path) else { return .failure(.unnamed(name)) }
            guard let prefix = memberPrefix(of: existing) else { return .failure(.computed(existing)) }
            // The path in front of the member has to end at the value's own
            // type. One that ends elsewhere (`House.ink`, a constant kept in a
            // namespace) names the value where the author keeps it, and
            // another member of the type is not a member of that place.
            if prefix != ".", let held = value.typeName.flatMap(typeHead),
               prefix.dropLast().split(separator: ".").last.map(String.init) != held {
                return .failure(.computed(existing))
            }
            return .success(whole(prefix + path))
        case .color(let red, let green, let blue, let alpha):
            guard [red, green, blue, alpha].allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["Color"]) { return .failure(reason) }
            return .success(whole(color(red, green, blue, alpha)))
        case .vector(let x, let y):
            guard [x, y].allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["Vector2"]) { return .failure(reason) }
            return .success(whole("Vector2(\(argument(x)), \(argument(y)))"))
        case .vector3(let x, let y, let z):
            guard [x, y, z].allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["Vector3"]) { return .failure(reason) }
            return .success(whole("Vector3(\(argument(x)), \(argument(y)), \(argument(z)))"))
        case .rectangle(let x, let y, let width, let height):
            guard [x, y, width, height].allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["Rectangle"]) { return .failure(reason) }
            return .success(whole("Rectangle(x: \(argument(x)), y: \(argument(y)), "
                                  + "width: \(argument(width)), height: \(argument(height)))"))
        case .insets(let top, let right, let bottom, let left):
            guard [top, right, bottom, left].allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["Insets"]) { return .failure(reason) }
            return .success(whole("Insets(top: \(argument(top)), right: \(argument(right)), "
                                  + "bottom: \(argument(bottom)), left: \(argument(left)))"))
        case .range(let lower, let upper):
            guard lower.isFinite, upper.isFinite else { return .failure(.notFinite) }
            if let reason = misfit(["ClosedRange"]) { return .failure(reason) }
            // Both ends keep a point, or the pair reads as a range of `Int`.
            // An upper end below zero keeps the dots apart from its sign:
            // `...-` is one operator to Swift, and the line stops compiling.
            let ends = (number(lower), number(upper))
            return .success(whole(ends.1.hasPrefix("-") ? "\(ends.0) ... \(ends.1)" : "\(ends.0)...\(ends.1)"))
        case .colors(let stops, let space):
            guard stops.allSatisfy({ [$0.position, $0.red, $0.green, $0.blue, $0.alpha].allSatisfy(\.isFinite) }) else {
                return .failure(.notFinite)
            }
            if let reason = misfit(["Palette", "Ramp"]) { return .failure(reason) }
            guard let space else {
                // A palette of the same length is changed color by color, so
                // the lines it is spread over and the notes beside them stay.
                if let places = elements(in: bytes, range, calling: "Palette"), places.count == stops.count {
                    return .success(zip(places, stops).map { ($0, color($1)) })
                }
                return .success(whole("Palette([" + stops.map { color($0) }.joined(separator: ", ") + "])"))
            }
            let written = stops.map { "(position: \(argument($0.position)), color: \(color($0)))" }
            return .success(whole("Ramp(stops: [" + written.joined(separator: ", ") + "], in: .\(space))"))
        case .curve(let points):
            guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return .failure(.notFinite) }
            if let reason = misfit(["ResponseCurve"]) { return .failure(reason) }
            // The pairs are passed to the curve, which fixes their type, so a
            // whole number needs no point of its own.
            let written = points.map { "(\(argument($0.x)), \(argument($0.y)))" }
            if let places = elements(in: bytes, range, calling: "ResponseCurve"), places.count == points.count,
               places.allSatisfy({ isPairOfNumbers(bytes, $0) }) {
                return .success(zip(places, written).map { ($0, $1) })
            }
            return .success(whole("ResponseCurve([" + written.joined(separator: ", ") + "])"))
        case .numbers(let values):
            guard values.allSatisfy(\.isFinite) else { return .failure(.notFinite) }
            if let reason = misfit(["[", "Array"]) { return .failure(reason) }
            // The scalar rule, element by element: a list written whole stays
            // whole while every value is whole, and otherwise every value keeps
            // a point, since a list of whole literals beside a range of whole
            // literals reads as a list of `Int`. What says a list is whole is
            // its own numbers, never a period in a note beside one.
            let places = elements(in: bytes, range, calling: nil)
            let literals = places?.map { text(bytes, $0) }
            // The sketch says what the numbers are when it can. A list of
            // `Double` written again whole (its items were not plain numbers)
            // takes points, or the new literal reads as a list of `Int`.
            let ints = value.typeName == "Array<Int>"
            let doubles = value.typeName == "Array<Double>"
            let wasWhole = ints
                || literals.map { $0.allSatisfy(isIntegerLiteral) } ?? (doubles ? false : !existing.contains("."))
            let wholes = values.map(wholeText)
            let staysWhole = wasWhole && !wholes.contains(nil)
            let written = zip(values, wholes).map { staysWhole ? $1 ?? number($0) : number($0) }
            // A list of the same length is changed number by number, so its
            // line breaks and its notes stay where they were.
            if let places, places.count == values.count, let literals, literals.allSatisfy(isNumberLiteral) {
                return .success(zip(places, written).map { ($0, $1) })
            }
            return .success(whole("[" + written.joined(separator: ", ") + "]"))
        }
    }

    /// The text for a number, a switch, or a piece of text, standing where
    /// `existing` stands, or why it does not belong there.
    private static func scalar(_ stored: ParamStored, existing: String,
                               isInt: Bool) -> Swift.Result<String, Reason> {
        let isText = existing.hasPrefix("\"") || existing.hasPrefix("#")
        let isSwitch = existing == "true" || existing == "false"
        switch stored {
        case .number(let value):
            guard value.isFinite else { return .failure(.notFinite) }
            guard !isText, !isSwitch else { return .failure(.otherKind(existing)) }
            // A default written whole stays whole while the value is whole, so
            // a parameter that was tuned to a round number reads as it did before.
            // A fraction always keeps its point: without one the literal reads
            // as an `Int` and the declaration can stop compiling. A number
            // written with an exponent (`1e1`) is a `Double` already, and
            // keeps a point too.
            // An `Int` property is whole however its default is spelled
            // (`Int.max`, `.zero`).
            // (An `Int` has one zero, so its payload is read without a sign.)
            guard isInt || isIntegerLiteral(existing), let whole = wholeText(isInt ? value + 0 : value) else {
                return .success(number(value))
            }
            return .success(whole)
        case .boolean(let value):
            guard isSwitch else { return .failure(.otherKind(existing)) }
            return .success(value ? "true" : "false")
        case .text(let value):
            guard isText else { return .failure(.otherKind(existing)) }
            return .success(quoted(value))
        default:
            return .failure(.otherKind(existing))
        }
    }

    /// Whether the call around `literal` holds what it is given, which is what
    /// makes the literal the place for the value: the declared payload is the
    /// literal itself.
    private static func holds(_ literal: String, _ declared: ParamStored) -> Bool {
        switch declared {
        case .number(let value):
            // Exactly: a call that keeps its number hands back the very
            // one the literal reads as, and near is what a call that scales
            // by a little gives.
            return Double(literal.replacingOccurrences(of: "_", with: "")) == value
        case .boolean(let value):
            return literal == (value ? "true" : "false")
        case .text(let value):
            // A literal with an escape in it is not compared: reading escapes
            // back is the compiler's work.
            return literal.contains("\\") || literal == "\"" + value + "\""
        default:
            return false
        }
    }

    /// The text of `range` as a sentence can show it and a rule can read it:
    /// its comments left out and each run of whitespace made one space, so a
    /// value spread over lines reads on one.
    private static func said(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        var out: [UInt8] = []
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                let end = min(SourceEdit.endOfString(bytes, from: index), range.upperBound)
                out += bytes[index ..< end]
                index = end
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = min(SourceEdit.endOfComment(bytes, from: index), range.upperBound)
                if out.last != UInt8(ascii: " ") { out.append(UInt8(ascii: " ")) }
                continue
            }
            if SourceEdit.isSpace(byte) {
                if out.last != UInt8(ascii: " ") { out.append(UInt8(ascii: " ")) }
            } else {
                out.append(byte)
            }
            index += 1
        }
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// The places of the values a default lists, when it is written as a list
    /// this can change in place: an array literal (`calling` is `nil`), or a
    /// call to `calling` around an array literal or around the values
    /// themselves (`Palette([…])`, `Palette(.red, .white)`), with nothing after
    /// its closing bracket. Each place is the value alone, with no note beside
    /// it, and a comma left hanging after the last counts for nothing.
    private static func elements(in bytes: [UInt8], _ range: Range<Int>, calling: String?) -> [Range<Int>]? {
        var open = range.lowerBound
        if let calling {
            // The call as its type names it, with its module in front or
            // not, or as `.init`.
            guard let paren = bytes[range].firstIndex(of: UInt8(ascii: "(")) else { return nil }
            let head = text(bytes, range.lowerBound ..< paren)
            let parts = head.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let named = parts.last == calling && parts.count <= 2 && parts.allSatisfy(isIdentifier)
            guard named || head == ".init" else { return nil }
            open = paren
        } else {
            guard bytes[open] == UInt8(ascii: "[") else { return nil }
        }
        /// The values listed between the bracket at `at` and its match, each
        /// alone, or `nil` when one of them carries a label: a labeled value
        /// is another initializer's (`Palette(named:)`, `ResponseCurve(points:)`),
        /// and what this writes is not what that one takes.
        func listed(at: Int) -> [Range<Int>]? {
            guard let raw = try? SourceEdit.arguments(in: bytes, openParen: at, keepingLabels: true) else {
                return nil
            }
            var places = raw.map { bare(bytes, $0) }
            if places.last?.isEmpty == true { places.removeLast() }       // a trailing comma
            guard !places.contains(where: \.isEmpty),
                  places.allSatisfy({ SourceEdit.value(in: bytes, $0) == $0 }) else { return nil }
            return places
        }
        guard SourceEdit.closeParen(in: bytes, openParen: open) == range.upperBound - 1,
              let places = listed(at: open) else { return nil }
        // A call around one array literal lists its values inside the array.
        if calling != nil, places.count == 1, let only = places.first,
           bytes[only.lowerBound] == UInt8(ascii: "["),
           SourceEdit.closeParen(in: bytes, openParen: only.lowerBound) == only.upperBound - 1 {
            return listed(at: only.lowerBound)
        }
        return places
    }

    /// Whether `range` is a pair of plain numbers in brackets, `(0.25, 1)`.
    private static func isPairOfNumbers(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        guard !range.isEmpty, bytes[range.lowerBound] == UInt8(ascii: "("),
              SourceEdit.closeParen(in: bytes, openParen: range.lowerBound) == range.upperBound - 1,
              let parts = try? SourceEdit.arguments(in: bytes, openParen: range.lowerBound, keepingLabels: true),
              parts.count == 2 else { return false }
        return parts.allSatisfy { isNumberLiteral(text(bytes, bare(bytes, $0))) }
    }

    /// `range` narrowed to the value in it: no whitespace and no comment
    /// before it or after it. A note in the middle of the value is part of
    /// what stands there, since what follows it still is.
    private static func bare(_ bytes: [UInt8], _ range: Range<Int>) -> Range<Int> {
        let lower = min(skip(bytes, from: range.lowerBound), range.upperBound)
        var index = lower, upper = lower
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index = min(SourceEdit.endOfString(bytes, from: index), range.upperBound)
                upper = index
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = min(SourceEdit.endOfComment(bytes, from: index), range.upperBound)
                continue
            }
            if !SourceEdit.isSpace(byte) { upper = index + 1 }
            index += 1
        }
        return lower ..< upper
    }

    /// How a member is reached in the text standing there, so a case keeps the
    /// spelling its author chose: `.dots` stays leading-dot, `Style.dots` keeps
    /// its type, and `Sketch.Style.dots` keeps the whole path to it. What
    /// follows the last type in the path is the member, which may be a path of
    /// its own (`.half.dotted`). `nil` when what stands there is not a member
    /// at all.
    private static func memberPrefix(of existing: String) -> String? {
        if existing.hasPrefix(".") {
            return isMemberPath(String(existing.dropFirst())) ? "." : nil
        }
        let parts = existing.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.allSatisfy(isIdentifier),
              let lastType = parts.lastIndex(where: { $0.first?.isUppercase == true }),
              lastType < parts.count - 1 else { return nil }
        return parts[...lastType].joined(separator: ".") + "."
    }

    /// The type a default calls to make its value (`Tint` in `Tint(.red)`,
    /// `Color` in `Ollin.Color(hex: 0xFF)`), or `nil` when it opens with
    /// anything else (`.red`, `Brand.primary`, `[1, 2]`, `0.5...1`).
    private static func leadingCall(of existing: String) -> String? {
        guard let paren = existing.firstIndex(of: "(") else { return nil }
        let parts = existing[..<paren].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy(isIdentifier),
              let last = parts.last, last.first?.isUppercase == true else { return nil }
        return last
    }

    /// The type a property is declared as, down to the name a rule can match:
    /// `Color` for `Ollin.Color?`, `ClosedRange` for `ClosedRange<Double>`, and
    /// `[` for any array written with brackets.
    private static func typeHead(_ annotation: String) -> String? {
        var text = annotation.filter { !$0.isWhitespace }
        while text.hasSuffix("?") || text.hasSuffix("!") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("[") { return "[" }
        if let generic = text.firstIndex(of: "<") { text = String(text[..<generic]) }
        return text.split(separator: ".").last.map(String.init)
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// One or more identifiers joined by dots: `rings`, `quarter.dotted`.
    private static func isMemberPath(_ path: String) -> Bool {
        let parts = path.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { isIdentifier(String($0)) }
    }

    /// A default read as a call around its argument: `open` is `Opacity(`,
    /// `close` is `)`, and `literal` is what stands between them when that is
    /// one plain literal (a number, `true`/`false`, or one quoted string).
    private struct Wrapper {
        let name: String
        let open: String
        let close: String
        let literal: String?
    }

    /// The calls that hand back the number, the switch, or the text they are
    /// given, as their own type.
    private static let conversions: Set<String> = ["Double", "Float", "Float32", "Float64", "CGFloat",
                                                   "Int", "Int32", "Int64", "UInt", "Bool", "String"]

    /// `existing` as a call to a type-like name, or to `.init`, and nothing
    /// else, or `nil` when it is anything else. Spaces inside the brackets
    /// stay where they were.
    private static func wrapper(around existing: String) -> Wrapper? {
        guard existing.hasSuffix(")"), let paren = existing.firstIndex(of: "(") else { return nil }
        let name = existing[..<paren]
        let isType = name.first?.isUppercase == true
            && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
        guard isType || name == ".init" else { return nil }
        // The bracket that closes the call has to be the last one, or what
        // stands there is a call and something after it.
        let bytes = Array(existing.utf8)
        let open = existing.utf8.distance(from: existing.startIndex, to: paren)
        guard SourceEdit.closeParen(in: bytes, openParen: open) == bytes.count - 1 else { return nil }
        let inside = String(existing[existing.index(after: paren)..<existing.index(before: existing.endIndex)])
        let core = inside.trimmingCharacters(in: .whitespaces)
        let opening = String(existing[...paren]) + inside.prefix(while: { $0 == " " })
        let closing = String(inside.reversed().prefix(while: { $0 == " " })) + ")"
        return Wrapper(name: String(name), open: opening, close: closing,
                       literal: isOneLiteral(core) ? core : nil)
    }

    /// Whether `text` is one plain literal: a number with at most one point, the
    /// word `true` or `false`, or one quoted string and nothing after it.
    private static func isOneLiteral(_ text: String) -> Bool {
        if text == "true" || text == "false" { return true }
        if text.hasPrefix("\"") {
            let bytes = Array(text.utf8)
            return bytes.count >= 2 && SourceEdit.endOfString(bytes, from: 0) == bytes.count
        }
        return isNumberLiteral(text)
    }

    /// Whether `text` is one bare number, switch, or piece of text.
    private static func isScalarLiteral(_ text: String) -> Bool {
        isOneLiteral(text) || text.hasPrefix("#\"")
    }

    /// Whether `text` is one number literal, signed or not, in any form Swift
    /// writes one.
    private static func isNumberLiteral(_ text: String) -> Bool {
        var bytes = Array(text.utf8)
        if bytes.first == UInt8(ascii: "-") || bytes.first == UInt8(ascii: "+") { bytes.removeFirst() }
        guard let first = bytes.first, SourceEdit.isDigit(first) else { return false }
        return SourceEdit.endOfNumber(bytes, from: 0, limit: bytes.count) == bytes.count
    }

    /// Whether `text` is a number literal Swift reads as an integer: digits
    /// alone, in decimal or behind `0x`, `0b`, or `0o`, with no point and no
    /// exponent. `1e1` is a number and not this.
    private static func isIntegerLiteral(_ text: String) -> Bool {
        guard isNumberLiteral(text) else { return false }
        let lower = text.lowercased()
        if lower.contains(".") { return false }
        let unsigned = lower.drop { $0 == "-" || $0 == "+" }
        if unsigned.hasPrefix("0x") { return !unsigned.contains("p") }
        if unsigned.hasPrefix("0b") || unsigned.hasPrefix("0o") { return true }
        return !unsigned.contains("e")
    }

    /// A whole number as an `Int` literal, or `nil` when the value is not
    /// whole or no `Int` holds it. `Int.max` as a `Double` is two to the
    /// sixty-third, one past what an `Int` holds, and it is the one whole
    /// value an `Int` property can hold that its payload overshoots.
    private static func wholeText(_ value: Double) -> String? {
        guard value.isFinite, value == value.rounded() else { return nil }
        // A zero with a minus sign is not the whole number 0: an `Int`
        // literal cannot say it, and the sign is part of the number held.
        if value == 0, value.sign == .minus { return nil }
        if let whole = value.int(rounded: .toNearestOrEven) { return String(whole) }
        return value == 0x1p63 ? String(Int.max) : nil
    }

    /// A `Double` written as the number it is: the shortest text that reads
    /// back as exactly this value, which always carries a decimal point or an
    /// exponent and so stays a `Double`. Nothing is rounded here. A value a
    /// hand put there is short because the inspector's controls land on short
    /// values (`ParamNumberText.dragged`, a picked color's four decimals); a
    /// value from anywhere else is written with every digit it has, since a
    /// file that says another number draws another picture when it is rebuilt.
    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        return String(value)
    }

    /// A number inside a call, where the type is already fixed by what it is
    /// passed to, so a whole number needs no point of its own.
    private static func argument(_ value: Double) -> String {
        if let whole = wholeText(value), abs(value) < 1e15 { return whole }
        return number(value)
    }

    /// A color written out, each channel the number held.
    private static func color(_ red: Double, _ green: Double, _ blue: Double,
                              _ alpha: Double) -> String {
        var text = "Color(red: \(channel(red)), green: \(channel(green)), blue: \(channel(blue))"
        if alpha != 1 { text += ", alpha: \(channel(alpha))" }
        return text + ")"
    }

    private static func color(_ stop: ParamColorStop) -> String {
        color(stop.red, stop.green, stop.blue, stop.alpha)
    }

    private static func channel(_ value: Double) -> String {
        argument(value)
    }

    /// A string written as a Swift literal, scalar by scalar: Swift counts a
    /// carriage return with its line feed as one character, and a quote with
    /// the accent after it as one too, so a walk over characters would pass
    /// both by and leave a literal that ends early or runs onto the next line.
    private static func quoted(_ value: String) -> String {
        var text = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": text += "\\\\"
            case "\"": text += "\\\""
            case "\n": text += "\\n"
            case "\t": text += "\\t"
            case "\r": text += "\\r"
            case "\0": text += "\\0"
            default:
                // What is left of the control characters, and the two
                // separators some tools break a line at.
                if scalar.value < 0x20 || scalar.value == 0x7F || scalar.value == 0x2028 || scalar.value == 0x2029 {
                    text += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        return text + "\""
    }

    // MARK: Reading the file as tokens

    /// The 1-based line `offset` stands on.
    private static func line(of offset: Int, in bytes: [UInt8]) -> Int {
        1 + bytes[..<min(offset, bytes.count)].reduce(0) { $0 + ($1 == UInt8(ascii: "\n") ? 1 : 0) }
    }

    /// The byte ranges of the name tokens in `bytes`, in order, with the ones
    /// inside a string or a comment left out.
    private static func nameTokens(in bytes: [UInt8]) -> [Range<Int>] {
        nameTokens(in: bytes, within: 0 ..< bytes.count)
    }

    private static func nameTokens(in bytes: [UInt8], within range: Range<Int>) -> [Range<Int>] {
        var tokens: [Range<Int>] = []
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index = SourceEdit.endOfString(bytes, from: index)
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < range.upperBound,
               bytes[index + 1] == UInt8(ascii: "/") || bytes[index + 1] == UInt8(ascii: "*") {
                index = SourceEdit.endOfComment(bytes, from: index)
                continue
            }
            // A name never starts with a digit, so `1_000` stays a number.
            if SourceEdit.isNameByte(byte), !SourceEdit.isDigit(byte),
               index == range.lowerBound || !SourceEdit.isNameByte(bytes[index - 1]) {
                var end = index
                while end < range.upperBound, SourceEdit.isNameByte(bytes[end]) { end += 1 }
                tokens.append(index ..< end)
                index = end
                continue
            }
            index += 1
        }
        return tokens
    }

    /// The name token standing at `index`, or `nil` when something else does.
    private static func nameToken(_ bytes: [UInt8], at index: Int) -> Range<Int>? {
        guard index < bytes.count, SourceEdit.isNameByte(bytes[index]),
              !SourceEdit.isDigit(bytes[index]) else { return nil }
        var end = index
        while end < bytes.count, SourceEdit.isNameByte(bytes[end]) { end += 1 }
        return index ..< end
    }

    /// The first byte at or after `index` that is neither whitespace nor a
    /// comment, since a declaration may carry either between its parts.
    private static func skip(_ bytes: [UInt8], from index: Int) -> Int {
        var scan = index
        while scan < bytes.count {
            if SourceEdit.isSpace(bytes[scan]) { scan += 1; continue }
            if bytes[scan] == UInt8(ascii: "/"), scan + 1 < bytes.count,
               bytes[scan + 1] == UInt8(ascii: "/") || bytes[scan + 1] == UInt8(ascii: "*") {
                scan = SourceEdit.endOfComment(bytes, from: scan)
                continue
            }
            break
        }
        return scan
    }

    /// The index just past the group that opens at `index`, counting the
    /// brackets inside it and stepping over strings and comments.
    private static func endOfGroup(_ bytes: [UInt8], from index: Int) -> Int {
        var scan = index
        var depth = 0
        while scan < bytes.count {
            let byte = bytes[scan]
            if byte == UInt8(ascii: "\"") { scan = SourceEdit.endOfString(bytes, from: scan); continue }
            if byte == UInt8(ascii: "/"), scan + 1 < bytes.count,
               bytes[scan + 1] == UInt8(ascii: "/") || bytes[scan + 1] == UInt8(ascii: "*") {
                scan = SourceEdit.endOfComment(bytes, from: scan)
                continue
            }
            if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") {
                depth += 1
            } else if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "]") || byte == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { return scan + 1 }
            }
            scan += 1
        }
        return bytes.count
    }

    private static func text(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }
}
