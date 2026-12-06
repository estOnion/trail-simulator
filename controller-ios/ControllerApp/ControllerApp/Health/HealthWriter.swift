import Foundation
import Combine
import HealthKit

@MainActor
final class HealthWriter: ObservableObject {
    private let store = HKHealthStore()
    @Published var authorized = false
    @Published var lastError: String?
    /// The problem behind `lastError`, for the notice it raises (STP-30).
    @Published var problem: LocalProblem?

    private var writeTypes: Set<HKSampleType> {
        [
            HKQuantityType(.stepCount),
            HKQuantityType(.distanceWalkingRunning),
        ]
    }

    /// Records a problem beside its text.
    func fail(_ problem: LocalProblem, text: String) {
        lastError = text
        self.problem = problem
    }

    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            fail(.healthUnavailable, text: "HealthKit not available on this device")
            return
        }
        do {
            try await store.requestAuthorization(toShare: writeTypes, read: [])
            if store.authorizationStatus(for: HKQuantityType(.stepCount)) == .sharingDenied {
                fail(.healthDenied, text: "HealthKit write permission denied")
            } else {
                authorized = true
            }
        } catch {
            fail(.healthDenied, text: "HealthKit auth failed: \(error.localizedDescription)")
        }
    }

    func writeSteps(count: Int, distanceMeters: Double, end: Date) async {
        let start = end.addingTimeInterval(-Double(count))
        let stepType = HKQuantityType(.stepCount)
        let stepSample = HKQuantitySample(
            type: stepType,
            quantity: HKQuantity(unit: .count(), doubleValue: Double(count)),
            start: start,
            end: end
        )
        let distType = HKQuantityType(.distanceWalkingRunning)
        let distSample = HKQuantitySample(
            type: distType,
            quantity: HKQuantity(unit: .meter(), doubleValue: distanceMeters),
            start: start,
            end: end
        )
        do {
            try await store.save([stepSample, distSample])
        } catch {
            fail(.healthWriteFailed, text: "write failed: \(error.localizedDescription)")
        }
    }
}
