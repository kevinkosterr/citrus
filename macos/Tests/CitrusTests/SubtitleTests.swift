import Foundation
import Testing
@testable import Citrus

extension Serial {
    final class SubtitleTests: CitrusTestCase {
        let srt = """
        1
        00:00:01,000 --> 00:00:02,500
        Hello <i>there</i>

        2
        00:01:01,123 --> 00:01:03,000
        Second line one
        Second line two

        """

        let vtt = """
        WEBVTT

        NOTE this is a comment block

        STYLE
        ::cue { color: red }

        intro
        00:01.000 --> 00:02.500 align:start position:10%
        Hello <i>there</i>

        01:01:01.123 --> 01:01:03.000
        Second
        """

        @Test func parsesSRTBlocks() {
            let cues = Subtitles.parse(srt)
            #expect(cues.count == 2)
            #expect(abs(cues[0].start - 1) <= 0.0001)
            #expect(abs(cues[0].end - 2.5) <= 0.0001)
            #expect(cues[0].text == "Hello <i>there</i>")
            #expect(abs(cues[1].start - 61.123) <= 0.0001)
            #expect(cues[1].text == "Second line one\nSecond line two")
        }

        @Test func parsesWindowsLineEndings() {
            let cues = Subtitles.parse(srt.replacingOccurrences(of: "\n", with: "\r\n"))
            #expect(cues.count == 2)
            #expect(cues[1].text == "Second line one\nSecond line two")
        }

        @Test func parsesVTTIncludingShortTimestampsAndCueSettings() {
            let cues = Subtitles.parse(vtt)
            #expect(cues.count == 2, "NOTE and STYLE blocks must be skipped, cue identifiers tolerated")
            #expect(abs(cues[0].start - 1) <= 0.0001)
            #expect(abs(cues[0].end - 2.5) <= 0.0001, "cue settings after the end time must be ignored")
            #expect(abs(cues[1].start - 3661.123) <= 0.0001)
        }

        @Test func timeParsing() {
            #expect(abs(Subtitles.time("00:00:01,500")! - 1.5) <= 0.0001)
            #expect(abs(Subtitles.time(" 01:02:03.004 ")! - 3723.004) <= 0.0001)
            #expect(abs(Subtitles.time("02:03.000")! - 123) <= 0.0001)
            #expect(abs(Subtitles.time("12.5")! - 12.5) <= 0.0001)
            #expect(Subtitles.time("garbage") == nil)
            #expect(Subtitles.time("") == nil)
        }

        @Test func stampFormatsHoursMinutesSecondsMillis() {
            #expect(Subtitles.stamp(3723.004, sep: ",") == "01:02:03,004")
            #expect(Subtitles.stamp(0, sep: ".") == "00:00:00.000")
            #expect(Subtitles.stamp(59.999, sep: ",") == "00:00:59,999")
        }

        @Test func stampDoesNotLoseAMillisecondToFloatingPoint() {
            // 61.123 is not exactly representable; the output must still read 123 ms, not 122.
            #expect(Subtitles.stamp(61.123, sep: ",") == "00:01:01,123")
            #expect(Subtitles.stamp(1.001, sep: ".") == "00:00:01.001")
            #expect(Subtitles.stamp(2.9999, sep: ",") == "00:00:03,000", "rounding up must carry into the seconds")
        }

        @Test func timestampsRoundTripThroughSRTAndVTT() {
            let cues = Subtitles.parse(srt)
            #expect(Subtitles.parse(Subtitles.srt(cues)).map(\.start) == cues.map(\.start))
            #expect(Subtitles.parse(Subtitles.vtt(cues)).map(\.end) == cues.map(\.end))
            #expect(Subtitles.vtt(cues).hasPrefix("WEBVTT\n\n"))
        }

        @Test func srtOutputIsNumberedAndStripsMarkup() {
            let out = Subtitles.srt(Subtitles.parse(vtt))
            #expect(out.hasPrefix("1\n00:00:01,000 --> 00:00:02,500\nHello there\n"))
            #expect(out.contains("\n2\n01:01:01,123 --> 01:01:03,000\nSecond\n"))
            #expect(!out.contains("<i>"))
        }

        @Test func vttOutputKeepsMarkup() {
            let out = Subtitles.vtt(Subtitles.parse(srt))
            #expect(out.contains("00:00:01.000 --> 00:00:02.500\nHello <i>there</i>\n"))
        }

        @Test func targetsExcludeTheCurrentFormat() {
            let c = SubtitleConverter()
            #expect(c.targets(for: URL(fileURLWithPath: "/a.srt")).map(\.id) == ["vtt", "txt"])
            #expect(c.targets(for: URL(fileURLWithPath: "/a.VTT")).map(\.id) == ["srt", "txt"])
        }

        @Test func convertWritesFilesBesideTheOriginal() async throws {
            let src = write(srt, "movie.srt")
            let vttOut = try await convert(src, to: "vtt")
            #expect(vttOut.map(\.lastPathComponent) == ["movie.vtt"])
            #expect(try String(contentsOf: vttOut[0], encoding: .utf8).hasPrefix("WEBVTT"))

            let txtOut = try await convert(src, to: "txt")
            let txt = try String(contentsOf: txtOut[0], encoding: .utf8)
            #expect(txt.contains("Second line one\nSecond line two"))
            #expect(!txt.contains("-->"), "text-only output has no timings")
            #expect(!txt.contains("<i>"), "text-only output has no markup")
            #expect(txt.contains("Hello there"))
        }

        @Test func convertingBackToSRTFromVTT() async throws {
            let src = write(vtt, "talk.vtt")
            let out = try await convert(src, to: "srt")
            let s = try String(contentsOf: out[0], encoding: .utf8)
            #expect(Subtitles.parse(s).count == 2)
            #expect(s.hasPrefix("1\n"))
        }

        @Test func emptyInputGivesEmptyOutputs() {
            #expect(Subtitles.parse("").count == 0)
            #expect(Subtitles.srt([]) == "")
            #expect(Subtitles.vtt([]) == "WEBVTT\n\n")
        }
    }
}
