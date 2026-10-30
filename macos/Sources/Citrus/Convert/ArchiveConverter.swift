import Foundation

struct ArchiveConverter: Converter {
    var kinds: Set<FileKind> { [.archive, .folder, .other] }

    /// "photos.zip" containing one top-level "photos/" should extract to "photos", not "photos/photos".
    private func flattenSingleFolder(_ dest: URL) -> URL {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
              items.count == 1, items[0].isDirectory else { return dest }
        let inner = items[0]
        let parent = dest.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".citrus-\(UUID().uuidString)")
        do {
            try fm.moveItem(at: inner, to: staging)
            try fm.removeItem(at: dest)
            let final = OutputLocation.unique(in: parent, base: inner.lastPathComponent, ext: "")
            try fm.moveItem(at: staging, to: final)
            return final
        } catch { return dest }
    }

    func targets(for url: URL) -> [Format] {
        let ext = url.pathExtension.lowercased()
        var list: [Format] = []
        if url.fileKind == .archive {
            var extract = Format(id: "extract", title: "Extract", ext: "", symbol: "shippingbox.and.arrow.backward")
            if ["rar", "7z"].contains(ext), ExternalTools.shared.unar == nil {
                extract.disabledReason = "Extracting \(ext.uppercased()) needs unar (brew install unar)."
            }
            list.append(extract)
        }
        if ext != "zip" { list.append(Format(id: "zip", title: "ZIP", ext: "zip", symbol: "doc.zipper")) }
        if ext != "tar" { list.append(Format(id: "tar", title: "TAR", ext: "tar", symbol: "archivebox")) }
        if ext != "gz" && ext != "tgz" { list.append(Format(id: "gz", title: "GZIP", ext: url.isDirectory ? "tar.gz" : "gz", symbol: "arrow.down.right.and.arrow.up.left")) }
        return list
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        let parent = url.deletingLastPathComponent().path
        let name = url.lastPathComponent
        switch format.id {
        case "zip":
            let out = OutputLocation.url(for: url, ext: "zip")
            // --keepParent puts a folder's own name at the top of the archive; for a single file it
            // would embed the name of whatever folder the file happens to sit in.
            let keepParent = url.isDirectory ? ["--keepParent"] : []
            try await Shell.run("/usr/bin/ditto", ["-c", "-k", "--norsrc"] + keepParent + [url.path, out.path])
            return [out]
        case "tar":
            let out = OutputLocation.url(for: url, ext: "tar")
            try await Shell.run("/usr/bin/tar", ["-cf", out.path, "-C", parent, name])
            return [out]
        case "gz":
            if url.isDirectory {
                let out = OutputLocation.url(for: url, ext: "tar.gz")
                try await Shell.run("/usr/bin/tar", ["-czf", out.path, "-C", parent, name])
                return [out]
            }
            let out = OutputLocation.unique(in: OutputLocation.directory(for: url), base: name, ext: "gz")
            try await Shell.run("/bin/zsh", ["-c", "gzip -c \"$0\" > \"$1\"", url.path, out.path])
            return [out]
        case "extract":
            let ext = url.pathExtension.lowercased()
            let isTarball = name.lowercased().hasSuffix(".tar.gz")
            if ext == "gz", !isTarball {
                // A single gzipped file ("notes.txt.gz") unpacks to that file, not to a folder.
                let stem = url.deletingPathExtension().lastPathComponent as NSString
                let out = OutputLocation.unique(in: OutputLocation.directory(for: url), base: stem.deletingPathExtension, ext: stem.pathExtension)
                try await Shell.run("/bin/zsh", ["-c", "gunzip -c \"$0\" > \"$1\"", url.path, out.path])
                return [out]
            }
            // "site.tar.gz" extracts into "site", not "site.tar".
            let dest = OutputLocation.uniqueFolder(for: isTarball ? url.deletingPathExtension() : url, suffix: "")
            switch ext {
            case "zip":
                try await Shell.run("/usr/bin/ditto", ["-x", "-k", url.path, dest.path])
            case "tar", "tgz", "bz2", "xz":
                try await Shell.run("/usr/bin/tar", ["-xf", url.path, "-C", dest.path])
            case "gz":
                try await Shell.run("/usr/bin/tar", ["-xzf", url.path, "-C", dest.path])
            default:
                guard let unar = ExternalTools.shared.unar else { throw ConvertError("Needs unar") }
                if unar.lastPathComponent == "unar" {
                    try await Shell.run(unar.path, ["-q", "-o", dest.path, url.path])
                } else {
                    try await Shell.run(unar.path, ["x", "-y", url.path, dest.path + "/"])
                }
            }
            return [flattenSingleFolder(dest)]
        default:
            throw ConvertError("Unknown archive target")
        }
    }
}
