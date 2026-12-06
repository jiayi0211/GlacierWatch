import Foundation
import Combine
import EventKit

struct CalendarEventItem: Identifiable, Equatable {
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let location: String?
    let isAllDay: Bool

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    var formattedStart: String {
        isAllDay ? "全天" : Self.timeFormatter.string(from: startDate)
    }
}

/// iOS 原生 EventKit 真实日历读取服务（读取未来 3 天日程并下发 K65 `bleapi_calendar_request_direct`）
final class CalendarSyncService: ObservableObject {
    @Published var upcomingEvents: [CalendarEventItem] = []
    @Published var isAuthorized: Bool = false
    @Published var statusText: String = "未读取系统日历"

    private let store = EKEventStore()

    func requestAccessAndFetchUpcoming(daysAhead: Int = 3) async -> [CalendarEventItem] {
        let granted = await requestCalendarPermission()
        await MainActor.run {
            self.isAuthorized = granted
        }
        guard granted else {
            await MainActor.run {
                self.statusText = "未授予日历读取权限"
            }
            return []
        }

        let now = Date()
        let end = Calendar.current.date(byAdding: .day, value: max(1, daysAhead), to: now) ?? now.addingTimeInterval(86400 * 3)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let rawEvents = store.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .prefix(10)

        let items = rawEvents.map { ev -> CalendarEventItem in
            let rawTitle = (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return CalendarEventItem(
                id: ev.eventIdentifier ?? UUID().uuidString,
                title: rawTitle.isEmpty ? "未命名日程" : rawTitle,
                startDate: ev.startDate,
                endDate: ev.endDate,
                location: ev.location,
                isAllDay: ev.isAllDay
            )
        }

        await MainActor.run {
            self.upcomingEvents = items
            self.statusText = items.isEmpty ? "未来 \(daysAhead) 天暂无日程" : "已读取 \(items.count) 条近期日程"
        }
        return items
    }

    private func requestCalendarPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            do {
                return try await store.requestFullAccessToEvents()
            } catch {
                return false
            }
        } else {
            return await withCheckedContinuation { cont in
                store.requestAccess(to: .event) { granted, _ in
                    cont.resume(returning: granted)
                }
            }
        }
    }
}
