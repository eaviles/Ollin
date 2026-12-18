import Foundation
import CoreServices

/// Watches one or more directories for file changes via FSEvents and reports the
/// changed paths, coalesced over a short debounce window.
///
/// It watches *directories* on purpose: editors save by writing a temp file and
/// renaming it over the original, which invalidates a file-descriptor watch but
/// shows up fine as a directory event.
package final class FileWatcher {
    private let paths: [String]
    private let debounce: TimeInterval
    private let onChange: @Sendable ([String]) -> Void

    private let queue = DispatchQueue(label: "studio.ollin.filewatcher")
    private var stream: FSEventStreamRef?
    /// What the system's stream holds in place of the watcher: an object of
    /// its own that the stream keeps alive, pointing weakly at the watcher. A
    /// stream handed the watcher's bare pointer calls into freed memory on
    /// the first change after the watcher is let go.
    private final class Relay {
        weak var watcher: FileWatcher?
        init(_ watcher: FileWatcher) { self.watcher = watcher }
    }
    private var pending: DispatchWorkItem?
    private var changed = Set<String>()

    package init(paths: [String], debounce: TimeInterval = 0.15, onChange: @escaping @Sendable ([String]) -> Void) {
        self.paths = paths
        self.debounce = debounce
        self.onChange = onChange
    }

    package func start() {
        // Already watching. A second stream would take the first one's place
        // in `stream` and leave it running where `stop()` cannot reach it,
        // still calling into this watcher after it is gone.
        guard stream == nil else { return }
        // The stream retains the relay for as long as it lives and lets go
        // of it when it is released, so the relay outlives every callback.
        let relay = Relay(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(relay).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<Relay>.fromOpaque(info).retain() }
                return info
            },
            release: { info in
                if let info { Unmanaged<Relay>.fromOpaque(info).release() }
            },
            copyDescription: nil)

        // C callback: no captures. The watcher is reached through the relay,
        // and one that is gone is simply not there.
        let callback: FSEventStreamCallback = { _, info, count, pathsPointer, _, _ in
            guard let info else { return }
            let relay = Unmanaged<Relay>.fromOpaque(info).takeUnretainedValue()
            guard let watcher = relay.watcher else { return }
            let paths = unsafeBitCast(pathsPointer, to: NSArray.self) as? [String] ?? []
            watcher.received(paths)
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,   // coalescing latency (s)
            // UseCFTypes makes `eventPaths` a CFArray of CFString (castable to
            // [String]); without it it's a C `char **` and the cast crashes.
            FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer))
        else {
            FileHandle.standardError.write(Data("Ollin: couldn't start file watcher\n".utf8))
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    /// A watcher let go while it is running stops with it.
    deinit {
        stop()
    }

    package func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// Called on `queue` for each FSEvents batch; coalesce + debounce, then fire.
    private func received(_ paths: [String]) {
        changed.formUnion(paths)
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let batch = Array(self.changed)
            self.changed.removeAll()
            self.onChange(batch)
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}
