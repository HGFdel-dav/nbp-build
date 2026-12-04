// Executed only in the separately approved FULL Apple build. This compiles the
// unchanged production Foundation value logic, not a UIDatePicker/API stub.
import Foundation

@main
struct GeckoDateCases {
    @MainActor static func main() {
        var localTimeZone = TimeZone(secondsFromGMT: 0)!
        var cases = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, "DATE_CASE_FAILED: " + name)
            cases += 1; print("DATE_CASE_PASS: " + name)
        }
        func date(_ text: String, _ format: String = "yyyy-MM-dd'T'HH:mm") -> Date {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian); f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = format; f.isLenient = false; f.defaultDate = Date(timeIntervalSince1970: 0)
            let d = f.date(from: text)!; precondition(f.string(from: d) == text); return d
        }
        let now = date("2026-12-05T12:34")
        func config(_ mode: String, _ value: String = "", _ min: String = "", _ max: String = "", _ step: String = "") -> GeckoDateConfiguration? {
            GeckoDateConfiguration(inputMode: mode, value: value, min: min, max: max, step: step, now: now, localTimeZone: localTimeZone)
        }
        let leap = config("date", "2024-02-29")!
        check(leap.result(leap.initial) == "2024-02-29", "leap_day_round_trip")
        check(config("date", "2025-02-29") == nil, "invalid_day_rejected")
        check(config("date", "2026-1-02") == nil, "noncanonical_day_rejected")
        check(config("date", "2026-12-05", "bad") == nil, "bad_min_rejected")
        check(config("date", "2026-12-05", "2026-12-07", "2026-12-06") == nil, "inverted_range_rejected")
        let below = config("date", "2026-12-01", "2026-12-03", "2026-12-06")!
        check(below.result(below.initial) == "2026-12-03", "initial_below_min_clamped")
        check(below.result(date("2026-12-02T00:00")) == nil, "result_below_min_rejected")
        check(below.result(date("2026-12-07T00:00")) == nil, "result_above_max_rejected")
        check(leap.result(leap.initial.addingTimeInterval(1)) == nil, "hidden_date_seconds_rejected")
        let minute = config("time", "12:30")!
        check(minute.result(minute.initial) == "12:30", "minute_round_trip")
        check(config("time", "12:30:00")?.result(minute.initial) == "12:30", "zero_second_suffix_lossless")
        check(config("time", "12:30:01") == nil, "nonzero_second_not_truncated")
        check(config("time", "12:30:00.500") == nil, "fraction_not_truncated")
        check(config("time", "25:00") == nil, "invalid_hour_rejected")
        check(config("time", "12:30", "23:00", "02:00") == nil, "wrapping_range_not_misrepresented")
        let aligned = config("time", "12:10", "00:00", "23:55", "300")!
        check(aligned.interval == 5, "aligned_five_minute_grid")
        let offset = config("time", "12:07", "00:02", "23:57", "300")!
        check(offset.interval == 1, "offset_grid_remains_selectable")
        check(offset.result(offset.initial) == "12:07", "offset_value_preserved")
        check(offset.result(date("12:12", "HH:mm")) == "12:12", "offset_next_step_accepted")
        check(offset.result(date("12:10", "HH:mm")) == nil, "wrong_offset_step_rejected")
        check(config("time", "12:02", "", "", "300") == nil, "unknown_attribute_step_origin_rejected")
        check(config("datetime-local", "2026-12-05T12:02", "", "", "300") == nil, "unknown_datetime_step_origin_rejected")
        let maxClamp = config("time", "12:30", "12:02", "12:11", "300")!
        check(maxClamp.result(maxClamp.initial) == "12:07", "clamp_last_legal_step_below_max")
        let any = config("time", "12:11", "", "", "any")!
        check(any.result(any.initial) == "12:11", "any_minute_supported")
        check(any.result(any.initial.addingTimeInterval(30)) == nil, "picker_seconds_not_truncated")
        for step in ["0", "-1", "NaN", "Infinity", "bad", "30", "90", "3600"] {
            check(config("time", "12:30", "", "", step) == nil, "unsupported_step_" + step)
        }
        check(config("date", "2026-12-05", "", "", "2") == nil, "multiday_step_not_faked")
        check(config("month", "2026-12") == nil, "month_needs_other_control")
        check(config("week", "2026-W49") == nil, "week_needs_other_control")
        let wall = config("datetime-local", "2026-03-08T02:30")!
        check(wall.result(wall.initial) == "2026-03-08T02:30", "wall_clock_not_DST_converted")
        localTimeZone = TimeZone(identifier: "America/Los_Angeles")!
        let wallUS = config("datetime-local", "2026-03-08T02:30")!
        check(wallUS.result(wallUS.initial) == "2026-03-08T02:30", "DST_gap_wall_clock_preserved")
        localTimeZone = TimeZone(identifier: "Asia/Shanghai")!
        let wallCN = config("datetime-local", "2026-03-08T02:30")!
        check(wallCN.initial == wallUS.initial, "explicit_value_independent_of_device_zone")
        check(config("datetime-local")?.result(config("datetime-local")!.initial) == "2026-12-05T20:34", "empty_field_uses_local_wall_clock")
        print("DATE_NATIVE_SUMMARY cases=\(cases) UIKit_executed=false")
    }
}
