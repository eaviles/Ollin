import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if !os(macOS)
import Photos
#endif

/// Where a take or a still goes, and the keeping of it once it is made.
///
/// A capture the sketch names a path for is a file at that path. One it names
/// no path for goes where the platform keeps such things: on a Mac a folder of
/// the person's own (`~/Movies/Ollin/`, `~/Pictures/Ollin/`), and on a phone
/// or a tablet the photo library, where a video or a picture is shared from.
/// A phone's capture is made in the app's temporary folder first and handed
/// to Photos whole, so nothing is kept twice. When Photos will not take it
/// (not allowed, no line in the app's property list to ask with, or a
/// failure of its own), it is kept in the app's own Documents folder
/// instead, never thrown away, and the sentence that says so is what the
/// recorder's `lastError` holds.
enum CaptureKeeping {

    /// Where a capture is meant to end up.
    enum Home: Equatable, Sendable {
        /// The file the capture is written to is where it stays.
        case file
        /// The file is a first stop, handed to the photo library once whole.
        case photos
    }

    /// A take or a still.
    enum Kind: Sendable {
        case video
        case picture

        var noun: String { self == .video ? "video" : "picture" }
    }

    /// Where a capture is written, and where it is headed.
    struct Target: Sendable {
        let url: URL
        let home: Home
    }

    // MARK: Paths

    /// A path the sketch named, as a file. On a Mac a path that is not
    /// absolute is read from the working directory, as every path a sketch
    /// writes is. A phone's working directory is the root of a disk nobody
    /// may write to, so there it is read from the app's own Documents folder,
    /// the one the Files app shows.
    static func resolved(_ path: String) -> URL {
        #if os(macOS)
        return URL(fileURLWithPath: path)
        #else
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return documents.appendingPathComponent(path)
        #endif
    }

    /// Where a capture the sketch named no path for goes.
    @MainActor
    static func defaultTarget(for sketch: Sketch, kind: Kind) -> Target {
        let name = baseName(for: sketch)
        #if os(macOS)
        // The home directory is read by name on a sandboxed platform, where the
        // property is not offered and the path is the container's own.
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let system: FileManager.SearchPathDirectory = kind == .video ? .moviesDirectory : .picturesDirectory
        let folder = (FileManager.default.urls(for: system, in: .userDomainMask).first
            ?? home.appendingPathComponent(kind == .video ? "Movies" : "Pictures"))
            .appendingPathComponent("Ollin", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Target(url: unused(name, kind == .video ? "mov" : "png", in: folder), home: .file)
        #else
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Ollin", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Target(url: unused(name, kind == .video ? "mov" : "png", in: folder), home: .photos)
        #endif
    }

    /// The sketch's own name and the moment, the way every capture is named.
    @MainActor
    static func baseName(for sketch: Sketch, at date: Date = Date()) -> String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(String(describing: type(of: sketch))) \(stamp.string(from: date))"
    }

    /// `name.ext` in `folder`, or with a count after the name when that is
    /// taken: two stills within a second are two files.
    static func unused(_ name: String, _ ext: String, in folder: URL) -> URL {
        var candidate = folder.appendingPathComponent(name).appendingPathExtension(ext)
        var count = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(name) \(count)").appendingPathExtension(ext)
            count += 1
        }
        return candidate
    }

    // MARK: Keeping

    /// Hand a finished movie to where it is headed. The completion runs on the
    /// main thread with where it went, or `nil` when it could not be kept at
    /// all, and the sentence to show when anything did not go as asked.
    @MainActor
    static func keep(movie target: Target,
                     completion: @escaping @MainActor (SessionRecorder.Destination?, String?) -> Void) {
        guard target.home == .photos else {
            completion(.file(target.url.path), nil)
            return
        }
        #if os(macOS)
        completion(.file(target.url.path), nil)
        #else
        addToPhotos(.video(target.url)) { refusal in
            guard let refusal else {
                completion(.photos, nil)
                return
            }
            let kept = moveToDocuments(target.url)
            completion(kept.map { .file($0.path) }, sentence(refusal, kind: .video, keptAt: kept))
        }
        #endif
    }

    /// Encode a still in the format its path names, off the main thread, and
    /// keep it. The completion runs on the main thread as `keep(movie:)`'s does.
    @MainActor
    static func keep(picture image: CGImage, as target: Target,
                     completion: @escaping @MainActor (SessionRecorder.Destination?, String?) -> Void) {
        guard let format = PictureFormat(forExtension: target.url.pathExtension) else {
            completion(nil, unwritable(target.url))
            return
        }
        let frame = StillImage(image: image)
        DispatchQueue.global(qos: .userInitiated).async {
            let data = format.encode(frame.image)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let data else {
                        completion(nil, "the frame could not be made into a \(format.name) picture")
                        return
                    }
                    keep(pictureData: data, as: target, completion: completion)
                }
            }
        }
    }

    @MainActor
    private static func keep(pictureData data: Data, as target: Target,
                             completion: @escaping @MainActor (SessionRecorder.Destination?, String?) -> Void) {
        guard target.home == .photos else {
            do {
                try FileManager.default.createDirectory(at: target.url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: target.url, options: .atomic)
                completion(.file(target.url.path), nil)
            } catch {
                completion(nil, "the picture could not be written to \(target.url.path) (\(error.localizedDescription))")
            }
            return
        }
        #if os(macOS)
        completion(nil, "the photo library is kept from a phone or a tablet")
        #else
        addToPhotos(.picture(data, target.url.lastPathComponent)) { refusal in
            guard let refusal else {
                completion(.photos, nil)
                return
            }
            let kept = unused(target.url.deletingPathExtension().lastPathComponent,
                              target.url.pathExtension, in: documents)
            do {
                try data.write(to: kept, options: .atomic)
                completion(.file(kept.path), sentence(refusal, kind: .picture, keptAt: kept))
            } catch {
                completion(nil, sentence(refusal, kind: .picture, keptAt: nil))
            }
        }
        #endif
    }

    /// A still's path with no extension is a PNG's.
    static func picturePath(_ url: URL) -> URL {
        url.pathExtension.isEmpty ? url.appendingPathExtension("png") : url
    }

    /// Why a still cannot be written at `url`, or `nil` when it can.
    static func unwritable(_ url: URL) -> String? {
        guard PictureFormat(forExtension: url.pathExtension) == nil else { return nil }
        return "a frame is saved as .png, .jpg, .heic, or .tiff, and \(url.lastPathComponent) is none of them"
    }

    /// One line in the console for a capture that was kept.
    static func announce(_ kept: SessionRecorder.Destination, what: String) {
        switch kept {
        case .photos: print("Ollin: \(what) went to Photos")
        case .file(let path): print("Ollin: \(what) was saved to \(path)")
        }
    }

    #if !os(macOS)

    // MARK: The photo library

    /// What is handed to Photos: a movie file, which Photos takes in place of
    /// copying, or a picture's encoded bytes and the name it was made under.
    private enum PhotosResource: Sendable {
        case video(URL)
        case picture(Data, String)
    }

    /// Why Photos did not take a capture.
    private enum Refusal {
        /// The person has not allowed it (or a profile on the device forbids it).
        case notAllowed
        /// The app carries no line in its property list to ask with, and a
        /// phone closes an app that asks without one.
        case noUsageLine
        /// Photos was allowed and failed on its own.
        case failed(String)

        /// Whether the person can change it in Settings.
        var isNotAllowed: Bool {
            if case .notAllowed = self { return true }
            return false
        }
    }

    /// Add `resource` to the photo library, asking first if nobody has been
    /// asked. Only the right to add is asked for: the sketch never reads the
    /// library. The completion runs on the main thread with `nil` when Photos
    /// took it.
    @MainActor
    private static func addToPhotos(_ resource: PhotosResource,
                                    completion: @escaping @MainActor (Refusal?) -> Void) {
        let lines = ["NSPhotoLibraryAddUsageDescription", "NSPhotoLibraryUsageDescription"]
        guard lines.contains(where: { Bundle.main.object(forInfoDictionaryKey: $0) != nil }) else {
            completion(.noUsageLine)
            return
        }
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            write(resource, completion: completion)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if status == .authorized || status == .limited {
                            write(resource, completion: completion)
                        } else {
                            completion(.notAllowed)
                        }
                    }
                }
            }
        default:
            completion(.notAllowed)
        }
    }

    /// The change itself, once Photos has said yes.
    private static func write(_ resource: PhotosResource,
                              completion: @escaping @MainActor (Refusal?) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            switch resource {
            case .video(let url):
                // Photos takes the file itself, so a take is never on the
                // phone twice.
                options.shouldMoveFile = true
                request.addResource(with: .video, fileURL: url, options: options)
            case .picture(let data, let name):
                options.originalFilename = name
                request.addResource(with: .photo, data: data, options: options)
            }
        }) { success, error in
            let reason = error?.localizedDescription ?? "no reason given"
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(success ? nil : .failed(reason)) }
            }
        }
    }

    /// The app's Documents folder: the one the Files app shows under the
    /// app's name when the app shares its files.
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Move a movie Photos would not take into the app's own files.
    private static func moveToDocuments(_ url: URL) -> URL? {
        let kept = unused(url.deletingPathExtension().lastPathComponent, url.pathExtension, in: documents)
        do {
            try FileManager.default.moveItem(at: url, to: kept)
            return kept
        } catch {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    /// The sentence a person reads when Photos did not take a capture: why,
    /// where it is instead, and, when the person can change it, how.
    private static func sentence(_ refusal: Refusal, kind: Kind, keptAt kept: URL?) -> String {
        let app = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "this app"
        let why: String
        switch refusal {
        case .notAllowed: why = "Photos is not allowed for \(app)"
        case .noUsageLine: why = "\(app) has no NSPhotoLibraryAddUsageDescription in its Info.plist to ask for Photos with"
        case .failed(let reason): why = "Photos could not take the \(kind.noun) (\(reason))"
        }
        guard let kept else { return "\(why), and the \(kind.noun) could not be kept in the app's own files either" }
        let shared = Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool == true
        let place = shared ? "the app's own files, which the Files app shows under \(app)"
                           : "the app's Documents folder, as \(kept.lastPathComponent)"
        let remedy = refusal.isNotAllowed ? ". Allow Photos for \(app) in Settings to save there" : ""
        return "\(why), so the \(kind.noun) was kept in \(place)\(remedy)"
    }

    #endif
}

/// A finished frame on its way to an encoder off the main thread. A
/// `CGImage` never changes once made, so handing it across is safe; the
/// annotation says so.
private struct StillImage: @unchecked Sendable {
    let image: CGImage
}

/// The format a still is written in, named by the extension of its path.
private enum PictureFormat: Sendable {
    case png
    case jpeg
    case heic
    case tiff

    init?(forExtension ext: String) {
        switch ext.lowercased() {
        case "png": self = .png
        case "jpg", "jpeg": self = .jpeg
        case "heic", "heif": self = .heic
        case "tif", "tiff": self = .tiff
        default: return nil
        }
    }

    var name: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .heic: return "HEIC"
        case .tiff: return "TIFF"
        }
    }

    private var type: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        case .tiff: return .tiff
        }
    }

    /// `image` encoded, carrying its color space, or `nil` if the system
    /// declines. A lossy format is written at the quality a camera keeps.
    func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, type.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        switch self {
        case .png:
            properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGSoftware: "Ollin"]
        case .tiff:
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFSoftware: "Ollin"]
        case .jpeg, .heic:
            properties[kCGImageDestinationLossyCompressionQuality] = 0.92
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFSoftware: "Ollin"]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
