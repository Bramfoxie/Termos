import AppKit
import Foundation
import TermosDesignGallery

let arguments = CommandLine.arguments

if let flag = arguments.firstIndex(of: "--snapshot") {
    guard flag + 1 < arguments.count else {
        FileHandle.standardError.write(Data("usage: termos-design-gallery [--snapshot <directory>]\n".utf8))
        exit(64)
    }
    let directory = URL(filePath: arguments[flag + 1], directoryHint: .isDirectory)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        do {
            let result = try await GallerySnapshot.write(to: directory)
            for file in result.files {
                print(file.path)
            }
            print("method: \(result.method.rawValue)")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
            exit(1)
        }
    }
    app.run()
} else {
    GalleryApp.main()
}
