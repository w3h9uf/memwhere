import Foundation
import MemwhereCore

let version = "0.3.0"
let usage = """
memwhere \(version): see what is really using your Mac's unified memory.

  memwhere                 models, simulators, coding agents and apps in RAM
  memwhere models          models on disk, and which ones fit right now

Options:
  --all                    show everything, including macOS processes
  --context <tokens>       context length for "needs" estimates (default 8192)
  --dir <folder>           also look for models here (repeatable)
  --json                   machine-readable output
  --version, --help
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("memwhere: \(message)\n".utf8))
    exit(1)
}

func printJSON(_ value: some Encodable) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(value) else { fail("could not encode the result") }
    print(String(decoding: data, as: UTF8.self))
}

var command: String?
var showAll = false, json = false
var context = 8192
var directories: [String] = []

var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    func value() -> String {
        guard !arguments.isEmpty else { fail("\(argument) needs a value") }
        return arguments.removeFirst()
    }
    switch argument {
    case "--all": showAll = true
    case "--json": json = true
    case "--context":
        guard let tokens = Int(value()), (1...100_000_000).contains(tokens) else { fail("--context needs a number of tokens") }
        context = tokens
    case "--dir":
        let path = URL(fileURLWithPath: value()).path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            fail("no such folder: \(path)")
        }
        directories.append(path)
    case "--version": print(version); exit(0)
    case "--help", "-h": print(usage); exit(0)
    case "models" where command == nil: command = argument
    default: fail("unknown argument \"\(argument)\"\n\n\(usage)")
    }
}

let store = ModelStore(extraDirectories: directories)
guard let snapshot = Snapshot.capture(modelNames: store.ollamaNames()) else { fail("could not read memory statistics") }

if command == "models" {
    let models = store.models()
    if json {
        struct Entry: Encodable { var model: DiskModel; var memoryNeeded: UInt64; var fit: String }
        printJSON(models.map { Entry(model: $0, memoryNeeded: $0.memoryNeeded(context: context), fit: snapshot.fit($0, context: context).label) })
    } else {
        print(ModelsReport(models: models, snapshot: snapshot, context: context, terminal: .current()).text())
    }
} else if json {
    printJSON(snapshot)
} else {
    print(Overview(snapshot: snapshot, terminal: .current(), showAll: showAll).text())
}
