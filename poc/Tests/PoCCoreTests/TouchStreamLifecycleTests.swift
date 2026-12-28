import CMultitouchShim
import Dispatch
import Testing

@Suite(.serialized) struct TouchStreamLifecycleTests {
    @Test func anEmptyTouchStreamCanStopAndRestartWithoutLoadingHardware() {
        #expect(hp_mt_prepare_stream())
        #expect(!hp_mt_prepare_stream()) // an existing owner cannot be replaced
        var frame = HPFrame()
        #expect(hp_mt_pop_frame(&frame, 0) == 0)
        #expect(hp_mt_shutdown())
        #expect(hp_mt_pop_frame(&frame, 0) == -1)

        #expect(hp_mt_prepare_stream())
        #expect(hp_mt_pop_frame(&frame, 0) == 0)
        #expect(hp_mt_shutdown())
        #expect(hp_mt_pop_frame(&frame, 0) == -1)
    }

    @Test func repeatedIdleConsumersWakeOnShutdown() throws {
        for cycle in 1...25 {
            try #require(hp_mt_prepare_stream(), "cycle \(cycle)")
            defer { #expect(hp_mt_shutdown()) }
            let entered = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var frame = HPFrame()
                entered.signal()
                #expect(hp_mt_pop_frame(&frame, -1) == -1)
                finished.signal()
            }
            try #require(entered.wait(timeout: .now() + 2) == .success)
            #expect(finished.wait(timeout: .now() + .milliseconds(5)) == .timedOut)
            #expect(hp_mt_shutdown())
            try #require(finished.wait(timeout: .now() + 2) == .success, "cycle \(cycle) did not join")
        }
    }
}
