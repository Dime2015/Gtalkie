import Foundation
import Observation

struct ModelPricing: Sendable {
    let inputPerMillion: Double
    let cachedInputPerMillion: Double
    let outputPerMillion: Double
    let audioOutputPerMillion: Double
    let groundingPerCall: Double
}

enum PricingCatalog {
    static func pricing(for modelId: String, now: Date = Date()) -> ModelPricing {
        let id = modelId.lowercased()
        let isPost2026 = Calendar(identifier: .gregorian).component(.year, from: now) >= 2027

        if id.contains("tts") {
            let isLite = id.contains("lite")
            if isPost2026 {
                return ModelPricing(
                    inputPerMillion: isLite ? 0.50 : 1.00,
                    cachedInputPerMillion: 0.10,
                    outputPerMillion: isLite ? 9.00 : 18.00,
                    audioOutputPerMillion: isLite ? 9.00 : 18.00,
                    groundingPerCall: 0
                )
            } else {
                return ModelPricing(
                    inputPerMillion: isLite ? 0.25 : 0.50,
                    cachedInputPerMillion: 0.05,
                    outputPerMillion: isLite ? 4.50 : 9.00,
                    audioOutputPerMillion: isLite ? 4.50 : 9.00,
                    groundingPerCall: 0
                )
            }
        }
        if id.contains("gemini-4-carbon") || id.contains("gemini-4-argon") {
            return ModelPricing(inputPerMillion: 4.00, cachedInputPerMillion: 0.40, outputPerMillion: 20.00, audioOutputPerMillion: 20.00, groundingPerCall: 0.035)
        }
        if id.contains("gemini-4-neon") {
            return ModelPricing(inputPerMillion: 3.00, cachedInputPerMillion: 0.30, outputPerMillion: 15.00, audioOutputPerMillion: 15.00, groundingPerCall: 0.035)
        }
        if id.contains("gemini-4-hydrogen") {
            return ModelPricing(inputPerMillion: 1.50, cachedInputPerMillion: 0.15, outputPerMillion: 7.50, audioOutputPerMillion: 7.50, groundingPerCall: 0.035)
        }
        if id.contains("pro") {
            return ModelPricing(inputPerMillion: 2.00, cachedInputPerMillion: 0.20, outputPerMillion: 12.00, audioOutputPerMillion: 12.00, groundingPerCall: 0.035)
        }
        if id.contains("transcribe") {
            return ModelPricing(inputPerMillion: 0.50, cachedInputPerMillion: 0.05, outputPerMillion: 2.50, audioOutputPerMillion: 2.50, groundingPerCall: 0)
        }
        if id.contains("embed") {
            return ModelPricing(inputPerMillion: 0.15, cachedInputPerMillion: 0.15, outputPerMillion: 0, audioOutputPerMillion: 0, groundingPerCall: 0)
        }
        return ModelPricing(inputPerMillion: 0.30, cachedInputPerMillion: 0.03, outputPerMillion: 2.50, audioOutputPerMillion: 2.50, groundingPerCall: 0.035)
    }

    static func estimateUSD(
        modelId: String,
        promptTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        thoughtTokens: Int,
        audioOutputTokens: Int,
        groundingCalls: Int,
        now: Date = Date()
    ) -> Double {
        let p = pricing(for: modelId, now: now)
        let uncachedPrompt = max(0, promptTokens - cachedTokens)
        let textOut = max(0, outputTokens - audioOutputTokens) + thoughtTokens

        let costInput = (Double(uncachedPrompt) / 1_000_000.0) * p.inputPerMillion
        let costCached = (Double(cachedTokens) / 1_000_000.0) * p.cachedInputPerMillion
        let costTextOut = (Double(textOut) / 1_000_000.0) * p.outputPerMillion
        let costAudioOut = (Double(audioOutputTokens) / 1_000_000.0) * p.audioOutputPerMillion
        let costGrounding = Double(groundingCalls) * p.groundingPerCall
        return costInput + costCached + costTextOut + costAudioOut + costGrounding
    }
}

enum QuotaState: Equatable {
    case ok
    case softWarning(spent: Double, limit: Double)
    case hardStopped(spent: Double, limit: Double)
}

@MainActor
@Observable
final class QuotaTracker {
    var monthlyEntries: [UsageEntry] = []
    var temporaryBypassGranted: Bool = false
    private var loadedMonthKey: String = ""

    var totalMonthlyUSD: Double {
        monthlyEntries.reduce(0) { $0 + $1.estimatedUSD }
    }

    func spendByCategory() -> [(UsageCategory, Double)] {
        UsageCategory.allCases.map { cat in
            let sum = monthlyEntries.filter { $0.category == cat }.reduce(0) { $0 + $1.estimatedUSD }
            return (cat, sum)
        }
        .filter { $0.1 > 0 }
        .sorted { $0.1 > $1.1 }
    }

    /// Returns 14-day daily spend buckets ending today for the editorial artifact bar chart.
    func dailySpendLast14Days(now: Date = Date()) -> [(dayLabel: String, usd: Double, isToday: Bool)] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        var buckets: [(String, Double, Bool)] = []
        for offset in stride(from: -13, through: 0, by: 1) {
            guard let day = cal.date(byAdding: .day, value: offset, to: todayStart),
                  let nextDay = cal.date(byAdding: .day, value: 1, to: day) else { continue }
            let sum = monthlyEntries
                .filter { $0.createdAt >= day && $0.createdAt < nextDay }
                .reduce(0) { $0 + $1.estimatedUSD }
            let dayNum = cal.component(.day, from: day)
            buckets.append(("\(dayNum)", sum, offset == 0))
        }
        return buckets
    }

    func state(for settings: AppSettings) -> QuotaState {
        ensureCurrentMonthFreshSync()
        let spent = totalMonthlyUSD
        let effectiveSoft = min(settings.softWarningUSD, settings.hardStopUSD)
        if settings.hardStopEnabled && !temporaryBypassGranted && spent >= settings.hardStopUSD {
            return .hardStopped(spent: spent, limit: settings.hardStopUSD)
        }
        if spent >= effectiveSoft {
            return .softWarning(spent: spent, limit: effectiveSoft)
        }
        return .ok
    }

    func canSendNewRequest(settings: AppSettings) -> Bool {
        if case .hardStopped = state(for: settings) {
            return false
        }
        return true
    }

    private func ensureCurrentMonthFreshSync() {
        let currentKey = SQLiteDB.monthKey(for: Date())
        if !loadedMonthKey.isEmpty && loadedMonthKey != currentKey {
            loadedMonthKey = currentKey
            monthlyEntries = []
            temporaryBypassGranted = false
            Task { await reload() }
        }
    }

    func reload() async {
        loadedMonthKey = SQLiteDB.monthKey(for: Date())
        monthlyEntries = await SQLiteDB.shared.loadMonthlyUsage()
    }

    func record(
        category: UsageCategory,
        modelId: String,
        promptTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        thoughtTokens: Int,
        audioOutputTokens: Int,
        groundingCalls: Int
    ) async {
        ensureCurrentMonthFreshSync()
        let usd = PricingCatalog.estimateUSD(
            modelId: modelId,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            thoughtTokens: thoughtTokens,
            audioOutputTokens: audioOutputTokens,
            groundingCalls: groundingCalls
        )
        let entry = UsageEntry(
            id: UUID().uuidString,
            createdAt: Date(),
            category: category,
            modelId: modelId,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            thoughtTokens: thoughtTokens,
            audioOutputTokens: audioOutputTokens,
            groundingCalls: groundingCalls,
            estimatedUSD: usd
        )
        await SQLiteDB.shared.insertUsage(entry)
        monthlyEntries.insert(entry, at: 0)
    }

    func resetMonth() async {
        await SQLiteDB.shared.resetCurrentMonthUsage()
        monthlyEntries = []
        temporaryBypassGranted = false
    }
}
