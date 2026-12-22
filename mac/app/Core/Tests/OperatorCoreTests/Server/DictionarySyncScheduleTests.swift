import Testing
@testable import OperatorCore

struct DictionarySyncScheduleTests {
    @Test func pulls_every_ten_minutes_only_while_connected() {
        var schedule = DictionarySyncSchedule()
        #expect(schedule.succeeded(connected: true) == 600)
        #expect(schedule.succeeded(connected: false) == nil)
    }
    @Test func failures_back_off_and_a_success_resets_the_delay() {
        var schedule = DictionarySyncSchedule()
        #expect((0..<10).map { _ in schedule.failed() } == [2, 4, 8, 16, 32, 64, 128, 256, 300, 300])
        #expect(schedule.succeeded(connected: true) == 600)
        #expect(schedule.failed() == 2)
    }
}
