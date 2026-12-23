import CoreVideo
import Foundation
import Testing
@testable import StudioCore

/// The app shows `errorDescription`, and `String(describing:)` without one: an enum dump such as
/// `sourceExists(name: "A.MOV")`.
struct ErrorMessageTests {
    static let errors: [any Error] = [
        ProjectError.notAProject(path: "/p"), ProjectError.alreadyExists(path: "/p"),
        ProjectError.unsupportedSchemaVersion(2), ProjectError.sourceExists(name: "A.MOV"),
        ProjectError.unsupportedSource(name: "notes.txt"), ProjectError.missingSource(path: "source/A.MOV"),
        ProjectError.noSources, ProjectError.invalidStepOrder, ProjectError.pipelineBusy,
        FramesError.invalidParameters, FramesError.unsupportedSource(name: "notes.txt"),
        FramesError.noVideoTrack(name: "A.MOV"), FramesError.emptyVideo(name: "A.MOV"),
        FramesError.duplicateFrameName("A_00001.jpg"), FramesError.noFrames,
        BlurError.missingFrameIndex, BlurError.unknownFrames(["A_00001.jpg", "A_00002.jpg"]), BlurError.noFramesSelected,
        ImagingError.unreadableImage(path: "/p/a.jpg"), ImagingError.unsupportedPixelFormat(kCVPixelFormatType_32BGRA),
        ImagingError.vImage(-21778), ImagingError.writeFailed(path: "/p/a.jpg"),
        TrainingError.missingLastExport(step: 30_000),
    ]

    @Test(arguments: errors.indices)
    func everyErrorHasAMessage(index: Int) throws {
        let error = Self.errors[index]
        let message = try #require((error as? LocalizedError)?.errorDescription, "\(error)")
        #expect(!message.isEmpty)
        #expect(!message.contains("("), "\(message)")
    }

    @Test func messagesNameWhatTheyAreAbout() {
        #expect(ProjectError.sourceExists(name: "A.MOV").errorDescription?.contains("A.MOV") == true)
        #expect(FramesError.unsupportedSource(name: "notes.txt").errorDescription?.contains("notes.txt") == true)
        #expect(ImagingError.unsupportedPixelFormat(kCVPixelFormatType_32BGRA).errorDescription?.contains("BGRA") == true)
    }
}
