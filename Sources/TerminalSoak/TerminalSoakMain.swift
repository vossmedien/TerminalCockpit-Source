import Foundation

@main
struct TerminalSoakMain {
    @MainActor
    static func main() async {
        do {
            let options = try SoakOptions.parse(arguments: CommandLine.arguments)
            let report = await SoakRunner(options: options).run()
            try report.write(to: options.outputURL)
            print(
                "Terminal soak completed: \(report.inputOperations) inputs, " +
                    "\(report.errors.count) errors, \(report.budgetViolations.count) budget violations",
            )
            if !report.passed {
                Foundation.exit(EXIT_FAILURE)
            }
        } catch {
            print(error.localizedDescription)
            Foundation.exit(EXIT_FAILURE)
        }
    }
}
