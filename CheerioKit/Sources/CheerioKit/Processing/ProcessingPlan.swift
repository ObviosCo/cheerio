import Foundation
import SwiftData

/// A non-nil plan marks a stopped meeting awaiting local processing. Keep
/// the legacy fields and types intact for SwiftData, including crash recovery
/// across an upgrade. They are inert and never included in MeetingExport.
public struct ProcessingPlan: Codable, Sendable, Equatable {
    public var runCallback: Bool
    public var callbackPrompt: String
    public var triggerID: UUID?

    public init(runCallback: Bool = false, callbackPrompt: String = "", triggerID: UUID? = nil) {
        self.runCallback = runCallback
        self.callbackPrompt = callbackPrompt
        self.triggerID = triggerID
    }
}

extension Meeting {
    /// Meetings a previous run left in the holding state — the app quit or crashed
    /// while one sat waiting for input. The plan on the row is the recovery
    /// contract: it only exists between entering the hold and processing being
    /// claimed, so any row still carrying one was never processed.
    ///
    /// `endedAt != nil` in the predicate is safe to rely on, not just an
    /// optimization: the plan is only ever assigned in the same synchronous stretch
    /// that sets `endedAt`, so a plan on a still-open row can't exist. A crash
    /// mid-*recording* leaves neither, and stays
    /// `StorageMigration.closeAbandonedRecordings`' problem, exactly as before.
    ///
    /// The composite plan itself is filtered in memory — `#Predicate` can't reach
    /// into an optional composite attribute — which is fine for a query that runs
    /// once per launch over the finished-meetings set.
    public static func awaitingProcessing(in context: ModelContext) throws -> [Meeting] {
        try context
            .fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.endedAt != nil }))
            .filter { $0.pendingProcessingPlan != nil }
    }
}
