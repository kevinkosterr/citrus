import Foundation
import Testing
@testable import Citrus

extension Serial {
    final class ArchiveConverterTests: CitrusTestCase {
        let conv = ArchiveConverter()

        func makeFolder(_ name: String, files: [String: String]) -> URL {
            let f = dir.appendingPathComponent(name, isDirectory: true)
            try! FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            for (n, body) in files {
                let u = f.appendingPathComponent(n)
                try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try! body.write(to: u, atomically: true, encoding: .utf8)
            }
            return f
        }

        @Test func archiveConverterHandlesFoldersAndUnknownFiles() {
            #expect(ConverterRegistry.converter(for: makeFolder("f", files: [:])) is ArchiveConverter)
            #expect(ConverterRegistry.converter(for: write("?", "x.unknownext")) is ArchiveConverter)
            #expect(ConverterRegistry.converter(for: write("?", "x.zip")) is ArchiveConverter)
        }

        @Test func targetsDependOnTheSource() {
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.zip")).map(\.id) == ["extract", "tar", "gz"])
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.tar")).map(\.id) == ["extract", "zip", "gz"])
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.tgz")).map(\.id) == ["extract", "zip", "tar"])
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.tar.gz")).map(\.id) == ["extract", "zip", "tar"])
            #expect(conv.targets(for: URL(fileURLWithPath: "/notes.txt")).map(\.id) == ["zip", "tar", "gz"])
            let folder = makeFolder("photos", files: [:])
            let ft = conv.targets(for: folder)
            #expect(ft.map(\.id) == ["zip", "tar", "gz"])
            #expect(ft.last!.ext == "tar.gz", "folders gzip as a tarball")
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.txt")).last!.ext == "gz")
        }

        @Test func rarAnd7zNeedUnar() {
            for ext in ["rar", "7z"] {
                let extract = conv.targets(for: URL(fileURLWithPath: "/a.\(ext)")).first { $0.id == "extract" }!
                if ExternalTools.shared.unar == nil {
                    #expect(extract.disabledReason != nil); #expect(extract.disabledReason!.contains("unar"))
                } else { #expect(extract.disabledReason == nil) }
            }
        }

        @Test func folderToZipTarAndTarGzThenExtract() async throws {
            let folder = makeFolder("site", files: ["index.html": "<p>hi</p>", "css/a.css": "p{}"])
            let zip = try await convert(folder, to: "zip")
            #expect(zip[0].lastPathComponent == "site.zip")
            #expect(Set(Self.zipEntries(zip[0]).map { $0.replacingOccurrences(of: "*", with: "") }).contains("site/index.html"), "the folder itself is kept as the top level")

            let tar = try await convert(folder, to: "tar")
            #expect(tar[0].lastPathComponent == "site.tar")
            let tgz = try await convert(folder, to: "gz")
            #expect(tgz[0].lastPathComponent == "site.tar.gz")

            for archive in [zip[0], tar[0], tgz[0]] {
                let scratch = dir.appendingPathComponent("x-\(archive.pathExtension)", isDirectory: true)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                let moved = scratch.appendingPathComponent(archive.lastPathComponent)
                try FileManager.default.moveItem(at: archive, to: moved)
                let out = try await convert(moved, to: "extract")
                #expect(out[0].lastPathComponent == "site", "a single top-level folder is not nested twice (\(archive.lastPathComponent))")
                #expect(try String(contentsOf: out[0].appendingPathComponent("css/a.css"), encoding: .utf8) == "p{}")
            }
        }

        @Test func extractingAFlatZipKeepsItsOwnFolder() async throws {
            let folder = makeFolder("flat", files: ["a.txt": "A", "b.txt": "B"])
            try await Shell.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", folder.path, file("loose.zip").path])
            let out = try await convert(file("loose.zip"), to: "extract")
            #expect(out[0].lastPathComponent == "loose")
            #expect(contents(of: out[0]) == ["a.txt", "b.txt"])
        }

        @Test func flatTarballExtractsIntoAFolderNamedAfterTheArchive() async throws {
            let folder = makeFolder("bundle", files: ["a.txt": "A", "b.txt": "B"])
            try await Shell.run("/usr/bin/tar", ["-czf", file("bundle.tar.gz").path, "-C", folder.path, "a.txt", "b.txt"])
            let out = try await convert(file("bundle.tar.gz"), to: "extract")
            #expect(out[0].lastPathComponent == "bundle 2", "'bundle' exists already; the name is 'bundle', not 'bundle.tar'")
            #expect(contents(of: out[0]) == ["a.txt", "b.txt"])
            try await Shell.run("/usr/bin/tar", ["-czf", file("other.tgz").path, "-C", folder.path, "a.txt", "b.txt"])
            let tgz = try await convert(file("other.tgz"), to: "extract")
            #expect(tgz[0].lastPathComponent == "other")
            #expect(contents(of: tgz[0]) == ["a.txt", "b.txt"])
        }

        @Test func extractNeverOverwritesAnExistingFolder() async throws {
            let folder = makeFolder("dup", files: ["a.txt": "A"])
            let zip = try await convert(folder, to: "zip")[0]
            let out = try await convert(zip, to: "extract")
            #expect(out[0].lastPathComponent == "dup 2", "the original 'dup' folder is still there")
            #expect(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8) == "A")
        }

        @Test func singleFileGzipAndBack() async throws {
            let src = write(String(repeating: "hello ", count: 1000), "big.txt")
            let gz = try await convert(src, to: "gz", with: conv)
            #expect(gz[0].lastPathComponent == "big.txt.gz", "gzip keeps the full name so the original name survives")
            #expect(try Data(contentsOf: gz[0]).count < Data(contentsOf: src).count)
            let scratch = dir.appendingPathComponent("gzout", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let moved = scratch.appendingPathComponent("big.txt.gz")
            try FileManager.default.moveItem(at: gz[0], to: moved)
            let out = try await convert(moved, to: "extract")
            #expect(out[0].lastPathComponent == "big.txt", "a gzipped single file extracts to just that file")
            #expect(try String(contentsOf: out[0], encoding: .utf8) == String(repeating: "hello ", count: 1000))
        }

        @Test func fileToZipKeepsOnlyTheFile() async throws {
            let src = write("one", "one.txt")
            let zip = try await convert(src, to: "zip", with: conv)
            #expect(zip[0].lastPathComponent == "one.zip")
            #expect(Self.zipEntries(zip[0]).map { $0.replacingOccurrences(of: "*", with: "") } == ["one.txt"])
        }

        @Test func outputFolderPreferenceAppliesToEveryTarget() async throws {
            let out = dir.appendingPathComponent("Out", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            Preferences.shared.outputMode = .folder
            Preferences.shared.outputFolder = out.path
            let src = write("data", "a.txt")
            for id in ["zip", "tar", "gz"] {
                let produced = try await convert(src, to: id, with: conv)
                #expect(produced[0].deletingLastPathComponent().standardizedFileURL.path == out.standardizedFileURL.path, Comment(rawValue: id))
            }
            #expect(contents(of: out) == ["a.tar", "a.txt.gz", "a.zip"])
        }

        @Test func corruptArchivesFail() async {
            let bad = write("nope", "bad.zip")
            do { _ = try await convert(bad, to: "extract"); Issue.record() } catch { #expect(error is ShellError) }
        }
    }
}
