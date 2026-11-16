import Foundation
import GaeaProtocol
import Testing

@Suite("Offer fields")
struct OfferTests {
    @Test func decomposeLimitsAndSupports() throws {
        let offer = PluginManifest.Offer(operation: "image.decompose", profile: "image", model: ["id": "layers"],
                                         limits: PluginManifest.Limits(maxLayerCount: 12), supports: ["composite": true])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any])
        #expect((json["limits"] as? [String: Any])?["max_layer_count"] as? Int == 12)
        #expect((json["supports"] as? [String: Bool]) == ["composite": true])
        let back = try JSONDecoder().decode(PluginManifest.Offer.self, from: JSONEncoder().encode(offer))
        #expect(back.limits?.maxLayerCount == 12 && back.supports == ["composite": true])
    }

    @Test func absentFieldsStayAbsent() throws {
        let offer = PluginManifest.Offer(operation: "image.generate", profile: "image", model: ["id": "m"])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any])
        #expect(json["supports"] == nil)
    }

    @Test func promptProfileTextOnlyTasks() throws {
        let profile = PluginManifest.PromptProfile(
            id: "fibo2", version: 1, title: "Fibo 2.0", models: ["fibo-2-dev"], policy: .recommended,
            tasks: ["imageEdit", "textToImage"], structured: true, suggestsSize: false, laysOutCanvas: false, large: true,
            passThroughStructured: true, detailedAtWords: nil, textOnlyTasks: ["imageEdit"])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        #expect(json["text_only_tasks"] as? [String] == ["imageEdit"])
        #expect(try JSONDecoder().decode(PluginManifest.PromptProfile.self, from: JSONEncoder().encode(profile)) == profile)
        // A manifest written before 0.16.0 has no such key and still decodes.
        var older = json; older["text_only_tasks"] = nil
        let back = try JSONDecoder().decode(PluginManifest.PromptProfile.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(back.textOnlyTasks == nil && back.tasks == profile.tasks)
    }
}
