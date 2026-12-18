import CryptoKit
import Foundation
import OSLog
import PythonKit

/// Manages official archives containing both yt-dlp and its EJS solver package.
@available(iOS 17.0, *)
nonisolated enum YtDlpModule {
    private static let releasesURL = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
    private static let releaseBaseURL = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download")!

    private struct BundledRelease: Decodable {
        let version: String
    }

    private static let bundledVersion: String? = {
        guard let url = Bundle.main.url(forResource: "yt-dlp", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(BundledRelease.self, from: data))?.version
    }()

    private struct Archive {
        let url: URL
        let version: String?
        let cached: Bool
    }

    // Freeze the candidates at process startup. A staged update takes effect on the
    // next launch, and zipimport can keep reading the current archive until exit.
    private static let archives: [Archive] = {
        var candidates: [Archive] = []
        if let bundled = Bundle.main.url(forResource: "yt-dlp", withExtension: "zip") {
            candidates.append(Archive(url: bundled, version: bundledVersion, cached: false))
        }
        if let directory = try? updatesDirectory(),
           let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let rejected = rejectedVersions(in: directory)
            for file in files where file.pathExtension == "zip" {
                let version = file.deletingPathExtension().lastPathComponent
                guard versionParts(version) != nil, !rejected.contains(version) else { continue }
                candidates.append(Archive(url: file, version: version, cached: true))
            }
        }
        return candidates.sorted { lhs, rhs in
            guard let left = lhs.version else { return false }
            guard let right = rhs.version else { return true }
            return isNewer(left, than: right)
        }
    }()

    static func activeArchive() throws -> URL {
        guard let first = archives.first else { throw ModuleError.missingArchive }
        return first.url
    }

    private static let log = AppLog(subsystem: "com.leshko.freetube", category: "YtDlpModule")

    static func load() throws -> PythonObject {
        let builtins = try Python.attemptImport("builtins")
        if builtins.checking.__ft_ytdlp_active_archive__ != nil {
            return try Python.attemptImport("yt_dlp")
        }

        for candidate in archives {
            do {
                try switchArchive(to: candidate.url, builtins: builtins)
                let ejsVersion = try validateArchive(at: candidate.url, version: candidate.version)
                try PythonJSBridge.install()
                let module = try Python.attemptImport("yt_dlp")
                let ejs = try Python.attemptImport("yt_dlp_ejs")
                let solver = try Python.attemptImport("yt_dlp_ejs.yt.solver")
                let archivePrefix = candidate.url.path + "/"
                guard ejs.checking.version.flatMap(String.init) == ejsVersion,
                      module.checking.__file__.flatMap(String.init)?.hasPrefix(archivePrefix) == true,
                      ejs.checking.__file__.flatMap(String.init)?.hasPrefix(archivePrefix) == true,
                      let core = solver.checking.core, let library = solver.checking.lib,
                      String(try core.throwing.dynamicallyCall(withArguments: []))?.isEmpty == false,
                      String(try library.throwing.dynamicallyCall(withArguments: []))?.isEmpty == false else {
                    throw ModuleError.incompatibleEJS
                }
                builtins.__ft_ytdlp_active_archive__ = PythonObject(candidate.url.path)
                builtins.__ft_ytdlp_active_ejs__ = PythonObject(ejsVersion)
                log.info("Activated yt-dlp \(candidate.version ?? "bundled", privacy: .public) with EJS \(ejsVersion, privacy: .public)")
                return module
            } catch {
                let version = candidate.version ?? "bundled"
                log.notice("yt-dlp/EJS pair \(version, privacy: .public) failed validation or activation")
                if candidate.cached, let version = candidate.version {
                    rejectVersion(version, in: candidate.url.deletingLastPathComponent())
                }
            }
        }
        throw ModuleError.incompatibleArchive
    }

    private static func switchArchive(to next: URL, builtins: PythonObject) throws {
        let namespace = PythonObject([
            "archive_paths": PythonObject(archives.map(\.url.path)),
            "next_archive": PythonObject(next.path),
        ])
        try builtins.exec.throwing.dynamicallyCall(withArguments: """
        import builtins
        import importlib
        import sys

        sys.path[:] = [path for path in sys.path if path not in archive_paths]
        sys.path.append(next_archive)
        for name in tuple(sys.modules):
            if name.split('.')[0] in ('yt_dlp', 'yt_dlp_ejs'):
                del sys.modules[name]
        if hasattr(builtins, '__ft_js_bridge_installed__'):
            del builtins.__ft_js_bridge_installed__
        importlib.invalidate_caches()
        """, namespace)
    }

    static func runtimeVersions() throws -> (python: String, ytDlp: String, ejs: String) {
        let sys = try Python.attemptImport("sys")
        _ = try Python.attemptImport("ssl")
        _ = try load()
        let version = try Python.attemptImport("yt_dlp.version")
        let builtins = try Python.attemptImport("builtins")
        guard let python = String(sys.version), let ytDlp = String(version.__version__),
              let ejs = builtins.checking.__ft_ytdlp_active_ejs__.flatMap(String.init) else {
            throw ModuleError.invalidArchive
        }
        return (python, ytDlp, ejs)
    }

    struct Release: Decodable, Sendable {
        let tag_name: String
        let assets: [Asset]
    }

    struct Asset: Decodable, Sendable {
        let name: String
        let browser_download_url: URL
        let digest: String?
        let size: Int
    }

    static func latestRelease() async throws -> Release {
        var request = URLRequest(url: releasesURL, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ModuleError.unavailableRelease
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard versionParts(release.tag_name) != nil else { throw ModuleError.unavailableRelease }
        return release
    }

    static func download(_ release: Release) async throws -> Data {
        let url = releaseBaseURL.appendingPathComponent(release.tag_name).appendingPathComponent("yt-dlp")
        guard let asset = release.assets.first(where: { $0.name == "yt-dlp" }),
              asset.browser_download_url == url,
              let digest = asset.digest,
              digest.hasPrefix("sha256:") else {
            throw ModuleError.unavailableRelease
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 60))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count == asset.size else {
            throw ModuleError.unavailableRelease
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == "sha256:\(hash)" else { throw ModuleError.invalidArchive }
        return data
    }

    /// Called on PythonRunner. Inspect both packages without importing downloaded code,
    /// then atomically publish their common archive for the next launch.
    static func stage(_ data: Data, version: String) throws -> String {
        guard versionParts(version) != nil else { throw ModuleError.invalidArchive }
        let directory = try updatesDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard !rejectedVersions(in: directory).contains(version) else { throw ModuleError.incompatibleArchive }
        let destination = directory.appendingPathComponent(version).appendingPathExtension("zip")
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination, options: .mappedIfSafe) == data else {
                throw ModuleError.invalidArchive
            }
            return try validateArchive(at: destination, version: version)
        }
        let candidate = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tmp")
        defer { try? FileManager.default.removeItem(at: candidate) }
        try data.write(to: candidate, options: .atomic)
        let ejsVersion = try validateArchive(at: candidate, version: version)
        try FileManager.default.moveItem(at: candidate, to: destination)

        // Keep the pair that actually loaded, which may differ from the first candidate
        // after rollback. Leave the bundled pair intact as another recovery option.
        let builtins = try? Python.attemptImport("builtins")
        if let activePath = builtins?.checking.__ft_ytdlp_active_archive__.flatMap(String.init),
           let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "zip"
                && versionParts(file.deletingPathExtension().lastPathComponent) != nil
                && file.path != activePath && file != destination {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return ejsVersion
    }

    private static func rejectedVersions(in directory: URL) -> Set<String> {
        let data = try? Data(contentsOf: rejectedVersionsURL(in: directory))
        var versions = data.flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        let legacy = directory.appendingPathComponent("rejected-version.txt")
        if let version = try? String(contentsOf: legacy, encoding: .utf8), versionParts(version) != nil {
            versions.insert(version)
        }
        return versions
    }

    private static func rejectVersion(_ version: String, in directory: URL) {
        var versions = rejectedVersions(in: directory)
        versions.insert(version)
        if let data = try? JSONEncoder().encode(versions) {
            try? data.write(to: rejectedVersionsURL(in: directory), options: .atomic)
        }
    }

    private static func rejectedVersionsURL(in directory: URL) -> URL {
        directory.appendingPathComponent("rejected-versions.json")
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidate = versionParts(candidate), let current = versionParts(current) else { return false }
        return current.lexicographicallyPrecedes(candidate)
    }

    private static func versionParts(_ version: String) -> [Int]? {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = fields.compactMap { Int($0) }
        guard fields.count == 3, numbers.count == 3,
              fields[0].count == 4, fields[1].count == 2, fields[2].count == 2,
              numbers[0] >= 2020, (1...12).contains(numbers[1]), (1...31).contains(numbers[2]) else { return nil }
        return numbers
    }

    private static func updatesDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        return appSupport.appendingPathComponent("yt-dlp-updates", isDirectory: true)
    }

    private static func validateArchive(at url: URL, version: String?) throws -> String {
        let zipfile = try Python.attemptImport("zipfile")
        let file = try zipfile.ZipFile.throwing.dynamicallyCall(withArguments: url.path)
        defer { _ = try? file.close.throwing.dynamicallyCall(withArguments: []) }
        let rawVersion = try file.read.throwing.dynamicallyCall(withArguments: "yt_dlp/version.py")
        let rawInit = try file.read.throwing.dynamicallyCall(withArguments: "yt_dlp/__init__.py")
        guard let versionSource = String(try rawVersion.decode.throwing.dynamicallyCall(withArguments: "utf-8")),
              let initSource = String(try rawInit.decode.throwing.dynamicallyCall(withArguments: "utf-8")) else {
            throw ModuleError.invalidArchive
        }
        if let version, !versionSource.split(whereSeparator: \.isNewline).contains("__version__ = '\(version)'") {
            throw ModuleError.invalidArchive
        }
        let matcher = try NSRegularExpression(pattern: #"(?m)^if sys\.version_info < \(([0-9]+),\s*([0-9]+)\):"#)
        guard let match = matcher.firstMatch(in: initSource, range: NSRange(initSource.startIndex..., in: initSource)),
              let majorMatch = Range(match.range(at: 1), in: initSource),
              let minorMatch = Range(match.range(at: 2), in: initSource),
              let major = Int(initSource[majorMatch]),
              let minor = Int(initSource[minorMatch]) else {
            throw ModuleError.invalidArchive
        }
        let runtime = try Python.attemptImport("sys").version_info
        guard let runtimeMajor = Int(runtime.major), let runtimeMinor = Int(runtime.minor),
              ![runtimeMajor, runtimeMinor].lexicographicallyPrecedes([major, minor]) else {
            throw ModuleError.incompatiblePython
        }
        return try EJSResources.validate(in: file)
    }

    enum ModuleError: LocalizedError {
        case missingArchive
        case invalidArchive
        case incompatiblePython
        case incompatibleEJS
        case incompatibleArchive
        case unavailableRelease

        var errorDescription: String? {
            switch self {
            case .missingArchive: "The bundled yt-dlp archive is missing."
            case .invalidArchive: "The yt-dlp release could not be verified."
            case .incompatiblePython: "The latest yt-dlp requires a newer version of Python."
            case .incompatibleEJS: "The release does not contain a compatible EJS solver."
            case .incompatibleArchive: "This yt-dlp and EJS pair failed to load."
            case .unavailableRelease: "The official yt-dlp release could not be downloaded."
            }
        }
    }
}
