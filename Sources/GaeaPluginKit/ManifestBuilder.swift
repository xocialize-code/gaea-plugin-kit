import Foundation
import GaeaProtocol
import MLXToolKit

/// The versions this kit build writes into hello and the manifest.
public enum GaeaPluginKitInfo {
    /// This kit's version (`hello.kit.version`).
    public static let version = "0.14.1"
    /// The mlx-engine-swift release the plugin linked, read from the linked MLXToolKit itself
    /// (`MLXEngineRelease`, from engine 0.76.0), as the contract below is. Up to kit 0.14.0 this was a
    /// constant in the kit, which stated the wrong release whenever a plugin resolved another one
    /// (SAM-Audio 0.1.0 said 0.74.1 beside contract 1.62.0; Gaea AB-T-0473).
    public static var engineVersion: String { MLXEngineRelease.version }
    /// The engine contract the linked MLXToolKit defines.
    public static var engineContract: String {
        let v = ContractVersion.current
        return "\(v.major).\(v.minor).\(v.patch)"
    }
}

extension GaeaPluginDefinition {
    /// The manifest this definition describes. `models[]` is MLXToolKit's own `PackageManifest` and
    /// `ResolvedLane` per lane, as tools/manifest-gen writes them.
    public func manifest() throws -> PluginManifest {
        try check()
        return PluginManifest(
            id: id, version: version, minGaea: minGaea, team: team, repo: repo, title: title, summary: summary,
            license: license, executable: executable,
            engine: declaresEngine
                ? PluginManifest.EngineRef(version: GaeaPluginKitInfo.engineVersion,
                                           contract: GaeaPluginKitInfo.engineContract)
                : nil,
            models: models.map { model in
                PluginManifest.Model(id: model.id, title: model.title, package: model.manifest,
                                     lanes: model.lanes.map {
                                         PluginManifest.Lane(id: $0.id, default: $0.isDefault,
                                                             resolved: manifestLane(model, $0))
                                     })
            },
            offers: offers.map { offer in model(offer.modelID ?? "").map(offer.withAdapters(of:)) ?? offer },
            helpers: helpers, settings: settings, storage: storage)
    }

    /// A lane as the manifest records it: its resolution, with its model's companions' weights (at their default lanes)
    /// added to what it downloads, so the host sees everything a run reads; and, for the companions the model charges
    /// (`ModelDefinition.composing(_:charged:)`), their memory added to what it holds: persistent bytes summed, the
    /// peak transient the largest of them, since a companion runs before the model and never beside it.
    func manifestLane(_ model: ModelDefinition, _ lane: LaneDefinition) -> ResolvedLane {
        let own = model.resolved(lane)
        let companions: [(id: String, lane: ResolvedLane)] = model.companions.compactMap { id in
            self.model(id).flatMap { companion in companion.defaultLane.map { (id, companion.resolved($0)) } }
        }
        let extra = companions.flatMap(\.lane.weightSources)
        let charged = companions.filter { model.chargedCompanions.contains($0.id) }.map(\.lane)
        guard own.materialization == .engine, !(extra.isEmpty && charged.isEmpty) else { return own }
        var sources = own.weightSources
        for source in extra where !sources.contains(where: { $0.repo == source.repo }) { sources.append(source) }
        return ResolvedLane(
            contractVersion: own.contractVersion, quant: own.quant, footprintQuant: own.footprintQuant,
            persistentBytes: charged.reduce(own.persistentBytes) { $0 + $1.persistentBytes },
            persistentSource: own.persistentSource,
            peakTransientBytes: charged.reduce(own.peakTransientBytes) { max($0, $1.peakTransientBytes) },
            peakTransientSource: own.peakTransientSource,
            activationScaling: own.activationScaling,
            expectedWeightReadBytesPerRun: own.expectedWeightReadBytesPerRun,
            minSustainedReadBytesPerSecond: own.minSustainedReadBytesPerSecond,
            materialization: own.materialization, weightSources: sources, selfMaterializing: own.selfMaterializing,
            capabilities: own.capabilities)
    }

    /// The rules a definition can break before the validator ever sees it.
    func check() throws {
        var problems: [String] = []
        if !GPP.isTeamID(team) {
            problems.append("team \(team) isn't an Apple Team ID (ten capital letters or digits): use the one on your Developer ID certificate")
        }
        for model in models {
            for id in model.companions {
                guard let companion = self.model(id), case .engine = companion.backing, id != model.id else {
                    problems.append("model \(model.id) composes with \(id), which isn't another engine model of this plugin")
                    continue
                }
            }
            if model.lanes.filter(\.isDefault).count != 1 {
                problems.append("model \(model.id) needs exactly one default lane")
            }
            if case .engine(_, let operations) = model.backing {
                if model.manifest.capabilities.isEmpty {
                    problems.append("engine model \(model.id) declares no surfaces, so the engine can't prepare it; make it .custom")
                }
                for op in operations.keys where !serves(op, model: model.id) {
                    problems.append("model \(model.id) maps \(op), which no offer or helper names")
                }
            } else if !model.adapters.isEmpty {
                problems.append("model \(model.id) ships adapters but is not an engine model")
            }
            for adapter in model.adapters {
                let offered = offers.contains { offer in
                    offer.modelID == model.id && adapterCapability(offer.operation).flatMap { capability in
                        model.adapterSupport(capability).map { $0.mismatch(adapter.descriptor, capability: capability) == nil }
                    } == true
                }
                if !offered { problems.append("model \(model.id) ships adapter \(adapter.id), which none of its offers admits") }
            }
            let ids = model.adapters.map(\.id)
            if Set(ids).count != ids.count { problems.append("model \(model.id) ships an adapter id twice") }
        }
        for offer in offers where model(offer.modelID ?? "") == nil {
            problems.append("offer \(offer.operation) names model \(offer.modelID ?? "?"), which isn't declared")
        }
        for helper in helpers where model(helper.model) == nil {
            problems.append("helper \(helper.operation) names model \(helper.model), which isn't declared")
        }
        if !problems.isEmpty {
            throw GPPError(.internal, "Invalid plugin definition: " + problems.joined(separator: "; "))
        }
    }

    /// Settings with every manifest default filled in, then `values` over them.
    func settings(merging values: [String: JSONValue]) -> [String: JSONValue] {
        var merged: [String: JSONValue] = [:]
        for setting in settings {
            if let d = setting.schema["default"] { merged[setting.key] = d }
        }
        merged.merge(values) { _, new in new }
        return merged
    }
}
