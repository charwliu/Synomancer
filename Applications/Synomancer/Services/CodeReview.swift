import Foundation
import CryptoKit

struct CodeReview: Codable, Sendable {
    static let verifierEnvironment = ProcessInfo.processInfo.operatingSystemVersionString +
        " · grep -F + JavaScriptCore arithmetic v2 · LC_ALL=C"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    struct PythonSuite: Codable, Equatable, Sendable {
        struct Unit: Codable, Hashable, Sendable {
            let target: String
            let arguments: [Int32]
            let expected: Int32

            var label: String { "\(target)(\(arguments.map(String.init).joined(separator: ",")))=\(expected)" }
        }

        enum Tool: String, Codable, Sendable, CaseIterable {
            case commandLineTools = "/Library/Developer/CommandLineTools"
            case xcode = "/Applications/Xcode.app/Contents/Developer"

            var executable: String { rawValue + "/usr/bin/python3" }
        }

        let tool: Tool
        let identity: String
        let units: [Unit]
        let runner: String

        #if os(macOS)
        static func parse(_ text: String, runner: String) throws -> Self {
            let units = try text.split(whereSeparator: \.isNewline).map { row -> Unit in
                let line = row.replacingOccurrences(of: " ", with: "")
                guard let m = line.wholeMatch(of: /([A-Za-z]\w*\.[A-Za-z]\w*)\((-?[0-9]+(?:,-?[0-9]+)*)\)=(-?[0-9]+)/),
                      let expected = Int32(m.3) else { throw Failure("每行一项，例如 mathlib.add(2,3)=5。") }
                let args = m.2.split(separator: ",")
                let numbers = args.compactMap { Int32($0) }
                guard numbers.count == args.count else { throw Failure("用例参数超出 Int32 范围。") }
                return Unit(target: String(m.1), arguments: numbers, expected: expected)
            }
            guard let (tool, identity) = Tool.allCases.lazy.compactMap({ tool in
                tool.fingerprint.map { (tool, $0) }
            }).first else { throw Failure("缺少可验证的 Apple Python 3。请检查 Command Line Tools 或 Xcode。") }
            return Self(tool: tool, identity: identity, units: units, runner: runner)
        }
        #endif

        static func module(_ file: String) -> String {
            ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        }

        func validate(_ plan: Plan) throws {
            let modules = Set(plan.sources.keys.map(Self.module))
            let folder = (plan.path as NSString).deletingLastPathComponent
            guard plan.companions != nil, plan.vectors == nil,
                  identity.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  runner.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  plan.sources.keys.allSatisfy({ $0.hasSuffix(".py") &&
                      ($0 as NSString).deletingLastPathComponent == folder &&
                      Self.module($0).wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*/) != nil }),
                  (1...32).contains(units.count),
                  units.allSatisfy({ unit in
                      (1...8).contains(unit.arguments.count) && unit.target.utf8.count <= 256 &&
                      unit.target.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*\.[A-Za-z][A-Za-z0-9_]*/) != nil &&
                      modules.contains(String(unit.target.prefix(while: { $0 != "." })))
                  }),
                  Set(units.map { Unit(target: $0.target, arguments: $0.arguments, expected: 0) }).count == units.count
            else { throw Failure("项目需要同目录普通 Python 模块及 1–32 个不同的整数用例，每项 1–8 个参数。") }
        }

        var commands: [String] {
            ["\(tool.executable) -I -S -B -c <冻结验证器 \(runner)> · 工具链 \(identity) · 基线与候选分别编译、链接全部模块 · 每进程 CPU 2 秒"] +
                units.map { "unittest · " + $0.label }
        }

        static func validResults(_ values: [Int32]) -> Bool {
            guard let build = values.first else { return false }
            if build == 0 { return values.dropFirst().allSatisfy { [0, 1, 5].contains($0) } }
            return [2, 3, 4, 7, 8].contains(build) && values.dropFirst().allSatisfy { $0 == 6 }
        }
    }

    struct Plan: Codable, Equatable, Sendable {
        let run: UUID
        let base: String
        let path: String
        let goal: String
        let evidence: String
        let checks: [String]
        let environment: String
        let original: String

        var companions: [String: String]?
        var pinned: Bool?
        var vectors: [Vector]?
        var python: PythonSuite?

        var sources: [String: String] { (companions ?? [:]).merging([path: original]) { _, new in new } }
        var commands: [String] {
            let text = checks.indices.map { "/usr/bin/grep -F -q -f check-\($0) candidate/\(path)" }
            return text + (python?.commands ?? []) +
                (vectors ?? []).map { "JavaScriptCore · baseline + candidate · \(path) · f(\($0.input)) == \($0.expected)" }
        }

        func matches(_ query: String) -> [String] {
            guard !query.isEmpty else { return [] }
            var hits = [String]()
            for (file, source) in sources.sorted(by: { $0.key < $1.key }) {
                for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                    where line.contains(query) {
                    hits.append("\(file):\(index + 1) \(line.prefix(160))")
                    if hits.count == 50 { return hits }
                }
            }
            return hits
        }

        var markdown: String {
            """
            # \(goal)
            \(run) · \(base) · \(path)
            \(environment)

            ## 研究交接
            \(evidence.isEmpty ? "直接编码" : evidence)

            ## 冻结检查
            \(checks.joined(separator: "\n"))
            """ + (companions == nil ? "" : """


            ## v2 · \(pinned == true ? "固定提交" : "跟踪 HEAD")
            \(sources.keys.sorted().joined(separator: "\n"))
            \(commands.joined(separator: "\n"))
            """)
        }

        static func allowed(_ path: String) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return path.utf8.count < 512 && parts.allSatisfy({ $0.utf8.count <= 255 && $0.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.-]*/) != nil }) &&
                  ["swift","py","js","ts","cpp","h","c","rs","md","json","txt"].contains((path as NSString).pathExtension)
        }

        func validate() throws {
            try python?.validate(self)
            let names = Set(sources.keys.map { $0.lowercased() })
            guard names.count == (companions?.count ?? 0) + 1, names.count <= 12,
                  sources.allSatisfy({ Self.allowed($0.key) && Self.validSource($0.value) }),
                  names.allSatisfy({ file in !names.contains { $0.hasPrefix(file + "/") } }),
                  sources.values.reduce(0, { $0 + $1.utf8.count }) <= 524288,
                  (companions == nil ? pinned == nil && vectors == nil : pinned != nil),
                  vectors.map({ path.hasSuffix(".js") && (1...16).contains($0.count) &&
                      Set($0.map(\.input)).count == $0.count }) ?? true
            else { throw Failure("最多 12 个不冲突的源文件，共 512 KiB。数值测试需要 .js 主文件和 1–16 组不同输入。") }
            guard environment.utf8.count <= 512, base.wholeMatch(of: /[0-9a-f]{40}/) != nil, Self.allowed(path),
                  !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  goal.utf8.count < 4096, evidence.utf8.count < 32768, !environment.isEmpty,
                  Self.validSource(original), (1...16).contains(checks.count),
                  checks.allSatisfy({ ($0.first == "+" || $0.first == "-") && $0.utf8.count <= 512 &&
                      !$0.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !$0.contains(where: { $0.isNewline || $0 == "\0" }) })
            else { throw Failure("需指定受支持的主文件、基线、目标和 1–16 条 +必须包含 / -禁止包含 检查。") }
        }

        static func validSource(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 256 * 1024 && !text.contains("\0") &&
                !text.utf8.contains(13) && text.hasSuffix("\n") && text.utf8.filter({ $0 == 10 }).count <= 10000
        }
    }

    struct Vector: Codable, Equatable, Sendable {
        let input: Int32
        let expected: Int32

        static func parse(_ text: String) throws -> [Self]? {
            let rows = text.split(whereSeparator: \.isNewline)
            return rows.isEmpty ? nil : try rows.map { row in
                let parts = row.split(separator: "=", omittingEmptySubsequences: false)
                guard parts.count == 2, let x = Int32(parts[0]), let y = Int32(parts[1])
                else { throw Failure("每行输入一个整数用例，例如 3=9。") }
                return Self(input: x, expected: y)
            }
        }
    }

    struct Edit: Codable, Sendable {
        let find: String
        let replacement: String

        func apply(to input: String) throws -> String {
            let match = Data(find.utf8)
            var bytes = Data(input.utf8)
            guard !match.isEmpty, let range = bytes.range(of: match),
                  range == bytes.range(of: match, options: .backwards),
                  !find.utf8.elementsEqual(replacement.utf8) else {
                throw Failure("候选修改没有唯一匹配，原有内容已保留。")
            }
            bytes.replaceSubrange(range, with: replacement.utf8)
            guard let output = String(data: bytes, encoding: .utf8), Plan.validSource(output) else {
                throw Failure("修改后的文件超出范围或格式不合规。")
            }
            return output
        }
    }

    struct Request: Codable, Sendable, Identifiable {
        var id: UUID { approval }
        let plan: Plan
        let candidate: String
        let approval: UUID
        let attempt: Int
        var edits: [String: String]?
        var files: [String: String] { (edits ?? [:]).merging([plan.path: candidate]) { _, new in new } }
        var changed: [String] {
            let originals = plan.sources
            return files.filter { !($0.value.utf8.elementsEqual((originals[$0.key] ?? "").utf8)) }.keys.sorted()
        }

        func validate() throws {
            try plan.validate()
            guard (1...3).contains(attempt), edits?.keys == plan.companions?.keys,
                  files.values.allSatisfy(Plan.validSource), !changed.isEmpty,
                  files.values.reduce(0, { $0 + $1.utf8.count }) <= 524288,
                  try CodeReview.bytes(self).count <= 3 * 1024 * 1024 else {
                throw Failure("候选必须修改原文，使用 LF 并以换行结尾，单次计划最多三次检查。")
            }
        }

        // One full-file hunk. Preserve byte-distinct Unicode and empty lines.
        var patch: String {
            let before = plan.sources, after = files
            return changed.map { Self.hunk($0, before[$0] ?? "", after[$0] ?? "") }.joined()
        }

        private static func hunk(_ path: String, _ original: String, _ candidate: String) -> String {
            let old = original.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            let new = candidate.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            return "--- a/\(path)\n+++ b/\(path)\n@@ -1,\(old.count) +1,\(new.count) @@\n" +
                old.map { "-\($0)\n" }.joined() + new.map { "+\($0)\n" }.joined()
        }
    }

    struct BuildTrace: Codable, Sendable {
        let runtime: String
        let module: String
        let line: Int
        let artifact: String

        func validate(_ files: [String: String], build: Int32) -> Bool {
            guard (0...10001).contains(line),
                  module.isEmpty || files.keys.contains(where: { PythonSuite.module($0) == module }),
                  runtime.wholeMatch(of: /3\.[0-9]{1,3}\.[0-9]{1,3}/) != nil else { return false }
            return build == 0 ? module.isEmpty && line == 0 && artifact.wholeMatch(of: /[a-f0-9]{64}/) != nil : artifact.isEmpty
        }

        var description: String {
            let location = module.isEmpty ? "无构建产物" : module + ".py" + (line == 0 ? "" : ":\(line)")
            return "Python \(runtime) · " + (artifact.isEmpty ? location : "SHA-256 \(artifact)")
        }
    }

    struct Report: Codable, Sendable {
        let version: Int
        let binding: String
        let patchDigest: String
        let codes: [Int32]
        let elapsedMS: Int
        let logDigest: String
        var baseline: [Int32]?
        var partial: Bool?
        var builds: [BuildTrace?]?
    }

    let request: Request
    let report: Report
    let log: String

    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func expectedCodes(_ request: Request) -> [Int32] {
        request.plan.checks.map { rule in
            request.candidate.utf8Contains(String(rule.dropFirst())) ? 0 : 1
        }
    }

    static func record(_ request: Request, codes: [Int32], elapsed: Int, baseline: [Int32]? = nil, partial: Bool = false, builds: [BuildTrace?]? = nil) throws -> Self {
        try request.validate()
        let legacy = codes.enumerated().map { "grep -F -q -f check-\($0.offset) candidate · exit \($0.element)" }.joined(separator: "\n")
        let modern = request.plan.companions != nil
        let results = zip(request.plan.commands, codes).enumerated().map { index, entry in
            let i = index - request.plan.checks.count
            let reference = i >= 0 && i < (baseline?.count ?? 0) ? " · baseline \(baseline?[i] ?? -1)" : ""
            if request.plan.python != nil, i >= 0, let baseline, i < baseline.count {
                let status: [Int32: String] = [0: "通过", 1: "断言失败", 2: "编译失败", 3: "超出权限",
                    4: "模块或函数缺失", 5: "运行错误", 6: "跳过", 7: "环境不可用", 8: "资源超限"]
                return "\(entry.0) · 基线 \(status[baseline[i]] ?? "未知") · 候选 \(status[entry.1] ?? "未知")"
            }
            return "\(entry.0)\(reference) · candidate \(entry.1)"
        }.joined(separator: "\n")
        var log = partial ? "未验证 · 仅供审阅" : (modern ? results : legacy)
        if let builds, builds.count == 2 {
            log += "\n基线 · " + (builds[0]?.description ?? "无构建回执")
            log += "\n候选 · " + (builds[1]?.description ?? "无构建回执")
        }
        let report = Report(version: modern ? 2 : 1, binding: digest(try bytes(request)), patchDigest: digest(Data(request.patch.utf8)),
                            codes: codes, elapsedMS: elapsed, logDigest: digest(Data(log.utf8)), baseline: baseline, partial: partial ? true : nil, builds: builds)
        return .init(request: request, report: report, log: log)
    }

    func validate() throws {
        try request.validate()
        let partial = report.partial == true
        let count = request.plan.commands.count - request.plan.checks.count
        let text = Self.expectedCodes(request)
        guard partial ? (request.plan.companions != nil && report.codes.isEmpty && report.elapsedMS == 0) :
                (report.codes.count == text.count + count && report.codes.starts(with: text)),
              report.baseline?.count == (partial || count == 0 ? nil : count),
              (report.codes + (report.baseline ?? [])).allSatisfy({ (0...8).contains($0) })
        else { throw Failure("缺少必需检查或检查结果无效。") }
        if request.plan.python != nil, !partial {
            let candidate = Array(report.codes.dropFirst(text.count))
            guard let baseline = report.baseline, let builds = report.builds, builds.count == 2,
                  PythonSuite.validResults(baseline), PythonSuite.validResults(candidate),
                  builds[0]?.validate(request.plan.sources, build: baseline[0]) ?? (baseline[0] >= 7),
                  builds[1]?.validate(request.files, build: candidate[0]) ?? (candidate[0] >= 7),
                  builds[0] == nil || builds[1] == nil || builds[0]?.runtime == builds[1]?.runtime else {
                throw Failure("构建结果与单元测试执行状态不匹配。")
            }
        } else if report.builds != nil || (report.codes + (report.baseline ?? [])).contains(where: { $0 > 2 }) {
            throw Failure("检查状态不匹配。")
        }
        let rebuilt = try Self.record(request, codes: report.codes, elapsed: report.elapsedMS,
                                      baseline: report.baseline, partial: partial, builds: report.builds)
        guard (0...30000).contains(report.elapsedMS),
              try Self.bytes(report) == Self.bytes(rebuilt.report), log == rebuilt.log else {
            throw Failure("报告、候选、环境或检查记录不匹配。")
        }
    }

    var blocked: Bool {
        request.plan.python != nil && (report.codes + (report.baseline ?? [])).contains { $0 == 7 || $0 == 8 }
    }

    var passed: Bool {
        guard !blocked, report.partial != true, (try? validate()) != nil, report.codes.dropFirst(request.plan.checks.count).allSatisfy({ $0 == 0 }) else { return false }
        return zip(request.plan.checks, report.codes).allSatisfy { $0.first == "+" ? $1 == 0 : $1 == 1 }
    }

    func files() throws -> [String: Data] {
        try validate()
        var files = ["code_plan.md": Data(request.plan.markdown.utf8), "changes.patch": Data(request.patch.utf8),
                "verify_report.json": try Self.bytes(report), "last_verify.log": Data(log.utf8),
                "review.json": try Self.bytes(self)]
        if report.version == 2 {
            files["manifest.json"] = try Self.bytes(files.mapValues(Self.digest))
        }
        return files
    }

    func replacing(_ old: Self?) throws -> Self {
        try validate()
        guard let old, old.request.plan.run == request.plan.run else { return self }
        guard try Self.bytes(old.request.plan) == Self.bytes(request.plan),
              old.report.partial == true || report.partial != true,
              request.attempt >= old.request.attempt,
              request.attempt > old.request.attempt || (old.request.patch.utf8.elementsEqual(request.patch.utf8)
                && (old.report.partial == true || (try? Self.bytes(self)) == (try? Self.bytes(old))))
        else { throw Failure("快照过期或冲突，保留原审阅。") }
        return self
    }

    static func inspect(_ files: [String: Data]) throws -> Self {
        guard let data = files["review.json"], data.count < 4 * 1024 * 1024 else { throw Failure("缺少审阅记录。") }
        let review = try JSONDecoder().decode(Self.self, from: data)
        guard try review.files() == files else { throw Failure("归档不完整或文件不配对。") }
        return review
    }
}

private extension String {
    func utf8Contains(_ part: String) -> Bool { Data(utf8).range(of: Data(part.utf8)) != nil }
}

#if os(macOS)
import Security

extension CodeReview.PythonSuite.Tool {
    // /usr/bin/python3 invokes xcrun, which cannot run in App Sandbox.
    // Never resolve PATH, user preferences or a repository-supplied interpreter.
    var fingerprint: String? {
        let binary = URL(fileURLWithPath: executable).resolvingSymlinksInPath()
        let framework = binary.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Python3").resolvingSymlinksInPath()
        let prefix = rawValue + "/Library/Frameworks/Python3.framework/Versions/"
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: 0)
        guard binary.path.hasPrefix(prefix), framework.path.hasPrefix(prefix),
              SecStaticCodeCreateWithPath(binary as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple and identifier \"com.apple.python3\"" as CFString,
                                             flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              let program = try? Data(contentsOf: binary, options: .mappedIfSafe),
              let library = try? Data(contentsOf: framework, options: .mappedIfSafe) else { return nil }
        return CodeReview.digest(Data((CodeReview.digest(program) + CodeReview.digest(library)).utf8))
    }
}

extension CodeReview.PythonSuite {
    static var runnerDigest: String { CodeReview.digest(Data(driver.utf8)) }

    // Only the signed verifier supplies this program. No repository import machinery,
    // module initializers, Python object traversal or repository test entry points.
    static let driver = #"""
    import ast, hashlib, json, marshal, resource, sys, unittest
    resource.setrlimit(resource.RLIMIT_CPU, (2, 3))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))
    resource.setrlimit(resource.RLIMIT_NOFILE, (64, 64))
    sys.setrecursionlimit(128)
    spec = json.load(sys.stdin)
    tests = spec["units"]

    module, line = "", 0
    def emit(codes, artifact=""):
        trace = dict(runtime="%d.%d.%d" % sys.version_info[:3], module=module, line=line, artifact=artifact)
        print(json.dumps(dict(codes=codes, trace=trace)))

    def stop(code):
        emit([code] + [6] * len(tests))
        sys.exit(0)

    def on_error(kind, value, trace):
        code = 2 if issubclass(kind, (SyntaxError, ValueError, RecursionError)) else 7
        global line
        line = getattr(value, "lineno", None) or 0
        emit([code] + [6] * len(tests))
    sys.excepthook = on_error

    def bounded(n):
        if type(n) is not int or n.bit_length() > 256:
            raise ArithmeticError()
        return n

    class Guard(ast.NodeTransformer):
        def visit_BinOp(self, node):
            self.generic_visit(node)
            return ast.copy_location(ast.Call(ast.Name("_bounded", ast.Load()), [node], []), node)

    allowed = (ast.FunctionDef, ast.arguments, ast.arg, ast.Return, ast.If, ast.While,
               ast.Assign, ast.Name, ast.Load, ast.Store, ast.Constant, ast.Call, ast.BinOp,
               ast.Add, ast.Sub, ast.Mult, ast.FloorDiv, ast.Mod, ast.UnaryOp, ast.USub,
               ast.UAdd, ast.Not, ast.BoolOp, ast.And, ast.Or, ast.IfExp, ast.Compare,
               ast.Eq, ast.NotEq, ast.Gt, ast.Lt, ast.GtE, ast.LtE)
    programs, imports, exports = {}, {}, {}
    for module, path in sorted(spec["files"].items()):
        line = 0
        with open(path, encoding="utf-8") as source:
            tree = ast.parse(source.read(), filename=path)
        links, names, calls, functions = {}, set(), set(), []
        for fn in tree.body:
            line = fn.lineno
            if isinstance(fn, ast.ImportFrom):
                if fn.level or not fn.module:
                    stop(3)
                for item in fn.names:
                    if item.asname or item.name.startswith("_") or item.name in links:
                        stop(3)
                    links[item.name] = fn.module
                continue
            if not isinstance(fn, ast.FunctionDef) or fn.name.startswith("_") or fn.name in names:
                stop(3)
            if (fn.decorator_list or fn.args.defaults or fn.args.kwonlyargs or fn.args.vararg
                or fn.args.kwarg or fn.args.posonlyargs or getattr(fn, "type_params", None)):
                stop(3)
            names.add(fn.name)
            functions.append(fn)
            for node in ast.walk(fn):
                line = getattr(node, "lineno", fn.lineno)
                if type(node) not in allowed or (isinstance(node, ast.FunctionDef) and node is not fn):
                    stop(3)
                if isinstance(node, ast.arg) and node.arg.startswith("_"):
                    stop(3)
                if isinstance(node, ast.Name) and node.id.startswith("_"):
                    stop(3)
                if isinstance(node, ast.Constant) and (type(node.value) is not int or node.value.bit_length() > 64):
                    stop(3)
                if isinstance(node, ast.Call):
                    if not isinstance(node.func, ast.Name) or node.keywords:
                        stop(3)
                    calls.add(node.func.id)
                if isinstance(node, (ast.arg, ast.FunctionDef)):
                    hint = node.annotation if isinstance(node, ast.arg) else node.returns
                    if hint and not (isinstance(hint, ast.Name) and hint.id == "int"):
                        stop(3)
            fn.returns = None
            for arg in fn.args.args:
                arg.annotation = None
        if not functions or names.intersection(links) or calls - names - links.keys():
            stop(4)
        tree.body = functions
        programs[module] = compile(ast.fix_missing_locations(Guard().visit(tree)), path, "exec")
        imports[module], exports[module] = links, names

    # Reject circular or missing imports, even for modules no test calls.
    order = []
    pending = set(programs)
    while pending:
        ready = sorted(key for key in pending if set(imports[key].values()).issubset(order))
        if not ready:
            module, line = min(pending), 0
            stop(4)
        order.extend(ready)
        pending.difference_update(ready)

    artifact = hashlib.sha256()
    for key in sorted(programs):
        artifact.update(marshal.dumps(programs[key]))

    def link():
        global module, line
        line = 0
        spaces = {}
        for module in order:
            scope = {"__builtins__": {}, "_bounded": bounded}
            for name, origin in imports[module].items():
                if name not in exports[origin]:
                    stop(4)
                scope[name] = spaces[origin][name]
            exec(programs[module], scope)
            spaces[module] = scope
        return spaces

    link()
    for test in tests:
        module, name = test["target"].split(".")
        if name not in exports.get(module, ()):
            stop(4)

    class FrozenCase(unittest.TestCase):
        def runTest(self):
            module, name = self.unit["target"].split(".")
            result = link()[module][name](*self.unit["arguments"])
            if type(result) is not int:
                raise TypeError()
            self.assertEqual(result, self.unit["expected"])

    codes = [0]
    for unit in tests:
        case = FrozenCase()
        case.unit = unit
        receipt = case.run()
        codes.append(5 if receipt.errors or receipt.testsRun != 1 else 1 if receipt.failures else 0)
    module, line = "", 0
    emit(codes, artifact.hexdigest())
    """#
}

@objc(CodeCheckProtocol)
protocol CodeCheckProtocol {
    func run(_ input: Data, reply: @escaping @Sendable (Data) -> Void)
    func stop()
}
#endif
