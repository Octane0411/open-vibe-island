import Foundation
import Testing
@testable import OpenIslandCore

struct CmuxTargetTests {
    private struct Request: Decodable {
        let id: Int
        let method: String
        let params: [String: String]
    }

    private func decode(_ id: String) throws -> [Request] {
        let data = try CmuxTarget.focusRequest(sessionID: id)
        #expect(data.last == 10)
        return try data.split(separator: 10).map { try JSONDecoder().decode(Request.self, from: Data($0)) }
    }

    @Test func scopesSurfaceFocusToItsWorkspace() throws {
        let id = try #require(CmuxTarget.sessionID(environment: [
            "CMUX_WORKSPACE_ID": "workspace:2", "CMUX_SURFACE_ID": "surface:4"
        ]))
        #expect(id == "cmux/workspace:2/surface:4")
        let requests = try decode(id)
        #expect(requests.map(\.method) == ["surface.focus"])
        #expect(requests.map(\.id) == [1])
        #expect(requests.last?.params == ["workspace_id": "workspace:2", "surface_id": "surface:4"])
    }

    @Test func keepsLegacySurfaceAndEscapesSocketInput() throws {
        let surface = "old\"\nid"
        #expect(CmuxTarget.sessionID(environment: ["CMUX_SURFACE_ID": surface]) == surface)
        #expect(CmuxTarget.sessionID(environment: ["CMUX_WORKSPACE_ID": "w"]) == nil)
        let requests = try decode(surface)
        #expect(requests.map(\.method) == ["surface.focus"])
        #expect(requests.first?.params == ["surface_id": surface])
    }
}
