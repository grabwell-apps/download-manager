import Foundation
import Testing
@testable import DownloadEngine

struct WakePlanTests {
    var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }()

    func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    @Test func wakesBeforeEachStartWithinTheHorizon() {
        var night = QueueSchedule(startAt: .init(hour: 2, minute: 0), days: [2, 4]) // Monday, Wednesday
        night.wakeMac = true
        var noWake = QueueSchedule(startAt: .init(hour: 3, minute: 0), days: Set(1...7))
        noWake.wakeMac = nil
        // 2026-12-14 is a Monday.
        let times = WakePlan.wakeTimes(for: [night, noWake], from: date("2026-12-14 10:00"), horizon: 10 * 86_400, calendar: calendar)
        #expect(times == [date("2026-12-16 01:58"), date("2026-12-21 01:58"), date("2026-12-23 01:58")])
        // A start a minute away is too close to wake for.
        let close = WakePlan.wakeTimes(for: [night], from: date("2026-12-16 01:59"), horizon: 86_400, calendar: calendar)
        #expect(close.isEmpty)
        var once = QueueSchedule(startAt: .init(hour: 23, minute: 30), onceOn: date("2026-12-20 00:00"))
        once.wakeMac = true
        #expect(WakePlan.wakeTimes(for: [once], from: date("2026-12-14 10:00"), calendar: calendar) == [date("2026-12-20 23:28")])
    }

    @Test func readsOnlyItsOwnWakes() {
        let output = """
        Scheduled power events:
         [0]  wake at 12/13/2026 00:08:52 by 'com.apple.alarm.user-invisible-com.apple.acmd.alarm'
         [1]  wake at 12/16/2026 01:58:00 by 'app.grabwell.mac'
         [2]  wakepoweron at 12/17/2026 01:58:00 by 'app.grabwell.mac'
         [3]  wake at 12/21/2026 01:58:00 by 'app.grabwell.mac'
         [4]  wake at 12/22/2026 01:58:00 by 'app.grabwell.mac.other'
        """
        #expect(WakePlan.scheduled(in: output, owner: "app.grabwell.mac") == [date("2026-12-16 01:58"), date("2026-12-21 01:58")])
    }

    @Test func commandsChangeOnlyWhatDiffers() {
        let current = [date("2026-12-16 01:58"), date("2026-12-21 01:58")]
        let wanted = [date("2026-12-21 01:58"), date("2026-12-23 01:58")]
        #expect(WakePlan.commands(wanted: wanted, current: current, owner: "app.grabwell.mac")
                == "/usr/bin/pmset schedule cancel wake \"12/16/26 01:58:00\" 'app.grabwell.mac'; "
                + "/usr/bin/pmset schedule wake \"12/23/26 01:58:00\" 'app.grabwell.mac'")
        #expect(WakePlan.commands(wanted: wanted, current: wanted, owner: "x").isEmpty)
        #expect(WakePlan.commands(wanted: [date("2026-12-23 01:58")], current: [], owner: "it's")
                .hasSuffix("'it'\\''s'"))
    }
}
