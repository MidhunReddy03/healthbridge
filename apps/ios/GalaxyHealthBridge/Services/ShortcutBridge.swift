import Foundation
import SwiftUI
import UIKit
import os

/// Hands samples to a user-installed Shortcut when HealthKit is unavailable.
///
/// A free Apple ID cannot carry the `com.apple.developer.healthkit` entitlement:
/// Apple only issues it to paid Developer Program profiles. When the app is
/// signed for free, `HKHealthStore.requestAuthorization` fails with
/// "Missing com.apple.developer.healthkit entitlement" and every write is
/// rejected. Shortcuts is Apple's own app and already holds that entitlement,
/// so it can log the samples on our behalf.
///
/// Flow:
///   1. BLE sync collects samples, `ingest` turns daily totals into deltas and
///      parks them in a pending queue (persisted across launches).
///   2. `sendToHealth` opens `shortcuts://run-shortcut` with the batch as text.
///   3. The Shortcut logs each sample, then opens `galaxyhealthbridge://ack`.
///   4. `acknowledge` drops exactly the items that were sent.
///
/// Every entry point is `@MainActor`; the type itself is not isolated so the
/// singleton can be reached from SwiftUI stored-property initialisers.
final class ShortcutBridge: ObservableObject {

    /// Single instance shared by the sync coordinator and the UI.
    static let shared = ShortcutBridge()

    /// The Shortcut the user has to create. Must match exactly.
    static let shortcutName = "Galaxy Health Bridge"

    /// One pending sample, trimmed for the URL payload.
    struct Item: Codable, Equatable {
        var uid: String
        var t: String      // steps | hr | cal | dist
        var v: Double
        var d: String      // ISO-8601, UTC
    }

    /// `shortcuts://` payloads travel through a URL, so keep each batch small
    /// and let the remainder wait for the next tap.
    private static let batchLimit = 120

    /// Types the watch reports as a running "so far today" total. Health *sums*
    /// whatever we add, so these must be converted to deltas or the user's step
    /// count multiplies on every sync.
    private static let additive: Set<CanonicalSampleType> = [.steps, .distance, .activeEnergy]

    @Published private(set) var pending: [Item] = []
    @Published private(set) var lastSent: Int = 0
    @Published private(set) var lastError: String?

    private let pendingKey = "ghb.shortcut.pending.v1"
    private let totalsKey  = "ghb.shortcut.totals.v1"
    private let log = Logger(subsystem: "dev.galaxyhealthbridge", category: "shortcut")

    init() { load() }

    var pendingCount: Int { pending.count }
    var hasPending: Bool { !pending.isEmpty }

    // MARK: – Ingest

    /// Adds a synced batch to the pending queue. Safe to call repeatedly: deltas
    /// are computed against the last total we emitted, and heart-rate samples are
    /// deduped by their client uid.
    @MainActor
    func ingest(_ samples: [CanonicalSample]) {
        guard !samples.isEmpty else { return }

        var totals = loadTotals()
        let iso = ISO8601DateFormatter()
        iso.timeZone = TimeZone(secondsFromGMT: 0)
        iso.formatOptions = [.withInternetDateTime]
        var incoming: [Item] = []

        for sample in samples {
            guard let value = sample.value, value.isFinite else { continue }
            guard let tag = Self.wireTag(for: sample.type) else { continue }
            let bucket = "\(tag)-\(Self.dayKey(sample.endedAt))"

            if Self.additive.contains(sample.type) {
                let previous = totals[bucket] ?? 0
                totals[bucket] = value
                let delta = value - previous
                guard delta > 0 else { continue }
                // Shortcuts logs distance in km, the watch reports metres.
                let out = (tag == "dist") ? delta / 1_000.0 : delta
                incoming.append(
                    Item(uid: "\(sample.clientUid)#\(Int(delta.rounded()))",
                         t: tag,
                         v: out,
                         d: iso.string(from: sample.endedAt))
                )
            } else {
                incoming.append(
                    Item(uid: sample.clientUid, t: tag, v: value, d: iso.string(from: sample.endedAt))
                )
            }
        }
        saveTotals(totals)

        guard !incoming.isEmpty else { return }
        let known = Set(pending.map(\.uid))
        let fresh = incoming.filter { !known.contains($0.uid) }
        guard !fresh.isEmpty else { return }

        pending.append(contentsOf: fresh)
        if pending.count > 5_000 { pending.removeFirst(pending.count - 5_000) }
        save()
        log.info("queued \(fresh.count) samples, \(self.pending.count) pending")
    }

    // MARK: – Handoff

    /// Opens the Shortcut with the next batch as its text input.
    @MainActor
    func sendToHealth() {
        guard !pending.isEmpty else { return }
        let slice = Array(pending.prefix(Self.batchLimit))
        let payload = Payload(samples: slice.map { Sample(t: $0.t, v: $0.v, d: $0.d) })

        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            lastError = "Could not encode the sample batch."
            return
        }

        var comps = URLComponents()
        comps.scheme = "shortcuts"
        comps.host = "run-shortcut"
        comps.queryItems = [
            URLQueryItem(name: "name", value: Self.shortcutName),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: json),
        ]
        guard let url = comps.url else {
            lastError = "Could not build the Shortcuts link."
            return
        }

        lastSent = slice.count
        lastError = nil
        log.info("handing off \(slice.count) samples")

        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            guard !opened else { return }
            Task { @MainActor in
                self?.lastSent = 0
                self?.lastError = "Shortcuts would not open. Check the shortcut is named \"\(Self.shortcutName)\"."
            }
        }
    }

    /// Called when the Shortcut opens `galaxyhealthbridge://ack`. Only clears
    /// when we actually sent something, so a manual run cannot wipe the queue.
    @MainActor
    func acknowledge() {
        guard lastSent > 0 else { return }
        let count = min(lastSent, pending.count)
        pending.removeFirst(count)
        lastSent = 0
        save()
        log.info("acknowledged \(count) samples, \(self.pending.count) still pending")
    }

    @MainActor
    func clear() {
        pending.removeAll()
        lastSent = 0
        lastError = nil
        save()
    }

    // MARK: – Persistence

    private func save() {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: pendingKey)
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: pendingKey),
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return }
        pending = items
    }

    private func loadTotals() -> [String: Double] {
        guard let raw = UserDefaults.standard.dictionary(forKey: totalsKey) else { return [:] }
        var out: [String: Double] = [:]
        for (key, value) in raw {
            if let d = value as? Double { out[key] = d }
            else if let n = value as? NSNumber { out[key] = n.doubleValue }
        }
        return out
    }

    private func saveTotals(_ totals: [String: Double]) {
        UserDefaults.standard.set(totals, forKey: totalsKey)
    }

    // MARK: – Mapping

    private static func wireTag(for type: CanonicalSampleType) -> String? {
        switch type {
        case .steps:        return "steps"
        case .heartRate:    return "hr"
        case .activeEnergy: return "cal"
        case .distance:     return "dist"
        default:            return nil
        }
    }

    private static func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd"
        return f.string(from: date)
    }

    private struct Payload: Encodable { let samples: [Sample] }
    private struct Sample: Encodable {
        let t: String
        let v: Double
        let d: String
    }
}
