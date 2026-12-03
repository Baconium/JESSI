import Foundation

final class CellularJITEnabler {
    func setAirplaneMode(enabled: Bool) {
        var url = URLComponents()
        url.scheme = "shortcuts"
        url.host = "run-shortcut"
        url.queryItems = [URLQueryItem(name: "name", value: "JESSI%20Cellular%20Manager"),
                          URLQueryItem(name: "input", value: "text"),
                          URLQueryItem(name: "text", value: (enabled ? "TurnOn " : "TurnOff ") + (jessi_is_livecontainer_installed() ? "LiveContainer" : "Standalone"))]
    }
}