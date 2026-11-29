import Foundation
import os

/// A headless browser as a GLSL compiler. WebGL compiles a shader synchronously,
/// so a page that compiles one and writes the result into its own DOM reports
/// through the browser's DOM dump; no server, no driver, no waiting on a promise.
///
/// The browser is waited on asynchronously, through its termination handler,
/// and its output goes to a file rather than a pipe. Both are load-bearing: a
/// blocking read on a pipe the browser's child processes still hold parked a
/// test-runner thread for good on a machine where the browser never exited, and
/// with the whole cooperative pool parked that way the run stalled until its
/// timeout. Nothing here blocks a thread, and a browser that hangs is killed.
package enum HeadlessBrowser {

    /// The browser to run, if one is installed: `OLLIN_CHROME` first, then the
    /// usual application paths.
    package static let executable: String? = {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["OLLIN_CHROME"], fm.isExecutableFile(atPath: env) {
            return env
        }
        let candidates = [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }()

    package static var isInstalled: Bool { executable != nil }

    package struct Failure: Error, CustomStringConvertible {
        package var description: String
        /// The browser did not exit on its own: its time ran out and it was
        /// stopped. A run that ends this way is worth one more try at a longer
        /// budget, since a machine that was merely busy will finish the second
        /// time and a page that truly hangs will not.
        ///
        /// Read from the clock that stopped it, never from how the browser
        /// left. A browser told to stop may die of the signal or catch it and
        /// exit with a status of its own, and the second reads as an ordinary
        /// exit: on a runner where it did that, six pages ran out their first
        /// ninety seconds together and none was tried again (2026-11-29).
        package var ranOutOfTime = false
    }

    /// The flags every run carries. No `--user-data-dir` on purpose: with one,
    /// the browser here dumped the DOM and then never exited. The keychain and
    /// password-store flags keep a fresh machine from raising a prompt nothing
    /// will answer. No virtual-time budget either: a page that decodes a
    /// picture holds the load event through an image element, which the dump
    /// waits for on its own, and the budget was measured to wait for a bitmap
    /// decode only two times in three.
    package static let baseFlags = ["--headless=new", "--no-first-run", "--no-default-browser-check",
                            "--disable-extensions", "--use-mock-keychain", "--password-store=basic",
                            "--enable-unsafe-swiftshader"]

    /// What the installed browser can do, found once: the flags that yield a
    /// WebGL2 context, or the reason none did. The GPU-backed run is tried first,
    /// then the software renderer for a machine without a GPU.
    package struct Capability: Sendable {
        package var flags: [String]?
        package var reason: String
        /// Wall-clock seconds the probe's own run took: one browser launch
        /// that compiles a trivial shader and writes a word into the DOM. It
        /// is this machine's floor for running any page at all, and it is what
        /// every other budget here is measured against.
        package var launchSeconds: TimeInterval = 0
    }

    package static let capability: Task<Capability, Never> = Task {
        guard isInstalled else { return Capability(flags: nil, reason: "no browser is installed") }
        var reasons: [String] = []
        for extra in [[], ["--use-angle=swiftshader"]] {
            let flags = baseFlags + extra
            do {
                let started = Date()
                let dom = try await dom(of: WebGLPage.compile(["#version 300 es\nprecision highp float;\nout vec4 o;\nvoid main() { o = vec4(1.0); }"]),
                                        flags: flags, timeout: 60)
                let launch = Date().timeIntervalSince(started)
                if text(of: "r0", in: dom) == "OK" {
                    // One line per run, so the machine's own number is in every
                    // log rather than only in the investigation that wanted it.
                    print(String(format: "web gate: the browser launched and compiled a shader in %.1fs here, "
                                 + "so no page waits less than %.0fs", launch, budget(0, launch: launch)))
                    return Capability(flags: flags, reason: "", launchSeconds: launch)
                }
                reasons.append("\(extra.joined(separator: " ")): \(text(of: "r0", in: dom) ?? "no report")")
            } catch {
                reasons.append("\(extra.joined(separator: " ")): \(error)")
            }
        }
        return Capability(flags: nil, reason: "the browser gave no WebGL2 context (\(reasons.joined(separator: "; ")))")
    }

    /// Whether the browser tests can run here. A test names this in its
    /// `.enabled` trait so a machine without a usable browser skips them with
    /// the reason in the log, rather than failing or waiting.
    package static func hasWebGL2() async -> Bool {
        await capability.value.flags != nil
    }

    /// How many pages one launch carries, as same-origin frames of one
    /// document. Eight on a browser with a GPU, where launching the browser is
    /// most of what a page costs (about five seconds here under a full run,
    /// against a second or two to draw a page), so a family of twenty cases
    /// that took twenty launches takes three. One under the software renderer,
    /// where drawing the page is the cost (a page that takes two seconds on a
    /// GPU has taken 230 s and 450 s on the runner) and the time limit has to
    /// stay the hang guard it is: eight such pages in one launch would need a
    /// budget no hang could be told from.
    package static var pagesPerLaunch: Int {
        get async {
            await capability.value.flags?.contains("--use-angle=swiftshader") == true ? 1 : 8
        }
    }

    /// How long a page may take here, given what the probe measured.
    ///
    /// `base` is what the work costs at a desk, which is the only number a
    /// test can honestly name: it knows its own page, not the machine reading
    /// it. The floor is eight times the probe's own launch, because a machine
    /// where merely starting the browser and compiling one shader takes N
    /// seconds is not going to draw a real page inside a desk's budget. The
    /// runner Ollin builds on has no GPU, so every pixel of a WebGL page is
    /// rasterized on the CPU: the same one-page test that takes 2.0s here has
    /// taken 229.7s and 450.9s there, in runs that passed. Measuring the
    /// machine beats naming a number, which would need a line per machine and
    /// would be wrong on the next one.
    ///
    /// The ceiling is there because the timeout's whole job is to fail a hang
    /// rather than park a test forever.
    package static func budget(_ base: TimeInterval, launch: TimeInterval) -> TimeInterval {
        min(600, max(base, launch * 8))
    }

    /// Loads `html` from a temporary file and returns the DOM once its scripts
    /// have run, with the flags the capability probe found.
    ///
    /// A run whose time ran out is tried once more with four times the budget.
    /// A slow machine is not a steady one: what is being waited on is wall
    /// clock, and the browser competes for the cores with the rest of the
    /// suite, so a page can land just under the line on one run and just over
    /// it on the next. A second attempt costs nothing where the first one
    /// passes, and a page that genuinely hangs still fails, twice, inside a
    /// bounded time.
    package static func dom(of html: String, timeout: TimeInterval = 90) async throws -> String {
        let capability = await capability.value
        guard let flags = capability.flags else {
            throw Failure(description: capability.reason)
        }
        let first = budget(timeout, launch: capability.launchSeconds)
        do {
            return try await dom(of: html, flags: flags, timeout: first)
        } catch let failure as Failure where failure.ranOutOfTime {
            return try await dom(of: html, flags: flags, timeout: min(900, first * 4))
        }
    }

    /// The run itself. The browser is killed after `timeout`, so a hang fails
    /// the call instead of parking anything; stdout goes to a file so a child
    /// process outliving the browser holds no pipe open.
    package static func dom(of html: String, flags: [String], timeout: TimeInterval,
                            browser: String? = executable) async throws -> String {
        guard let browser else { throw Failure(description: "no browser is installed") }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-web-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("page.html")
        try html.write(to: page, atomically: true, encoding: .utf8)
        let output = folder.appendingPathComponent("dom.html")
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw Failure(description: "could not create \(output.path)")
        }
        let handle = try FileHandle(forWritingTo: output)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: browser)
        process.arguments = flags + ["--dump-dom", page.absoluteString]
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice

        let stoppedByTheClock = OSAllocatedUnfairLock(initialState: false)
        let ending: (status: Int32, signaled: Bool) = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: (finished.terminationStatus,
                                                finished.terminationReason == .uncaughtSignal))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    stoppedByTheClock.withLock { $0 = true }
                    process.terminate()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 5) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        try? handle.close()

        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        guard !text.isEmpty else {
            throw Failure(description: String(format: "the browser wrote nothing (exit status %d, %.0fs allowed)",
                                              ending.status, timeout),
                          ranOutOfTime: ending.signaled || stoppedByTheClock.withLock { $0 })
        }
        return text
    }

    /// The text content of the element with `id`, with the DOM dump's escapes undone.
    package static func text(of id: String, in dom: String) -> String? {
        guard let attribute = dom.range(of: "id=\"\(id)\"") else { return nil }
        let rest = dom[attribute.upperBound...]
        guard let open = rest.range(of: ">"),
              let close = rest.range(of: "</", range: open.upperBound..<rest.endIndex) else { return nil }
        return unescape(String(rest[open.upperBound..<close.lowerBound]))
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// The two pages the gate uses: one that compiles and links a list of fragment
/// shaders, and one that draws a fragment shader across a row of pixels and
/// reads the bytes back.
package enum WebGLPage {

    /// Each shader lands in `<script id="sN">`, each verdict in `<pre id="rN">`:
    /// `OK`, or `FAIL` followed by the compiler's log.
    package static func compile(_ shaders: [String]) -> String {
        var html = "<!doctype html><html><body>\n"
        for (i, shader) in shaders.enumerated() {
            html += "<script type=\"text/plain\" id=\"s\(i)\">\(shader)</script>\n"
            html += "<pre id=\"r\(i)\">PENDING</pre>\n"
        }
        html += """
        <script>
        (function () {
          var count = \(shaders.count);
          function report(i, text) { document.getElementById('r' + i).textContent = text; }
          var gl = document.createElement('canvas').getContext('webgl2');
          if (!gl) { for (var i = 0; i < count; i++) report(i, 'FAIL no WebGL2 context'); return; }
          // The page's own fullscreen vertex stage, so a fragment that reads `uv` links.
          var vertexSource = '#version 300 es\\nout vec2 uv;\\nvoid main() {'
            + ' vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));'
            + ' gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); uv = vec2(p.x, 1.0 - p.y); }';
          for (var i = 0; i < count; i++) {
            var source = document.getElementById('s' + i).textContent;
            var fs = gl.createShader(gl.FRAGMENT_SHADER);
            gl.shaderSource(fs, source);
            gl.compileShader(fs);
            if (!gl.getShaderParameter(fs, gl.COMPILE_STATUS)) {
              report(i, 'FAIL compile\\n' + gl.getShaderInfoLog(fs));
              continue;
            }
            var vs = gl.createShader(gl.VERTEX_SHADER);
            gl.shaderSource(vs, vertexSource);
            gl.compileShader(vs);
            var program = gl.createProgram();
            gl.attachShader(program, vs);
            gl.attachShader(program, fs);
            gl.linkProgram(program);
            if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
              report(i, 'FAIL link\\n' + gl.getProgramInfoLog(program));
              continue;
            }
            report(i, 'OK');
          }
        })();
        </script>
        </body></html>
        """
        return html
    }

    /// Draws `fragment` over a `width` by 1 canvas and writes the pixels read back
    /// into `<pre id="r0">` as bytes, `r,g,b,a` per pixel joined by `;`. A failure
    /// to compile or link reports as the compile page does.
    package static func pixels(fragment: String, width: Int) -> String {
        """
        <!doctype html><html><body>
        <script type="text/plain" id="s0">\(fragment)</script>
        <pre id="r0">PENDING</pre>
        <script>
        (function () {
          function report(text) { document.getElementById('r0').textContent = text; }
          var canvas = document.createElement('canvas');
          canvas.width = \(width); canvas.height = 1;
          var gl = canvas.getContext('webgl2', { preserveDrawingBuffer: true, antialias: false, premultipliedAlpha: false });
          if (!gl) { report('FAIL no WebGL2 context'); return; }
          var vertexSource = '#version 300 es\\nvoid main() {'
            + ' vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);'
            + ' gl_Position = vec4(p, 0.0, 1.0); }';
          var vs = gl.createShader(gl.VERTEX_SHADER);
          gl.shaderSource(vs, vertexSource); gl.compileShader(vs);
          var fs = gl.createShader(gl.FRAGMENT_SHADER);
          gl.shaderSource(fs, document.getElementById('s0').textContent); gl.compileShader(fs);
          if (!gl.getShaderParameter(fs, gl.COMPILE_STATUS)) { report('FAIL compile\\n' + gl.getShaderInfoLog(fs)); return; }
          var program = gl.createProgram();
          gl.attachShader(program, vs); gl.attachShader(program, fs); gl.linkProgram(program);
          if (!gl.getProgramParameter(program, gl.LINK_STATUS)) { report('FAIL link\\n' + gl.getProgramInfoLog(program)); return; }
          gl.useProgram(program);
          gl.viewport(0, 0, \(width), 1);
          gl.drawArrays(gl.TRIANGLES, 0, 3);
          var bytes = new Uint8Array(\(width) * 4);
          gl.readPixels(0, 0, \(width), 1, gl.RGBA, gl.UNSIGNED_BYTE, bytes);
          var pixels = [];
          for (var i = 0; i < \(width); i++) pixels.push(Array.from(bytes.slice(i * 4, i * 4 + 4)).join(','));
          report(pixels.join(';'));
        })();
        </script>
        </body></html>
        """
    }

    /// The bytes a `pixels` page reported, one `[r, g, b, a]` per pixel.
    package static func bytes(from report: String) -> [[Int]] {
        report.split(separator: ";").map { $0.split(separator: ",").compactMap { Int($0) } }
    }
}
