import Observation

@MainActor
@Observable
final class AppRuntimeEnvironmentLoader {
    private(set) var environment: AppRuntimeEnvironment?
    private var isLoading = false

    func load() async {
        guard environment == nil, !isLoading else {
            return
        }
        isLoading = true
        environment = await AppRuntimeEnvironment.live()
        isLoading = false
    }
}
