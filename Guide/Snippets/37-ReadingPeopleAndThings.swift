// The names Chapter 37's prose establishes around its fragments.
// See Guide/AUTHORING.md, "The code in the prose".
import OllinSamplePhotos
import OllinVideo

// The film the chapter's steps read, the feed its family entries name, and the
// rectangle a fragment says the frame was drawn in.
@MainActor let film = try! VideoPlayer(url: SampleClip.dance.url)
@MainActor let feed = try! VideoPlayer(url: SampleClip.dance.url)
@MainActor let rect = Rectangle(x: 0, y: 0, width: 1080, height: 1080)
@MainActor let view = rect
@MainActor let player = film
