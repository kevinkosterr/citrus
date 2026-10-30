import Foundation
import Testing
@testable import Citrus

extension Serial {
    @MainActor
    final class JobCenterTests {
        isolated deinit { JobCenter.shared.dismissAll() }

        /// Polls the main actor until `condition` holds; Swift Testing has no expectations to wait on.
        func waitUntil(timeout: Double, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                try #require(Date() < deadline, "timed out")
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        @Test func jobsRunOneAfterAnotherAndRecordTheirOutcome() async throws {
            let center = JobCenter.shared
            center.dismissAll()
            var order: [String] = []
            var finished = 0
            center.run(title: "First", urls: [URL(fileURLWithPath: "/a")]) { urls in
                #expect(urls.map(\.path) == ["/a"])
                order.append("first-start")
                try await Task.sleep(nanoseconds: 100_000_000)
                order.append("first-end"); finished += 1
            }
            center.run(title: "Second", urls: []) { _ in
                order.append("second-start"); finished += 1
                throw ConvertError("it broke")
            }
            #expect(center.jobs.map(\.title) == ["First", "Second"])
            #expect(center.current?.title == "First")
            #expect(center.jobs[1].state == .running, "queued jobs look like they are running until their turn")
            try await waitUntil(timeout: 5) { finished == 2 }
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(order == ["first-start", "first-end", "second-start"], "strictly sequential")
            #expect(center.jobs[0].state == .done)
            #expect(center.jobs[0].progress == 1)
            #expect(center.jobs[1].state == .failed("it broke"))
            #expect(center.current == nil)
        }

        @Test func progressIsClampedAndReachesTheRunningJob() async throws {
            let center = JobCenter.shared
            center.dismissAll()
            var release: CheckedContinuation<Void, Never>?
            center.run(title: "Slow", urls: []) { _ in
                await withCheckedContinuation { c in release = c }
            }
            try await waitUntil(timeout: 2) { release != nil }
            let job = center.jobs[0]
            JobCenter.progress(0.5)
            try await Task.sleep(nanoseconds: 30_000_000)
            #expect(job.progress == 0.5)
            JobCenter.progress(7)
            try await Task.sleep(nanoseconds: 30_000_000)
            #expect(job.progress == 1)
            JobCenter.progress(-1)
            try await Task.sleep(nanoseconds: 30_000_000)
            #expect(job.progress == 0)
            release?.resume()
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(job.state == .done)
        }

        @Test func noticeShowsAsAFailedRowWithoutFiles() {
            let center = JobCenter.shared
            center.dismissAll()
            center.notice(title: "AirDrop", message: "not now")
            #expect(center.jobs.count == 1)
            #expect(center.jobs[0].state == .failed("not now"))
            #expect(center.jobs[0].files.isEmpty)
            center.dismissAll()
            #expect(center.jobs.isEmpty)
        }
    }
}
