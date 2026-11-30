// PhoneRecordingFormat: a recording of the phone's stream as a folder on disk,
// shared by the Ollin capture app (Apps/OllinPhoneApp), which writes it, and the
// Mac satellite (OllinPhone), which reads it.
//
// LOAD-BEARING: like PhoneWire.swift this file is compiled *verbatim into both
// ends*, so the Mac's tests write a recording with the exact code the phone
// runs. It imports AVFoundation, Compression, and their media types, and nothing
// of Ollin's.
//
// A recording is a folder holding three files:
//
//   stream.bin      the wire's own framed messages, each stamped with its
//                   capture time, in the order the phone made them (a depth
//                   map in a lighter form of its own, see PhoneDepthPacking)
//   camera.mov      the camera's picture as HEVC video, one sample for each
//                   frame at the frame's own time, with the microphone's sound
//   recording.json  a short description: the mode, how the phone was held, the
//                   picture's size, how many frames, the format's version
//
// One rule keeps the picture and the data together: a frame goes to both files
// or to neither. The camera record for frame `k` is written only after the
// video took picture `k`, so the two files always count the same frames.
//
// A recording begins on the first frame its video can take. A phone opens the
// video while the camera's frames are already arriving, and the frames offered
// during that opening are before the recording, never holes in it. A frame
// lost after that is named in the description: when, and why.

import AVFoundation
import Compression
import CoreMedia
import CoreVideo
import Foundation
import os
import simd

/// The names and the numbers of a recording on disk.
enum PhoneRecordingFile {
    /// What a recording's folder name ends in.
    static let folderExtension = "ollinrecording"
    static let streamName = "stream.bin"
    static let videoName = "camera.mov"
    static let descriptionName = "recording.json"

    /// The format's version, written into the description and the stream. A
    /// reader refuses a recording newer than it knows. Version 2 stores a
    /// depth map packed (`PhoneDepthPacking`); a version 1 recording holds
    /// every message as its wire frame and still reads.
    static let formatVersion = 2

    /// The stream file's marker, "OLNS" as a little-endian `UInt32`.
    static let streamMagic: UInt32 = 0x4F4C_4E53

    /// The stream file opens with: magic(4) + version(1) + reserved(11).
    static let streamHeaderByteCount = 16

    /// Each record opens with: time(8) + flags(1) + kind(1) + reserved(2)
    /// + storedLength(4) + fullLength(4).
    static let recordHeaderByteCount = 20

    /// A wire frame at least this long is stored compressed when that makes it
    /// smaller. A depth map compresses to about half; a pose is not worth the
    /// call.
    static let compressionThreshold = 4096

    /// The longest wire frame there is, which bounds what a record may claim
    /// before anything is set aside for it.
    static let maxFrameBytes = PhoneWire.headerByteCount + PhoneWire.maxPayloadBytes

    /// The video's time scale: ticks to the second.
    static let videoTimeScale: CMTimeScale = 90_000

    /// How many dropped frames a description names one by one. The count
    /// beside the list stays exact past it.
    static let maxDroppedFramesNamed = 2000

    /// How many surfaces and blocks of the room a recording holds from before
    /// its first frame, to write with it.
    static let maxStandingMessages = 4096

    /// How long a recording waits for its first frame before the screen says
    /// that none has come, and how long before it gives up, in seconds.
    static let saysNoFrameAfter = 1.0
    static let givesUpAfter = 5.0

    /// Remove the recordings in `folder` that never took a frame: a folder
    /// whose description says it was not finished and that holds no video. An
    /// app stopped before its first frame leaves one behind, and nothing can
    /// play it. Returns how many were removed. Never called while a recording
    /// is being written, since a new recording looks the same until its
    /// first frame.
    @discardableResult
    static func removeEmptyRecordings(in folder: URL) -> Int {
        let manager = FileManager.default
        guard let found = try? manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }
        var removed = 0
        for url in found where url.pathExtension == folderExtension {
            guard let description = try? PhoneRecordingDescription.read(
                    from: url.appendingPathComponent(descriptionName)),
                  !description.isFinished,
                  !manager.fileExists(atPath: url.appendingPathComponent(videoName).path) else { continue }
            if (try? manager.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}

/// The short description that sits beside a recording's two big files.
struct PhoneRecordingDescription: Codable, Equatable, Sendable {
    /// The format's version (`PhoneRecordingFile.formatVersion` when written).
    var format: Int
    /// The mode the phone was in, as `PhoneCaptureMode`'s raw value, and its
    /// name for a person reading the file.
    var mode: Int
    var modeName: String
    /// Quarter turns clockwise that stand the picture upright for how the phone
    /// was held when the recording started. Held for the whole recording.
    var quarterTurnsCW: Int
    /// The picture's size as the sensor delivered it, before any turn.
    var pictureWidth: Int
    var pictureHeight: Int
    /// Whether the video carries the microphone's sound.
    var hasSound: Bool
    /// When the recording started, as an ISO 8601 date.
    var started: String
    /// The device that made it, as the device names itself.
    var device: String
    /// Whether the recording was closed properly. False in a recording whose
    /// app was stopped mid-way: its files hold what was written until then.
    var isFinished: Bool
    /// How many frames both files hold, and how many were dropped whole because
    /// the writer fell behind. Zero until the recording is finished.
    var frameCount: Int
    var droppedFrames: Int
    /// From the first frame to the last, in seconds.
    var duration: Double
    /// The dropped frames one by one, oldest first, as far as the list goes
    /// (`PhoneRecordingFile.maxDroppedFramesNamed`). Absent from a recording
    /// made before frames were named, and from one that lost none.
    var dropped: [PhoneRecordingDroppedFrame]?
    /// Whether the picture, and everything measured in it, is a mirror image:
    /// true for the front camera's face session. Written for a person reading
    /// the file. Absent from a recording made before it was written, which a
    /// reader answers from the mode.
    var isMirrored: Bool?

    static func read(from url: URL) throws -> PhoneRecordingDescription {
        try JSONDecoder().decode(PhoneRecordingDescription.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Why a frame was left out of a recording. The raw value is what the
/// description stores, so a reader meets a reason it does not know as a string.
enum PhoneRecordingDropReason: String, Sendable {
    /// As many pictures as the camera can lend were already waiting to be
    /// written when this one arrived.
    case writerBehind
    /// The video would not take another picture yet.
    case videoNotReady
    /// The frame's time was not later than the one before it.
    case timeNotLater
    /// The video had stopped.
    case videoFailed

    /// The reason as a sentence's ending: "the recorder was behind".
    var said: String {
        switch self {
        case .writerBehind: return "the recorder was behind"
        case .videoNotReady: return "the video was not ready for it"
        case .timeNotLater: return "its time was not later than the frame before"
        case .videoFailed: return "the video had stopped"
        }
    }
}

/// One frame a recording does not hold.
struct PhoneRecordingDroppedFrame: Codable, Equatable, Sendable {
    /// When it was captured, in seconds from the recording's first frame.
    var time: Double
    /// Why it was left out: a `PhoneRecordingDropReason`'s raw value.
    var reason: String
    /// How long after its capture it reached the writer, in seconds on the
    /// phone's clock. A camera delivers a frame a few hundredths of a second
    /// after it is taken. A run of frames that all arrive much later than that
    /// were held up before the writer saw them, which is a different fault
    /// from a writer that fell behind on frames delivered on time.
    var late: Double
}

/// What opens each record of the stream file.
struct PhoneRecordingRecordHeader: Equatable, Sendable {
    /// The message's capture time, in seconds on the phone's own clock.
    var time: Double
    /// Whether the bytes that follow are compressed.
    var isCompressed: Bool
    /// Whether the bytes are a depth frame in the recording's own packed form
    /// (`PhoneDepthPacking`) and not a wire frame.
    var isPackedDepth = false
    /// The wire kind of the message, repeated here so a reader can index a
    /// recording without opening a compressed record.
    var kind: UInt8
    /// How many bytes follow in the file, and how long the wire frame is once
    /// it is opened.
    var storedLength: Int
    var fullLength: Int
}

/// The stream file's own framing: a short header, then one record per message.
enum PhoneRecordingStream {

    /// The bytes a stream file opens with.
    static func fileHeader() -> Data {
        var d = Data()
        LittleEndian.append(&d, PhoneRecordingFile.streamMagic)
        d.append(UInt8(PhoneRecordingFile.formatVersion))
        d.append(contentsOf: [UInt8](repeating: 0, count: PhoneRecordingFile.streamHeaderByteCount - 5))
        return d
    }

    /// The version a stream file says it is, or `nil` when the bytes are not a
    /// stream file's opening at all.
    static func version(ofFileHeader data: Data) -> Int? {
        guard data.count >= PhoneRecordingFile.streamHeaderByteCount,
              LittleEndian.u32(data, data.startIndex) == PhoneRecordingFile.streamMagic
        else { return nil }
        return Int(data[data.startIndex + 4])
    }

    /// One record: when the message was captured, then its wire frame, stored
    /// compressed when the frame is big and compressing it makes it smaller.
    static func record(time: Double, frame: Data) -> Data {
        // The kind sits at the same place in every wire header.
        record(time: time, body: frame, kind: frame.count > 5 ? frame[frame.startIndex + 5] : 0,
               isPackedDepth: false)
    }

    /// One record for a message: a depth frame in the packed form, anything
    /// else as its wire frame. `nil` when the message is longer than a record
    /// may be, which no reader would take.
    static func record(time: Double, message: PhoneMessage) -> Data? {
        if case .depth(let depth) = message, let body = PhoneDepthPacking.body(for: depth) {
            guard body.count <= PhoneRecordingFile.maxFrameBytes else { return nil }
            return record(time: time, body: body, kind: PhoneMessageKind.depth.rawValue, isPackedDepth: true)
        }
        let frame = PhoneWire.encode(message)
        guard frame.count <= PhoneRecordingFile.maxFrameBytes else { return nil }
        return record(time: time, frame: frame)
    }

    private static func record(time: Double, body full: Data, kind: UInt8, isPackedDepth: Bool) -> Data {
        var body = full
        var compressed = false
        if full.count >= PhoneRecordingFile.compressionThreshold,
           let smaller = compress(full), smaller.count < full.count {
            body = smaller
            compressed = true
        }
        var d = Data(capacity: PhoneRecordingFile.recordHeaderByteCount + body.count)
        LittleEndian.append(&d, time)
        d.append((compressed ? 1 : 0) | (isPackedDepth ? 2 : 0))
        d.append(kind)
        d.append(0); d.append(0)
        LittleEndian.append(&d, UInt32(body.count))
        LittleEndian.append(&d, UInt32(full.count))
        d.append(body)
        return d
    }

    /// Read the record header at `offset`, or `nil` when the file ends before a
    /// whole header, or the header claims more than a wire frame can be.
    ///
    /// Both lengths are bounded here, before anything adds to them or sets
    /// memory aside for them.
    static func recordHeader(in data: Data, at offset: Int) -> PhoneRecordingRecordHeader? {
        let count = PhoneRecordingFile.recordHeaderByteCount
        guard offset >= 0, data.count - offset >= count else { return nil }
        let s = data.startIndex + offset
        let time = LittleEndian.f64(data, s)
        let flags = data[s + 8]
        let kind = data[s + 9]
        let stored = Int(LittleEndian.u32(data, s + 12))
        let full = Int(LittleEndian.u32(data, s + 16))
        guard time.isFinite,
              stored >= 0, stored <= PhoneRecordingFile.maxFrameBytes,
              full >= PhoneWire.headerByteCount, full <= PhoneRecordingFile.maxFrameBytes
        else { return nil }
        let isCompressed = flags & 1 != 0
        guard isCompressed || stored == full else { return nil }
        return PhoneRecordingRecordHeader(time: time, isCompressed: isCompressed,
                                          isPackedDepth: flags & 2 != 0, kind: kind,
                                          storedLength: stored, fullLength: full)
    }

    /// The bytes a record holds, opened if they were stored compressed, or
    /// `nil` when the file ends inside them or they do not open to the length
    /// the header promised.
    private static func body(of header: PhoneRecordingRecordHeader, in data: Data, at offset: Int) -> Data? {
        let start = offset + PhoneRecordingFile.recordHeaderByteCount
        guard start >= 0, data.count - start >= header.storedLength else { return nil }
        let s = data.startIndex + start
        let stored = data.subdata(in: s ..< s + header.storedLength)
        guard header.isCompressed else { return stored }
        return decompress(stored, to: header.fullLength)
    }

    /// The wire frame a record holds: the frame the cable would have carried.
    /// A packed depth frame is opened and framed again for it.
    static func frame(of header: PhoneRecordingRecordHeader, in data: Data, at offset: Int) -> Data? {
        guard let body = body(of: header, in: data, at: offset) else { return nil }
        guard header.isPackedDepth else { return body }
        return PhoneDepthPacking.sample(from: body).map { PhoneWire.encode(.depth($0)) }
    }

    /// The message a record holds, decoded through the path the cable uses.
    static func message(of header: PhoneRecordingRecordHeader, in data: Data, at offset: Int) -> PhoneMessage? {
        guard let body = body(of: header, in: data, at: offset) else { return nil }
        if header.isPackedDepth { return PhoneDepthPacking.sample(from: body).map(PhoneMessage.depth) }
        return message(fromFrame: body)
    }

    /// A wire frame decoded, or `nil` when it is not one.
    static func message(fromFrame frame: Data) -> PhoneMessage? {
        guard let wire = PhoneHeader.parse(frame),
              frame.count - PhoneWire.headerByteCount >= wire.payloadLength else { return nil }
        let s = frame.startIndex + PhoneWire.headerByteCount
        return PhoneWire.decode(header: wire, payload: frame.subdata(in: s ..< s + wire.payloadLength))
    }

    private static func compress(_ data: Data) -> Data? {
        let capacity = data.count
        guard capacity > 0 else { return nil }
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(d, capacity, s, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0, written < capacity else { return nil }
        out.removeSubrange(written ..< out.count)
        return out
    }

    private static func decompress(_ data: Data, to length: Int) -> Data? {
        guard length > 0, length <= PhoneRecordingFile.maxFrameBytes, !data.isEmpty else { return nil }
        var out = Data(count: length)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, length, s, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        return written == length ? out : nil
    }
}

/// A depth map as a recording stores it: lighter than the wire's, and within
/// half a millimeter of it.
///
/// On the cable a depth map is a 32-bit float for every sample, which is what
/// the sensor hands over, and a float's low bits are noise that no compressor
/// shrinks: a 256 by 192 map weighs about 177 KB a frame stored that way, and a
/// minute of them most of a gigabyte. A recording stores each sample as a
/// 16-bit count of millimeters instead, written as its difference from what its
/// neighbors predict (the median of the sample to the left, the one above, and
/// the plane through those two and the one between them). A surface is smooth,
/// so the differences are small numbers, and their low bytes and their high
/// bytes are compressed as two planes. Every map stands alone: none is written
/// against the map before it, so a recording still opens on any frame.
///
/// What it loses, exactly: a depth comes back within 0.5 mm of what was stored
/// (and the last digit a float of that size has, a thousandth of a millimeter
/// at ten meters), up to 65.535 m, and a farther one comes back as 65.535 m. A sample with no
/// reading (zero, negative, or not a number) comes back as zero. Everything
/// else in the frame (the confidence map, the lens, where the camera stood, the
/// time) is stored as the wire has it, bit for bit.
enum PhoneDepthPacking {

    /// The one packing there is so far: 16-bit millimeters as median residuals.
    static let scheme: UInt8 = 1

    /// The depth one step of the stored count stands for, and the farthest
    /// depth a count can say.
    static let stepsPerMeter: Float = 1000
    static let farthest: Float = 65.535

    /// The bytes after the depth frame's own in a packed body, before the two
    /// planes: sampleCount(4) + width(4) + height(4) + scheme(1).
    private static let packedHeaderByteCount = 13

    /// A depth frame's packed body: the length of its wire frame with the
    /// depths left out, that frame, then the map's size and its depths packed.
    /// The frame inside carries a grid of no size, since the wire refuses a
    /// grid its samples do not fill; the size sits with the packed depths.
    /// `nil` for a frame too big to count or a grid its samples do not fill.
    static func body(for sample: PhoneDepthSample) -> Data? {
        let count = sample.depth.count
        guard gridFits(width: sample.depthWidth, height: sample.depthHeight, in: count),
              count <= PhoneRecordingFile.maxFrameBytes / 2 else { return nil }
        var bare = sample
        bare.colorJPEG = Data()
        bare.depth = []
        bare.depthWidth = 0
        bare.depthHeight = 0
        let frame = PhoneWire.encode(.depth(bare))
        guard frame.count <= PhoneRecordingFile.maxFrameBytes else { return nil }
        var d = Data(capacity: 4 + frame.count + packedHeaderByteCount + count * 2)
        LittleEndian.append(&d, UInt32(frame.count))
        d.append(frame)
        LittleEndian.append(&d, UInt32(count))
        LittleEndian.append(&d, UInt32(sample.depthWidth))
        LittleEndian.append(&d, UInt32(sample.depthHeight))
        d.append(scheme)
        d.append(contentsOf: pack(sample.depth, rowLength: max(1, sample.depthWidth)))
        return d
    }

    /// The depth frame a packed body holds, or `nil` when the bytes are not
    /// one. Every length is checked against the bytes there are before
    /// anything is read by it or set aside for it.
    static func sample(from body: Data) -> PhoneDepthSample? {
        guard body.count >= 4 else { return nil }
        let frameLength = Int(LittleEndian.u32(body, body.startIndex))
        guard frameLength >= PhoneWire.headerByteCount,
              body.count - 4 - packedHeaderByteCount >= frameLength else { return nil }
        let frameStart = body.startIndex + 4
        guard case .depth(var sample)? = PhoneRecordingStream.message(
            fromFrame: body.subdata(in: frameStart ..< frameStart + frameLength)) else { return nil }
        let at = frameStart + frameLength
        let count = Int(LittleEndian.u32(body, at))
        let width = Int(LittleEndian.u32(body, at + 4))
        let height = Int(LittleEndian.u32(body, at + 8))
        guard body[at + 12] == scheme,
              count <= PhoneRecordingFile.maxFrameBytes / 2,
              body.endIndex - (at + packedHeaderByteCount) == count * 2,
              gridFits(width: width, height: height, in: count) else { return nil }
        sample.depthWidth = width
        sample.depthHeight = height
        sample.depth = unpack(body, from: at + packedHeaderByteCount, count: count, rowLength: max(1, width))
        return sample
    }

    /// Whether a grid of `width` by `height` fits in `count` samples, the
    /// product taken carefully, as the wire's own decoder takes it.
    private static func gridFits(width: Int, height: Int, in count: Int) -> Bool {
        guard width >= 0, height >= 0 else { return false }
        let (cells, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && cells <= count
    }

    /// A depth in meters as its count of millimeters. No reading is zero.
    private static func steps(_ meters: Float) -> UInt16 {
        guard meters.isFinite, meters > 0 else { return 0 }
        return UInt16(min(65535, (meters * stepsPerMeter).rounded()))
    }

    /// What a sample's neighbors predict for it: the median of the sample to
    /// its left, the one above, and the plane through those and the one
    /// between them. The first row follows the left, the first column the row
    /// above, and the first sample starts from zero.
    @inline(__always)
    private static func predicted(_ q: UnsafePointer<UInt16>, _ i: Int, _ x: Int, _ y: Int, _ rowLength: Int) -> Int32 {
        if x > 0, y > 0 {
            let a = Int32(q[i - 1]), b = Int32(q[i - rowLength]), c = Int32(q[i - rowLength - 1])
            return max(min(a, b), min(max(a, b), a + b - c))
        }
        if x > 0 { return Int32(q[i - 1]) }
        if y > 0 { return Int32(q[i - rowLength]) }
        return 0
    }

    /// The depths as two planes: the low byte of every sample's difference
    /// from its prediction, then the high bytes. A difference is folded so a
    /// small one of either sign is a small number, which leaves the high
    /// plane nearly all zeros.
    static func pack(_ depth: [Float], rowLength: Int) -> [UInt8] {
        let count = depth.count
        let q = depth.map(steps)
        var planes = [UInt8](repeating: 0, count: count * 2)
        q.withUnsafeBufferPointer { q in
            guard let base = q.baseAddress else { return }
            var x = 0, y = 0
            for i in 0..<count {
                // The difference wraps at 16 bits, and reading undoes the same wrap.
                let d = Int32(Int16(truncatingIfNeeded: Int32(base[i]) - predicted(base, i, x, y, rowLength)))
                let folded = UInt16(truncatingIfNeeded: (d << 1) ^ (d >> 31))
                planes[i] = UInt8(folded & 0xFF)
                planes[count + i] = UInt8(folded >> 8)
                x += 1
                if x == rowLength { x = 0; y += 1 }
            }
        }
        return planes
    }

    /// The depths two planes hold, in meters.
    static func unpack(_ data: Data, from start: Data.Index, count: Int, rowLength: Int) -> [Float] {
        var q = [UInt16](repeating: 0, count: count)
        var depth = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let low = start - data.startIndex, high = low + count
            q.withUnsafeMutableBufferPointer { q in
                guard let base = q.baseAddress else { return }
                var x = 0, y = 0
                for i in 0..<count {
                    let folded = Int32(bytes[low + i]) | (Int32(bytes[high + i]) << 8)
                    let d = (folded >> 1) ^ -(folded & 1)
                    base[i] = UInt16(truncatingIfNeeded: predicted(UnsafePointer(base), i, x, y, rowLength) + d)
                    x += 1
                    if x == rowLength { x = 0; y += 1 }
                }
            }
        }
        for i in 0..<count { depth[i] = Float(q[i]) / stepsPerMeter }
        return depth
    }
}

/// What a recording could not do while it was being written.
enum PhoneRecordingWriteError: Error, CustomStringConvertible {
    case folderExists(String)
    case cannotCreate(String)
    case video(String)
    /// The recording ended before the camera delivered a frame its video
    /// could take. Its folder has been removed.
    case noFrames

    var description: String {
        switch self {
        case .folderExists(let path): return "There is already a recording at \(path)."
        case .cannotCreate(let why): return "The recording could not be created: \(why)"
        case .video(let why): return "The recording's video could not be written: \(why)"
        case .noFrames: return "Nothing was recorded: the camera delivered no picture."
        }
    }
}

/// Writes a recording: the stream file, the video beside it, and the description.
///
/// Everything it is handed goes onto one serial queue, so the two files are
/// written by one thread in the order the calls were made, whichever threads
/// made them (the camera's frames arrive on one, the microphone's sound on
/// another). `@unchecked Sendable` asserts exactly that: the mutable state below
/// is touched only on `queue`, and the two counters read from outside sit behind
/// a lock.
///
/// The picture's size is known only when the first frame arrives, so the video
/// is opened then rather than at `init`. Opening it takes a tenth of a second
/// or more, and a camera does not wait: so a live writer opens the video off
/// the first picture it is offered and keeps none until the video is open.
/// The recording's first frame is the first one offered after that, and every
/// frame from there is contiguous. Opened inside the first frame's own write,
/// as it once was, the video stood in front of every frame behind it, and all
/// but the three allowed to wait were dropped.
///
/// A message handed over before the first frame is kept only when it says
/// something that still stands when the recording begins: the room's light, the
/// phone's state, a surface, a block of the room. Those are written with the
/// first frame, at its time, so a recording opens knowing them. Everything else
/// from before the first frame belongs to pictures the recording does not hold.
final class PhoneRecordingWriter: @unchecked Sendable {

    /// The folder being written.
    let folder: URL

    /// How many pictures may wait to be written before a live writer drops the
    /// next frame whole. A waiting picture holds one of the camera's own
    /// buffers, and the camera has only a few to lend.
    static let maxPicturesWaiting = 3

    private let queue = DispatchQueue(label: "dev.ollin.recording.writer", qos: .userInitiated)
    private let isRealTime: Bool
    private let framesPerSecond: Double
    private let wantsSound: Bool
    private let bitRate: Int?
    private let streamHandle: FileHandle
    /// A wait planted in front of the video's opening, for a test that has to
    /// see what a slow opening does to the frames that arrive during it.
    private let plantedOpeningDelay: TimeInterval

    // Touched only on `queue`.
    private var description: PhoneRecordingDescription
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var soundInput: AVAssetWriterInput?
    private var firstTime: Double?
    private var lastTime: Double?
    private var failure: String?
    private var isClosed = false
    /// What stood before the first frame, in the order it first arrived, to be
    /// written with that frame.
    private var standing: [StandingKey: PhoneMessage] = [:]
    private var standingOrder: [StandingKey] = []

    private enum StandingKey: Hashable {
        case light, state
        case plane(UUID), block(UUID)
    }

    /// Where a live writer's video stands. `closed` until the first picture is
    /// offered, `opening` while the video is being opened off it, `open` from
    /// then on (whether or not the opening worked: a failure is read on the
    /// queue, where it was set).
    private enum VideoGate { case closed, opening, open }

    private struct Counts {
        var frames = 0
        var dropped = 0
        var waiting = 0
        var gate = VideoGate.closed
        /// Each dropped frame: its capture time, why, and how late it came.
        var named: [(time: Double, reason: PhoneRecordingDropReason, late: Double)] = []

        mutating func drop(at time: Double, _ reason: PhoneRecordingDropReason, late: Double) {
            dropped += 1
            if named.count < PhoneRecordingFile.maxDroppedFramesNamed {
                named.append((time, reason, late))
            }
        }
    }
    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    /// How many frames both files hold so far.
    var frameCount: Int { counts.withLock { $0.frames } }
    /// How many frames were dropped whole so far.
    var droppedFrames: Int { counts.withLock { $0.dropped } }
    /// How many of the dropped frames were lost for each reason so far.
    var droppedFramesByReason: [PhoneRecordingDropReason: Int] {
        counts.withLock { state in
            state.named.reduce(into: [:]) { $0[$1.reason, default: 0] += 1 }
        }
    }

    /// Create the folder and open the stream file.
    ///
    /// `isRealTime` is how the phone writes: a frame that finds the video busy is
    /// dropped from both files. A writer that is not live (the Mac making a
    /// recording of a known scene) waits for the video instead, so it keeps
    /// every frame. `bitRate` names the video's bit rate in place of the one
    /// worked out from the picture's size.
    init(folder: URL, mode: PhoneCaptureMode, quarterTurnsCW: UInt8, device: String,
         started: Date = Date(), framesPerSecond: Double = 60, wantsSound: Bool = false,
         isRealTime: Bool = true, bitRate: Int? = nil,
         plantedOpeningDelay: TimeInterval = 0) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: folder.path) else {
            throw PhoneRecordingWriteError.folderExists(folder.path)
        }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw PhoneRecordingWriteError.cannotCreate(error.localizedDescription)
        }
        let streamURL = folder.appendingPathComponent(PhoneRecordingFile.streamName)
        guard manager.createFile(atPath: streamURL.path, contents: PhoneRecordingStream.fileHeader()),
              let handle = try? FileHandle(forWritingTo: streamURL) else {
            throw PhoneRecordingWriteError.cannotCreate("the stream file would not open")
        }
        _ = try? handle.seekToEnd()
        self.folder = folder
        self.streamHandle = handle
        self.isRealTime = isRealTime
        self.framesPerSecond = max(1, framesPerSecond)
        self.wantsSound = wantsSound
        self.bitRate = bitRate
        self.plantedOpeningDelay = plantedOpeningDelay
        let formatter = ISO8601DateFormatter()
        description = PhoneRecordingDescription(
            format: PhoneRecordingFile.formatVersion, mode: Int(mode.rawValue), modeName: mode.title,
            quarterTurnsCW: Int(quarterTurnsCW % 4), pictureWidth: 0, pictureHeight: 0,
            hasSound: false, started: formatter.string(from: started), device: device,
            isFinished: false, frameCount: 0, droppedFrames: 0, duration: 0,
            isMirrored: mode.isMirrored ? true : nil)
        // The description is on disk from the start, marked unfinished, so a
        // recording whose app was stopped mid-way still says what it is.
        try? description.write(to: folder.appendingPathComponent(PhoneRecordingFile.descriptionName))
    }

    // MARK: Appending

    /// One frame of the camera: its picture into the video and its record into
    /// the stream, or neither.
    ///
    /// The record's `frameIndex` is written by the writer, as the count of
    /// frames the video has taken, and its turn count is the recording's own.
    ///
    /// A live writer opens its video off the first picture offered and takes
    /// none until the video is open: those pictures are before the recording.
    /// From then on a frame that finds the writer already behind is dropped
    /// here, before it holds the camera's buffer, and named.
    func append(picture: CVPixelBuffer, camera: PhoneCameraSample) {
        if isRealTime {
            enum Step { case open, wait, take }
            let late = ProcessInfo.processInfo.systemUptime - camera.timestamp
            let step = counts.withLock { state -> Step in
                switch state.gate {
                case .closed:
                    state.gate = .opening
                    return .open
                case .opening:
                    return .wait
                case .open:
                    if state.waiting >= Self.maxPicturesWaiting {
                        state.drop(at: camera.timestamp, .writerBehind, late: late)
                        return .wait
                    }
                    state.waiting += 1
                    return .take
                }
            }
            switch step {
            case .wait:
                return
            case .open:
                let width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture)
                queue.async { [self] in
                    if !isClosed {
                        if plantedOpeningDelay > 0 { Thread.sleep(forTimeInterval: plantedOpeningDelay) }
                        openVideo(width: width, height: height)
                    }
                    counts.withLock { $0.gate = .open }
                }
                return
            case .take:
                let box = Unchecked(picture)
                queue.async { [self] in
                    counts.withLock { $0.waiting -= 1 }
                    write(picture: box.value, camera: camera, late: late)
                }
            }
            return
        }
        let box = Unchecked(picture)
        queue.async { [self] in write(picture: box.value, camera: camera, late: 0) }
    }

    /// Any other message, stamped with the time it was captured. A depth frame
    /// is written without its small JPEG, since the video holds the picture.
    ///
    /// Before the recording's first frame only what still stands is kept (the
    /// newest light and state, the newest of each surface and block), and it is
    /// written with that frame. `time` is not read for those.
    func append(_ message: PhoneMessage, at time: Double) {
        queue.async { [self] in
            guard !isClosed else { return }
            guard firstTime != nil else {
                hold(message)
                return
            }
            writeRecord(time: time, message)
        }
    }

    /// Keep a message from before the first frame if it says something that
    /// still stands when the recording begins. A newer one of the same thing
    /// replaces the older in its place, and a surface or a block that was
    /// retired is forgotten.
    private func hold(_ message: PhoneMessage) {
        let key: StandingKey
        var isRemoved = false
        switch message {
        case .light: key = .light
        case .state: key = .state
        case .plane(let plane): key = .plane(plane.id); isRemoved = plane.isRemoved
        case .sceneMesh(let block): key = .block(block.id); isRemoved = block.isRemoved
        default: return
        }
        if isRemoved {
            if standing.removeValue(forKey: key) != nil { standingOrder.removeAll { $0 == key } }
            return
        }
        if standing.updateValue(message, forKey: key) == nil {
            guard standingOrder.count < PhoneRecordingFile.maxStandingMessages else {
                standing.removeValue(forKey: key)
                return
            }
            standingOrder.append(key)
        }
    }

    /// A stretch of the microphone's sound, on the same clock as the frames.
    /// Ignored until the first frame has opened the video.
    func append(sound sampleBuffer: CMSampleBuffer) {
        let box = Unchecked(sampleBuffer)
        queue.async { [self] in
            // Sound from before the first frame is before the recording.
            guard !isClosed, failure == nil, firstTime != nil, let soundInput,
                  writer?.status == .writing, soundInput.isReadyForMoreMediaData else { return }
            if soundInput.append(box.value) {
                description.hasSound = true
            }
        }
    }

    /// Close both files and write the finished description. Returns it, or
    /// throws what went wrong with the video.
    func finish() async throws -> PhoneRecordingDescription {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                close { result in continuation.resume(with: result) }
            }
        }
    }

    /// Wait until everything handed over so far has been written. A test uses
    /// it to look at a recording that was never finished, the way a recording
    /// is left when its app is stopped mid-way.
    func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    // MARK: On the queue

    private func write(picture: CVPixelBuffer, camera: PhoneCameraSample, late: Double) {
        guard !isClosed, failure == nil else { return }
        if writer == nil {
            // A writer that is not live opens its video here, on its first
            // frame, and keeps that frame: nothing arrives while it waits.
            openVideo(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture))
        }
        guard failure == nil, let writer, let videoInput, let adaptor else { return }

        // A frame must be later than the one before it, or the video refuses it.
        if let lastTime, camera.timestamp <= lastTime {
            counts.withLock { $0.drop(at: camera.timestamp, .timeNotLater, late: late) }
            return
        }
        if firstTime == nil {
            // The session starts at the first frame's own time, so the video
            // opens on that frame and every later sample, picture or sound,
            // is placed by the clock the frames are stamped on.
            writer.startSession(atSourceTime: CMTime(
                seconds: camera.timestamp, preferredTimescale: PhoneRecordingFile.videoTimeScale))
        }
        if !isRealTime {
            // Not live: wait for the video rather than lose the frame.
            var waited = 0
            while !videoInput.isReadyForMoreMediaData, writer.status == .writing, waited < 20_000 {
                usleep(500)
                waited += 1
            }
        }
        let time = CMTime(seconds: camera.timestamp,
                          preferredTimescale: PhoneRecordingFile.videoTimeScale)
        let isReady = videoInput.isReadyForMoreMediaData
        guard isReady, adaptor.append(picture, withPresentationTime: time) else {
            let hasFailed = writer.status == .failed
            counts.withLock {
                $0.drop(at: camera.timestamp, hasFailed ? .videoFailed : .videoNotReady, late: late)
            }
            if hasFailed {
                failure = writer.error?.localizedDescription ?? "the video writer stopped"
            }
            return
        }
        // The video took the picture, so the record follows it.
        var record = camera
        record.frameIndex = UInt32(clamping: counts.withLock { $0.frames })
        record.quarterTurnsCW = UInt8(description.quarterTurnsCW)
        writeRecord(time: camera.timestamp, PhoneWire.encode(.camera(record)))
        counts.withLock { $0.frames += 1 }
        lastTime = camera.timestamp
        if firstTime == nil {
            firstTime = camera.timestamp
            // What stood before the recording began goes in with its first
            // frame, so the recording opens knowing it.
            for key in standingOrder {
                if let message = standing[key] { writeRecord(time: camera.timestamp, message) }
            }
            standing.removeAll()
            standingOrder.removeAll()
        }
    }

    /// One record into the stream. A frame longer than a wire frame can be is
    /// left out: no reader takes a record that long, and one written would end
    /// the recording there for all of them.
    private func writeRecord(time: Double, _ frame: Data) {
        guard frame.count <= PhoneRecordingFile.maxFrameBytes else { return }
        try? streamHandle.write(contentsOf: PhoneRecordingStream.record(time: time, frame: frame))
    }

    /// One message into the stream as a recording stores it: a depth frame
    /// packed and without its JPEG (the video holds the picture), anything
    /// else as its wire frame.
    private func writeRecord(time: Double, _ message: PhoneMessage) {
        guard let record = PhoneRecordingStream.record(time: time, message: message) else { return }
        try? streamHandle.write(contentsOf: record)
    }

    /// Open the video for pictures of this size, as far as it goes without a
    /// frame: the file, the encoder, the sound's track. The session itself
    /// starts on the first frame, at that frame's time.
    private func openVideo(width: Int, height: Int) {
        description.pictureWidth = width
        description.pictureHeight = height
        let url = folder.appendingPathComponent(PhoneRecordingFile.videoName)
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            // A second of pictures at most is lost if the app is stopped mid-way.
            writer.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)

            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitRate ?? Self.bitRate(
                    width: width, height: height, framesPerSecond: framesPerSecond),
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                // A picture that stands alone every half second, so a reader
                // asked for any frame decodes few to reach it, and no picture
                // that waits on a later one, so the file's order is time's order.
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((framesPerSecond / 2).rounded())),
                AVVideoAllowFrameReorderingKey: false,
            ]
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: compression,
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = isRealTime
            input.mediaTimeScale = PhoneRecordingFile.videoTimeScale
            // So a player shows it upright; the Mac turns the frames itself.
            input.transform = CGAffineTransform(
                rotationAngle: CGFloat(description.quarterTurnsCW) * .pi / 2)
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input, sourcePixelBufferAttributes: nil)
            guard writer.canAdd(input) else {
                failure = "the video track was refused"
                return
            }
            writer.add(input)

            if wantsSound {
                let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 96_000,
                ])
                sound.expectsMediaDataInRealTime = isRealTime
                if writer.canAdd(sound) {
                    writer.add(sound)
                    soundInput = sound
                }
            }

            guard writer.startWriting() else {
                failure = writer.error?.localizedDescription ?? "the video would not start"
                return
            }
            self.writer = writer
            self.videoInput = input
            self.adaptor = adaptor
        } catch {
            failure = error.localizedDescription
        }
    }

    private func close(_ completion: @escaping @Sendable (Result<PhoneRecordingDescription, Error>) -> Void) {
        guard !isClosed else {
            completion(.success(description))
            return
        }
        isClosed = true
        try? streamHandle.close()

        let (frames, dropped, named) = counts.withLock { ($0.frames, $0.dropped, $0.named) }
        description.frameCount = frames
        description.droppedFrames = dropped
        if let firstTime, let lastTime { description.duration = lastTime - firstTime }
        if let firstTime, !named.isEmpty {
            description.dropped = named.sorted { $0.time < $1.time }.map {
                PhoneRecordingDroppedFrame(time: $0.time - firstTime, reason: $0.reason.rawValue,
                                           late: $0.late)
            }
        }
        let descriptionURL = folder.appendingPathComponent(PhoneRecordingFile.descriptionName)

        guard frames > 0 else {
            // No frame was ever taken: there is nothing to play, so nothing is
            // left behind. The video, if it opened, is abandoned with the folder.
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: folder)
            completion(.failure(failure.map(PhoneRecordingWriteError.video) ?? PhoneRecordingWriteError.noFrames))
            return
        }
        guard let writer, failure == nil else {
            // The video failed part way: say so, and leave what was written,
            // its description marked unfinished.
            try? description.write(to: descriptionURL)
            completion(.failure(PhoneRecordingWriteError.video(failure ?? "the video stopped")))
            return
        }
        videoInput?.markAsFinished()
        soundInput?.markAsFinished()
        let finished = Unchecked(writer)
        let unfinished = description
        writer.finishWriting {
            let writer = finished.value
            guard writer.status == .completed else {
                try? unfinished.write(to: descriptionURL)
                completion(.failure(PhoneRecordingWriteError.video(
                    writer.error?.localizedDescription ?? "the video would not close")))
                return
            }
            var closed = unfinished
            closed.isFinished = true
            do {
                try closed.write(to: descriptionURL)
                completion(.success(closed))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// A copy of a sound buffer with its times moved from one clock to
    /// another, or `nil` when the buffer carries no timing to move.
    ///
    /// A microphone stamps its buffers on its own clock and a camera frame is
    /// stamped on the system's, so the phone converts each buffer before it is
    /// written, and the sound lands where the frames say it happened.
    static func restamped(_ sampleBuffer: CMSampleBuffer, from source: CMClock,
                          to destination: CMClock) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count) == noErr
        else { return nil }
        for index in timing.indices {
            if timing[index].presentationTimeStamp.isValid {
                timing[index].presentationTimeStamp = CMSyncConvertTime(
                    timing[index].presentationTimeStamp, from: source, to: destination)
            }
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMSyncConvertTime(
                    timing[index].decodeTimeStamp, from: source, to: destination)
            }
        }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: count, sampleTimingArray: &timing,
                sampleBufferOut: &copy) == noErr else { return nil }
        return copy
    }

    /// The bit rate a picture size is written at: about a tenth of a bit for
    /// every pixel of every frame, which keeps the grain of a wall, held to a
    /// range a phone's storage and its encoder both take.
    static func bitRate(width: Int, height: Int, framesPerSecond: Double) -> Int {
        let rate = Double(width * height) * framesPerSecond * 0.1
        return Int(min(max(rate, 2_000_000), 60_000_000))
    }
}

/// The stream file's numbers, little-endian like the wire's own.
private enum LittleEndian {
    static func append(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func append(_ d: inout Data, _ v: Double) {
        var le = v.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    static func u32(_ d: Data, _ i: Data.Index) -> UInt32 {
        UInt32(d[i]) | (UInt32(d[i + 1]) << 8) | (UInt32(d[i + 2]) << 16) | (UInt32(d[i + 3]) << 24)
    }

    static func f64(_ d: Data, _ i: Data.Index) -> Double {
        var bits: UInt64 = 0
        for byte in 0..<8 { bits |= UInt64(d[i + byte]) << UInt64(8 * byte) }
        return Double(bitPattern: bits)
    }
}

/// Carries a media object the compiler cannot vouch for across to the writer's
/// queue. The promise is the writer's: the object is handed over once and only
/// the queue touches it afterwards.
private struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
