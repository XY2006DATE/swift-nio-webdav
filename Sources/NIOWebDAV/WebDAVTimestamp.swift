//===----------------------------------------------------------------------===//
//
// This source file is part of the NIOWebDAV open source project
//
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

/// A date in a WebDAV property or HTTP header, with a resolution of one second.
///
/// Use `Date(timeIntervalSince1970: Double(timestamp.secondsSinceEpoch))` to get a Foundation date.
public struct WebDAVTimestamp: Hashable, Comparable, Sendable {
    /// Seconds since 1970-01-01T00:00:00Z.
    public var secondsSinceEpoch: Int64

    public init(secondsSinceEpoch: Int64) {
        self.secondsSinceEpoch = secondsSinceEpoch
    }

    public static func < (lhs: WebDAVTimestamp, rhs: WebDAVTimestamp) -> Bool {
        lhs.secondsSinceEpoch < rhs.secondsSinceEpoch
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    // 1970-01-01 was a Thursday.
    private static let weekdays = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"]

    /// Parse an HTTP date such as `Sun, 06 Nov 1994 08:49:37 GMT` (used by `getlastmodified`).
    public init?(httpDate text: String) {
        let fields = text.split(whereSeparator: { $0 == " " || $0 == "," })
        guard fields.count == 6, fields[5] == "GMT" || fields[5] == "UTC",
            let day = Int64(fields[1]), let month = Self.months.firstIndex(of: String(fields[2])),
            let year = Int64(fields[3])
        else { return nil }
        self.init(year: year, month: Int64(month + 1), day: day, time: fields[4], offset: 0)
    }

    /// Parse an RFC 3339 date such as `1997-12-01T17:42:21-08:00` (used by `creationdate`). Fractions are dropped.
    public init?(internetDate text: String) {
        let halves = text.split(whereSeparator: { $0 == "T" || $0 == "t" || $0 == " " })
        guard halves.count == 2 else { return nil }
        let date = halves[0].split(separator: "-")
        guard date.count == 3, let year = Int64(date[0]), let month = Int64(date[1]), let day = Int64(date[2])
        else { return nil }

        let time = halves[1].prefix { $0.isNumber || $0 == ":" }
        var zone = halves[1].dropFirst(time.count)
        if zone.first == "." { zone = zone.dropFirst().drop { $0.isNumber } }
        var offset: Int64 = 0
        if zone != "Z" && zone != "z" {
            let parts = zone.dropFirst().split(separator: ":")
            guard let sign = zone.first, sign == "+" || sign == "-", parts.count == 2,
                let hours = Int64(parts[0]), let minutes = Int64(parts[1]), hours < 24, minutes < 60
            else { return nil }
            offset = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
        }
        self.init(year: year, month: month, day: day, time: time, offset: offset)
    }

    private init?(year: Int64, month: Int64, day: Int64, time: Substring, offset: Int64) {
        let parts = time.split(separator: ":").compactMap { Int64($0) }
        guard parts.count == 3, (0...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
            (0..<24).contains(parts[0]), (0..<60).contains(parts[1]), (0...60).contains(parts[2])
        else { return nil }
        // Howard Hinnant's days_from_civil. Years start in March, so the leap day comes last.
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        self.init(secondsSinceEpoch: days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2] - offset)
    }

    private var components: (year: Int64, month: Int64, day: Int64, weekday: Int, time: String) {
        var days = self.secondsSinceEpoch / 86400
        var seconds = self.secondsSinceEpoch % 86400
        if seconds < 0 {
            seconds += 86400
            days -= 1
        }
        let weekday = Int(((days % 7) + 7) % 7)
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        let time = [seconds / 3600, seconds / 60 % 60, seconds % 60].map { Self.pad($0, 2) }.joined(separator: ":")
        return (year, month, day, weekday, time)
    }

    private static func pad(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// This date as an HTTP date, e.g. `Sun, 06 Nov 1994 08:49:37 GMT`.
    public var httpDate: String {
        let c = self.components
        return "\(Self.weekdays[c.weekday]), \(Self.pad(c.day, 2)) \(Self.months[Int(c.month) - 1]) "
            + "\(Self.pad(c.year, 4)) \(c.time) GMT"
    }

    /// This date as an RFC 3339 date, e.g. `1994-11-06T08:49:37Z`.
    public var internetDate: String {
        let c = self.components
        return "\(Self.pad(c.year, 4))-\(Self.pad(c.month, 2))-\(Self.pad(c.day, 2))T\(c.time)Z"
    }
}
