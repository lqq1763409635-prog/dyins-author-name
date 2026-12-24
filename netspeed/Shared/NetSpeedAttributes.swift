import ActivityKit
import Foundation

struct NetSpeedAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var downText: String
        var upText: String
    }
    var title: String
}
