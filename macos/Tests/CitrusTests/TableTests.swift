import Foundation
import Testing
@testable import Citrus

extension Serial {
    final class TableTests: CitrusTestCase {
        @Test func parsesQuotedFieldsEscapedQuotesAndEmbeddedNewlines() {
            let csv = "name,note\n\"Smith, J\",\"said \"\"hi\"\"\"\nplain,\"two\nlines\"\n"
            let rows = Table.parseDelimited(csv, sep: ",")
            #expect(rows == [["name", "note"], ["Smith, J", "said \"hi\""], ["plain", "two\nlines"]])
        }

        @Test func parsesCRLFAndLoneCR() {
            #expect(Table.parseDelimited("a,b\r\nc,d\r\n", sep: ",") == [["a", "b"], ["c", "d"]])
            #expect(Table.parseDelimited("a,b\rc,d", sep: ",") == [["a", "b"], ["c", "d"]])
        }

        @Test func keepsEmptyTrailingFields() {
            #expect(Table.parseDelimited("a,,\nb,c,", sep: ",") == [["a", "", ""], ["b", "c", ""]])
        }

        @Test func tsvUsesTabs() {
            #expect(Table.parseDelimited("a\tb,c\nd\te", sep: "\t") == [["a", "b,c"], ["d", "e"]])
        }

        @Test func readAutoDetectsSemicolonSeparator() throws {
            let u = write("a;b;c\n1;2;3\n", "euro.csv")
            #expect(try Table.read(u) == [["a", "b", "c"], ["1", "2", "3"]])
            let v = write("a,b;c\n1,2\n", "comma.csv")
            #expect(try Table.read(v) == [["a", "b;c"], ["1", "2"]])
        }

        @Test func readFallsBackToLatin1() throws {
            let latin = "caf\u{E9},1\n".data(using: .isoLatin1)!
            let u = write(latin, "latin.csv")
            #expect(try Table.read(u) == [["café", "1"]])
        }

        @Test func readTSVByExtension() throws {
            #expect(try Table.read(write("x\ty\n1\t2\n", "t.tsv")) == [["x", "y"], ["1", "2"]])
        }

        @Test func delimitedQuotesOnlyWhatNeedsIt() {
            let s = Table.delimited([["plain", "has,comma", "has \"quote\"", "multi\nline"]], sep: ",")
            #expect(s == "plain,\"has,comma\",\"has \"\"quote\"\"\",\"multi\nline\"\n")
            #expect(Table.delimited([["a", "b"], ["c", "d"]], sep: "\t") == "a\tb\nc\td\n")
        }

        @Test func delimitedRoundTrips() {
            let rows = [["h1", "h2"], ["a,b", "c\"d"], ["", "e\nf"]]
            #expect(Table.parseDelimited(Table.delimited(rows, sep: ","), sep: ",") == rows)
        }

        @Test func markdownTablePadsRaggedRowsAndEscapesPipes() {
            let md = Table.markdown([["a", "b|c"], ["1"]])
            #expect(md == "| a | b\\|c |\n| --- | --- |\n| 1 |  |\n")
            #expect(Table.markdown([]) == "")
        }

        @Test func htmlEscapesAndUsesHeaderCells() {
            let html = Table.html([["<a>", "b&c"], ["1", "2"]])
            #expect(html.contains("<th>&lt;a></th><th>b&amp;c</th>"))
            #expect(html.contains("<td>1</td><td>2</td>"))
            #expect(html.hasPrefix("<!DOCTYPE html>"))
        }

        @Test func jsonUsesHeaderRowAsKeysAndNamesBlankHeaders() throws {
            let data = try Table.json([["name", "", "age"], ["Ann", "x", "3"], ["Bob"]])
            let objs = try JSONSerialization.jsonObject(with: data) as! [[String: String]]
            #expect(objs == [["name": "Ann", "column2": "x", "age": "3"], ["name": "Bob", "column2": "", "age": ""]])
            #expect(String(decoding: try Table.json([]), as: UTF8.self) == "[]")
        }

        // MARK: XLSX

        @Test func xlsxRoundTripsStringsNumbersAndBlanks() throws {
            let rows = [["Name", "Qty", "Note"], ["Ann", "3", "a & <b>"], ["Bob", "", "007"], ["Zed", "0.5", "-2"]]
            let out = file("sheet.xlsx")
            try XLSX.write(rows, to: out)
            #expect(exists(out))
            #expect(try XLSX.read(out) == rows)
        }

        @Test func xlsxLeadingZeroStringsAreNotTurnedIntoNumbers() throws {
            let out = file("zip.xlsx")
            try XLSX.write([["code"], ["007"], ["0"], ["0.25"]], to: out)
            let back = try XLSX.read(out)
            #expect(back == [["code"], ["007"], ["0"], ["0.25"]])
        }

        @Test func xlsxPackageHasTheRequiredParts() throws {
            let out = file("parts.xlsx")
            try XLSX.write([["a"]], to: out)
            let names = Set(Self.zipEntries(out).map { $0.replacingOccurrences(of: "*", with: "") })
            for required in ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/worksheets/sheet1.xml"] {
                #expect(names.contains(required), "missing \(required) in \(names)")
            }
        }

        @Test func sheetParserResolvesSharedStringsWithRichTextRuns() {
            let shared = SharedStringsParser.parse(Data("""
            <sst xmlns="x"><si><t>plain</t></si><si><r><t>ri</t></r><r><rPr/><t>ch</t></r></si></sst>
            """.utf8))
            #expect(shared == ["plain", "rich"])
            let sheet = Data("""
            <worksheet><sheetData>
            <row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>
            <row r="2"><c r="B2"><v>42</v></c><c r="C2" t="inlineStr"><is><t>inline</t></is></c></row>
            </sheetData></worksheet>
            """.utf8)
            #expect(SheetParser.parse(sheet, shared: shared) == [["plain", "", "rich"], ["", "42", "inline"]])
        }

        @Test func sheetParserHandlesWideColumnsAndCellsWithoutReferences() {
            let sheet = Data("""
            <worksheet><sheetData>
            <row r="1"><c r="AA1"><v>1</v></c></row>
            <row r="2"><c><v>x</v></c><c><v>y</v></c></row>
            </sheetData></worksheet>
            """.utf8)
            let rows = SheetParser.parse(sheet, shared: [])
            #expect(rows[0].count == 27)
            #expect(rows[0][26] == "1")
            #expect(rows[1] == ["x", "y"], "cells with no r= attribute are placed in order")
        }

        @Test func xlsxReadRejectsNonArchives() {
            #expect(throws: (any Error).self) { try XLSX.read(write("not a zip", "bad.xlsx")) }
        }
    }

    final class SpreadsheetConverterTests: CitrusTestCase {
        let csv = "name,qty\nAnn,3\n\"Smith, J\",\"4\"\n"

        @Test func targetsExcludeCurrentFormatAndGateNumbers() {
            let c = SpreadsheetConverter()
            let ids = c.targets(for: URL(fileURLWithPath: "/a.csv")).map(\.id)
            #expect(!ids.contains("csv"))
            #expect(Set(ids) == ["xlsx", "tsv", "md", "html", "json", "pdf", "numbers"])
            let numbers = c.targets(for: URL(fileURLWithPath: "/a.csv")).first { $0.id == "numbers" }!
            #expect((numbers.disabledReason == nil) == OfficeApp.numbers.isInstalled)
            #expect(!c.targets(for: URL(fileURLWithPath: "/a.xlsx")).map(\.id).contains("xlsx"))
        }

        @Test func targetsForLegacyFormatsNeedAnOfficeApp() {
            let c = SpreadsheetConverter()
            let xls = URL(fileURLWithPath: "/a.xls")
            let reason = OfficeBridge.unavailableReason(for: xls)
            for f in c.targets(for: xls) where f.id != "numbers" {
                #expect(f.disabledReason == reason)
            }
        }

        @Test func csvToEveryNativeFormat() async throws {
            let src = write(csv, "data.csv")
            let tsv = try await convert(src, to: "tsv")
            #expect(try String(contentsOf: tsv[0], encoding: .utf8) == "name\tqty\nAnn\t3\nSmith, J\t4\n")
            let md = try await convert(src, to: "md")
            #expect(try String(contentsOf: md[0], encoding: .utf8).hasPrefix("| name | qty |\n| --- | --- |\n"))
            let html = try await convert(src, to: "html")
            #expect(try String(contentsOf: html[0], encoding: .utf8).contains("<td>Smith, J</td>"))
            let json = try await convert(src, to: "json")
            let objs = try JSONSerialization.jsonObject(with: Data(contentsOf: json[0])) as! [[String: String]]
            #expect(objs.count == 2)
            #expect(objs[1]["name"] == "Smith, J")
            let xlsx = try await convert(src, to: "xlsx")
            #expect(try XLSX.read(xlsx[0]) == Table.parseDelimited(csv, sep: ","))
            let pdf = try await convert(src, to: "pdf")
            #expect(pdf[0].lastPathComponent == "data.pdf")
            #expect(exists(pdf[0]))
        }

        @Test func xlsxBackToCSV() async throws {
            let src = write(csv, "data.csv")
            let xlsx = try await convert(src, to: "xlsx")[0]
            let back = try await convert(xlsx, to: "csv")
            #expect(back[0].lastPathComponent == "data 2.csv", "must not overwrite the original data.csv")
            #expect(try String(contentsOf: back[0], encoding: .utf8) == "name,qty\nAnn,3\n\"Smith, J\",4\n", "same cells; only fields that need quotes get them")
        }

        @Test func tsvToCSV() async throws {
            let src = write("a\tb\n1\t2\n", "t.tsv")
            let out = try await convert(src, to: "csv")
            #expect(try String(contentsOf: out[0], encoding: .utf8) == "a,b\n1,2\n")
        }
    }
}
