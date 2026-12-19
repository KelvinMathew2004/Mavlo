import Foundation

@main
struct CrashReportSummaryTests {
    static func main() throws {
        let report = Data("""
        {"app_name":"Mavlo","bundleID":"com.kelvinmathew.mavlo","incident_id":"private-id"}
        {"bundleInfo":{"CFBundleIdentifier":"com.kelvinmathew.mavlo","CFBundleShortVersionString":"1.1.0"},
         "exception":{"type":"EXC_BAD_ACCESS","message":"private-path"},
         "termination":{"namespace":"SIGNAL","code":11,"indicator":"private-token"},
         "faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"imageOffset":24,"symbol":"private-symbol"},
                                                  {"imageIndex":1,"imageOffset":57}]}],
         "usedImages":[{"name":"Mavlo","path":"/Users/private/Mavlo.app"},
                       {"name":"library","path":"/Users/private/Library"}]}
        """.utf8)
        let summary = try CrashReportSummary.redact(report)
        let result = try JSONSerialization.jsonObject(with: summary) as! [String: Any]
        precondition(result["appVersion"] as? String == "1.1.0")
        precondition(result["exception"] as? String == "EXC_BAD_ACCESS")
        precondition(result["terminationCode"] as? Int == 11)
        precondition(result["appFrameOffsets"] as? [Int] == [24])
        precondition(!String(decoding: summary, as: UTF8.self).contains("private"))

        let otherApp = Data(#"{"bundleID":"com.example.Other"}"#.utf8) + Data([0x0A]) + report
        for invalid in [otherApp, Data(), Data(repeating: 0x20, count: 8 * 1024 * 1024 + 1)] {
            do {
                _ = try CrashReportSummary.redact(invalid)
                fatalError("Invalid crash report was accepted.")
            } catch CrashReportSummary.ReportError.unsupported { }
        }
        print("Crash report validation, allowlist and redaction checks passed")
    }
}
