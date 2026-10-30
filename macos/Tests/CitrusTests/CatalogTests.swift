import Foundation
import Testing
@testable import Citrus

/// `spec/catalog.json` describes what every Citrus build offers; the Windows and Linux builds embed it.
/// These checks keep the macOS registries and the catalog from drifting apart.
extension Serial {
    final class CatalogTests: CitrusTestCase {
        private struct Catalog: Decodable {
            struct Kind: Decodable { let id: String; let title: String; let extensions: [String] }
            struct Entry: Decodable { let id: String; let title: String; let symbol: String; let platforms: [String]? }
            struct Sample: Decodable { let file: String; let kind: String; let convert: [String] }
            let kinds: [Kind]
            let tools: [String: [Entry]]
            let actions: [Entry]
            let samples: [Sample]
        }

        private let catalog: Catalog = {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("spec/catalog.json")
            return try! JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        }()

        private func onMac(_ e: Catalog.Entry) -> Bool { e.platforms?.contains("macos") ?? true }

        @Test func everyCatalogExtensionMapsToItsKind() {
            for kind in catalog.kinds {
                #expect(FileKind(rawValue: kind.id)?.title == kind.title, "\(kind.id)")
                for ext in kind.extensions {
                    #expect(URL(fileURLWithPath: "/nowhere/file.\(ext)").fileKind.rawValue == kind.id, "\(ext)")
                }
            }
        }

        @Test func convertWheelMatchesTheSamples() {
            for sample in catalog.samples {
                let u = URL(fileURLWithPath: "/nowhere/\(sample.file)")
                #expect(u.fileKind.rawValue == sample.kind, "\(sample.file)")
                #expect(WheelBuilder.build(kind: .convert, urls: [u]).items.map(\.id) == sample.convert, "\(sample.file)")
            }
        }

        @Test func toolsWheelMatchesTheCatalog() {
            for (kind, entries) in catalog.tools {
                let u = URL(fileURLWithPath: "/nowhere/sample.\(catalog.kinds.first { $0.id == kind }!.extensions[0])")
                let items = WheelBuilder.build(kind: .tools, urls: [u]).items
                let expected = entries.filter(onMac)
                #expect(items.map(\.id) == expected.map(\.id), "\(kind)")
                #expect(items.map(\.title) == expected.map(\.title), "\(kind)")
                #expect(items.map(\.symbol) == expected.map(\.symbol), "\(kind)")
            }
        }

        @Test func actionsWheelMatchesTheCatalog() {
            let items = WheelBuilder.build(kind: .actions, urls: [URL(fileURLWithPath: "/nowhere/a.txt")]).items
            let expected = catalog.actions.filter(onMac)
            #expect(items.map(\.id) == expected.map(\.id))
            #expect(items.map(\.title) == expected.map(\.title))
            #expect(items.map(\.symbol) == expected.map(\.symbol))
        }
    }
}
