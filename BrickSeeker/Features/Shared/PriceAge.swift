import Foundation

/// "il y a X jours"-style wording for a price's `fetchedAt` (#244). A price is kept indefinitely
/// now — no TTL evicts it — so anywhere one is shown must also be able to say how old it is,
/// or a six-month-old quote reads as today's. Kept as plain day/month arithmetic rather than
/// `RelativeDateTimeFormatter` so the wording matches the app's own French phrasing exactly,
/// the same choice already made for the fixed `fr_FR` `Date.FormatStyle`s elsewhere (e.g.
/// `PriceAlertsView.dateStyle`).
enum PriceAge {
    static func caption(for fetchedAt: Date, now: Date = Date()) -> String {
        let days = max(0, Calendar.current.dateComponents([.day], from: fetchedAt, to: now).day ?? 0)
        switch days {
        case 0: return "aujourd'hui"
        case 1: return "il y a 1 jour"
        case 2..<7: return "il y a \(days) jours"
        case 7..<14: return "il y a 1 semaine"
        case 14..<60: return "il y a \(days / 7) semaines"
        case 60..<730: return "il y a \(days / 30) mois"
        default: return "il y a \(days / 365) ans"
        }
    }
}
