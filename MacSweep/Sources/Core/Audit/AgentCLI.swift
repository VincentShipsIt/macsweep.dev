import Foundation

/// Finds and runs the Claude and Codex command line tools.
///
/// An app opened from Finder or started by launchd gets a minimal `PATH`, so a search of `PATH`
/// alone misses tools installed by Homebrew, npm or the vendors' own installers.
enum AgentCLI {
    static func path(for command: String) -> String? {
        UpdateCommands.manager(command)
    }

    /// Arguments for `/usr/bin/env` that start `command`. They pass a full `PATH` on, because an
    /// npm-installed tool has to find `node`.
    static func launchArguments(_ command: String) -> [String] {
        let executable = command.contains("/") ? command : path(for: command) ?? command
        return ["PATH=" + UpdateCommands.nativePath(executable), executable]
    }

    static func run(executable: String, arguments: [String], timeout: TimeInterval) async throws -> ProcessResult {
        try await ProcessRunner.run(
            executable: "/usr/bin/env",
            arguments: launchArguments(executable) + arguments,
            timeout: timeout)
    }
}
