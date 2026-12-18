// The text a live host knows the sketch on stage by.
//
// A running sketch was compiled from one text, and everything it says about
// itself is said in that text: a shape's place is a line and a column of it,
// and a parameter's value belongs to the declaration it reads there. A save
// from the inspector changes the text without changing the sketch: it writes
// values the sketch already holds into the lines that declare them. So a host
// has nothing to rebuild after its own save, as long as it knows exactly what
// that save wrote. This keeps that knowledge: the text the sketch was built
// from, the same text with the saved values standing in it (which is what the
// file or the buffer reads while nothing else has changed), and where a place
// in the first is found in the second.

import Foundation
import Ollin

/// Where a place in one text stands in another made from it by replacing
/// stretches of it. Lines are counted by line feeds and columns in UTF-8
/// bytes, both from 1, which is how a sketch reports where a call was written
/// and how `SourceEdit` finds it again.
package struct SourceShift: Equatable, Sendable {
    /// The byte each line of the old text starts at, and of the new.
    private let oldLines: [Int]
    private let newLines: [Int]
    private let oldCount: Int
    /// What was replaced, in the order it stood in the old text.
    private let edits: [ParamWrite.Replaced]

    package init(from old: String, to new: String, edits: [ParamWrite.Replaced]) {
        let before = Array(old.utf8)
        oldLines = Self.lineStarts(before)
        newLines = Self.lineStarts(Array(new.utf8))
        oldCount = before.count
        self.edits = edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// The place in the new text of what stood at `line` and `column` of the
    /// old one. `nil` when that place was inside a stretch that was replaced,
    /// where nothing of it is left to point at, and when the old text has no
    /// such place.
    package func moved(line: Int, column: Int) -> (line: Int, column: Int)? {
        guard line >= 1, line <= oldLines.count, column >= 1 else { return nil }
        let offset = oldLines[line - 1] + column - 1
        // The line ends at its line feed, or with the text.
        let end = line < oldLines.count ? oldLines[line] - 1 : oldCount
        guard offset <= end else { return nil }
        var delta = 0
        for edit in edits {
            if edit.range.upperBound <= offset {
                delta += edit.length - edit.range.count
            } else if edit.range.lowerBound <= offset {
                return nil
            } else {
                break
            }
        }
        let moved = offset + delta
        // The last line that starts at or before it.
        var low = 0, high = newLines.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if newLines[middle] <= moved { low = middle } else { high = middle - 1 }
        }
        return (low + 1, moved - newLines[low] + 1)
    }

    private static func lineStarts(_ bytes: [UInt8]) -> [Int] {
        var starts = [0]
        for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "\n") {
            starts.append(index + 1)
        }
        return starts
    }
}

/// The sketch on stage, as text: what it was built from, and what the host's
/// own saves have written into that since.
package struct StagedSource {

    /// One save of one parameter: the value written, and its declaration as
    /// it read before and after. A host keeps it with the save's undo step,
    /// so that the step being undone (and redone) can put the declaration
    /// back here exactly as the editor puts it back in the text.
    package struct Save: Equatable, Sendable {
        package let value: ParamWrite.Value
        package let before: [UInt8]
        package let after: [UInt8]

        package var name: String { value.name }
    }

    /// The text the sketch on stage was compiled from. A shape's place is a
    /// line and a column of this text, and of no other.
    package let built: String
    /// The built text with every value the host's saves have written since
    /// standing in its `@Param` lines. The sketch on stage holds those values,
    /// so this text and the sketch say the same thing: it is what the file or
    /// the buffer reads when nothing but the saves has changed it, and what an
    /// edit is measured against.
    package private(set) var equivalent: String
    /// How a place in `built` is carried to `equivalent`, one step for each
    /// change made to it.
    private var shifts: [SourceShift] = []

    package init(built: String) {
        self.built = built
        equivalent = built
    }

    /// Whether `text` is, byte for byte, the text the sketch on stage stands
    /// for. Bytes, since a place in a text is a count of them, and two texts
    /// Swift calls equal (an accent written as one scalar or as two) put the
    /// same call at different counts.
    package func stands(for text: String) -> Bool {
        text.utf8.elementsEqual(equivalent.utf8)
    }

    /// Where a place in the built text stands in the equivalent one, or `nil`
    /// when a save replaced what stood there.
    package func place(line: Int, column: Int) -> (line: Int, column: Int)? {
        var place = (line: line, column: column)
        for shift in shifts {
            guard let next = shift.moved(line: place.line, column: place.column) else { return nil }
            place = next
        }
        return place
    }

    /// The host's save wrote `values` into its source. They are written into
    /// the equivalent text the same way, which gives the same bytes: a value
    /// goes only into a declaration that reads as it does here, and what is
    /// written depends on nothing but that declaration and the value. Answers
    /// one record for each declaration that changed.
    @discardableResult
    package mutating func saved(_ values: [ParamWrite.Value]) -> [Save] {
        guard !values.isEmpty else { return [] }
        let before = ParamWrite.declarations(in: equivalent) ?? [:]
        let result = ParamWrite.writing(equivalent, values: values, built: equivalent)
        guard !result.edits.isEmpty else { return [] }
        let after = ParamWrite.declarations(in: result.text) ?? [:]
        shifts.append(SourceShift(from: equivalent, to: result.text, edits: result.edits))
        equivalent = result.text
        return values.compactMap { value in
            guard result.written.contains(value.name), let was = before[value.name]?.first,
                  let now = after[value.name]?.first, was != now else { return nil }
            return Save(value: value, before: was, after: now)
        }
    }

    /// The save's text was taken back in the host's source (its undo step
    /// ran). The sketch on stage holds what it held, so the text that says
    /// the same as the sketch is the one without the save: the declaration
    /// goes back to how it read before, when it still reads as the save left
    /// it. `false`, with nothing changed, when it reads another way (the
    /// stage has since been rebuilt from other text).
    @discardableResult
    package mutating func takeBack(_ save: Save) -> Bool {
        rewrite(save.name, from: save.after, to: save.before)
    }

    /// The save's text stands again in the host's source (its redo ran).
    @discardableResult
    package mutating func bringBack(_ save: Save) -> Bool {
        rewrite(save.name, from: save.before, to: save.after)
    }

    /// Replace `name`'s declaration in the equivalent text, when it reads
    /// `from` there, and carry places across the change.
    private mutating func rewrite(_ name: String, from: [UInt8], to: [UInt8]) -> Bool {
        guard let found = ParamWrite.spans(in: equivalent),
              let ranges = found.ranges[name], ranges.count == 1,
              found.bytes[name]?.first == from else { return false }
        var bytes = Array(equivalent.utf8)
        bytes.replaceSubrange(ranges[0], with: to)
        let next = String(decoding: bytes, as: UTF8.self)
        shifts.append(SourceShift(from: equivalent, to: next,
                                  edits: [ParamWrite.Replaced(range: ranges[0], length: to.count)]))
        equivalent = next
        return true
    }
}
