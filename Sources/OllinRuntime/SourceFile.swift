// Reading a sketch's file to edit it, and putting the edit back.
//
// A save from the inspector and a drag on the canvas both rewrite the artist's
// own file, so the write has to leave everything about the file but its text
// as it found it. A plain atomic write does not: it puts a new file where the
// path points, which turns a symbolic link into a copy and leaves the real
// sketch as it was, drops the file's own extended attributes, and replaces a
// file its owner marked read-only. And reading through `String` drops a
// byte-order mark, so every edit would take it off.

import Foundation

/// A sketch's source file, read whole and written back in place.
package enum SourceFile {

    /// Why a file could not be read or written, as a sentence's ending.
    package enum Failure: Error, LocalizedError {
        /// The bytes are not UTF-8 text.
        case notText
        /// The file is marked read-only.
        case readOnly

        package var errorDescription: String? {
            switch self {
            case .notText: "it is not UTF-8 text"
            case .readOnly: "it is read-only"
            }
        }
    }

    /// A file's text, and what a write has to put back with it.
    package struct Contents: Equatable {
        package var text: String
        /// Whether the file opens with a byte-order mark. Swift reads past
        /// one, some editors write one, and an edit is not a reason to take
        /// it off.
        package let hasByteOrderMark: Bool

        package init(text: String, hasByteOrderMark: Bool = false) {
            self.text = text
            self.hasByteOrderMark = hasByteOrderMark
        }
    }

    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// The file at `path`, read whole. The text is exactly the file's, down to
    /// its line endings.
    package static func read(_ path: String) throws -> Contents {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let marked = data.starts(with: byteOrderMark)
        let body = marked ? data.dropFirst(byteOrderMark.count) : data
        guard let text = String(validating: Array(body), as: UTF8.self) else { throw Failure.notText }
        return Contents(text: text, hasByteOrderMark: marked)
    }

    /// Put `contents` where `path` leads. The file a symbolic link points to is
    /// the one written, so the link stays a link; the swap is atomic, and the
    /// new file keeps the old one's permissions and extended attributes; a
    /// read-only file is refused rather than replaced.
    package static func write(_ contents: Contents, to path: String) throws {
        let target = URL(fileURLWithPath: resolved(path))
        let manager = FileManager.default
        if manager.fileExists(atPath: target.path), !manager.isWritableFile(atPath: target.path) {
            throw Failure.readOnly
        }
        var data = Data()
        if contents.hasByteOrderMark { data.append(contentsOf: byteOrderMark) }
        data.append(Data(contents.text.utf8))
        guard manager.fileExists(atPath: target.path) else {
            try data.write(to: target, options: .atomic)
            return
        }
        // Beside the file, so the swap never crosses a volume.
        let staged = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).saving")
        do {
            try data.write(to: staged)
            _ = try manager.replaceItemAt(target, withItemAt: staged)
        } catch {
            try? manager.removeItem(at: staged)
            throw error
        }
    }

    /// `path` with every symbolic link in it followed, through the system's
    /// own resolver, which keeps `/private` where Foundation's drops it.
    package static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}
