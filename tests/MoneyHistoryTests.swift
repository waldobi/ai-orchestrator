import Foundation

@main
struct MoneyHistoryTests {
    static func main() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        func date(_ month: Int, _ day: Int, _ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
        }
        func reading(_ date: Date, _ amount: Double, provider: String = "claude", account: String = "work") -> UsageSnapshot {
            UsageSnapshot(t: date, provider: provider, account: account, name: account, extraUsed: amount)
        }

        // A provider's reset can arrive after local midnight. Multiple identical
        // readings on the 1st must not become December's maximum.
        let snapshots = [
            reading(date(11, 30, 23), 482),
            reading(date(12, 1, 0), 482),
            reading(date(12, 1, 1), 482),
            reading(date(12, 1, 2), 0),
            reading(date(12, 2, 8), 12),
            reading(date(12, 4, 8), 11),
            reading(date(12, 1, 1), 3, account: "home"),
            reading(date(12, 1, 1), 0, provider: "openai", account: "api"),
            reading(date(12, 1, 1), 99, provider: "openai", account: "desktop")
        ]
        var rows: [Date: ReportModel.MonthRow] = [:]
        ReportModel.addReadings(snapshots.reversed(), to: &rows, calendar: calendar)
        let november = rows[date(11, 1, 0)]!
        let december = rows[date(12, 1, 0)]!
        precondition(november.extra == 482 && !november.apiRecorded)
        precondition(december.extra == 15 && december.extraBy == ["work": 12, "home": 3])
        precondition(december.lastReadingBy["work"] == date(12, 4, 8))
        precondition(december.apiRecorded && december.api == 0)

        var brief = Manager.Brief(date: date(12, 2, 8), model: "fixture")
        brief.headline = "Usage review"
        brief.nextActions = ["Review plans", "Enter December Revenue"]
        brief.findings = [.init(waste: "Income was $12345", fix: "Review locally")]
        let status = brief.sharedStatus(dateFormatter: ISO8601DateFormatter())
        precondition(status["headline"] as? String == "Usage review")
        precondition(status["nextActions"] as? [String] == ["Review plans"])
        precondition((status["findings"] as? [[String: String]])?.isEmpty == true)
        precondition(brief.nextActions.count == 2 && brief.findings.count == 1)
        print("Money history tests passed")
    }
}
