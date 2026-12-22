import Foundation

enum HTTPStatus {
    /// The error for a status that isn't a success: a rate limit when the server says so, else `.http`.
    static func error(_ response: HTTPURLResponse, url: URL) -> DownloadError {
        let status = response.statusCode
        if status == 403 || status == 429 {
            if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
                return .rateLimited(until: reset.map { Date(timeIntervalSince1970: $0) }, status: status)
            }
            if let until = response.value(forHTTPHeaderField: "Retry-After").flatMap({ retryAfter($0) }) {
                return .rateLimited(until: until, status: status)
            }
        }
        return .http(status: status, url: url)
    }

    /// Retry-After as seconds ("120") or as an RFC 7231 IMF-fixdate ("Wed, 21 Oct 2026 07:28:00 GMT").
    static func retryAfter(_ value: String, now: Date = .now) -> Date? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(text), seconds.isFinite { return now.addingTimeInterval(max(0, seconds)) }
        return parseHTTPDate(text)
    }

    /// Parses an RFC 7231 / RFC 9110 IMF-fixdate ("Wed, 21 Oct 2026 07:28:00 GMT") without allocating a DateFormatter.
    static func parseHTTPDate(_ text: String) -> Date? {
        // Expected: "EEE, dd MMM yyyy HH:mm:ss GMT" (also tolerates "UTC" and single-digit day).
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count == 6,
              parts[0].hasSuffix(","),
              let day = Int(parts[1]),
              let month = monthNumber(parts[2]),
              let year = Int(parts[3]), year >= 1970, year <= 9999,
              parts[5] == "GMT" || parts[5] == "UTC" else { return nil }
        let timeParts = parts[4].split(separator: ":")
        guard timeParts.count == 3,
              let hour = Int(timeParts[0]), (0...23).contains(hour),
              let minute = Int(timeParts[1]), (0...59).contains(minute),
              let second = Int(timeParts[2]), (0...60).contains(second) else { return nil }
        guard day >= 1, day <= daysInMonth(month, year: year) else { return nil }

        // Howard Hinnant's civil-from-days formula (UTC days since 1970-01-01).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let timestamp = Double(days) * 86_400 + Double(hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: timestamp)
    }

    private static func monthNumber(_ name: Substring) -> Int? {
        switch name {
        case "Jan": 1
        case "Feb": 2
        case "Mar": 3
        case "Apr": 4
        case "May": 5
        case "Jun": 6
        case "Jul": 7
        case "Aug": 8
        case "Sep": 9
        case "Oct": 10
        case "Nov": 11
        case "Dec": 12
        default: nil
        }
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) ? 29 : 28
        default: 0
        }
    }

    static func check(_ response: URLResponse, url: URL) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(url) }
        guard (200..<300).contains(http.statusCode) else { throw error(http, url: url) }
        return http
    }
}
