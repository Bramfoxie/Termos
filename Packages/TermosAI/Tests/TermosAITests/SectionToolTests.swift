import Foundation
import Testing

@testable import TermosAI

@Test func moveHostPutsAHostInASectionOfTheTargetGroup() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "work", assignable: true)
    let web = await harness.app.addSection("Web", to: group.id)
    let host = await harness.app.addHost()
    let moved = try object(try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": group.id.uuidString, "section_id": web.id.uuidString]))
    #expect(moved["group_id"] as? String == group.id.uuidString)
    #expect(moved["section_id"] as? String == web.id.uuidString)
    #expect(moved["section"] as? String == "Web")

    let cleared = try object(try await call(harness, "update_host", [
        "host_id": host.id.uuidString, "section_id": ""]))
    #expect(cleared["section_id"] is NSNull)
    #expect(cleared["section"] is NSNull)
    #expect(cleared["group_id"] as? String == group.id.uuidString)
}

@Test func aSectionOfAnotherGroupIsNotFound() async throws {
    let harness = Harness.make()
    let work = await harness.app.addGroup(name: "work", assignable: true)
    let home = await harness.app.addGroup(name: "home", assignable: true)
    let foreign = await harness.app.addSection("Elsewhere", to: home.id)
    let host = await harness.app.addHost(group: work.id)
    let result = try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": work.id.uuidString, "section_id": foreign.id.uuidString])
    #expect(result.isError)
    #expect(result.text == "section not found")
    let ungrouped = try await call(harness, "move_host", ["host_id": host.id.uuidString, "section_id": foreign.id.uuidString])
    #expect(ungrouped.text == "section not found")
    #expect(await harness.app.snapshot().hosts[host.id]?.groupID == work.id)
}

@Test func movingToAnotherGroupWithoutASectionClearsIt() async throws {
    let harness = Harness.make()
    let work = await harness.app.addGroup(name: "work", assignable: true)
    let home = await harness.app.addGroup(name: "home", assignable: true)
    let web = await harness.app.addSection("Web", to: work.id)
    let host = await harness.app.addHost(group: work.id)
    _ = try await call(harness, "update_host", ["host_id": host.id.uuidString, "section_id": web.id.uuidString])
    let renamed = try object(try await call(harness, "update_host", ["host_id": host.id.uuidString, "label": "x"]))
    #expect(renamed["section"] as? String == "Web")
    let moved = try object(try await call(harness, "move_host", ["host_id": host.id.uuidString, "group_id": home.id.uuidString]))
    #expect(moved["section_id"] is NSNull)
}

@Test func listGroupsNamesTheSectionsInOrder() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "work", assignable: true)
    let web = await harness.app.addSection("Web", to: group.id)
    let data = await harness.app.addSection("Data", to: group.id)
    let items = try array(try await call(harness, "list_groups"))
    let sections = try #require(items.first?["sections"] as? [[String: Any]])
    #expect(sections.compactMap { $0["id"] as? String } == [web.id.uuidString, data.id.uuidString])
    #expect(sections.compactMap { $0["name"] as? String } == ["Web", "Data"])
}
