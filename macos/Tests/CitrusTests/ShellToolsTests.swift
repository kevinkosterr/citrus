import Foundation
import Testing
@testable import Citrus

extension Serial {
    @MainActor
    struct ShellTests {
        @Test func runReturnsStdoutAndStreamsLines() async throws {
            var lines: [String] = []
            let out = try await Shell.run("/bin/sh", ["-c", "echo one; echo two; echo err 1>&2"]) { lines.append($0) }
            #expect(Set(out.split(separator: "\n").map(String.init)) == ["one", "two", "err"], "stderr is merged into the output")
            #expect(Set(lines) == ["one", "two", "err"])
        }

        @Test func nonZeroExitThrowsShellErrorWithStatusAndOutput() async {
            do {
                try await Shell.run("/bin/sh", ["-c", "echo boom; exit 3"])
                Issue.record("should throw")
            } catch let e as ShellError {
                #expect(e.status == 3)
                #expect(e.output.contains("boom"))
                #expect(e.errorDescription!.contains("failed (3)"))
                #expect(e.command.hasPrefix("/bin/sh -c"))
            } catch { Issue.record("wrong error \(error)") }
        }

        @Test func missingExecutableThrows() async {
            do { try await Shell.run("/no/such/binary", []); Issue.record() } catch { }
        }

        @Test func largeOutputIsFullyCaptured() async throws {
            let out = try await Shell.run("/bin/sh", ["-c", "i=0; while [ $i -lt 20000 ]; do echo line$i; i=$((i+1)); done"])
            #expect(out.split(separator: "\n").count == 20000)
        }
    }

    final class ExternalToolsTests: CitrusTestCase {
        @Test func findLocatesSystemBinariesAndRejectsUnknown() {
            #expect(ExternalTools.shared.find("ditto")?.path == "/usr/bin/ditto")
            #expect(ExternalTools.shared.find("definitely-not-installed-anywhere") == nil)
        }

        @Test func customFFmpegPathWinsWhenExecutable() {
            let saved = Preferences.shared.ffmpegPath
            defer { Preferences.shared.ffmpegPath = saved; ExternalTools.shared.scan() }
            Preferences.shared.ffmpegPath = "/usr/bin/true"
            ExternalTools.shared.scan()
            #expect(ExternalTools.shared.ffmpeg?.path == "/usr/bin/true")
            Preferences.shared.ffmpegPath = dir.appendingPathComponent("missing").path
            ExternalTools.shared.scan()
            #expect(ExternalTools.shared.ffmpeg?.path != Preferences.shared.ffmpegPath, "a non-executable custom path falls back to the search")
        }
    }

    @MainActor
    struct PreferencesTests {
        @Test func wheelKindMatchesExactlyOneModifier() {
            let p = Preferences.shared
            let saved = (p.convertModifier, p.toolsModifier, p.actionsModifier)
            defer { (p.convertModifier, p.toolsModifier, p.actionsModifier) = saved }
            p.convertModifier = .shift; p.toolsModifier = .command; p.actionsModifier = .control
            #expect(p.wheelKind(for: .shift) == .convert)
            #expect(p.wheelKind(for: .command) == .tools)
            #expect(p.wheelKind(for: .control) == .actions)
            #expect(p.wheelKind(for: .option) == nil)
            #expect(p.wheelKind(for: [.shift, .command]) == nil, "two wheel keys at once is ambiguous")
            #expect(p.wheelKind(for: []) == nil)
            #expect(p.wheelKind(for: [.shift, .capsLock, .function]) == .convert, "non-wheel flags are ignored")
            #expect(p.usesControlWheel)
            p.actionsModifier = .option
            #expect(!p.usesControlWheel)
            #expect(p.wheelKind(for: .option) == .actions)
        }

        @Test func modifierAndHotKeyChoicesDescribeThemselves() {
            #expect(ModifierChoice.shift.flag == .shift)
            #expect(ModifierChoice.option.displayName == "⌥ Option")
            #expect(ModifierChoice.allCases.count == 4)
            #expect(HotKeyChoice.off.carbonModifiers == 0)
            #expect(HotKeyChoice.controlReturn.carbonModifiers != HotKeyChoice.optionReturn.carbonModifiers)
            #expect(HotKeyChoice.commandShiftReturn.displayName == "⇧⌘ Return")
            #expect(OutputMode.allCases.map(\.id) == ["besideOriginal", "folder"])
        }

        @Test func preferencesPersistToUserDefaults() {
            let p = Preferences.shared
            let saved = p.imageQuality
            defer { p.imageQuality = saved }
            p.imageQuality = 0.42
            #expect(UserDefaults.standard.double(forKey: "imageQuality") == 0.42)
        }
    }
}
