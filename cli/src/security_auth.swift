import Foundation
import LocalAuthentication

// Gate for disarming the Security Robot: strictly biometric — Touch ID only,
// no password fallback (macOS itself asks for the login password after three
// failed touches). Exit 0 = device owner authenticated; 1 = denied or
// unavailable (recording stays armed — the safe failure mode); --check
// reports availability without prompting (exit 3 when unavailable).
let context = LAContext()
context.localizedFallbackTitle = ""            // hides the "Enter Password" button
let reason = "Authenticate to disarm Security Robot recording"
let policy: LAPolicy = .deviceOwnerAuthenticationWithBiometrics
var canEvaluateError: NSError?

if CommandLine.arguments.contains("--check") {
    let available = context.canEvaluatePolicy(policy, error: &canEvaluateError)
    print(available ? "Touch ID available"
                    : "Touch ID unavailable: \(canEvaluateError?.localizedDescription ?? "unknown reason")")
    exit(available ? 0 : 3)
}

guard context.canEvaluatePolicy(policy, error: &canEvaluateError) else {
    print("Touch ID unavailable: \(canEvaluateError?.localizedDescription ?? "unknown reason")")
    exit(1)
}
let evaluated = DispatchSemaphore(value: 0)
var authenticated = false
context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
    authenticated = success
    evaluated.signal()
}
evaluated.wait()
print(authenticated ? "authenticated" : "denied")
exit(authenticated ? 0 : 1)
