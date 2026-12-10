import Foundation

/// Keep the locator in terminalSessionID, like Zellij. Older records contain just
/// the surface ID. The slash separates cmux IDs, including refs like workspace:1.
public enum CmuxTarget {
    static func sessionID(environment: [String: String]) -> String? {
        guard let surface = environment["CMUX_SURFACE_ID"], !surface.isEmpty else { return nil }
        guard let workspace = environment["CMUX_WORKSPACE_ID"], !workspace.isEmpty else { return surface }
        return "cmux/\(workspace)/\(surface)"
    }

    /// A scoped surface.focus selects the owning window, workspace and tab in
    /// one operation. A separate workspace.select can restore focus between calls.
    public static func focusRequest(sessionID: String) throws -> Data {
        let parts = sessionID.components(separatedBy: "/")
        let params: [String: String]
        if parts.count == 3, parts[0] == "cmux", !parts[1].isEmpty, !parts[2].isEmpty {
            params = ["workspace_id": parts[1], "surface_id": parts[2]]
        } else {
            params = ["surface_id": sessionID]
        }
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "surface.focus", "params": params]
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(0x0a)
        return data
    }
}
