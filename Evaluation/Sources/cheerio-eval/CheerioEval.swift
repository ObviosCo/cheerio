import EvaluationCore
import Foundation

struct Options: Sendable {
    var values: [String: String] = [:]
    var files: [String] = []

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            guard argument.hasPrefix("--") else {
                files.append(argument)
                continue
            }
            guard let value = rest.popFirst() else { throw UsageError.missing(argument) }
            values[String(argument.dropFirst(2))] = value
        }
    }

    func required(_ name: String) throws -> String {
        guard let value = values[name] else { throw UsageError.missing("--\(name)") }
        return value
    }

    /// Meetings and results hold what people said, and this repository is public.
    func privateFolder(_ name: String) throws -> URL {
        try Self.outsideRepository(URL(fileURLWithPath: try required(name)))
    }

    /// The real location of `url`, once it's known not to be in a git repository.
    /// Checked for every file opened, since a link can lead back into one.
    static func outsideRepository(_ url: URL) throws -> URL {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var parent = resolved
        while parent.path != "/" {
            if FileManager.default.fileExists(atPath: parent.appending(path: ".git").path) {
                throw UsageError.insideRepository(resolved.path)
            }
            parent.deleteLastPathComponent()
        }
        return resolved
    }

    var sortformer: URL {
        URL(fileURLWithPath: values["sortformer"] ?? "Cheerio/Resources/Models/Sortformer_v2.1.mlmodelc")
    }
}

enum UsageError: Error, CustomStringConvertible {
    case missing(String)
    case unknownCandidate(String, Job)
    case unknownJob(String)
    case unknownSplit(String)
    case insideRepository(String)
    case noCases(String)
    case meetingsFailed(Int, Int)

    var description: String {
        switch self {
        case .missing(let name): "\(name) is missing."
        case .unknownCandidate(let name, let job):
            "No \(job.rawValue) candidate is called \(name). Known: \(Candidates.names(for: job).joined(separator: ", "))."
        case .unknownJob(let name): "\(name) isn't a job. Use transcription, speakers or summary."
        case .unknownSplit(let name): "\(name) isn't a split. Use tune or report."
        case .insideRepository(let path): "\(path) is inside a git repository. Meetings and results must stay outside one."
        case .noCases(let path): "No meeting in \(path) has answers for this job and split."
        case .meetingsFailed(let failed, let total): "The model failed on \(failed) of \(total) meetings. The report has the reasons."
        }
    }
}

@main
struct CheerioEval {
    static let usage = """
        Compares local models for Cheerio. See docs/MODEL-SELECTION.md.

          cheerio-eval list
          cheerio-eval run --job JOB --cases FOLDER --out FOLDER [--candidate NAME] [--split tune|report]
          cheerio-eval compare CURRENT.json CANDIDATE.json
          cheerio-eval review CURRENT.json CANDIDATE.json --out FOLDER
        """

    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        let options = try Options(Array(arguments.dropFirst()))
        switch arguments.first {
        case "list":
            for job in Job.allCases {
                let names = Candidates.names(for: job).map { $0 == Candidates.current[job] ? "\($0) (current)" : $0 }
                print("\(job.rawValue): \(names.joined(separator: ", "))")
            }
        case "run":
            try await measure(options)
        case "compare":
            let (current, candidate) = try reports(options)
            print(current.markdown, candidate.markdown, separator: "\n\n")
            let decision = Decision.compare(current: current, candidate: candidate)
            print("\n**\(decision.verdict.rawValue)**\n")
            for reason in decision.reasons { print("- \(reason)") }
            if decision.verdict == .switch, current.job == .summary { print("- Next: a blind review, which has the final say.") }
        case "review":
            try writeReview(options)
        default:
            print(usage)
        }
    }

    private static func measure(_ options: Options) async throws {
        let jobName = try options.required("job")
        guard let job = Job(rawValue: jobName) else { throw UsageError.unknownJob(jobName) }
        let splitName = options.values["split"] ?? Split.report.rawValue
        guard let split = Split(rawValue: splitName) else { throw UsageError.unknownSplit(splitName) }
        guard let candidate = options.values["candidate"] ?? Candidates.current[job] else { throw UsageError.missing("--candidate") }
        let folder = try options.privateFolder("cases")
        let out = try options.privateFolder("out")

        let cases = try LoadedCase.all(in: folder).filter { $0.details.supports(job) && $0.details.split == split }
        guard !cases.isEmpty else { throw UsageError.noCases(folder.path) }

        print("\(candidate) on \(cases.count) \(split.rawValue) meetings")
        let report = try await Runner.run(job: job, candidate: candidate, cases: cases, options: options)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = out.appending(path: "\(job.rawValue)-\(candidate)-\(split.rawValue).json")
        try encoder.encode(report).write(to: file, options: .atomic)
        print("\n\(report.markdown)\n\nSaved to \(file.path)")
        // The report is still useful, but a script or CI must not read this as success.
        let failed = report.cases.count { $0.failure != nil }
        if failed > 0 { throw UsageError.meetingsFailed(failed, report.cases.count) }
    }

    private static func reports(_ options: Options) throws -> (Report, Report) {
        guard options.files.count == 2 else { throw UsageError.missing("Two report files are needed. One") }
        let loaded = try options.files.map {
            try JSONDecoder().decode(Report.self, from: Data(contentsOf: Options.outsideRepository(URL(fileURLWithPath: $0))))
        }
        return (loaded[0], loaded[1])
    }

    /// Both models' output for each meeting, in random order, with the key in a
    /// separate file so the reader can choose without knowing which is which.
    private static func writeReview(_ options: Options) throws {
        let (current, candidate) = try reports(options)
        let out = try options.privateFolder("out")
        var sheet = "# Blind review\n\nFor each meeting, write down A, B or tie before opening key.md.\n"
        var key = "# Key\n\n"
        for first in current.cases {
            guard let second = candidate.cases.first(where: { $0.id == first.id }), first.failure == nil, second.failure == nil else {
                continue
            }
            let currentIsA = Bool.random()
            sheet += "\n# \(first.id)\n\n## A\n\n\(currentIsA ? first.output : second.output)\n"
            sheet += "\n## B\n\n\(currentIsA ? second.output : first.output)\n"
            key += "- \(first.id): A is \(currentIsA ? current.candidate : candidate.candidate)\n"
        }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try sheet.write(to: out.appending(path: "review.md"), atomically: true, encoding: .utf8)
        try key.write(to: out.appending(path: "key.md"), atomically: true, encoding: .utf8)
        print("Read \(out.appending(path: "review.md").path), then open key.md.")
    }
}
