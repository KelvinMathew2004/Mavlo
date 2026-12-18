import Foundation

@main struct AccessibilityValuesTests {
    static func main() {
        precondition(AccessibilityValues.adjusted(95, in: 0...100, step: 10, direction: 1) == 100)
        precondition(AccessibilityValues.adjusted(5, in: 0...100, step: 10, direction: -1) == 0)
        precondition(AccessibilityValues.adjusted(0.2, in: 0...1, step: 0.1, direction: -1) == 0.1)
        precondition(AccessibilityValues.time(3661) == "1:01:01")
        precondition(AccessibilityValues.time(65) == "1:05")
        precondition(AccessibilityValues.time(.nan) == "0:00")
        precondition(AccessibilityValues.progress(0) == "Unwatched")
        precondition(AccessibilityValues.progress(42.1) == "42% watched")
        precondition(AccessibilityValues.progress(100) == "Watched")
        print("Accessibility value checks passed")
    }
}
