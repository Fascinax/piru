import Foundation
import SwiftData

/// The durable record of "was routine item X due on day Y, and what happened
/// to it" — one row per (routine, item, day) where the item was due.
///
/// Written only by `RoutineOccurrenceService`:
/// `reconcile(in:)` re-derives the day's
/// states, `skipToday(slotKeys:)` records the Skip Today action. Follow-up
/// cancellation and the future "did I take it" surfaces read this record
/// instead of re-inferring from raw `DoseEntry` scans.
///
/// The item is referenced by an identity snapshot (`substance` /
/// `substanceUID` / `routeRaw`), not a UUID — `DailyDoseItem` has no stable
/// id field, and adding one repeats the `DoseEntry.id` lightweight-migration
/// trap. Property-level defaults keep the addition a pure lightweight
/// migration.
@Model
final class RoutineOccurrence {
    /// The owning routine, string-joined like `DailyDoseItem.category`.
    var routineName: String = ""
    /// Which life of this record's key it is, counted by sync: it rises when the record is made again
    /// after a deletion, so the new one takes an id of its own (``SyncGenerational``).
    var syncGeneration: Int = 0
    /// The item's substance name at materialization time.
    var substance: String = ""
    /// The item's PSID identity, when resolved — the preferred join key, so a
    /// relabeled dose still matches.
    var substanceUID: String?
    /// The item's route; a dose must match it to satisfy the occurrence.
    /// Literal defaults throughout — a `@Model` stored-property default that
    /// references the type's own nested enum traps SwiftData's schema
    /// generation at runtime.
    var routeRaw: String = "oral"
    /// The journal day it is due on, as the start of the calendar date that
    /// day is named after (`Calendar.journalDay`).
    var dueDay: Date = Date.distantPast
    /// Logical calendar date (`"YYYY-MM-DD"`) this occurrence belongs to,
    /// independent of the device's time zone. Additive with `nil` default —
    /// a pure lightweight migration. Keeps time zone re-anchoring unambiguous
    /// across exact 24-hour date-line jumps and lets peers anchor `dueDay`
    /// onto their own local midnight.
    var dueDayKey: String?
    /// Immutable Sync wire anchor for `"dueDay"` (the original creation midnight),
    /// preserved untouched across local time-zone re-anchoring so `syncID` stays
    /// stable across travel, peers in different zones converge without ping-pong,
    /// and older builds (`v1.19-b105`) keep matching their local midnight.
    var syncDueDay: Date?
    /// Backing storage for ``state``.
    var stateRaw: String = "pending"
    /// The `DoseEntry.id` that satisfied this occurrence (when `logged`).
    var satisfyingEntryID: UUID?
    /// The med's reminder time this occurrence tracks, as minutes from
    /// midnight — the Meds redesign keys occurrences per (med × time slot),
    /// so an 8:00 + 13:00 med has two rows per day. `nil` = the single
    /// "anytime" slot of a med with no set times (and every pre-redesign
    /// legacy row). Additive with a default — a pure lightweight migration.
    var slotMinutes: Int?

    init(
        routineName: String = "",
        substance: String,
        substanceUID: String? = nil,
        route: RouteOfAdministration,
        dueDay: Date,
        dueDayKey: String? = nil,
        syncDueDay: Date? = nil,
        slotMinutes: Int? = nil,
    ) {
        self.routineName = routineName
        self.substance = substance
        self.substanceUID = substanceUID
        routeRaw = route.rawValue
        self.dueDay = dueDay
        self.dueDayKey = dueDayKey ?? (dueDay == .distantPast ? nil : Self.dayKey(for: dueDay))
        self.syncDueDay = syncDueDay ?? (dueDay == .distantPast ? nil : dueDay)
        self.slotMinutes = slotMinutes
    }

    /// Formats `date`'s calendar date in `timeZone` as `"YYYY-MM-DD"`.
    nonisolated static func dayKey(for date: Date, in timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = parts.year ?? 1970
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        return "\(pad(year, width: 4))-\(pad(month, width: 2))-\(pad(day, width: 2))"
    }

    /// Midnight of logical calendar date `key` (`"YYYY-MM-DD"`) in `timeZone`.
    nonisolated static func localMidnight(forDayKey key: String, in timeZone: TimeZone = .current) -> Date? {
        let pieces = key.split(separator: "-")
        guard pieces.count == 3,
              let year = Int(pieces[0]),
              let month = Int(pieces[1]), (1 ... 12).contains(month),
              let day = Int(pieces[2]), (1 ... 31).contains(day)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    private nonisolated static func pad(_ value: Int, width: Int) -> String {
        let digits = String(max(0, value))
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    /// What happened to the due item. `missed` is neutral end-of-day history,
    /// never a delivered reprimand; `skipped` is a user choice and sticky.
    enum State: String {
        case pending
        case logged
        case skipped
        case missed
    }

    var state: State {
        get { State(rawValue: stateRaw) ?? .pending }
        set { stateRaw = newValue.rawValue }
    }

    var route: RouteOfAdministration {
        get { RouteOfAdministration(rawValue: routeRaw) ?? .oral }
        set { routeRaw = newValue.rawValue }
    }
}
