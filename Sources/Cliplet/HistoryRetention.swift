import Foundation

enum HistoryRetention: String, CaseIterable, Identifiable {
    case day, week, month, threeMonths, halfYear, year, never
    var id: String { rawValue }
    var label: String {
        switch self {
        case .day: return "一天"
        case .week: return "一周"
        case .month: return "一个月"
        case .threeMonths: return "三个月"
        case .halfYear: return "半年"
        case .year: return "一年"
        case .never: return "永不"
        }
    }
    func cutoff(now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .day: return calendar.date(byAdding: .day, value: -1, to: now)
        case .week: return calendar.date(byAdding: .day, value: -7, to: now)
        case .month: return calendar.date(byAdding: .month, value: -1, to: now)
        case .threeMonths: return calendar.date(byAdding: .month, value: -3, to: now)
        case .halfYear: return calendar.date(byAdding: .month, value: -6, to: now)
        case .year: return calendar.date(byAdding: .year, value: -1, to: now)
        case .never: return nil
        }
    }
}
