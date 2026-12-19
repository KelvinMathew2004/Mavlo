import Foundation
@main
struct CouchRemoteProtocolTests {
    static func main() {
        func request(_ line: String) -> CouchRemoteRequest? {
            CouchRemoteRequest(Data((line + " HTTP/1.1\r\nHost: localhost\r\n\r\n").utf8))
        }
        let valid = request("POST /api/cmd?t=token&c=abc&a=seek&v=-10")!
        precondition(valid.commandIsValid && valid.allowedMethod && valid.clientID == "abc")
        precondition(request("GET /api/cmd?t=token&a=toggle")?.allowedMethod == false)
        precondition(request("POST /api/cmd?t=token&a=seek&v=nan")?.commandIsValid == false)
        precondition(request("POST /api/cmd?t=token&a=vol&v=999")?.commandIsValid == false)
        precondition(request("POST /api/cmd?t=a&t=b&a=toggle") == nil)
        precondition(request("GET //remote.example/api/state") == nil)
        precondition(CouchRemoteRequest(Data("GET /api/state HTTP/1.1\r\n".utf8)) == nil)
        var presence = CouchRemotePresence()
        let now = Date(timeIntervalSince1970: 0)
        presence.touch("first", at: now)
        presence.listen("second", active: true, at: now)
        presence.prune(at: now.addingTimeInterval(16), retainListening: true)
        precondition(presence.count == 1 && presence.isListening)
        presence.prune(at: now.addingTimeInterval(16))
        precondition(presence.count == 0 && !presence.isListening)
        print("Couch remote protocol checks passed")
    }
}
