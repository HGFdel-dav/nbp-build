#if MINIS_GECKO_BROWSER
import Foundation

// R's formats and UIDatePicker mapping, with exact round-trip validation. HTML
// date/time are wall-clock components, not timezone conversions; UTC in the
// picker preserves them even across the device's DST gaps. Foundation-only
// value logic is also compiled unchanged by the approved full-build host tests.
@MainActor
struct GeckoDateConfiguration {
    enum Mode { case date, time, dateAndTime }
    let mode: Mode
    let initial: Date
    let minimum: Date?
    let maximum: Date?
    let interval: Int
    let timeZone = TimeZone(secondsFromGMT: 0)!
    private let format: String
    private let seconds: Double?
    private let base: Date
    init?(inputMode: String, value inputValue: String, min inputMin: String,
          max inputMax: String, step inputStep: String, now: Date = Date(),
          localTimeZone: TimeZone = .current) {
        switch inputMode {
        case "date": mode = .date; format = "yyyy-MM-dd"
        case "time": mode = .time; format = "HH:mm"
        case "datetime-local": mode = .dateAndTime; format = "yyyy-MM-dd'T'HH:mm"
        default: return nil // month/week require a different UI, not an incorrect date.
        }
        let step = inputStep.isEmpty ? (inputMode == "date" ? "1" : "60") : inputStep
        let nativeInterval: Int
        if step == "any" { seconds = nil; nativeInterval = 1 }
        else {
            guard let n = Double(step), n.isFinite, n > 0 else { return nil }
            if inputMode == "date" {
                guard n == 1 else { return nil }
                seconds = 86400; nativeInterval = 1
            } else {
                let minutes = n / 60
                guard [1.0, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30].contains(minutes) else { return nil }
                // Gecko's current request carries the live value, not HTML's
                // original value attribute (the actual step origin). Without
                // min a custom grid cannot be reconstructed safely.
                guard n == 60 || !inputMin.isEmpty else { return nil }
                seconds = n; nativeInterval = Int(minutes)
            }
        }
        let fmt = Self.formatter(format)
        func parse(_ s: String) -> Date? {
            // Zero seconds lose no information. Other second/fraction values
            // need a different control and are never silently truncated.
            let value = inputMode != "date" && s.hasSuffix(":00") && s.count == (inputMode == "time" ? 8 : 19) ? String(s.dropLast(3)) : s
            guard let d = fmt.date(from: value), fmt.string(from: d) == value else { return nil }
            return d
        }
        let lower: Date?, upper: Date?, value: Date?
        if inputMin.isEmpty { lower = nil }
        else { guard let d = parse(inputMin) else { return nil }; lower = d }
        if inputMax.isEmpty { upper = nil }
        else { guard let d = parse(inputMax) else { return nil }; upper = d }
        // Reversed time ranges wrap midnight in HTML; this single system picker
        // cannot express that disjoint range. Cancel instead of altering it.
        if let lower, let upper, lower > upper { return nil }
        if inputValue.isEmpty { value = nil }
        else { guard let d = parse(inputValue) else { return nil }; value = d }
        let local = Self.formatter(format); local.timeZone = localTimeZone
        guard now.timeIntervalSince1970.isFinite, let current = parse(local.string(from: now)) else { return nil }
        var chosen = value ?? current
        if let lower, chosen < lower { chosen = lower }
        if let upper, chosen > upper { chosen = upper }
        let origin = lower ?? value ?? Date(timeIntervalSince1970: 0)
        if let step = seconds {
            let offset = chosen.timeIntervalSince(origin)
            chosen = origin.addingTimeInterval((offset / step).rounded(.up) * step)
            if let upper, chosen > upper {
                chosen = origin.addingTimeInterval((upper.timeIntervalSince(origin) / step).rounded(.down) * step)
            }
            if let lower, chosen < lower { return nil }
        }
        // UIDatePicker's minute grid starts at :00, while HTML's step may start
        // at min/value (:02, :07, ...). Use every minute for an offset grid and
        // validate the exact HTML step on Done rather than hiding legal values.
        let gridAligned = seconds.map { abs(origin.timeIntervalSince1970.remainder(dividingBy: $0)) < 0.001 } ?? true
        interval = gridAligned ? nativeInterval : 1
        minimum = lower; maximum = upper; base = origin; initial = chosen
    }
    func result(_ date: Date) -> String? {
        guard date.timeIntervalSince1970.isFinite else { return nil }
        let f = Self.formatter(format); let text = f.string(from: date)
        guard let value = f.date(from: text), f.string(from: value) == text,
              abs(value.timeIntervalSince(date)) < 0.001 else { return nil }
        if let minimum, value < minimum { return nil }
        if let maximum, value > maximum { return nil }
        if let seconds, abs(value.timeIntervalSince(base).remainder(dividingBy: seconds)) > 0.001 { return nil }
        return text
    }
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = format; f.isLenient = false; f.defaultDate = Date(timeIntervalSince1970: 0)
        return f
    }
}
#endif
