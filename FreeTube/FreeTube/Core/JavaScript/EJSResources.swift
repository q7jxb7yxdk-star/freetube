import Foundation
import JavaScriptCore
import PythonKit

/// Checks the solver package shipped inside the official yt-dlp archive before importing it.
@available(iOS 17.0, *)
nonisolated enum EJSResources {
    static func validate(in archive: PythonObject) throws -> String {
        let requiredSource = try read(
            "yt_dlp/extractor/youtube/jsc/_builtin/vendor/_info.py", in: archive
        )
        let packageSource = try read("yt_dlp_ejs/_version.py", in: archive)
        let required = version(in: requiredSource, assignment: #"VERSION"#)
        let packaged = version(in: packageSource, assignment: #"(?:__version__\s*=\s*)?version"#)
        guard let required, let packaged,
              required.split(separator: ".").prefix(2) == packaged.split(separator: ".").prefix(2) else {
            throw YtDlpModule.ModuleError.incompatibleEJS
        }

        _ = try read("yt_dlp_ejs/__init__.py", in: archive)
        _ = try read("yt_dlp_ejs/yt/solver/__init__.py", in: archive)
        let library = try verifiedScript("lib", in: archive, metadata: requiredSource)
        let core = try verifiedScript("core", in: archive, metadata: requiredSource)
        guard let context = JSGlobalContextCreate(nil) else {
            throw YtDlpModule.ModuleError.incompatibleEJS
        }
        defer { JSGlobalContextRelease(context) }
        let source = Array(("(function() {\n" + library + "\n" + core + "\n})").utf16)
        let script = source.withUnsafeBufferPointer { JSStringCreateWithCharacters($0.baseAddress, $0.count) }
        guard let script else { throw YtDlpModule.ModuleError.incompatibleEJS }
        defer { JSStringRelease(script) }
        guard JSCheckScriptSyntax(context, script, nil, 1, nil) else {
            throw YtDlpModule.ModuleError.incompatibleEJS
        }
        return packaged
    }

    private static func read(_ member: String, in archive: PythonObject) throws -> String {
        guard let data = try? archive.read.throwing.dynamicallyCall(withArguments: member),
              let value = try? data.decode.throwing.dynamicallyCall(withArguments: "utf-8"),
              let text = String(value), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw YtDlpModule.ModuleError.incompatibleEJS
        }
        return text
    }

    private static func version(in source: String, assignment: String) -> String? {
        capture(#"(?m)^\s*"# + assignment + #"\s*=\s*['"]([0-9]+\.[0-9]+\.[0-9]+)['"]\s*$"#, in: source)
    }

    private static func verifiedScript(_ name: String, in archive: PythonObject, metadata: String) throws -> String {
        let source = try read("yt_dlp_ejs/yt/solver/\(name).min.js", in: archive)
        let key = NSRegularExpression.escapedPattern(for: "yt.solver.\(name).min.js")
        let pattern = #"(?m)^\s*['"]"# + key + #"['"]\s*:\s*['"]([a-f0-9]{128})['"]\s*,?\s*$"#
        let expected = capture(pattern, in: metadata)
        let hashlib = try Python.attemptImport("hashlib")
        let bytes = try PythonObject(source).encode.throwing.dynamicallyCall(withArguments: "utf-8")
        let hash = try hashlib.sha3_512.throwing.dynamicallyCall(withArguments: bytes)
        let digest = try hash.hexdigest.throwing.dynamicallyCall(withArguments: [])
        guard let expected, String(digest) == expected else {
            throw YtDlpModule.ModuleError.incompatibleEJS
        }
        return source
    }

    private static func capture(_ pattern: String, in source: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let value = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[value])
    }
}
