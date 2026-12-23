import Foundation
import JavaScriptCore

/// PDF actions are parsed as expressions. Only this bundled evaluator is run as JavaScript.
public struct ReaderPDFFormula: Equatable, Sendable {
    public let source: String
    public let dependencies: Set<String>

    public init?(_ source: String, evaluator: JSValue) {
        guard source.utf8.count <= 4096,
              let result = evaluator.call(withArguments: [source]), !result.isNull,
              let dependencies = result.forProperty("dependencies")?.toArray() as? [String] else { return nil }
        self.source = source
        self.dependencies = Set(dependencies)
    }

    public func value(fields: [String: String], current: String, evaluator: JSValue) -> String? {
        guard let result = evaluator.call(withArguments: [source, fields, current]), !result.isNull,
              let value = result.forProperty("value"), value.isString else { return nil }
        return value.toString()
    }

    public static func evaluator() -> JSValue? {
        JSContext()?.evaluateScript(program)
    }

    private static let program = #"""
    (function (source, fields, current) {
        try {
            const tokens = [];
            const lexer = /\s+|"(?:[^"\\\r\n]|\\["\\])*"|'(?:[^'\\\r\n]|\\['\\])*'|(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?|[A-Za-z_$][\w$]*|[+*%/(),.;=\-\[\]]/y;
            while (lexer.lastIndex < source.length) {
                const token = lexer.exec(source);
                if (!token || tokens.length >= 240) throw Error();
                if (token[0].trim()) tokens.push(token[0]);
            }
            let position = 0, depth = 0, result = current ?? "";
            const variables = new Map();
            const dependencies = new Set();
            const active = fields !== undefined;
            const own = (name) => Object.prototype.hasOwnProperty.call(fields, name);
            const text = (name) => {
                dependencies.add(name);
                if (active && !own(name)) throw Error();
                return active ? fields[name] : "";
            };
            const fieldValue = (name) => {
                const value = text(name);
                return value.trim() && Number.isFinite(Number(value)) ? Number(value) : value;
            };
            const peek = () => tokens[position];
            const take = (token) => {
                if (peek() !== token) return false;
                position++;
                return true;
            };
            const need = (token) => { if (!take(token)) throw Error(); };
            const identifier = /^[A-Za-z_$][\w$]*$/;
            const string = (token) => {
                if (!token || (token[0] !== '"' && token[0] !== "'")) throw Error();
                return token.slice(1, -1).replace(/\\(["'\\])/g, "$1");
            };
            const field = () => {
                need("this"); need("."); need("getField"); need("(");
                const name = string(tokens[position++]);
                need(")"); need(".");
                if (take("valueAsString")) return text(name);
                need("value");
                return fieldValue(name);
            };
            const methods = new Map([
                ["abs", Math.abs], ["ceil", Math.ceil], ["floor", Math.floor], ["round", Math.round],
                ["trunc", Math.trunc], ["min", Math.min], ["max", Math.max], ["pow", Math.pow], ["sqrt", Math.sqrt]
            ]);
            const conversions = new Map([["Number", Number], ["parseFloat", parseFloat], ["parseInt", parseInt]]);
            function args(end, item) {
                const values = [];
                if (!take(end)) {
                    do { values.push(item()); } while (take(","));
                    need(end);
                }
                return values;
            }
            function primary() {
                if (++depth > 32) throw Error();
                let value;
                if (take("(")) {
                    value = expression();
                    need(")");
                } else if (peek() === "this") {
                    value = field();
                } else if (take("event")) {
                    need("."); need("value");
                    value = result;
                } else {
                    const token = tokens[position++];
                    if (token === "Math") {
                        need(".");
                        const method = methods.get(tokens[position++]);
                        if (!method) throw Error();
                        need("(");
                        value = method(...args(")", expression));
                    } else if (conversions.has(token)) {
                        need("(");
                        value = conversions.get(token)(...args(")", expression));
                    } else if (variables.has(token)) {
                        value = variables.get(token);
                    } else if (/^(?:\d|\.\d)/.test(token || "")) {
                        value = Number(token);
                    } else {
                        value = string(token);
                    }
                }
                if (take(".")) {
                    need("toFixed"); need("(");
                    const digits = tokens[position++];
                    if (!/^[0-9]$/.test(digits || "")) throw Error();
                    need(")");
                    value = Number(value).toFixed(Number(digits));
                }
                depth--;
                return value;
            }
            function unary() {
                if (++depth > 32) throw Error();
                const value = take("+") ? +unary() : take("-") ? -unary() : primary();
                depth--;
                return value;
            }
            function product() {
                let value = unary();
                while (true) {
                    if (take("*")) value *= unary();
                    else if (take("/")) value /= unary();
                    else if (take("%")) value %= unary();
                    else return value;
                }
            }
            function expression() {
                let value = product();
                while (true) {
                    if (take("+")) value += product();
                    else if (take("-")) value -= product();
                    else return value;
                }
            }
            function calculate() {
                need("(");
                const operation = string(tokens[position++]);
                need(",");
                let names;
                const item = () => string(tokens[position++]);
                if (take("[")) names = args("]", item);
                else if (take("new")) {
                    need("Array"); need("(");
                    names = args(")", item);
                } else names = item().split(",").map(name => name.trim());
                need(")");
                if (!names.length || names.some(name => !name)) throw Error();
                const values = names.map(name => {
                    const number = Number(text(name));
                    return Number.isFinite(number) ? number : 0;
                });
                const sum = () => typeof Math.sumPrecise === "function"
                    ? Math.sumPrecise(values) : values.reduce((a, b) => a + b, 0);
                switch (operation) {
                case "SUM": return sum();
                case "AVG": return sum() / values.length;
                case "PRD": return values.reduce((a, b) => a * b, 1);
                case "MIN": return Math.min(...values);
                case "MAX": return Math.max(...values);
                default: throw Error();
                }
            }
            let assignsResult = false;
            while (position < tokens.length) {
                if (take(";")) continue;
                if (take("AFSimple_Calculate")) {
                    result = calculate();
                    assignsResult = true;
                } else if (take("event")) {
                    need("."); need("value"); need("=");
                    result = expression();
                    assignsResult = true;
                } else {
                    const declares = take("var") || take("let") || take("const");
                    const name = tokens[position++];
                    if (!identifier.test(name || "") || (!declares && !variables.has(name))) throw Error();
                    need("=");
                    variables.set(name, expression());
                }
                if (position < tokens.length) need(";");
            }
            if (!assignsResult) throw Error();
            if (!active) return { dependencies: Array.from(dependencies) };
            if ((typeof result === "number" && !Number.isFinite(result)) ||
                (typeof result === "string" && /^(?:NaN|[+-]?Infinity)$/.test(result))) return null;
            const value = String(result);
            return value.length <= 4096 ? { value } : null;
        } catch (_) {
            return null;
        }
    })
    """#
}
