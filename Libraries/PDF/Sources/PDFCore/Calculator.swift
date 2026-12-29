import Foundation

/// PDF Type 4 functions have no names, files, loops or general PostScript
/// execution. Compile both sides of every conditional before evaluating it.
struct PDFCalculator: Sendable {
    private enum Value: Equatable, Sendable {
        case number(Double), boolean(Bool)
    }

    private enum Op: String, Sendable {
        case abs, add, atan, ceiling, cos, cvi, cvr, div, exp, floor, idiv, ln, log, mod
        case mul, neg, round, sin, sqrt, sub, truncate
        case and, bitshift, eq, ge, gt, le, lt, ne, not, or, xor
        case copy, dup, exch, index, pop, roll
    }

    private enum Instruction: Sendable {
        case push(Value), apply(Op), branch([Instruction], [Instruction])
    }
    private let code: [Instruction]

    init(_ data: Data) throws {
        guard data.count <= 65536 else { throw PDFUnsupported("calculator size") }
        let bytes = [UInt8](data)
        var cursor = 0, remaining = 4096
        func skip() {
            while cursor < bytes.count {
                switch bytes[cursor] {
                case 0, 9, 10, 12, 13, 32: cursor += 1
                case 37:
                    while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
                default: return
                }
            }
        }
        func word() throws -> String {
            skip()
            let start = cursor
            while cursor < bytes.count, (33...126).contains(bytes[cursor]),
                  ![37, 123, 125].contains(bytes[cursor]) { cursor += 1 }
            guard (1...64).contains(cursor - start) else { throw PDFUnsupported("calculator token") }
            return String(decoding: bytes[start..<cursor], as: UTF8.self)
        }
        func block(_ depth: Int) throws -> [Instruction] {
            skip()
            guard depth < 32, cursor < bytes.count, bytes[cursor] == 123 else {
                throw PDFUnsupported("calculator procedure")
            }
            cursor += 1
            var result = [Instruction]()
            while true {
                skip()
                guard cursor < bytes.count else { throw PDFUnsupported("unterminated calculator") }
                if bytes[cursor] == 125 { cursor += 1; return result }
                remaining -= 1
                guard remaining >= 0 else { throw PDFUnsupported("calculator instruction count") }
                if bytes[cursor] == 123 {
                    let yes = try block(depth + 1)
                    skip()
                    let alternate = cursor < bytes.count && bytes[cursor] == 123
                    let no = alternate ? try block(depth + 1) : []
                    guard try word() == (alternate ? "ifelse" : "if") else { throw PDFUnsupported("calculator branch") }
                    result.append(.branch(yes, no))
                    continue
                }
                let token = try word()
                if let op = Op(rawValue: token) { result.append(.apply(op)) }
                else if token == "true" || token == "false" { result.append(.push(.boolean(token == "true"))) }
                else if token.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46].contains($0) }),
                        let x = Double(token), x.isFinite { result.append(.push(.number(x))) }
                else { throw PDFUnsupported("calculator operator") }
            }
        }
        code = try block(0)
        skip()
        guard cursor == bytes.count else { throw PDFUnsupported("trailing calculator content") }
    }

    func evaluate(_ input: Double, second: Double? = nil, outputs: Int, budget: inout Int) throws -> [Double] {
        var stack: [Value] = [.number(input)]
        if let second { stack.append(.number(second)) }
        let invalid = PDFUnsupported("calculator operand")
        func pop() throws -> Value { try require(stack.popLast(), "calculator stack underflow") }
        func number() throws -> Double {
            guard case .number(let x) = try pop() else { throw invalid }
            return x
        }
        func integer() throws -> Int32 { try require(Int32(exactly: number()), "calculator integer") }
        func push(_ x: Double) throws {
            guard x.isFinite else { throw PDFUnsupported("calculator arithmetic") }
            stack.append(.number(x))
        }
        func execute(_ instructions: [Instruction], _ remaining: inout Int) throws {
            for instruction in instructions {
                remaining -= 1
                guard remaining >= 0 else { throw PDFUnsupported("calculator budget") }
                switch instruction {
                case .push(let value): stack.append(value)
                case .branch(let yes, let no):
                    guard case .boolean(let condition) = try pop() else { throw invalid }
                    try execute(condition ? yes : no, &remaining)
                case .apply(let op):
                    switch op {
                    case .pop: _ = try pop()
                    case .dup: stack.append(try require(stack.last))
                    case .exch:
                        guard stack.count >= 2 else { throw invalid }
                        stack.swapAt(stack.count - 1, stack.count - 2)
                    case .index:
                        let i = Int(try integer())
                        guard i >= 0 && i < stack.count else { throw invalid }
                        stack.append(stack[stack.count - i - 1])
                    case .copy, .roll:
                        let shift = op == .roll ? Int(try integer()) : 0
                        let n = Int(try integer())
                        guard n >= 0, n <= stack.count else { throw invalid }
                        remaining -= n
                        guard remaining >= 0 else { throw PDFUnsupported("calculator budget") }
                        if op == .copy { stack += stack.suffix(n) }
                        else if n > 0 {
                            let k = (shift % n + n) % n
                            let tail = Array(stack.suffix(n))
                            stack.removeLast(n)
                            stack += tail.suffix(k)
                            stack += tail.prefix(n - k)
                        }
                    case .abs: try push(abs(number()))
                    case .ceiling: try push(ceil(number()))
                    case .floor: try push(floor(number()))
                    case .round:
                        let x = try number()
                        try push(x - floor(x) >= 0.5 ? ceil(x) : floor(x))
                    case .truncate: try push(number().rounded(.towardZero))
                    case .cvi: try push(Double(require(Int32(exactly: number().rounded(.towardZero)))))
                    case .cvr: try push(number())
                    case .neg: try push(-number())
                    case .ln: try push(log(number()))
                    case .log: try push(log10(number()))
                    case .sqrt: try push(sqrt(number()))
                    case .sin: try push(sin(number() * (.pi / 180)))
                    case .cos: try push(cos(number() * (.pi / 180)))
                    case .add, .sub, .mul, .div, .exp, .atan:
                        let b = try number(), a = try number()
                        switch op {
                        case .add: try push(a + b)
                        case .sub: try push(a - b)
                        case .mul: try push(a * b)
                        case .div: try push(a / b)
                        case .exp: try push(pow(a, b))
                        default:
                            guard a != 0 || b != 0 else { throw invalid }
                            let angle = atan2(a, b) * 180 / .pi
                            try push(angle < 0 ? angle + 360 : angle)
                        }
                    case .idiv, .mod:
                        let b = Int64(try integer()), a = Int64(try integer())
                        guard b != 0 else { throw invalid }
                        try push(Double(require(Int32(exactly: op == .idiv ? a / b : a % b))))
                    case .bitshift:
                        let shift = try integer(), bits = UInt32(bitPattern: try integer())
                        let value = bits << shift
                        try push(Double(Int32(bitPattern: value)))
                    case .not:
                        if case .boolean(let x) = stack.last { _ = try pop(); stack.append(.boolean(!x)) }
                        else { try push(Double(~integer())) }
                    case .and, .or, .xor:
                        if case .boolean(let b) = stack.last {
                            _ = try pop()
                            guard case .boolean(let a) = try pop() else { throw invalid }
                            stack.append(.boolean(op == .and ? a && b : op == .or ? a || b : a != b))
                        } else {
                            let b = try integer(), a = try integer()
                            try push(Double(op == .and ? a & b : op == .or ? a | b : a ^ b))
                        }
                    case .eq, .ne:
                        let b = try pop(), a = try pop()
                        stack.append(.boolean(op == .eq ? a == b : a != b))
                    case .ge, .gt, .le, .lt:
                        let b = try number(), a = try number()
                        stack.append(.boolean(op == .ge ? a >= b : op == .gt ? a > b : op == .le ? a <= b : a < b))
                    }
                }
                guard stack.count <= 100 else { throw PDFUnsupported("calculator stack limit") }
            }
        }
        try execute(code, &budget)
        guard stack.count == outputs else { throw PDFUnsupported("calculator result count") }
        return try stack.map {
            guard case .number(let x) = $0 else { throw invalid }
            return x
        }
    }
}
