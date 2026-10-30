import Foundation

enum Zip {
    /// Synchronous zip using /usr/bin/zip, run from inside `dir` so paths are relative.
    static func create(at out: URL, fromDirectory dir: URL, storedFirst: String? = nil) throws {
        try? FileManager.default.removeItem(at: out)
        func zip(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.currentDirectoryURL = dir
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            if p.terminationStatus != 0 { throw ConvertError("zip failed (\(p.terminationStatus))") }
        }
        if let first = storedFirst {
            try zip(["-X", "-0", out.path, first])
            try zip(["-X", "-r", out.path, ".", "-x", first])
        } else {
            try zip(["-X", "-r", out.path, "."])
        }
    }
}
