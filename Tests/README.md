# The test suite

`Scripts/test.sh` runs everything here, and it runs a few suites in phases of
their own. This page says why, so that placing a new test is a decision rather
than something re-derived from a failure six months from now.

## Running it

```sh
Scripts/test.sh <Suite>     # one suite, seconds; also the isolation rerun
Scripts/test.sh quick       # the sub-minute pass (no GPU snapshots, no nested builds)
Scripts/test.sh shard       # the whole suite, OllinTests split across processes
Scripts/test.sh             # the whole suite, one process per phase
Scripts/test.sh milestone   # the whole suite plus the five signed-bundle builds
Scripts/test.sh ci          # the runner's own recipe, on one machine
Scripts/test.sh ci 2/3      # one machine's share of it, as build.yml runs it (or: ci rest)
Scripts/test.sh tsan        # the non-GPU targets under Thread Sanitizer, a second build
Scripts/test.sh coverage    # the shard run and the hosts' gates under code coverage
Scripts/host-gates.sh       # the host apps' own headless gates (--all adds the gallery's)
```

The whole suite takes many minutes, so run it in the background or with an
explicit long timeout, never as a plain foreground call. `Scripts/shard-tests.sh`
carries the mechanism behind `shard` and what it measured.

The runner spreads the same recipe over four machines that each restore one
build: `ci 1/3`, `ci 2/3`, and `ci 3/3` are the shards of OllinTests, three to
a machine, and `ci rest` is every other target behind the suites that need a
machine to themselves. The runner's build holds every target in one bundle, so
`ci rest` deals the other targets into three shards there too; a desk's build
has a bundle per target, and there it runs them under one `swift test`. A share
never builds, so run `swift build --build-tests` before trying one at a desk.
`.github/workflows/build.yml` says why the suite is spread over machines
rather than processes.

Filters and skips are unanchored regexes over the full test ID, so write
`OllinTests.SnapshotTests` and never a bare `SnapshotTests`, which also matches
`OllinPhysicsTests.PhysicsSnapshotTests` and silently drops 46 real tests.

Three suites read the machine they run on rather than a device of their own, and
fail on a desk that is asleep. `ScreenCaptureTests` needs the screen unlocked,
since ScreenCaptureKit lists no displays behind the lock screen. The tests that
start the live audio engine (`TransportMuteTests`, `MIDIRecordingTests`) need the
default output device awake: with the lid closed and a display's speakers as
the output, the engine starts late or not at all and they fail after about a
minute. Both pass on the runner and on an awake desk; rerun them there before
reading anything into a red.

A machine whose GPU cannot be trusted with ray-traced shadows sets `OLLIN_NO_TRACED_SHADOWS=1` in its environment, and `Scripts/test.sh` then switches ray tracing off for the whole run (`OLLIN_NO_RAY_TRACING=1`). That is the run a machine without ray tracing already makes: every test that needs it is gated on `Snapshot.hasRaytracing`, which reads that variable, and reports as skipped, while the rest take the rasterized paths. The script says so before it starts. A green run there has not checked the traced paths, so a change to them is checked on another machine or on the runner's pull-request build, which has no ray tracing either and says the same. A new test that renders a point or area caster and compares it with a traced reference takes that gate like the others; one that does not need the traced picture runs everywhere unchanged.

## The one rule behind the phases

**A suite that measures the outside world against a clock, or that holds a
device or a name only one process can have, runs on a quiet machine.** Everything
else runs together.

That is the whole rule. The lists at the top of `Scripts/test.sh` are its cases,
and every one of them is there because a run failed on it.

**`sensitive`, the wall-clock and device suites.** `DataFeedTests` counts polls
per elapsed second. `ListeningTests` waits on the system speech stack.
`FrameSourceTests` and `ModelTrackerTests` want the Vision compute device.
`SpatialVideoTests` is here for a different reason than the rest: its stereo
HEVC readback goes through the hardware video decoder, and under a full parallel
run that wait has wedged indefinitely rather than failing. `PhoneMediaTests` sits beside
it for the same decoder: it holds `PhonePictureRoundTripTests`, which decodes the phone's
pictures, and `PhoneRecordingTests`, which writes a recording's video and reads every
frame of it back, with the suites that write a recording to ask something else of it
(`PhoneSurfaceTests`, `PhoneRecordingWriterTests`, `PhoneDepthSurfaceTests`). They are
nested in one serialized suite because they cannot run at
once inside their own target either: the first drives a sender that closes after two
seconds without a frame, and the second holds the main actor longer than that. `DataFeedTests` keeps
its place even though the two rules below kill most of what looks like load: its
last test loads through the real system rather than a stub, and that load timed
out inside a batch of every target at once with both rules already applied.

**`loopback`, the suites that talk to a real system service.** They send a clock
train or a frame out through Core MIDI, the Link session's socket, the laser's
stand-in DAC, or a Syphon server, and measure what arrives against a window.
Beside a full run they starve: the timecode clock's one-second window closed
before its probe ran, and the tempo clock read no tempo at all (2026-09-08, run
34248343439, both in the third process at minute ten); a published Syphon source
travels through the machine's notification daemon and took longer than the
thirty seconds its test waits to surface (2026-10-12, run 38287439739, in the
same third process). Run alone they take seconds.

**`crowded`, the suites that cannot share the machine with the drawing shards.**
`PushFeedTests` drives a real local HTTP server and measures what arrives against
deadlines; beside the shards its tasks resumed so late that seven of them expired
together at three minutes on a stopwatch none of them got to read (2026-09-09,
run 34299549773). `MaterialSourceTests` spawns a `swiftc` to typecheck the source
it prints, which is a minute of compiler on a quiet machine and neither finished
nor useful on a busy one. `PhoneTouchTests` is here for a combination no other
suite has: it is the one `@MainActor` suite carrying a per-test time limit, and a
main-actor hop is measured inside the test's own window, so its seventeen tests
wait on one actor while every drawing test in the phase holds it. The work itself
is 0.012 s on a quiet machine; the phase ran 255 s on 2026-09-14 and passed, then
563 s on the next commit with all seventeen failing together at 527 s against a
one-minute limit, having done nothing. One test of `MQTTSessionTests` is here on
its own, `theHeartbeatKeepsAQuietLineOpen`: it holds a line to a broker in the
same process open on a one-second heartbeat, and the client gives a line up for
gone when it has heard nothing for a beat and a half. In a shard whose tasks
resumed ten minutes late an answer was that late somewhere on its way (which side
stalled the count alone does not say), the client dialed again, and the test
counted two and three connections where it wants one (2026-12-18, run 50341915600,
twice running: 629 s and 794 s for a test that waits six). The rest of the suite
waits on deadlines of its own and only waits longer.

A second suite repeated it on 2026-11-30 (run 46527126485): nine tests over
staged values, main-actor bound because the type they read is, failed together
at 910 s against the same one-minute limit. That suite lost its limit, which
timed nothing but the queue, and preflight now refuses the combination: a file
under `Tests/` that names both `@MainActor` and a `timeLimit` passes only when
its suite is on this list.

**`runner`, which is a skip list rather than a phase.** What a CI runner cannot
do at all: the snapshot references are recorded on a developer's GPU and the
runner's paravirtual one anti-aliases differently, Vision reports no compute
device there (optical flow, the segmenter's live wiring), screen capture is
permitted and delivers no frame, the frame-interpolation gate wants a camera, and
the two build suites run whole nested builds inside a test. The virtual camera
suite is the one no probe can guard: its first call into CoreMediaIO makes the
framework initialize its extension plug-ins, which sends an XPC message to an
extension host that never answers on the runner, and a thread parked in a
synchronous C call is beyond any suite time limit (2026-09-08, run 34236822231:
2,971 tests in seven minutes, then silence until the watchdog sampled and killed
it).

A new device test belongs behind an `.enabled(if:)` probe of its device rather
than on that list, because a probe refuses itself wherever the device is absent
and a list has to be maintained per machine.

## What a phase does not fix

A phase helps a suite that is competing with *other targets* for something. A
suite that fails while running alone has a defect, and moving it into a phase
hides the defect. These all looked exactly like load, and none of them was:

- **A suite starving inside its own target.** `OllinVisionTests` reached 113 s
  and 129 s with the target running completely alone, at 15% CPU (2026-08-26).
- **A parked cooperative pool.** The pool is one thread per core, and a helper
  that parks every worker on a semaphore freezes the process. A timeout while
  the process burns 2% CPU is a parked pool, not a busy machine, and
  `sample <pid>` names the culprit in one shot. Never park a worker.
- **A deadline read before the probe.** `while Date() < deadline { probe }` gives
  up having never looked when the task is starved past its own deadline: thirteen
  `DataFeedTests` threw `Timeout` together with the stub's answer already in hand
  (2026-08-29). Probe first, then read the clock, and poll `>=` on a counter
  rather than `==`, since a full run can hand a task back long after the thing it
  watches happened.
- **A deadline that times the wait for the actor.** A main-actor suite shares its
  actor with every drawing test in its process, and a poll there can sit for
  minutes between two looks while the answer sits in the same queue, behind the
  waiter's own turn. A plain deadline throws on the first look after the queue
  moves: a still's save failed that way on the runner, a ten-second wait inside
  a test that spent 812 s in line (2026-12-04, run 47427148002). `waitFor`
  charges each look the time since the one before it and never more than a
  twentieth of a second, so its budget is time spent looking; the `Timeout` it
  throws says how many looks it had and over how long. A wait written by hand
  wants the same rule, or better, `waitFor`.
- **A main-actor hop from a suite that is not on it.** The drawing suites are
  main-actor bound and run one at a time, so each hop waits behind every one of
  them already queued. Measured in one 3,107-test run: no hop 74.8 s, one hop
  142.6 s, two hops 617.0 s and over the limit, for tests that take 2.5 s
  together on their own. `OllinApp.isRenderingHeadless` is `nonisolated(unsafe)`
  and `DataFeed.start` / `PushFeed.start` are nonisolated so that neither suite
  has to hop at all.
- **A process global held across a suspension.** A test that sets
  `OllinApp.isRenderingHeadless` and then `await`s releases the main actor with
  the flag still up, and every main-actor test scheduled during that suspension
  reads somebody else's export as its own (2026-09-01: two `SessionRecorderTests`
  failed with `isRecording` false because `PushFeedTests` was mid-`await` with
  the flag set). Start off-main work with `startOffTheMainThread`
  (`OllinTests/HeadlessFlagSupport.swift`), which joins a plain `Thread`, so the
  work leaves the main thread without ever yielding the main actor.

## Serializing against a machine-global name

`.serialized` on a suite orders *that suite's* tests. It says nothing about a
sibling suite, so two suites that share a name the whole Mac can see still run at
the same time.

Core MIDI is that case in this tree: the endpoints are machine-global and an
input connects to *every* source on the Mac, so one suite's teardown is the
other's setup change. Both loopback suites are nested under one serialized parent
(`CoreMIDILoopback`), and the trait is recursive, so only one of them holds the
link at a time. Nesting is what makes it work; two `.serialized` siblings do not.

Pseudoterminal pairs are the same case inside one process. The kernel gives a
freed pair's number to the next pair anyone asks for, and a `SerialPort` whose
device went away retries its path every second, so a test that closes its fake
device leaves a port that opens whatever pair the next test makes. Every suite
that makes a pair sits under `Pseudoterminals`, one serialized parent, so each
port is closed before another pair exists. A new suite that makes one goes there
too.

Two *processes* can still collide, and no trait reaches that far: the Core MIDI
endpoint names, the Link session's UDP port, and a few fixed `$TMPDIR` paths are
global to the machine. Don't run the suite in two checkouts at once, and never
record snapshots while another session is running tests.

## Bytes that arrived from outside

Every decoder that reads a network or a cable, and every reader of a file a
sketch is handed, runs under a seeded mutation harness: `OllinMutation` (a regular target under `Tests/`, Foundation only,
for the same reason as the browser gate), driven from `OllinMutationTests`, one
suite per wire. The one thing asserted is that every call comes back: a value,
a `nil`, or a throw. A trap (an index out of range, an overflow, a narrowing
that does not fit, a force unwrap) is the failure, because a stranger's packet
must never end a show.

`MutationRun.run(name, seeds:count:seed:sweeps:decode:)` takes the inputs a
module's own encoder wrote and, for each, tries the seed itself, the empty
input, every truncation, a field sweep (every value in `Mutator.extremes` at
every width and byte order at every offset in the first 128 bytes and the last
32, where the length fields live), and `count` random mutations of one to three
stacked edits (truncate, flip a bit or a byte, splice, insert, delete, an
extreme field, swap, repeat a run, and a number written as text such as `1e300`
over a run of digits, the edit for a protocol that carries numbers as words).
The report says how many cases decoded, were refused, or threw, and which seeds
did not decode as given, since a seed that never decodes tests nothing.

A trap ends the process, and the harness cannot catch that. What it does
instead is write the case it is about to try, before every call, to
`$TMPDIR/ollin-mutation/<name>.log` (the run's name, its seed, the case number,
the byte count, and the bytes in hex), and remove the file when the run
completes. So a log that exists after a run always means a run that died, and
it holds the input that killed it: `MutationLog.lastEntry(for:)` reads it back
and `MutationLog.bytes(fromHex:)` turns the hex into a test's fixture. The
harness's own test proves this end to end: an unsafe decoder runs in a child
process (`#expect(processExitsWith:)`), dies, and the parent reads the dying
case from the child's log.

Adding a decoder: build the seeds with the module's own encoder, hand `run` a
closure that decodes *and reads* the result every way a sketch would (a reader
that narrows a number is on the wire as much as the decoder before it, and
nine of the thirteen traps found were readers), and assert `report.seedsRefused` is
empty. A stateful reader is either fresh per case or small: a room that kept
every mutated block rebuilt a mesh of thousands per case. A decoder reached
only through state (a pong that lands on a measurement in flight) needs that
state set up in the closure. A message the parser reads as nothing is not a
seed.

### Files, and what a file declares

The readers of the files a sketch is handed run under the same harness, one
suite per family: color files (`.cube`, palettes, ICC), timelines (takes,
automations, cue sheets, formula text), MIDI, IES, and SVG, models (glTF text
and binary, OBJ and its material, PLY and STL through Model I/O, and USD as
text, crate, and package), depth recordings and sound files and SFZ
instruments, shader text (the GLSL importer and the include resolver), data
tables and JSON, and physics snapshots. A reader that only opens a path is
handed each case through a file in a `ScratchFolder`. A file adds two things a
datagram does not have.

**What a file declares.** A count or a size in a file is checked against the
bytes that remain before anything is set aside for it, so a forty-byte file
that claims four billion entries is refused rather than answered with a
gigabyte. A block set aside and never touched costs nothing a trap check can
see, so a run can pass `allocations:` and the harness watches the largest
single block the decoding thread asks for, through the allocator's own logging
hook (`AllocationWatch`, written in C in `COllinAllocationWatch` because it
runs inside the allocator, where generic Swift in a debug build allocates). A
case over its `AllocationBound` (16 MB plus so much per byte of input, 64 for
most readers, 4096 for a USD crate, whose LZ4 and integer coding together pack
a thousand values into a byte) is named in `report.oversized`; a block past a
gigabyte stops the process before it can be filled, writing the case to
standard error, and the log holds it as it would for a trap. The watch cannot
see past Thread Sanitizer's own allocator, so the file suites stand down under
`Scripts/test.sh tsan`. Text formats take the **number sweep**
(`numberSweep: true`): every number in the input replaced, one at a time, by
each of `Mutator.numberSpellings` (`-1`, `256`, `65536`, `2147483648`,
`9223372036854775807`, `1e999`, `nan`, …), the field sweep's twin for a format
that writes its numbers as words. A seed built with `JSONSerialization` is
written with `.sortedKeys`, or its bytes (and every case number) change with
the process's hash seed.

**How deep a file nests.** A stack overflow is a trap the edits never reach:
they do not nest a structure ten thousand deep. `DeepInputTests` hands each
reader that recurses such an input directly, on a thread with a 512 KB stack,
the size a background thread or a task gets, where the main thread's eight
megabytes would hide a recursion a background load dies of. The limits are
measured there: a scene nests at most 256 levels (`Scene.maxDepth`, which
glTF's `GLTFDocument.maxNodeDepth` and USD's `USDStage.maxDepth` read), and a
scene at that depth is parsed, built, walked, merged, written out, and dropped
on 256 KB, half a background thread's stack. Every walk of a scene keeps its
pending nodes on a list, so the stack a level costs is the runtime's own
release of the nested nodes when the scene is dropped, about 440 bytes, which
no walk removes and which is the same under any compiler of Ollin's code (a
limit set by a walk's frames was not: with three percent to spare on the desk,
the runner's compiler overflowed it). A walk the test adds to read a scene
keeps its pending nodes on a list, or the test measures itself; a USD value
nests at most 64 levels; a formula is at most 1,024 tokens nested 64 deep. The include resolver stops at 32,
which `ShaderIncludeTests.aNestTooDeepIsBounded` pins in `OllinTests`, since
its chain never came near the stack. A
file that names another file (a model's buffer, a material's picture, a
shader's include) reads it only when it is a regular file, never a device such
as `/dev/zero`.

## The handoffs under Thread Sanitizer

`Scripts/test.sh tsan` builds the package a second time with `--sanitize=thread`,
under `.build/tsan` so that no object is shared with the plain build, and runs
every target whose tests run without the GPU. That is where the
producer-to-reader shape lives: a wire's receiver, the audio analyzer, a phone
reader, or a feed produces on a thread of its own and a sketch reads on the
main one, through an `@unchecked Sendable` producer and an
`OSAllocatedUnfairLock` handoff. The convention runs through a dozen
satellites, and until this run no tool had ever checked it. The sanitizer
watches every memory access and every lock, and reports two accesses to one
address from two threads with nothing ordering them.

**What is in.** The `tsan` list at the top of `Scripts/test.sh`: OSC, MIDI,
MQTT, Link, Serial, DMX, the laser, Bluetooth, the controllers, haptics, the
remote surface, the room, the phone's codecs and readers (`OllinPhoneTests`,
`OllinRecord3DTests`), the audio engine, the mutation harness, and the two
feeds out of `OllinTests` (`DataFeedTests`, `PushFeedTests`). One process, one
phase: the sanitizer's own slowdown spreads the suites out, and the loopback
windows held in the measured runs.

**What stays out, and why.** The drawing suites: a render's threads are
Metal's, and Metal, like every system framework, is not instrumented, so the
sanitizer sees a render only where it comes back into Ollin's code; a snapshot
compares pixels, not orderings; and a drawing suite is main-actor bound, so the
run's several-fold slowdown lands on the one thread the whole suite waits on.
Vision and the screen, for the same reasons (the Vision compute device and
ScreenCaptureKit are not instrumented, and their probes pull the GPU in). The
nested project builds, which spawn a `swiftc` the sanitizer has no business in.

**What a run costs** (2026-09-23, the 8 GB M2, on battery). The cold
instrumented build took 3m51s at a 1.7 GB peak, with free memory never under
1.2 GB while a second, plain build ran beside it. The run took 9m28s for 1,310
tests over 17 bundles, about four minutes of it the listing (each bundle is
loaded under the sanitizer twice, once per testing library, before anything
runs), at a 1.6 GB peak with free memory never under 2.4 GB. The tree under
`.build/tsan` is 5.7 GB. That cost is why it is a milestone check rather than a
preflight gate: `Scripts/preflight.sh --milestone` runs it, and a commit that
touches a handoff should run it by hand.

**How to read a report.** A report names two stacks, the access and the
previous one, each with a file and line, and says which thread made each. The
fix is a lock the two accesses share, or an ordering the sanitizer can see (a
dispatch queue, a semaphore, an actor hop); a suppression is never the fix for
Ollin's own code. The script writes the reports to files (`log_path`) and
prints them after the run, so one cannot scroll off among ten thousand test
lines; any report fails the run whatever the tests said, since the sanitizer
sets its own exit status only when its runtime finalizes, which a test process
does not always let it. Driving a bundle by hand, as `Scripts/shard-tests.sh`
does, needs the runtime inserted (`DYLD_INSERT_LIBRARIES` naming the
`libclang_rt.tsan_osx_dynamic.dylib` under the bundle's `Frameworks`), or the
helper refuses to start; `swift test` sets it for its own children.

**One class of report is excused**, in `Scripts/tsan-suppressions.txt`, with
the reason above each entry: an ordering that is real and runs through a system
framework the sanitizer cannot see into. Core MIDI moves a receive block to its
own thread over a lock-free queue in its C++ runtime, so the block's first read
of a field the initializer wrote reports against that write, though the port
was created after the initializer returned. The entry is the narrowest frame
that names the class (`MIDIInput.init`), so every later access on the object
still reports; a race in Ollin's own handoff is fixed in the source, never
listed.

**The exit test's child does not come up under the sanitizer.** The harness's
dying-case self-test (`anUnsafeDecoderGoesRedAndTheLogNamesTheDyingCase`)
spawns a child through `#expect(processExitsWith:)`; under the sanitizer its
exit is reported within a few milliseconds, before a sanitized process could
have loaded, and the log the body would have written is absent. It refuses
itself there through `underThreadSanitizer`, read off the loaded images, and
runs in every plain run.

**Proven both ways.** One lock dropped from one handoff (the serial port's
descriptor store, read by `isOpen` on the test's thread while the read queue
writes it) was reported at both lines with both stacks, and the helper exited
nonzero; the committed tree reports nothing.

## Coverage, and the hosts' own gates

`Scripts/test.sh coverage` runs the same four phases as `shard`, then every
host gate, under a build instrumented for coverage, and writes a report by
file to `.build/coverage/report.txt` (the same numbers as JSON beside it, and
the merged profile for `xcrun llvm-cov show` when a file needs reading line by
line). It is a reading tool: nothing compares its numbers with a target, and a
file's percentage says nothing about whether the lines that run are checked.
What it is for is the list of what never runs at all.

It builds in place rather than under a scratch path of its own, since a second
whole build is 13 GB, so the next plain build recompiles everything (about
four minutes). Each process, the shards, the hosts, and whatever the tests
start included, writes a profile named by its pid; they are merged once at
the end. `swift test --enable-code-coverage` would set its own profile path
and clear it at the start of every invocation, which is why the phases run a
plain `--skip-build` over the instrumented products instead.

A read is the coverage of the machine it ran on. On a Mac with ray tracing the
raster point-light shadow never runs, and on the CI runner, which has none, it
runs every time; a branch that depends on the device is read where that
device is.

**The hosts test themselves.** OllinLive, OllinLiveCoding, OllinRun, the
project generator, and the gallery carry their tests as flags of their own
binaries, since what they check lives in executable targets `swift test`
cannot import. `Scripts/host-gates.sh` runs the eleven of them in about 71 s
on the M2, and the gallery's cycle through 42 examples with `--all`, about two
minutes more. Preflight runs it on any change to a host or to `OllinRuntime`,
with `--all` on a gallery change and at a milestone. Before the first coverage
read (2026-10-10) nothing ran them but a hand, and under the test suite alone
every host read 0%.

**What the inspector's gate reaches.** `OllinLive --inspectortest` hosts the
parameters list in a window of its own process and drives it three ways, all
of which work behind the lock screen. *A view AppKit built* is found by its
class under the hosting view and clicked with a posted event: the switch, the
number field, the color wells, and the grouped menu's pull-down, whose menu is
read as built and chosen from with `performActionForItem` (opening it would
start a tracking loop that no posted event ends). *A control SwiftUI draws
itself* has no view, and is found through the accessibility tree. SwiftUI
builds that tree only for a client that asked, and setting
`AXEnhancedUserInterface` and `AXManualAccessibility` on the application is
the ask; without it the tree holds one node. Each element then gives a role, a
label, a value, and a frame on the screen, so a button is pressed by a click
at its frame, and the slider is dragged from its `AXValueIndicator` by a
mouse-down, a run of `leftMouseDragged`, and a mouse-up. *An action* (undo,
redo) goes down the window's responder chain with `tryToPerform`, the route a
menu item with no target takes. The Colors panel is a window of the process,
so its frame and its color are read and set directly. The pump calls
`updateWindows()` after each event, as the application's own loop does. What
stays a desk check: the curve and bars rows, the palette strip, the XY pad,
the timeline's lanes, and the cues card, none of which has been tried against
the tree yet.

**What the first read found.** 83.2% of 186,385 lines with the host gates
(78.6% without them), the core module at 86.7%. Most of what stays unreached
is SwiftUI views (the inspector, the timeline panel, the host windows), device
and network backends, and the command fronts that scripts drive. The public
behavior no test reached went one of two ways: a test, red under a planted
fault of its own (the bare drawing forms against their typed twins, the
filter and visual catalogs, the SVG outlines of the distance-field shapes, the
separations export, text along a path and per glyph, the USD parser's skipped
statements, the triangle's accessors, Vision's failure sentences), or a
filing with its reason under *Testing* in `DESIGN-NOTES.md`.

**What the second read found** (2026-11-11). 84.1% of 205,899 lines, the core
module at 88.8% of 131,523. The files a month of tests had been written for
moved the most: the push transport from 52.6% to 91.9% (its web socket half
had run under no test, and now dials a server on the loopback), `Sketch.swift`
from 69.1% to 95.8% (the public forwarders, each paired with its core call in
six tables), the text calls on the drawer from 58.5% to 79.6%. The read is
short by one process: the gallery's cycle stopped at an example whose setup
took minutes in a debug build and exited without writing its profile, so the
inspector's own number (45%) is not the one to compare with the first read's.
The cycle runs through since 2026-11-13 (the pairing solver that example
calls, `CAPABILITIES.md` under **Optimal matching**), so the next read
counts it.

## What the suites share

A helper that more than one suite needs lives once, where every suite that
needs it can reach it, and a test file never carries a copy of one: copies
drift (sixty readbacks had grown three return shapes and two color spaces), and
a rule written into sixty bodies is checked in none of them. Three homes:

- **`OllinTests`'s own support files**, for what only the drawing suites read.
  `InkProbeSupport.swift` carries the one readback, `pixels(of:)` (a frame's
  RGBA bytes, rows from the top), `Pixels` (the same with its size beside it,
  and `gray(_:_:)` and `channel(_:_:_:)` to address a pixel), and `linear(_:)`
  (an sRGB byte as linear light), beside the `InkProbe` that reads ink coats
  through it. `SceneFixtureSupport.swift` reads a USD or a glTF fixture written
  as text straight into a `Scene` through the loaders' in-memory halves, with
  no file written and nothing to remove. `HeadlessFlagSupport.swift` and
  `TempPathSupport.swift` are the older two.
- **`OllinTestSupport`**, a regular target under `Tests/`, for what crosses
  targets, since a test target may depend on a library target and never on
  another test target (the `OllinWebGate` precedent): `waitFor(timeout:_:)` and
  its `Timeout`, the poll that probes before it reads the clock and charges
  its budget only the time it spent looking, and
  `Record3DFrameBytes`, the header, the JPEG, and the LZFSE maps of a synthetic
  RGBD frame that the decoder's suite and the mutation harness both build. A
  suite whose budget is not the three-second default keeps a one-line
  forwarder that names its own and why (the feeds' twenty seconds under a full
  run, the Link session's fifteen over multicast), so every call reads the same
  and the rule has one body.
- **A target's own shared file**, for what only its suites use:
  `OllinPhoneTests/PhoneWireSupport.swift` holds the wire's two round trips.

Measured once so that no suite has to again (2026-10-06): the frame
`OllinApp.image(of:)` returns is an 8-bit device-RGB image, and drawing it into
a device-RGB or an sRGB context gives identical bytes over a full ramp, so the
readback's color space is a formality and the copies' split on it never read a
different picture.

## Adding a test

- **Does it need a device?** Put an `.enabled(if:)` probe on it, so it refuses
  itself wherever the device is absent.
- **Does it read a rendered frame, or wait for something?** `pixels(of:)` and
  `Pixels` from the test support, and `waitFor` from `OllinTestSupport`, never a
  readback or a poll of its own (the section above).
- **Does it measure elapsed time?** Probe before reading the clock, and poll `>=`.
- **Does it bound the cost of its own work?** `threadCPUSeconds()` from `OllinTestSupport`, read twice on one thread with nothing awaited between, never the wall clock (which reports what else the machine was doing: under a second of work has read thirty-one beside a full run).
- **Is it `@MainActor`?** Don't hop to it from a suite that is not.
- **Does it write a file?** `ollinTempPath` in the test support, never a fixed
  name: the shards deal suites blind, so two suites sharing a literal path can
  land in different processes and clobber each other.
- **Does it set a process global?** Never hold one across an `await`.
- **Does it want the machine to itself?** Run its whole target alone first. If it
  still fails there, it has a defect, and a phase is the wrong tool.
- **Does it decode bytes from outside?** Put its decoder under the mutation
  harness (`OllinMutationTests`, the section above) beside its round trips.
- **Does it hand something between threads?** Run its target under
  `Scripts/test.sh tsan` once before committing; a report there is a defect,
  whatever the plain run said.
- **Does it render something another test already renders?** Read both
  facts off one render: a test that renders once and asserts several things, or
  a `@MainActor` memo inside the suite keyed on everything that changes the
  picture. Each `OllinApp.image(of:)` builds a renderer and compiles its
  pipelines, which is most of what a render test costs. A test whose point is
  determinism still renders twice.
- **Does it read several frames of one run?** Drive it once with
  `OllinApp.renderFrames` and read each frame in the callback, rather than a
  fresh `image(of:frame:)` per checkpoint, which replays the run from frame 0
  every time.
- **Can a precondition fail?** Make it a `#require` (a value the test needs) or
  an `.enabled(if:)` trait (a device, a model, a system file), never a
  `guard … else { return }`, which reports a pass that checked nothing.
- **Is it the same check as another test?** Put the new assertion in that test.
  A test is worth its own name when it pins a different branch, a boundary, a
  regression, or the same invariant from the other side.

## What a long run leaves behind

Installation mode, the wallpaper, the screen saver, and the menu-bar strip run
for days, and a cache that gains an entry a frame is invisible to any ordinary
test. Two checks read a long run.

`SoakTests` drives twenty thousand frames of one sketch through the live path
(`SketchRunner`), churning everything the renderer keeps across frames:
pictures made again, layers made and dropped, feedback and accumulators
replaced, a batch rebuilt, atlas text that fills the page again and again, and
a gradient and a sea state that change every frame. It counts what the renderer
and the drawer hold (`MetalRenderer.census`, `Drawer.census`) every frame of
two windows and fails when a count in the last half of the run passes the most
it reached between frames 2,000 and 4,000, with a margin for the caches that
fill and clear on a cycle. Counts rather than bytes, because the counts belong
to one renderer and a process's memory is shared with every suite in it. A new
cache the renderer or the drawer keeps goes into its census. The suite takes
about 45 seconds; a planted leak of one texture a frame fails it.

The other is `leaks` over a headless export, which sees memory nothing points
to any more, a reference cycle above all, where the census sees memory something
still points to:

```sh
MallocStackLogging=1 leaks --atExit -- .build/debug/OllinRun \
    Examples/Effects/Feedback/Sketch.swift --export-sequence /tmp/frames --frames 30
```

Run it over a few representative sketches (strokes, an effect chain with
feedback, an accumulator, a simulation, lit 3D with shadows, text, and a video
export) when the renderer's ownership changes. It found the cycle that kept
every feedback, accumulator, and simulation layer alive for the life of the
process.

## Recording snapshot references

`OLLIN_RECORD_SNAPSHOTS=1` rewrites every reference PNG under
`OllinTests/References/`. Set it to a name instead (any value other than `0` or
`1`, matched as a case-insensitive substring, commas separating several) to
record only those and leave every other case comparing, which is what makes
adding one snapshot a one-file diff. `SnapshotSupport.swift` carries the details.
