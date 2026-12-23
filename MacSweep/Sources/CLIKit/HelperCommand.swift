import AppKit
import Darwin
import MacSweepCore

/// `macsweep helper`: pairs this Mac with the hosted adviser and answers it.
enum HelperCommand {
    private static let pollInterval: Duration = .seconds(15)

    static func run(_ action: HelperAction) async throws -> Int32 {
        let helper = HostedHelper()
        switch action {
        case .pair(let server):
            let name = Host.current().localizedName ?? "Mac"
            print("Pairing “\(printable(name))” with \(server.absoluteString)")
            print("It will share cleanup categories, sizes and this name. It never sends paths or file names.")
            try await helper.pair(server: server, name: name) { page, code in
                print("\nOpen \(page.absoluteString)\nand check that it shows this code: \(printable(code))\n")
                NSWorkspace.shared.open(page)
            }
            print("Paired. Keep this running so your assistant can reach your Mac: macsweep helper run")

        case .status:
            guard let server = helper.pairedServer else {
                print("Not paired. Run: macsweep helper pair")
                return CLIExitCode.generic.rawValue
            }
            print("Paired with \(server.absoluteString)")

        case .unpair:
            print(try await helper.unpair()
                ? "Unpaired."
                : "Unpaired on this Mac, but the adviser couldn't be told. Remove it on its Macs page too.")

        case .run(let once):
            print("Waiting for your assistant. Press Control-C to stop.")
            while true {
                do {
                    let worked = try await helper.runOnce(approve: review, report: show)
                    if once { break }
                    if worked { continue }
                } catch HelperError.unavailable where !once {
                    show(.offline)
                }
                try await Task.sleep(for: pollInterval)
            }
        }
        return CLIExitCode.success.rawValue
    }

    @Sendable private static func show(_ event: HelperEvent) {
        switch event {
        case .scanning: print("Scanning…")
        case .scanSent(let findings): print("Sent \(findings) findings, without paths or names.")
        case .scanTooLate: print("The scan took too long, so the adviser stopped waiting for it.")
        case .cleanupFinished(let outcome): print("Cleanup \(outcome).")
        case .cleanupUnconfirmed: print("The cleanup's result isn't known yet. MacSweep will report it later.")
        case .offline: print("The adviser can't be reached. Trying again…")
        }
    }

    /// Shows every real item. Nil without a terminal, which refuses the cleanup.
    @Sendable private static func review(_ review: HelperReview) async -> Bool? {
        guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else { return nil }
        print("\nYour assistant asks to clean \(review.items.count) items (\(review.totalBytes.formattedFileSize)):")
        for item in review.items {
            print("  \(action(item.action))  \(item.bytes.formattedFileSize)  \(printable(item.path))")
            if let reason = item.reviewReason { print("      Check first: \(printable(reason))") }
        }
        if !review.skipped.isEmpty { print("\(review.skipped.count) more were left out because they changed or are in use.") }
        // Drop anything typed before the list appeared.
        tcflush(STDIN_FILENO, TCIFLUSH)
        print("Clean these items? [y/N]", terminator: " ")
        let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return answer == "y" || answer == "yes"
    }

    private static func action(_ name: String) -> String {
        switch name {
        case "moveToTrash": return "Move to Trash     "
        case "removeLocalDownload": return "Remove download   "
        case "runToolCleanup": return "Run tool cleanup  "
        default: return "DELETE PERMANENTLY"
        }
    }

    /// File names can hold terminal control codes that would rewrite the list.
    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? "\u{FFFD}" : $0
        }))
    }
}
