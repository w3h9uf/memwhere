import Foundation

public struct DiskModel: Codable, Equatable {
    public var name: String
    public var source: String
    public var files: [String]
    public var bytes: UInt64
    /// Nil when the format doesn't say.
    public var cacheBytesPerToken: UInt64?
    public var missingShards: Int
    /// Models with the same number hold the same weights.
    public var duplicateGroup: Int?

    /// Weights, attention cache for `context` tokens, and roughly what engines need for scratch buffers.
    public func memoryNeeded(context: Int) -> UInt64 {
        let cache = cacheBytesPerToken.map { $0 * UInt64(context) } ?? bytes / 20
        return bytes + cache + 512 << 20
    }
}

public struct ModelStore {
    public var home: String
    public var environment: [String: String]
    public var extraDirectories: [String]
    /// Ask Spotlight for model files outside the known folders.
    public var useSpotlight: Bool

    public init(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment,
                extraDirectories: [String] = [], useSpotlight: Bool = true) {
        self.home = home
        self.environment = environment
        self.extraDirectories = extraDirectories
        self.useSpotlight = useSpotlight
    }

    public func models() -> [DiskModel] {
        var result = ollamaModels()
        var seen = Set(result.flatMap(\.files).map(Self.resolve))
        var files: [String] = []
        for directory in knownDirectories() + extraDirectories { files += Self.modelFiles(in: directory) }
        if useSpotlight { files += spotlightFiles() }

        // Hugging Face and others link one stored file from several places.
        var shards: [String: [String]] = [:]
        for file in files where seen.insert(Self.resolve(file)).inserted {
            shards[Self.shardGroup(file), default: []].append(file)
        }
        for group in shards.values {
            if let model = Self.model(from: group.sorted()) { result.append(model) }
        }
        result.sort { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
        Self.markDuplicates(&result)
        return result
    }

    // MARK: Finding files

    private func knownDirectories() -> [String] {
        let huggingFace = environment["HF_HUB_CACHE"] ?? environment["HF_HOME"].map { $0 + "/hub" } ?? home + "/.cache/huggingface/hub"
        return [huggingFace, home + "/.lmstudio/models", home + "/.cache/lm-studio/models",
                home + "/Library/Caches/llama.cpp", home + "/.cache/llama.cpp"]
    }

    static func modelFiles(in directory: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return [] }
        return enumerator.compactMap { $0 as? String }.map { directory + "/" + $0 }.filter(isLargeModelFile)
    }

    private static func isLargeModelFile(_ path: String) -> Bool {
        ["gguf", "safetensors"].contains((path as NSString).pathExtension.lowercased())
            && size(path) >= ProcessSampler.minimumModelBytes
    }

    private func spotlightFiles() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-onlyin", home, "kMDItemFSName == '*.gguf' || kMDItemFSName == '*.safetensors'"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { !$0.contains("/.Trash/") && Self.isLargeModelFile($0) }
    }

    static func resolve(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    static func size(_ path: String) -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolve(path))
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    // MARK: Ollama

    private struct Manifest: Decodable {
        struct Layer: Decodable { var mediaType: String; var digest: String }
        var layers: [Layer]
    }

    /// Ollama stores weights under their hash. Maps each stored file to the names people know it by.
    public func ollamaNames() -> [String: String] {
        let root = environment["OLLAMA_MODELS"] ?? home + "/.ollama/models"
        let manifests = root + "/manifests"
        guard let enumerator = FileManager.default.enumerator(atPath: manifests) else { return [:] }
        var names: [String: [String]] = [:]
        for case let relative as String in enumerator {
            guard let data = FileManager.default.contents(atPath: manifests + "/" + relative),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  let layer = manifest.layers.first(where: { $0.mediaType.hasSuffix("image.model") }) else { continue }
            let blob = root + "/blobs/" + layer.digest.replacingOccurrences(of: ":", with: "-")
            names[blob, default: []].append(Self.ollamaName(relative))
        }
        return names.mapValues { $0.sorted().joined(separator: ", ") }
    }

    private func ollamaModels() -> [DiskModel] {
        ollamaNames().compactMap { blob, name in
            guard Self.size(blob) >= ProcessSampler.minimumModelBytes, var model = Self.model(from: [blob]) else { return nil }
            model.name = name
            model.source = "Ollama"
            return model
        }
    }

    /// "registry.ollama.ai/library/qwen3/8b" is shown by Ollama as "qwen3:8b".
    static func ollamaName(_ manifest: String) -> String {
        var parts = manifest.split(separator: "/").map(String.init)
        guard parts.count > 1 else { return manifest }
        let tag = parts.removeLast()
        if parts.first == "registry.ollama.ai" { parts.removeFirst() }
        if parts.first == "library" { parts.removeFirst() }
        return parts.joined(separator: "/") + ":" + tag
    }

    // MARK: Building models

    private static let shardSuffix = try! NSRegularExpression(pattern: "-(\\d{5})-of-(\\d{5})$")

    private static func shard(_ path: String) -> (base: String, total: Int?) {
        let base = (path as NSString).deletingPathExtension
        let range = NSRange(base.startIndex..., in: base)
        guard let match = shardSuffix.firstMatch(in: base, range: range), let whole = Range(match.range, in: base),
              let total = Range(match.range(at: 2), in: base) else { return (base, nil) }
        return (String(base[..<whole.lowerBound]), Int(base[total]))
    }

    static func shardGroup(_ path: String) -> String {
        shard(path).base + "." + (path as NSString).pathExtension
    }

    static func model(from files: [String]) -> DiskModel? {
        guard let first = files.first else { return nil }
        let headers = files.compactMap { try? ModelFile(path: $0) }
        guard let header = headers.first else { return nil }
        if header.architecture == "clip" { return nil } // The vision half of another model.
        return DiskModel(
            name: displayName(forFile: first), source: source(first), files: files,
            bytes: files.reduce(0) { $0 + size($1) },
            cacheBytesPerToken: header.cacheBytesPerToken ?? configCacheBytesPerToken(nextTo: first),
            missingShards: max(0, (shard(first).total ?? files.count) - files.count), duplicateGroup: nil)
    }

    private static func source(_ path: String) -> String {
        if path.contains("/huggingface/") { return "Hugging Face" }
        if path.contains("/lm-studio/") || path.contains("/.lmstudio/") { return "LM Studio" }
        if path.contains("/llama.cpp/") { return "llama.cpp" }
        return "Files"
    }

    static func displayName(forFile path: String) -> String {
        for component in path.split(separator: "/") where component.hasPrefix("models--") {
            return component.dropFirst(8).replacingOccurrences(of: "--", with: "/")
        }
        let base = (shard(path).base as NSString).lastPathComponent
        // "model.safetensors" says nothing; its folder does.
        guard ["model", "weights", "diffusion_pytorch_model"].contains(base) else { return base }
        return ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }

    /// safetensors files don't describe the model; the config.json beside them does.
    static func configCacheBytesPerToken(nextTo file: String) -> UInt64? {
        let path = (file as NSString).deletingLastPathComponent + "/config.json"
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let config = root["text_config"] as? [String: Any] ?? root
        func value(_ key: String) -> UInt64? { (config[key] as? NSNumber)?.uint64Value }
        guard let layers = value("num_hidden_layers"), let heads = value("num_attention_heads"), heads > 0,
              let headSize = value("head_dim") ?? value("hidden_size").map({ $0 / heads }) else { return nil }
        return layers &* (value("num_key_value_heads") ?? heads) &* headSize &* 4
    }

    // MARK: Duplicates

    static func markDuplicates(_ models: inout [DiskModel]) {
        // Repackaging changes the header, not the weights, so real duplicates differ by well under 1%.
        let candidates = models.indices.filter { index in
            models.indices.contains { other in
                guard other != index else { return false }
                let (a, b) = (models[index].bytes, models[other].bytes)
                return max(a, b) - min(a, b) <= max(a, b) / 100
            }
        }
        var byFingerprint: [String: [Int]] = [:]
        for index in candidates where models[index].missingShards == 0 {
            guard let files = try? models[index].files.map(ModelFile.init), let print = try? WeightFingerprint.compute(files)
            else { continue }
            byFingerprint[print, default: []].append(index)
        }
        let groups = byFingerprint.values.filter { $0.count > 1 }.sorted { $0[0] < $1[0] }
        for (number, group) in groups.enumerated() {
            for index in group { models[index].duplicateGroup = number + 1 }
        }
    }
}
