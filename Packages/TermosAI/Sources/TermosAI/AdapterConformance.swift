public enum AIAdapterConformance {
    public enum Scenario: String, CaseIterable, Sendable {
        case trustedConnection
        case changedHostKey
        case firstUseForward
        case changedEndpoint
        case repeatedEndpoint
        case credentialRotation
        case sudoStandardInput
        case chunkedRedaction
        case generationStop
        case revokedDownload
    }

    /// Runs each isolated scenario from AdapterConformance.md. The supplied fixture exercises
    /// the app adapters and returns true only when it observes the required result.
    public static func failures(
        checking exercise: @Sendable (Scenario) async throws -> Bool
    ) async rethrows -> [Scenario] {
        var failures: [Scenario] = []
        for scenario in Scenario.allCases where try await !exercise(scenario) {
            failures.append(scenario)
        }
        return failures
    }
}
