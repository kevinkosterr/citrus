import Combine
import Foundation

final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let files: [URL]
    @Published var progress: Double = 0
    @Published var state: State = .running
    enum State: Equatable { case running, done, failed(String) }
    init(title: String, files: [URL]) { self.title = title; self.files = files }
}
