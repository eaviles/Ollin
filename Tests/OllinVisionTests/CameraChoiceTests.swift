import AVFoundation
import Testing
@testable import OllinVision

/// Which device a `Camera` opens, read off made-up lists of devices: no test
/// here touches a capture device. The first list is a Mac seen at the desk,
/// where the Ollin Camera was the system's default and every sketch drew its
/// test card instead of the room.
@Suite struct CameraChoiceTests {
    typealias Candidate = Camera.Candidate

    static let ollinCamera = Candidate(kind: .external, isOllinCamera: true)
    static let faceTime = Candidate(kind: .builtIn)
    static let phone = Candidate(kind: .continuity)
    static let deskView = Candidate(kind: .deskView)
    static let webcam = Candidate(kind: .external)

    /// The Ollin Camera listed first and named the system's default, with
    /// the built-in camera, a phone nearby, and the phone's desk view.
    static let deskMac = [ollinCamera, faceTime, phone, deskView]

    @Test func theDefaultSkipsTheOllinCameraForTheBuiltInOne() {
        #expect(Camera.choice(.default, among: Self.deskMac, systemDefault: 0) == 1)
    }

    @Test func eachKindFindsItsOwnDevicePastTheOllinCamera() {
        #expect(Camera.choice(.builtIn, among: Self.deskMac, systemDefault: 0) == 1)
        #expect(Camera.choice(.continuity, among: Self.deskMac, systemDefault: 0) == 2)
        #expect(Camera.choice(.deskView, among: Self.deskMac, systemDefault: 0) == 3)
    }

    @Test func externalMeansAWebcamAndNeverTheOllinCamera() {
        // The Ollin Camera reports itself as an external camera, so with no
        // webcam the ask falls back to the default's choice...
        #expect(Camera.choice(.external, among: Self.deskMac, systemDefault: 0) == 1)
        // ...and with one plugged in, the webcam, wherever it is listed.
        let withWebcam = Self.deskMac + [Self.webcam]
        #expect(Camera.choice(.external, among: withWebcam, systemDefault: 0) == 4)
    }

    @Test func theSystemsOwnDefaultIsKeptWhenItIsNotTheOllinCamera() {
        // A webcam the system chose stays the default over the built-in one.
        let devices = [Self.faceTime, Self.webcam, Self.ollinCamera]
        #expect(Camera.choice(.default, among: devices, systemDefault: 1) == 1)
        #expect(Camera.choice(.default, among: devices, systemDefault: 0) == 0)
    }

    @Test func withNoSystemDefaultTheBuiltInCameraComesFirst() {
        let devices = [Self.ollinCamera, Self.webcam, Self.faceTime]
        #expect(Camera.choice(.default, among: devices, systemDefault: nil) == 2)
        // A Mac with no camera of its own takes the first one that is not
        // the Ollin Camera.
        let noBuiltIn = [Self.ollinCamera, Self.webcam]
        #expect(Camera.choice(.default, among: noBuiltIn, systemDefault: nil) == 1)
    }

    @Test func aKindThatIsNotConnectedFallsBackToTheDefault() {
        #expect(Camera.choice(.continuity, among: [Self.faceTime], systemDefault: 0) == 0)
        #expect(Camera.choice(.deskView, among: [Self.ollinCamera, Self.webcam],
                              systemDefault: 0) == 1)
    }

    @Test func aDeviceIsReadFromWhatItSaysAboutItself() {
        // The desk Mac's four, as the system described them.
        #expect(Candidate(deviceType: .external, isContinuityCamera: false,
                          manufacturer: "Ollin", modelID: "Ollin Camera") == Self.ollinCamera)
        #expect(Candidate(deviceType: .builtInWideAngleCamera, isContinuityCamera: false,
                          manufacturer: "Apple Inc.", modelID: "FaceTime HD Camera") == Self.faceTime)
        // The phone lists itself as an external camera that is a Continuity Camera.
        #expect(Candidate(deviceType: .external, isContinuityCamera: true,
                          manufacturer: "", modelID: "iPhone16,2") == Self.phone)
        #expect(Candidate(deviceType: .deskViewCamera, isContinuityCamera: false,
                          manufacturer: "", modelID: "iPhone16,2") == Self.deskView)
        // Another maker's camera of the same name is a webcam like any other.
        #expect(Candidate(deviceType: .external, isContinuityCamera: false,
                          manufacturer: "Somebody", modelID: "Ollin Camera") == Self.webcam)
    }

    @Test func theOllinCameraAloneIsNoCameraAtAll() {
        for device in [Camera.Device.default, .builtIn, .continuity, .external, .deskView] {
            #expect(Camera.choice(device, among: [Self.ollinCamera], systemDefault: 0) == nil)
        }
        #expect(Camera.choice(.default, among: [], systemDefault: nil) == nil)
    }
}
