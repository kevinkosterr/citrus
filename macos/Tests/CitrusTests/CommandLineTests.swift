import Foundation
import Testing
@testable import Citrus

extension Serial {
    /// Drives the built `Citrus` binary headlessly, the way scripts and the README do.
    final class CommandLineTests: CitrusTestCase {
        static var binary: URL? = {
            // The test bundle lives next to the executable product in .build/<config>/.
            let bin = Bundle(for: CommandLineTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Citrus")
            return FileManager.default.isExecutableFile(atPath: bin.path) ? bin : nil
        }()

        func citrus(_ args: [String]) throws -> (status: Int32, out: String, err: String) {
            let bin = try #require(Self.binary, "build the Citrus executable first")
            let p = Process()
            p.executableURL = bin
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["CITRUS_TEST"] = "1"
            p.environment = env
            let out = Pipe(), err = Pipe()
            p.standardOutput = out; p.standardError = err
            try p.run()
            let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)   // a flag that launches the GUI would otherwise hang the suite
            let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            watchdog.cancel()
            #expect(p.terminationReason == .exit, "\(args) did not exit on its own")
            return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
        }

        @Test func helpInBothSpellings() throws {
            for flag in ["--help", "-h"] {
                let r = try citrus([flag])
                #expect(r.status == 0, Comment(rawValue: flag))
                #expect(r.out.contains("--convert <fmt> <file>"), Comment(rawValue: flag))
            }
        }

        @Test func listShowsKindAndEveryWheel() throws {
            let src = write("1\n00:00:01,000 --> 00:00:02,000\nhi\n", "a.srt")
            let r = try citrus(["--list", src.path])
            #expect(r.status == 0, Comment(rawValue: r.err))
            #expect(r.out.contains("Kind: Subtitles"))
            #expect(r.out.contains("Convert: vtt, txt"))
            #expect(r.out.contains("Tools: none (unavailable)"))
            #expect(r.out.contains("Actions: airdrop, localsend, float, copy, move, path, terminal, reveal, trash"))
        }

        @Test func convertRunsASliceAndReportsDone() throws {
            let src = write("1\n00:00:01,000 --> 00:00:02,000\nhi\n", "b.srt")
            let r = try citrus(["--convert", "vtt", src.path])
            #expect(r.status == 0, Comment(rawValue: r.err))
            #expect(r.out.contains("Done: VTT"))
            #expect(exists(file("b.vtt")))
        }

        @Test func toolRunsAndFailuresExitNonZero() throws {
            let img = writeImage(Self.redBlueImage(8, 4), "c.png")
            let r = try citrus(["--tool", "resize", img.path])
            #expect(r.status == 0, Comment(rawValue: r.err))
            #expect(exists(file("c small.png")))
            let unknown = try citrus(["--tool", "nope", img.path])
            #expect(unknown.status == 1)
            #expect(unknown.err.contains("No tools item 'nope'"))
            let disabled = try citrus(["--tool", "combine", img.path])
            #expect(disabled.status == 1)
            #expect(disabled.err.contains("Unavailable: Drag two or more images"), Comment(rawValue: disabled.err))
            let broken = try citrus(["--convert", "txt", write("nope", "bad.pdf").path])
            #expect(broken.status == 1)
            #expect(broken.err.contains("Failed: Could not open PDF"), Comment(rawValue: broken.err))
        }

        @Test func missingArgumentsPrintUsage() throws {
            for args in [["--list"], ["--convert"], ["--convert", "png"], ["--tool", "x"], ["--demo"]] {
                let r = try citrus(args)
                #expect(r.status == 2, "\(args)")
                #expect(r.out.contains("Citrus --list <file>"), "\(args)")
            }
        }

        @Test func runIfRequestedIgnoresNonFlagArguments() {
            // In-process: the test runner's own arguments never look like Citrus commands.
            #expect(!CommandLineMode.runIfRequested())
            #expect(CommandLineMode.usage.contains("--demo-background"))
        }
    }
}
