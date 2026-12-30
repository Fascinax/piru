import Foundation
import Observation
import SwiftData
#if canImport(WidgetKit) && !os(Android)
    import WidgetKit
#endif

/// Detects device time zone changes — live via `.NSSystemTimeZoneDidChange`
/// (or Android's `onTimeZoneChanged`) as well as across launches and returns to
/// the foreground — so views invalidate cached day boundaries and persisted
/// ``RoutineOccurrence/dueDay`` rows re-anchor onto the same calendar date in
/// the new zone.
@Observable
@MainActor
final class TimeZoneMonitor {
    static let shared = TimeZoneMonitor()

    /// Device-level last observed time zone identifier. Drives UI and cache
    /// invalidation even while viewing a linked profile or before a store opens.
    static let systemZoneKey = "lastKnownSystemTimeZoneIdentifier"

    /// Per-profile base key for the time zone each profile's persisted
    /// ``RoutineOccurrence/dueDay`` values were last anchored to.
    static let storeZoneKeyBase = "lastKnownStoreTimeZoneIdentifier"

    /// The latest observed system time zone identifier.
    private(set) var currentIdentifier: String
    /// Incremented on every detected time zone change so SwiftUI views and
    /// caches that key off it refresh immediately.
    private(set) var revision = 0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var installed = false
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var containerProvider: (() -> ModelContainer?)?

    init(
        defaults: UserDefaults = UserDefaults(suiteName: AppIdentity.appGroup) ?? .standard,
        initialZoneID: String = TimeZone.current.identifier,
    ) {
        self.defaults = defaults
        currentIdentifier = initialZoneID
    }

    /// Registers the live system time zone change observer once per process.
    func install(containerProvider: @escaping @MainActor () -> ModelContainer?) {
        self.containerProvider = containerProvider
        guard !installed else { return }
        installed = true
        #if !os(Android)
            observer = NotificationCenter.default.addObserver(
                forName: .NSSystemTimeZoneDidChange,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleSystemTimeZoneChange(container: self.containerProvider?())
                }
            }
        #endif
    }

    /// Responds to a live OS time zone notification (iOS/macOS or Android).
    func handleSystemTimeZoneChange(container: ModelContainer?) {
        #if !os(Android)
            NSTimeZone.resetSystemTimeZone()
        #endif
        let current = TimeZone.current.identifier
        let capturedProfileID = ProfileScope.currentID
        let isLinked = ProfileScope.linkedProfile?.id == capturedProfileID
        let changed = reconcileIfNeeded(
            container: container,
            profileID: capturedProfileID,
            currentZoneID: current,
            forceNotify: true,
        )
        guard changed else { return }
        invalidateExternalCaches()
        guard let container, !container.isLaunchFallback else { return }
        Task(name: "Resync med reminders after time zone change") {
            await SubstanceStore.shared.ensureAllLoaded()
            if DoseLogService.takesBookkeeping(capturedProfileID), !isLinked {
                ProfileScope.$pinned.withValue(capturedProfileID) {
                    DoseNotificationManager.syncMedReminders(in: container.mainContext)
                }
            }
            await AppLaunch.syncOtherProfilesReminders()
        }
    }

    /// Checks whether the system time zone moved since `profileID`'s store was
    /// last reconciled (launch, foreground, profile switch, background refresh,
    /// remote merge, or background profile reminder sync). Re-anchors
    /// `RoutineOccurrence.dueDay` before reminder reconciliation runs so
    /// today's occurrences are neither expired as `missed` nor duplicated.
    @discardableResult
    func reconcileStoreIfNeeded(
        container: ModelContainer?,
        profileID: UUID = ProfileScope.currentID,
    ) -> Bool {
        #if !os(Android)
            NSTimeZone.resetSystemTimeZone()
        #endif
        let current = TimeZone.current.identifier
        let changed = reconcileIfNeeded(
            container: container,
            profileID: profileID,
            currentZoneID: current,
            forceNotify: false,
        )
        if changed {
            invalidateExternalCaches()
        }
        return changed
    }

    /// Pure state and store reconciliation over injectable `defaults` and
    /// `currentZoneID`, keeping multi-profile and travel transitions directly
    /// unit-testable without touching global system settings.
    @discardableResult
    func reconcileIfNeeded(
        container: ModelContainer?,
        profileID: UUID = ProfileScope.currentID,
        currentZoneID: String = TimeZone.current.identifier,
        forceNotify: Bool = false,
        reanchor: (TimeZone, TimeZone, ModelContext) throws -> Int = RoutineOccurrenceService.reanchorDueDays(from:to:in:),
    ) -> Bool {
        guard let toZone = TimeZone(identifier: currentZoneID) else { return false }

        let previousSystem = defaults.string(forKey: Self.systemZoneKey)
        var systemChanged = false
        if previousSystem == nil {
            defaults.set(currentZoneID, forKey: Self.systemZoneKey)
        } else if previousSystem != currentZoneID {
            defaults.set(currentZoneID, forKey: Self.systemZoneKey)
            systemChanged = true
        }
        if forceNotify, currentIdentifier != currentZoneID {
            systemChanged = true
        }

        var storeChanged = false
        if let container, !container.isLaunchFallback,
           DoseLogService.takesBookkeeping(profileID),
           ProfileScope.linkedProfile?.id != profileID {
            let storeKey = ProfileScope.key(Self.storeZoneKeyBase, for: profileID)
            let previousStore = defaults.string(forKey: storeKey) ?? previousSystem
            if let previousStore {
                if previousStore != currentZoneID,
                   let fromZone = TimeZone(identifier: previousStore) {
                    do {
                        _ = try reanchor(fromZone, toZone, container.mainContext)
                        defaults.set(currentZoneID, forKey: storeKey)
                        storeChanged = true
                    } catch {
                        // Keep the previous marker so the next pass retries re-anchoring.
                    }
                }
            } else {
                defaults.set(currentZoneID, forKey: storeKey)
            }
        }

        if systemChanged || storeChanged {
            currentIdentifier = currentZoneID
            revision += 1
            return true
        }
        if currentIdentifier != currentZoneID {
            currentIdentifier = currentZoneID
        }
        return false
    }

    private func invalidateExternalCaches() {
        try? TimelineStripCache.clear()
        #if canImport(WidgetKit) && !os(Android)
            WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
