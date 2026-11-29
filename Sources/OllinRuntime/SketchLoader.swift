import Foundation
import Ollin
import os

/// Compiles a sketch `.swift` file into a `.dylib` and loads the `Sketch`
/// instance out of it: the one file, or every file of the SwiftPM target it
/// sits in (`Scope`). Each `load()` produces a fresh dylib at a unique path, so
/// `dlopen` returns a new image rather than a cached one — that fresh-image swap
/// is the mechanism behind live reload, and the way the examples gallery embeds
/// a selected sketch.
///
/// It works because the host process (OllinLive, OllinExamples, or
/// OllinLiveCoding) and the compiled dylib resolve to the *same* `Sketch`: the
/// host links Ollin and
/// exports its symbols (`-export_dynamic`), and the dylib is compiled with
/// `-undefined dynamic_lookup` so its Ollin symbols bind to the host at load.
/// The cast across the `dlopen` boundary therefore succeeds.
public struct SketchLoader: Sendable {
    public let sketchPath: String

    /// How hard `swiftc` optimizes the sketch. `.speed` (`-O`) is the default:
    /// the compiled dylib runs at release speed whatever the host was built
    /// as, so a sketch that does real CPU work every frame (points displaced
    /// by noise, a particle system stepped on the CPU, geometry rebuilt per
    /// frame) draws under the live window at the rate a release build gets,
    /// rather than the several-times-slower `-Onone` picture the compiler's
    /// default would give. Measured under a release host on 50k points moved
    /// by six octaves of noise a frame: 35 ms optimized against 80 ms plain
    /// when the noise is the framework's (the host's own code, already
    /// optimized, does most of the work), and 52 ms against 1,170 ms when the
    /// noise is written in the sketch itself. `.none` (`-Onone`) is for
    /// debugging the sketch: an `assert` fires again and a crash's backtrace
    /// names every frame. The hosts expose it as `--no-optimize`.
    public var optimization: Optimization

    public enum Optimization: Sendable {
        /// `-O`: the release speed the sketch would get from `swift run -c release`.
        case speed
        /// `-Onone`: no optimization, for debugging the sketch.
        case none

        var flag: String {
            switch self {
            case .speed: return "-O"
            case .none: return "-Onone"
            }
        }
    }

    /// What a compile takes in besides the sketch file. `.file` (the default)
    /// is the one file and nothing else, which is what a host that compiles
    /// files it chose itself wants (the gallery's examples, the Guide's
    /// figures). `.target` compiles every file of the SwiftPM target the
    /// sketch sits in, under the target's Swift settings and with its
    /// declared resources where `Bundle.module` looks, so a sketch split into
    /// several files runs live as the package build runs it; a file in no
    /// package's target compiles alone, as under `.file`. The hosts that run
    /// what a person names use `.target`. See `SketchTarget`.
    public var scope: Scope

    public enum Scope: Sendable {
        /// The sketch file alone.
        case file
        /// Every file of the target the sketch file sits in, when it sits in one.
        case target
    }

    /// The moment the framework modules a compile reads must predate for the
    /// sketch to load into this process: the process's own start, so a module
    /// a build wrote while the window was open refuses the reload
    /// (`LoadError.frameworkRebuilt`). Set earlier only to test that refusal.
    package var launchedAt: Date = SketchLoader.processLaunch

    public init(sketchPath: String, optimization: Optimization = .speed, scope: Scope = .file) {
        self.sketchPath = sketchPath
        self.optimization = optimization
        self.scope = scope
    }

    /// What to compile: the file at `sketchPath`, or an in-memory buffer standing
    /// in for that file's content (the live-coding host's evaluate-on-command,
    /// where the editor buffer runs without being saved). A `.source` compile
    /// writes the text into the per-compile work directory under the sketch's own
    /// file name, so diagnostics carry the same file name and exact line numbers
    /// while the real file on disk stays untouched; the generated `Bundle.module`
    /// still points at `sketchPath`'s directory (or a target's resources), so
    /// co-located assets resolve. A target's other files compile from disk.
    public enum Input: Sendable {
        case file
        case source(String)
    }

    public enum LoadError: Error, CustomStringConvertible, Sendable {
        case unreadable(String)
        case noSketchClass(String)
        /// The package around a `.target` compile has a `Package.swift` that
        /// cannot be read; SwiftPM's own words.
        case packageUnreadable(String)
        case compileFailed(String)
        /// Something the sketch's target depends on cannot be built for a
        /// live run, in a sentence that names it (a target that is not
        /// Swift, a package that could not be fetched).
        case dependencyUnbuildable(String)
        case loadFailed(String)
        /// A framework module the compile read was written after this process
        /// started: a build replaced the framework under a running host, so the
        /// sketch was compiled against a framework this process is not, and
        /// loading it would crash the host. The module's name and when it was
        /// written. Nothing is loaded; a relaunch picks up the new framework.
        case frameworkRebuilt(module: String, at: Date)

        public var description: String {
            switch self {
            case .unreadable(let p): return "couldn't read sketch file: \(p)"
            case .noSketchClass(let p):
                return "no `class …: Sketch` declaration found in \(p)"
            case .packageUnreadable(let message): return message
            case .compileFailed(let log): return "compile failed —\n\(log)"
            case .dependencyUnbuildable(let message): return message
            case .loadFailed(let msg): return "load failed — \(msg)"
            case .frameworkRebuilt(let module, let date):
                return "The framework was rebuilt since this window opened (\(module) at "
                    + "\(date.formatted(date: .omitted, time: .standard))), so the edit was not "
                    + "loaded; relaunch to run it."
            }
        }
    }

    /// The directory holding this executable (`.build/debug` and friends). The
    /// sketch dylib is compiled against the Ollin module found from here (for
    /// type-checking only; the Ollin *symbols* resolve against this host process at
    /// load time). Where exactly the module and the C module maps sit relative to
    /// this depends on the build system; see `moduleSearchPaths()`.
    private var buildDir: String {
        (Bundle.main.executablePath! as NSString).deletingLastPathComponent
    }

    /// Compile + instantiate in one step, on the main actor. Convenience for
    /// callers already on the main thread (the initial load, the self-test); to
    /// keep the slow `swiftc` off the main thread, call `compile()` off-main and
    /// then `instantiate(dylibPath:)` on the main actor instead.
    @MainActor
    public func load() -> Result<Sketch, LoadError> {
        switch compile() {
        case .success(let dylibPath): return instantiate(dylibPath: dylibPath)
        case .failure(let error): return .failure(error)
        }
    }

    /// Compile the sketch into a fresh `.dylib` and return its path, the slow
    /// step (it shells out to `swiftc`). Safe to run **off the main thread**: it
    /// touches no main-actor state, so the host window keeps drawing the old
    /// sketch while this runs. Pair with `instantiate(dylibPath:)`.
    public func compile() -> Result<String, LoadError> {
        compile(.file)
    }

    /// `compile()`, but with the source selected by `input`: the file on disk, or
    /// an in-memory buffer compiled *as* that file (see `Input`).
    public func compile(_ input: Input) -> Result<String, LoadError> {
        // The modules the last compile read, checked before this one starts:
        // a framework rebuilt since launch refuses at once, without a compile
        // against module files a build may still be writing.
        if let rebuilt = Self.rebuiltModule(Self.lastLoadedModules.withLock { $0 }, since: launchedAt) {
            return .failure(rebuilt)
        }
        var source: String
        switch input {
        case .file:
            guard let text = try? String(contentsOfFile: sketchPath, encoding: .utf8) else {
                return .failure(.unreadable(sketchPath))
            }
            source = text
        case .source(let text):
            source = text
        }
        // A `#!/usr/bin/env ollin` hashbang line makes a sketch file directly
        // executable from the shell, but swiftc allows a hashbang only in a
        // main file and this compile is a library. Swapping the two marker
        // characters for `//` turns the line into a comment of identical
        // length, so every diagnostic keeps its exact line and column; the
        // modified text then compiles from the work dir like a buffer (see
        // below), leaving the file on disk untouched.
        let hasShebang = source.hasPrefix("#!")
        if hasShebang { source = "//" + source.dropFirst(2) }

        // The target the file sits in, when the scope asks for it: its other
        // files compile beside this one, under its settings.
        var target: SketchTarget?
        if scope == .target {
            do {
                target = try SketchTarget.containing(file: sketchPath)
            } catch {
                return .failure(.packageUnreadable(error.description))
            }
        }
        let thisFile = SketchTarget.resolved(sketchPath)
        let siblings = target?.swiftSources().filter { $0 != thisFile } ?? []
        // What the target imports besides the framework, built before it:
        // each a library of its own, compiled once and kept until its files
        // change, so a save to the sketch compiles the sketch and nothing else.
        var imports: [BuiltDependency] = []
        if let target {
            switch buildDependencies(of: target) {
            case .success(let built): imports = built
            case .failure(let error): return .failure(error)
            }
        }
        // The class the factory builds: declared in this file, or, in a
        // target, in one of its other files.
        guard let className = Self.sketchClassName(in: source) ?? siblings.lazy.compactMap({
            (try? String(contentsOfFile: $0, encoding: .utf8)).flatMap(Self.sketchClassName(in:))
        }).first else {
            return .failure(.noSketchClass(sketchPath))
        }

        // A unique token per load gives a fresh dylib *path* (so dlopen sees a
        // new image — it caches by path) and a fresh *module name* (so each
        // loaded version is a distinct mangled type; without it, every reload of
        // `HelloCircle` collides in the objc runtime and risks bad casts).
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let work = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinRuntime-\(token)")
        try? FileManager.default.createDirectory(
            atPath: work, withIntermediateDirectories: true)

        // A generated sibling file gives the dylib a stable C-ABI entry point that
        // builds the sketch — without touching (or even parsing beyond the class
        // name) the user's file. `@main` in the user file is harmless here.
        // `Sketch.init` is main-actor isolated, so the factory asserts main-actor
        // isolation (the host calls the C entry point from `instantiate`, which is
        // `@MainActor`) to construct it synchronously across the C boundary.
        let factoryPath = (work as NSString).appendingPathComponent("__OllinFactory.swift")
        // A `Bundle.module` resolving to the sketch's own folder, so a loaded
        // sketch reaches assets sitting beside it through `resource:in:.module`
        // (the per-example asset convention). A loose compile has no
        // SwiftPM-synthesized accessor, so without this `.module` doesn't even
        // compile — it binds to Ollin's *internal* one — and a font/image sketch
        // that bundles a resource can't load it. Pointed at the source directory,
        // a flat-directory `Bundle` finds the file by name.
        //
        // A target that declares resources gets the bundle the package build
        // would make instead: its resources laid out in the work directory as
        // the build lays them out (a processed folder flattened), as links back
        // to the files. The folder beside the sketch would miss everything
        // under a processed folder, since a bundle looks a name up at its top.
        var bundleDir = (sketchPath as NSString).deletingLastPathComponent
        if let target, target.declaresBundledResources {
            bundleDir = (work as NSString).appendingPathComponent("Resources")
            do {
                try target.linkResources(into: bundleDir)
            } catch {
                return .failure(.loadFailed("couldn't lay out the target's resources: \(error)"))
            }
        }
        // Both declarations are `nonisolated` and the address crosses the
        // isolation boundary as a plain integer, so the shim compiles in every
        // language mode and under a target's main-actor default isolation:
        // a pointer is not `Sendable`, which the Swift 6 mode a package asks
        // for refuses.
        let factory = """
        import Foundation
        import Ollin
        extension Bundle {
            nonisolated static let module: Bundle = Bundle(path: "\(escapedForSwiftLiteral(bundleDir))") ?? .main
        }
        @_cdecl("ollin_make_sketch")
        nonisolated public func ollin_make_sketch() -> UnsafeMutableRawPointer {
            let address = MainActor.assumeIsolated {
                UInt(bitPattern: Unmanaged.passRetained(\(className)()).toOpaque())
            }
            return UnsafeMutableRawPointer(bitPattern: address)!
        }
        """
        do {
            try factory.write(toFile: factoryPath, atomically: true, encoding: .utf8)
        } catch {
            return .failure(.loadFailed("couldn't write factory shim: \(error)"))
        }

        // A `.file` compile hands swiftc the real file, so diagnostics name the
        // path the user knows. A `.source` compile (and a hashbang file, whose
        // first line was neutralized above) writes the text into the work dir
        // under the same file name: line numbers match the original exactly
        // (identical line count), and the file *name* in a diagnostic still
        // matches the sketch, which is what an editor keys on to map errors.
        let sourceFile: String
        switch input {
        case .file where !hasShebang:
            sourceFile = sketchPath
        default:
            sourceFile = (work as NSString)
                .appendingPathComponent((sketchPath as NSString).lastPathComponent)
            do {
                try source.write(toFile: sourceFile, atomically: true, encoding: .utf8)
            } catch {
                return .failure(.loadFailed("couldn't write source buffer: \(error)"))
            }
        }

        let dylibPath = (work as NSString).appendingPathComponent("sketch.dylib")
        let tracePath = (work as NSString).appendingPathComponent("modules.json")
        var args = Self.compileArguments(
            dylibPath: dylibPath, moduleName: "OllinRuntimeSketch_\(token)",
            sources: [sourceFile] + siblings + [factoryPath], optimization: optimization,
            flags: (target?.compilerFlags(debug: optimization == .none) ?? [])
                + Self.importArguments(imports))
        args += moduleArguments()
        args += ["-emit-loaded-module-trace-path", tracePath]
        let result = Self.run("/usr/bin/xcrun", args)
        guard result.status == 0 else {
            let log = result.stderr.isEmpty ? result.stdout : result.stderr
            var message = Self.naming(imports, in: log.trimmingCharacters(in: .whitespacesAndNewlines))
            if let target, let note = Self.missingModuleNote(in: message, target: target) {
                message += "\n\n" + note
            }
            return .failure(.compileFailed(message))
        }
        // The framework modules this compile actually read, from the trace
        // the compiler wrote, and the ones its dependencies' compiles read: a
        // sketch built against a module newer than this process would load
        // into a host that does not match it.
        var read = Self.frameworkModules(inTrace: tracePath, under: moduleSearchPaths())
        for module in imports.flatMap(\.frameworkModules) where !read.contains(module) {
            read.append(module)
        }
        let loaded = read
        Self.lastLoadedModules.withLock { $0 = loaded }
        if let rebuilt = Self.rebuiltModule(loaded, since: launchedAt) {
            return .failure(rebuilt)
        }
        return .success(dylibPath)
    }

    /// When this process started, from the kernel's record of it; the moment
    /// of the first read if the kernel will not say.
    package static let processLaunch: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var request: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&request, u_int(request.count), &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// The framework module files the last compile in this process read.
    private static let lastLoadedModules = OSAllocatedUnfairLock<[String]>(initialState: [])

    /// The module files a compile's loaded-module trace names under the
    /// framework's search directories: the framework and whatever of its
    /// libraries the sketch imports, and never the SDK's modules. Empty when
    /// the trace is missing or unreadable. Both sides are compared through
    /// their symbolic links: the compiler names the real file, and a host run
    /// as `.build/debug/…` finds its directories through the link.
    package static func frameworkModules(inTrace path: String, under directories: [String]) -> [String] {
        guard let data = FileManager.default.contents(atPath: path),
              let trace = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modules = trace["swiftmodules"] as? [String] else { return [] }
        let roots = directories.map { directory -> String in
            let real = SketchTarget.resolved(directory)
            return real.hasSuffix("/") ? real : real + "/"
        }
        return modules.map(SketchTarget.resolved).filter { module in roots.contains { module.hasPrefix($0) } }
    }

    /// The first of `modules` written after `launch`, as the refusal that
    /// names it, or nil when every one predates it (or is gone).
    package static func rebuiltModule(_ modules: [String], since launch: Date) -> LoadError? {
        for path in modules {
            guard let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  written > launch else { continue }
            // `Ollin.swiftmodule/arm64-apple-macos.swiftmodule` in one build
            // layout, `Modules/Ollin.swiftmodule` in the other.
            let parent = (path as NSString).deletingLastPathComponent
            let file = parent.hasSuffix(".swiftmodule") ? parent : path
            let name = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
            return .frameworkRebuilt(module: name, at: written)
        }
        return nil
    }

    /// A sentence for a compile that failed on a module the package could
    /// have given it, or `nil` when the failure is anything else: a target of
    /// the package the sketch's target does not list among its dependencies,
    /// or a dependency the manifest holds for other platforms only. Either
    /// would otherwise read as a missing install.
    static func missingModuleNote(in log: String, target: SketchTarget,
                                  manifest: SketchTarget.Manifest? = nil) -> String? {
        guard let match = log.range(of: #"no such module '[^']+'"#, options: .regularExpression) else {
            return nil
        }
        let module = String(log[match].dropFirst("no such module '".count).dropLast())
        if let link = target.links.first(where: { SketchTarget.identifier($0.name) == module }),
           !link.appliesHere {
            return "\(module) is a dependency of the target \(target.name) in Package.swift on "
                + "\(link.platforms.joined(separator: ", ")) only, so it is not built on the Mac."
        }
        let manifest = manifest ?? (try? SketchTarget.Manifest.read(root: target.packageRoot))
        guard target.links.allSatisfy({ SketchTarget.identifier($0.name) != module }),
              manifest?.targets.contains(where: { $0.moduleName == module }) == true else { return nil }
        return "\(module) is a target of this package, and the target \(target.name) does not list it "
            + "under `dependencies:` in Package.swift."
    }

    /// The `swiftc` line a sketch compile starts from, before the module search
    /// paths: the dylib to emit, the per-load module name, the sources, the
    /// optimization level, and the linker flags. Pure, so a test can read it.
    ///
    /// `-undefined dynamic_lookup` (and *no* `-lOllin`) leaves Ollin symbols
    /// unresolved at link time so they bind to the host process at `dlopen`,
    /// keeping one shared copy of `Sketch` across the boundary. The
    /// optimization flag is always spelled out: `swiftc`'s own default is
    /// `-Onone`, and a sketch compiled that way ran its CPU work several
    /// times slower under the live window than under a release build.
    ///
    /// `-wmo` puts the sources (the sketch, a target's other files, and the
    /// factory shim) through one frontend job. Without it the driver starts one job per file, and
    /// each loads the framework's module on its own, which is most of what a
    /// small sketch's compile costs. Measured here on the loader's own line:
    /// a 20-line sketch went from 1.00 s to 0.57 s plain and 0.95 s to 0.61 s
    /// optimized, a 470-line one from 0.96 s to 0.74 s and 1.48 s to 1.09 s.
    ///
    /// `flags` are a target's own Swift settings (`SketchTarget.compilerFlags`),
    /// which go after the level so a target's unsafe flags are read last.
    static func compileArguments(dylibPath: String, moduleName: String,
                                 sources: [String],
                                 optimization: Optimization,
                                 flags: [String] = []) -> [String] {
        var args = [
            "swiftc", "-emit-library", "-o", dylibPath,
            "-module-name", moduleName,
            optimization.flag, "-wmo",
        ]
        args += flags
        args += sources
        args += ["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"]
        return args
    }

    /// Type-check a source that is not a sketch, against the same modules a
    /// sketch compile sees. For a library file (an extension's starter, say),
    /// which has no `Sketch` subclass to build and nothing to run, this is the
    /// whole honest check: does it still compile against the framework on this
    /// machine. No dylib is produced and nothing is linked, so it is a fraction
    /// of a compile. Safe to run off the main thread.
    ///
    /// The text is written into a work directory under `fileName`, so a
    /// diagnostic names the file the caller knows and keeps its exact line.
    public func typecheck(_ source: String, fileName: String) -> Result<Void, LoadError> {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let work = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinRuntime-check-\(token)")
        try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        let sourceFile = (work as NSString).appendingPathComponent(fileName)
        do {
            try source.write(toFile: sourceFile, atomically: true, encoding: .utf8)
        } catch {
            return .failure(.loadFailed("couldn't write source buffer: \(error)"))
        }
        defer { try? FileManager.default.removeItem(atPath: work) }

        var args = [
            "swiftc", "-typecheck", "-parse-as-library",
            "-module-name", "OllinRuntimeCheck_\(token)",
            sourceFile,
        ]
        args += moduleArguments()
        let result = Self.run("/usr/bin/xcrun", args)
        guard result.status == 0 else {
            let log = result.stderr.isEmpty ? result.stdout : result.stderr
            return .failure(.compileFailed(log.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return .success(())
    }

    /// The compiler arguments a code-completion request over this sketch needs
    /// (`CodeCompleter.open`): the same modules a compile sees, so every
    /// framework name completes, plus what the service does not infer for
    /// itself. `swiftc` finds the SDK on its own; the service is handed it.
    /// The module name is spelled out for the same reason the compile spells
    /// its own: a single file called `Sketch.swift` would otherwise name its
    /// module `Sketch`, and the class the sketch extends would resolve to the
    /// module instead of the type. `-parse-as-library` matches the compile,
    /// where the factory shim beside the sketch makes it a library anyway.
    /// `sourceFile` is the path the buffer stands for, which the request also
    /// names; it need not exist, since the text travels with the request.
    public func completionArguments(sourceFile: String) -> [String] {
        var args = ["-sdk", Self.sdkPath, "-parse-as-library", "-module-name", "OllinRuntimeCompletion"]
        args += moduleArguments()
        args.append(sourceFile)
        return args
    }

    /// The SDK `swiftc` would pick on its own, asked once per process.
    private static let sdkPath: String = {
        let result = run("/usr/bin/xcrun", ["--show-sdk-path"])
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    /// The module arguments every compile against the framework needs.
    ///
    /// `-I` the dirs holding `Ollin.swiftmodule` (so `import Ollin` type-checks)
    /// and the C targets' clang module maps that `import Ollin` pulls in
    /// (`CLibtess2` / `CClipper2` / `COllinShaders`). Discovered across both
    /// build layouts; see `moduleSearchPaths()`. Without them the compile fails
    /// with "no such module 'Ollin'" or "missing required modules".
    /// One build layout does not put its C module maps anywhere `-I` can find
    /// them, so they are named outright; see `explicitModuleMaps()`.
    func moduleArguments() -> [String] {
        var args: [String] = []
        let named = explicitModuleMaps()
        // A module named outright must not also be reachable through a search path,
        // or clang sees it declared twice and refuses the whole compile with
        // "umbrella for module ... already covers this directory". Only some C
        // targets get collected into the generated directory, so the ones that do
        // are skipped by name and the rest still travel as search paths.
        let alreadyNamed = Set(named.map {
            ((($0 as NSString).lastPathComponent) as NSString).deletingPathExtension
        })
        for path in moduleSearchPaths() where !alreadyNamed.contains(moduleName(declaredIn: path) ?? "") {
            args.append(contentsOf: ["-I", path])
        }
        for path in named {
            args.append(contentsOf: ["-Xcc", "-fmodule-map-file=\(path)"])
        }
        return args
    }

    /// `dlopen` the compiled dylib and build the `Sketch` from its factory entry
    /// point. **Runs on the main actor**: `Sketch.init` is main-actor isolated, so
    /// the factory's `MainActor.assumeIsolated` requires this to be called on the
    /// main thread. `dlopen`/`dlsym` are cheap, so confining this step costs
    /// nothing while `compile()` stays off-main.
    @MainActor
    public func instantiate(dylibPath: String) -> Result<Sketch, LoadError> {
        // This process compiles sketch files, so its command line is its own:
        // unless the host has said which words are the sketch's, none are
        // (`Sketch.launchFiles`). Before the factory runs, since a stored
        // property of the sketch may read the list as the object is made.
        OllinApp.claimCommandLineForHost()
        guard let handle = dlopen(dylibPath, RTLD_NOW) else {
            return .failure(.loadFailed(String(cString: dlerror())))
        }
        guard let sym = dlsym(handle, "ollin_make_sketch") else {
            return .failure(.loadFailed("factory symbol `ollin_make_sketch` not found"))
        }
        typealias Factory = @convention(c) () -> UnsafeMutableRawPointer
        let make = unsafeBitCast(sym, to: Factory.self)
        let object = Unmanaged<AnyObject>.fromOpaque(make()).takeRetainedValue()
        guard let sketch = object as? Sketch else {
            return .failure(.loadFailed("loaded object is not an Ollin.Sketch"))
        }
        return .success(sketch)
    }

    /// The `-I` directories the sketch compile needs: the one holding
    /// `Ollin.swiftmodule` (so `import Ollin` type-checks) and the C targets'
    /// `module.modulemap` dirs that `import Ollin` pulls in. Discovered, not
    /// assumed, because the build layout differs by build system:
    ///
    /// - **Classic SwiftPM build:** everything sits next to the executable, at
    ///   `<bin>/Modules/Ollin.swiftmodule` and `<bin>/<C>.build/module.modulemap`.
    /// - **Xcode/Swift build system:** `Ollin.swiftmodule` is directly in `<bin>`
    ///   (`.build/out/Products/Debug`), while the C module maps live under the
    ///   index-store build at `.build/index-build/<triple>/debug/<C>.build/`, so
    ///   the classic `<bin>`-only scan finds neither and the compile fails with
    ///   "no such module 'Ollin'".
    ///
    /// Each *layout root* follows the same classic shape (an optional `Modules/`
    /// for the Swift modules, plus `<C>.build/module.modulemap` children for the C
    /// targets, with `Ollin.swiftmodule` possibly sitting in the root itself). We
    /// collect from `<bin>` and from each `index-build/<triple>/debug`, taking
    /// whichever exist; a classic build (no index-build) just uses `<bin>`.
    ///
    /// One more source sits outside the build tree entirely: a vendored C target
    /// with a *checked-in* module map (`External/<Target>/include/module.modulemap`)
    /// is compiled straight from the source tree, so no generated map ever lands
    /// under a `*.build` dir. A sketch importing a satellite whose swiftmodule
    /// depends on one (the physics library's rigid side, say) needs that map on
    /// the search path, so those `include/` dirs are collected from the package
    /// root, the `.build` directory's parent.
    func moduleSearchPaths() -> [String] {
        let fm = FileManager.default
        var dirs: [String] = []
        func add(_ dir: String) {
            var isDir: ObjCBool = false
            if !dirs.contains(dir), fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                dirs.append(dir)
            }
        }

        var roots = [buildDir]
        if let buildRoot = dotBuildDirectory() {
            let indexBuild = (buildRoot as NSString).appendingPathComponent("index-build")
            for triple in (try? fm.contentsOfDirectory(atPath: indexBuild)) ?? [] {
                roots.append(((indexBuild as NSString).appendingPathComponent(triple) as NSString)
                    .appendingPathComponent("debug"))
            }
            let external = ((buildRoot as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("External")
            for name in (try? fm.contentsOfDirectory(atPath: external)) ?? [] {
                let include = ((external as NSString).appendingPathComponent(name) as NSString)
                    .appendingPathComponent("include")
                if fm.fileExists(atPath: (include as NSString).appendingPathComponent("module.modulemap")) {
                    add(include)
                }
            }
        }

        for root in roots {
            // The Swift module: in a `Modules/` subdir (classic / index-build) or
            // directly in the root (the Xcode build system's product dir).
            let modules = (root as NSString).appendingPathComponent("Modules")
            if fm.fileExists(atPath: (modules as NSString).appendingPathComponent("Ollin.swiftmodule")) { add(modules) }
            if fm.fileExists(atPath: (root as NSString).appendingPathComponent("Ollin.swiftmodule")) { add(root) }
            // C module maps: a `module.modulemap` that's a *direct* child of a
            // `*.build` dir is a C target's (the Swift targets keep theirs a level
            // deeper under `include/`), so matching direct children selects exactly
            // the C targets, and a new C target needs no change here.
            for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where name.hasSuffix(".build") {
                let dir = (root as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: (dir as NSString).appendingPathComponent("module.modulemap")) { add(dir) }
            }
        }
        return dirs
    }

    /// Walk up from the executable's directory to the enclosing `.build` directory
    /// (the SwiftPM build root), or `nil` if it isn't under one.
    /// C module maps that have to be named one by one rather than searched for.
    ///
    /// `-I` finds a clang module only when the directory holds a file called exactly
    /// `module.modulemap`, which is how the classic build layout writes them. The
    /// Xcode build system instead collects every target's map into one
    /// `GeneratedModuleMaps` directory and names each after its target
    /// (`CClipper2.modulemap`, `COllinShaders.modulemap`, …), where no amount of
    /// `-I` will ever find them: the compile fails with "missing required modules"
    /// even though the maps are right there. That layout is what a plain `swift
    /// build` produces on this toolchain, which is why every host that compiles a
    /// sketch (the Guide figures, `OllinLive`, the gallery, `ollin`) could stop
    /// working after a clean with nothing obviously wrong. Naming them outright is
    /// what the real build does too.
    func explicitModuleMaps() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        // The products dir is `<root>/Products/<config>`, so the intermediates sit
        // two levels up. Derived from where this executable actually is rather than
        // from an assumed `.build`, which is what makes it work from a checkout laid
        // out any other way.
        var roots: [String] = []
        let productsParent = ((buildDir as NSString).deletingLastPathComponent as NSString)
            .deletingLastPathComponent
        roots.append((productsParent as NSString).appendingPathComponent("Intermediates.noindex"))
        if let dotBuild = dotBuildDirectory() {
            roots.append(((dotBuild as NSString).appendingPathComponent("out") as NSString)
                .appendingPathComponent("Intermediates.noindex"))
        }
        for root in roots {
            let dir = (root as NSString).appendingPathComponent("GeneratedModuleMaps")
            for name in (try? fm.contentsOfDirectory(atPath: dir))?.sorted() ?? []
            where name.hasSuffix(".modulemap") {
                let path = (dir as NSString).appendingPathComponent(name)
                if !out.contains(path) { out.append(path) }
            }
        }
        return out
    }

    /// The module a search directory would contribute, read from the
    /// `module.modulemap` it holds, or `nil` if it holds none (a Swift module
    /// directory, which never collides).
    func moduleName(declaredIn dir: String) -> String? {
        let map = (dir as NSString).appendingPathComponent("module.modulemap")
        guard let text = try? String(contentsOfFile: map, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "module" { return String(parts[1]) }
        }
        return nil
    }

    private func dotBuildDirectory() -> String? {
        var dir = buildDir
        while !dir.isEmpty, dir != "/" {
            if (dir as NSString).lastPathComponent == ".build" { return dir }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { break }
            dir = parent
        }
        return nil
    }

    /// Escape a string so it's safe to splice into a Swift `"…"` literal in the
    /// generated factory (backslashes and quotes). Filesystem paths can in
    /// principle contain either.
    func escapedForSwiftLiteral(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The name of the first `class …: Sketch` in the source (allowing a leading
    /// `final` and trailing protocol conformances after `Sketch`). Comments and
    /// string literals are not read, so a class a doc comment or a template
    /// string names is not taken for the file's own.
    package static func sketchClassName(in source: String) -> String? {
        SketchDeclarations(source).classes.first?.name
    }

    /// Run a process to completion, draining stdout and stderr concurrently so a
    /// verbose compiler error can't fill a pipe buffer and deadlock us.
    static func run(_ launchPath: String, _ args: [String])
        -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return (-1, "", "couldn't launch \(launchPath): \(error)")
        }
        // Drained on `drain` while we block reading stderr below; `drain.sync {}`
        // establishes the happens-before before we read it, so the concurrent
        // write is safe — which is what `nonisolated(unsafe)` vouches for.
        nonisolated(unsafe) var outData = Data()
        let drain = DispatchQueue(label: "ollin.subprocess.stdout")
        drain.async { outData = outPipe.fileHandleForReading.readDataToEndOfFile() }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        drain.sync {}   // ensure stdout finished reading
        return (process.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? "")
    }
}
