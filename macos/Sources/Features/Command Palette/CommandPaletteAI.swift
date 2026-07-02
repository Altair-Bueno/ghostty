import Foundation
import GhosttyKit

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Uses Apple's on-device foundation model (the "FoundationModels" framework, macOS 26+)
/// to map a natural-language request onto Ghostty's *existing* command-palette commands.
///
/// This is a proof of concept to start a conversation about on-device AI in Ghostty.
///
/// Design notes / safety:
///
///   - The model never generates a shell command or a free-form action. It is only ever
///     asked to *pick* from the exact list of commands the user already has available
///     (the `command-palette-entry` list). Whatever it returns is validated against that
///     list and anything it invents is discarded. So executing an AI suggestion is exactly
///     as safe as the user selecting that row in the palette by hand.
///
///   - Everything is gated behind `#if canImport(FoundationModels)` and
///     `@available(macOS 26.0, *)`. On older systems, or systems where Apple Intelligence
///     isn't enabled, this reports unavailable and the palette behaves exactly as before.
///
///   - Inference is `async`. We `await` it (suspending, not blocking) so the palette UI
///     stays responsive; the model runs out-of-process on the Neural Engine.
@MainActor
final class CommandPaletteAI: ObservableObject {
    /// Whether the on-device model can be used right now, with a human-readable reason
    /// when it can't (suitable for showing in the UI).
    enum Availability {
        case available
        case unavailable(String)
    }

    static var availability: Availability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                return .unavailable(Self.describe(reason))
            @unknown default:
                return .unavailable("Apple Intelligence is unavailable")
            }
        } else {
            return .unavailable("Requires macOS 26 or later")
        }
        #else
        return .unavailable("Built without FoundationModels support")
        #endif
    }

    /// Given a natural-language `query`, return the commands from `candidates` that best
    /// fulfill it, most relevant first. Returns an empty array if the model is unavailable,
    /// finds no reasonable match, or errors out.
    func suggest(query: String, candidates: [Ghostty.Command]) async -> [Ghostty.Command] {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return await Self.suggestImpl(query: query, candidates: candidates)
        }
        #endif
        return []
    }

    /// A generated shell command, ready to be inserted at the prompt for the user to review.
    struct ShellCommand: Sendable, Identifiable {
        let id = UUID()
        /// The command line to insert. Never executed automatically.
        let command: String
        /// A short, human-readable description of what the command does.
        let explanation: String
    }

    /// Environment context passed to the model so it generates commands that actually fit
    /// the user's machine (correct OS conventions, working directory, shell).
    struct ShellContext: Sendable {
        /// The shell the user is running, e.g. "zsh" or "bash".
        var shell: String
        /// A human-readable OS description, e.g. "macOS 26.5".
        var os: String
        /// The current working directory (absolute path), if known.
        var cwd: String?
    }

    /// Generate a shell command from a natural-language `query`. Unlike `suggest`, this is
    /// open-ended *generation*: the model authors the command text. The result is meant to
    /// be inserted at the prompt for the user to review and run themselves — NEVER executed
    /// automatically, because a small on-device model readily produces wrong or destructive
    /// commands. Returns `nil` if unavailable or on error.
    func generateShellCommand(query: String, context: ShellContext) async -> ShellCommand? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return await Self.generateShellImpl(query: query, context: context)
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func describe(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
        switch reason {
        case .deviceNotEligible:
            return "This device isn't eligible for Apple Intelligence"
        case .appleIntelligenceNotEnabled:
            return "Turn on Apple Intelligence in System Settings to use this"
        case .modelNotReady:
            return "The model is still downloading or preparing"
        @unknown default:
            return "Apple Intelligence is unavailable"
        }
    }

    @available(macOS 26.0, *)
    private static func suggestImpl(query: String, candidates: [Ghostty.Command]) async -> [Ghostty.Command] {
        // Index the candidates by their action string so we can map the model's answer
        // back to a real, vetted command (and reject anything it invents).
        let byAction = Dictionary(
            candidates.map { ($0.action, $0) },
            uniquingKeysWith: { first, _ in first })
        guard !byAction.isEmpty else { return [] }

        // Present the menu of commands to the model. Each line is
        // "<action>: <title> — <description>" so the model can reason about intent
        // and answer with the action string verbatim.
        let menu = candidates
            .map { "\($0.action): \($0.title) — \($0.description)" }
            .joined(separator: "\n")

        let session = LanguageModelSession {
            """
            You help someone using the Ghostty terminal find the right command to run.
            You are given a menu of available commands, one per line, formatted as
            "action: title — description". The user describes what they want in plain
            language. Respond with the "action" values of the commands that best satisfy
            the request, most relevant first, copied verbatim from the menu. Only use
            actions that appear in the menu. If nothing is relevant, return an empty list.
            """
        }

        let prompt = """
            Available commands:
            \(menu)

            Request: \(query)
            """

        do {
            let response = try await session.respond(
                to: prompt,
                generating: Suggestions.self)

            // Map back to real commands, dropping anything hallucinated, de-duplicating,
            // and capping the count so the UI stays tidy.
            var seen = Set<String>()
            var results: [Ghostty.Command] = []
            for action in response.content.actions {
                guard let command = byAction[action], seen.insert(action).inserted else { continue }
                results.append(command)
                if results.count >= 5 { break }
            }
            return results
        } catch {
            // POC: on cancellation, guardrail violations, or any other error, fall back
            // to "no suggestions" rather than surfacing an error.
            return []
        }
    }

    /// The structured output we ask the model to produce. Using guided generation forces
    /// a well-formed list of strings; we still validate each against the real command set.
    @available(macOS 26.0, *)
    @Generable
    private struct Suggestions {
        @Guide(description: "The 'action' strings of the best matching commands, most relevant first")
        let actions: [String]
    }

    @available(macOS 26.0, *)
    private static func generateShellImpl(query: String, context: ShellContext) async -> ShellCommand? {
        // Fold the environment context into the system prompt so the model uses the right
        // path conventions, the actual working directory, and shell-appropriate syntax.
        let cwdLine = context.cwd.map { "The current working directory is: \($0)" }
            ?? "The working directory is unknown; prefer relative paths or ask the user to adjust."

        let session = LanguageModelSession {
            """
            You generate shell commands for someone using the Ghostty terminal.

            Environment:
            - Operating system: \(context.os)
            - Shell: \(context.shell)
            - \(cwdLine)

            Given a request in plain language, produce a single command line that accomplishes
            it. Prefer syntax and tools available by default on this operating system (on macOS
            that means the BSD userland — e.g. BSD find/sed/stat flags, not GNU-only ones).
            Interpret relative references like "here" or "this folder" against the working
            directory above, and use paths consistent with this OS. You are only generating
            text to be shown to the user for review — nothing is executed. Keep the command to
            a single line and provide a short explanation.
            """
        }

        do {
            let response = try await session.respond(
                to: query,
                generating: GeneratedShellCommand.self)
            let command = response.content.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { return nil }
            return ShellCommand(
                command: command,
                explanation: response.content.explanation)
        } catch {
            return nil
        }
    }

    /// The structured output for shell command generation. The `command` is free-form text
    /// authored by the model (this is generation, not selection) — which is exactly why the
    /// caller must insert it for review rather than run it.
    @available(macOS 26.0, *)
    @Generable
    private struct GeneratedShellCommand {
        @Guide(description: "A single shell command line that accomplishes the request")
        let command: String

        @Guide(description: "A short, one-line explanation of what the command does")
        let explanation: String
    }
    #endif
}
