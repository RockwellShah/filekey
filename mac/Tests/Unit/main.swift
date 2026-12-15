// Unit tests: plain functions of the core and the app, run without the app's windows (Tests/unit.sh builds this
// with Sources/Core and Sources/App, leaving out the app's own main.swift).
import Foundation

MainActor.assumeIsolated {
    coreTests()
    appTests()
    securityKeyTests()
}
print("unit: \(unitFailures == 0 ? "ALL PASS" : "\(unitFailures) FAILED") (\(unitChecks) checks)")
exit(unitFailures == 0 ? 0 : 1)
