import Foundation

/// Runs the bundled `dustkeeper-pet` command, one call at a time.
final class ForageCLI {
    static let shared = ForageCLI()
    private let queue = DispatchQueue(label: "dustkeeper.forage")
    private let decoder = makeDecoder()

    var binary: URL {
        if let u = Bundle.main.url(forResource: "dustkeeper-pet", withExtension: nil) { return u }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/dustkeeper-pet")
    }

    func run<T: Decodable>(_ args: [String], as type: T.Type, done: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let result: Result<T, Error> = self.runSync(args, as: T.self)
            DispatchQueue.main.async { done(result) }
        }
    }

    private func runSync<T: Decodable>(_ args: [String], as type: T.Type) -> Result<T, Error> {
        let p = Process()
        p.executableURL = binary
        // flags must come before any path arguments
        p.arguments = args.isEmpty ? ["--json"] : [args[0], "--json"] + args.dropFirst()
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            return .failure(CLIError(error: "启动不了 dustkeeper-pet：\(error.localizedDescription)"))
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            if let e = try? decoder.decode(CLIError.self, from: data) { return .failure(e) }
            let msg = String(data: errData, encoding: .utf8) ?? ""
            return .failure(CLIError(error: msg.isEmpty ? "dustkeeper-pet 退出码 \(p.terminationStatus)" : msg))
        }
        do {
            return .success(try decoder.decode(T.self, from: data))
        } catch {
            return .failure(CLIError(error: "看不懂 dustkeeper-pet 的输出：\(error)"))
        }
    }

    // MARK: commands

    func status(_ done: @escaping (Result<PetStatus, Error>) -> Void) { run(["status"], as: PetStatus.self, done: done) }
    func tick(_ done: @escaping (Result<TickResult, Error>) -> Void) { run(["tick", "--budget", "30s"], as: TickResult.self, done: done) }
    func scan(_ done: @escaping (Result<ForageMenu, Error>) -> Void) { run(["scan", "--budget", "30s"], as: ForageMenu.self, done: done) }
    func menu(_ done: @escaping (Result<ForageMenu, Error>) -> Void) { run(["menu"], as: ForageMenu.self, done: done) }
    func stomach(_ done: @escaping (Result<[StomachEntry], Error>) -> Void) { run(["stomach"], as: [StomachEntry].self, done: done) }

    func eat(ids: [String], _ done: @escaping (Result<EatResult, Error>) -> Void) {
        run(["eat", "--ids", ids.joined(separator: ",")], as: EatResult.self, done: done)
    }

    func feed(paths: [String], _ done: @escaping (Result<EatResult, Error>) -> Void) {
        run(["feed"] + paths, as: EatResult.self, done: done)
    }

    func treat(kind: String, _ done: @escaping (Result<TreatResult, Error>) -> Void) {
        run(["treat", "--kind", kind], as: TreatResult.self, done: done)
    }

    func spit(_ entry: StomachEntry, batch: Bool, rename: Bool, _ done: @escaping (Result<SpitResult, Error>) -> Void) {
        var args = ["spit", "--id", entry.id]
        if batch, let id = entry.batch_id { args = ["spit", "--batch", id] }
        if rename { args.append("--rename") }
        run(args, as: SpitResult.self, done: done)
    }

    func ignore(ids: [String], always: Bool, _ done: @escaping (Result<IgnoredResult, Error>) -> Void) {
        let args = ["ignore", "--ids", ids.joined(separator: ",")]
        run(always ? args + ["--always"] : args, as: IgnoredResult.self, done: done)
    }

    func protectedPaths(_ done: @escaping (Result<ProtectedResult, Error>) -> Void) {
        run(["protected"], as: ProtectedResult.self, done: done)
    }

    func unprotect(_ path: String, _ done: @escaping (Result<UnprotectedResult, Error>) -> Void) {
        run(["unprotect", "--path", path], as: UnprotectedResult.self, done: done)
    }

    func digestNow(ids: [String], _ done: @escaping (Result<DigestResult, Error>) -> Void) {
        guard !ids.isEmpty, ids.allSatisfy(ReviewItem.validID) else {
            done(.failure(CLIError(error: "请重新选择需要删除的项目")))
            return
        }
        run(["digest", "--ids", ids.joined(separator: ",")], as: DigestResult.self, done: done)
    }
}

/// ~/.dustkeeper-pet/config.json, edited in place so unknown keys survive.
enum PetConfig {
    static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/config.json")
    }

    static func set(_ key: String, _ value: Any) throws {
        var config: [String: Any] = [:]
        do {
            let data = try Data(contentsOf: url)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CLIError(error: "请检查 config.json 的内容")
            }
            config = object
        } catch CocoaError.fileReadNoSuchFile {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        config[key] = value
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

}
