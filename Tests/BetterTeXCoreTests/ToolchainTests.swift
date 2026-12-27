import XCTest
@testable import BetterTeXCore

final class ToolchainTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BetterTeX shell tests \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func discover(rc: String, inherited: [String: String] = [:]) throws -> Toolchain {
        try rc.write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        var environment = inherited
        environment["HOME"] = directory.path
        environment["ZDOTDIR"] = directory.path
        environment["SHELL"] = "/bin/zsh"
        environment["PATH"] = "/usr/bin:/bin"
        return Toolchain.discover(environment: environment)
    }

    func testUnconfiguredNetworkStaysDirect() throws {
        let tools = try discover(rc: "export PATH=\"/direct tools/bin:$PATH\"")
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
            XCTAssertNil(tools.environment[key], key)
        }
        XCTAssertTrue(tools.environment["PATH"]?.hasPrefix("/direct tools/bin:") == true)
    }

    private func makeExecutable(_ executable: URL) throws {
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func testDiscoversAntigravityCLIFromLoginPath() throws {
        let executable = directory.appendingPathComponent("agy")
        try makeExecutable(executable)
        let tools = try discover(rc: "export PATH=\"\(directory.path):$PATH\"")
        XCTAssertEqual(tools[AgentProvider.antigravity.executableName], executable.path)
    }

    func testAntigravitySkipsEditorAliasAndFindsCLIInstalledAfterLaunch() throws {
        let launcher = directory.appendingPathComponent("Antigravity.app/Contents/Resources/app/bin/antigravity")
        try makeExecutable(launcher)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("agy"), withDestinationURL: launcher)
        let rc = "export PATH=\"\(directory.path):$PATH\""
        let tools = try discover(rc: rc)
        XCTAssertNil(tools["agy"])
        let cli = directory.appendingPathComponent(".local/bin/agy")
        try makeExecutable(cli)
        XCTAssertEqual(tools["agy"], cli.path)
        XCTAssertEqual(try discover(rc: rc).paths["agy"], cli.path)
        try FileManager.default.removeItem(at: launcher)
        XCTAssertEqual(try discover(rc: rc).paths["agy"], cli.path)
    }

    func testCodexUsesNewerDesktopCLIWithoutDowngradingOrReplacingCustomCommands() throws {
        let app = directory.appendingPathComponent("ChatGPT.app")
        let resources = app.appendingPathComponent("Contents/Resources/codex-cli")
        let bundled = resources.appendingPathComponent("CodexCLI.app/Contents/MacOS/codex")
        try makeExecutable(bundled)
        let info = ["CFBundleIdentifier": "com.openai.codex", "CFBundlePackageType": "APPL"]
        try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let manifest = resources.appendingPathComponent("codex-package.json")
        try #"{"variant":"codex","version":"0.177.4"}"#.write(to: manifest, atomically: true, encoding: .utf8)

        let npm = directory.appendingPathComponent("lib/node_modules/@openai/codex")
        let entry = npm.appendingPathComponent("bin/codex.js")
        try makeExecutable(entry)
        let path = directory.appendingPathComponent("codex")
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: entry)
        func preferred(_ version: String) throws -> String? {
            let metadata = ["name": "@openai/codex", "version": version]
            try JSONEncoder().encode(metadata).write(to: npm.appendingPathComponent("package.json"))
            return Toolchain.preferredCodex(onPath: path.path, applications: [app])
        }
        XCTAssertEqual(try preferred("0.170.0"), bundled.path)
        XCTAssertEqual(try preferred("0.177.4"), path.path)
        XCTAssertEqual(try preferred("0.177.10"), path.path)
        XCTAssertEqual(try preferred("unknown"), path.path)
        XCTAssertEqual(Toolchain.preferredCodex(onPath: nil, applications: [app]), bundled.path)
        let wrapper = directory.appendingPathComponent("custom/codex")
        try makeExecutable(wrapper)
        XCTAssertEqual(Toolchain.preferredCodex(onPath: wrapper.path, applications: [app]), wrapper.path)
        try FileManager.default.removeItem(at: bundled)
        XCTAssertEqual(try preferred("0.170.0"), path.path)
    }

    func testFinderLaunchPassesShellProxiesToChildProcess() throws {
        let tools = try discover(rc: """
        printf 'shell startup message\\n'
        export PATH="/custom tools/bin:$PATH"
        export HTTP_PROXY='http://127.0.0.1:7890'
        export HTTPS_PROXY='http://127.0.0.1:7890'
        export https_proxy='http://127.0.0.1:7891'
        export NO_PROXY='localhost,127.0.0.1,::1,.local'
        export UNRELATED_SECRET='must-not-be-imported'
        """)
        XCTAssertTrue(tools.environment["PATH"]?.hasPrefix("/custom tools/bin:") == true)
        XCTAssertNil(tools.environment["UNRELATED_SECRET"])
        // Exercise the same launch path used by ClaudeTurn, starting without GUI proxy exports.
        let result = try ProcessRunner().run("/bin/sh", ["-c", "printf '%s\\n' \"$HTTP_PROXY\" \"$HTTPS_PROXY\" \"$https_proxy\" \"$NO_PROXY\""], environment: tools.environment)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.output, "http://127.0.0.1:7890\nhttp://127.0.0.1:7890\nhttp://127.0.0.1:7891\nlocalhost,127.0.0.1,::1,.local\n")
    }

    func testShellCanReplaceUnsetOrEmptyInheritedProxySettings() throws {
        let tools = try discover(rc: """
        export HTTPS_PROXY='http://proxy.example:8080/?a=b'
        unset https_proxy
        export NO_PROXY=''
        export no_proxy='localhost
        example.test'
        """, inherited: ["HTTPS_PROXY": "http://old:8080", "https_proxy": "http://old:8080", "NO_PROXY": "*", "EXISTING_VALUE": "retained"])
        XCTAssertEqual(tools.environment["HTTPS_PROXY"], "http://proxy.example:8080/?a=b")
        XCTAssertNil(tools.environment["https_proxy"])
        XCTAssertEqual(tools.environment["NO_PROXY"], "")
        XCTAssertEqual(tools.environment["no_proxy"], "localhost\nexample.test")
        XCTAssertEqual(tools.environment["EXISTING_VALUE"], "retained")
    }

    func testFailedShellPreservesInheritedEnvironmentAndToolFallbacks() {
        let tools = Toolchain.discover(environment: ["SHELL": "/missing/bettertex-shell", "PATH": "/custom/bin", "HTTPS_PROXY": "http://127.0.0.1:7890"])
        XCTAssertEqual(tools.environment["HTTPS_PROXY"], "http://127.0.0.1:7890")
        XCTAssertTrue(tools.environment["PATH"]?.hasPrefix("/custom/bin:") == true)
        XCTAssertNotNil(tools["git"])
    }
}
