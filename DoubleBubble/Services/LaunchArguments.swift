import Foundation

/// Extra command-line arguments an account's app is started with.
///
/// People were already doing this by hand: opening the generated launcher
/// inside a copy and typing `--remote-debugging-port=9223` into it. That edit
/// breaks the copy's ad-hoc signature the moment it is saved, and it is wiped
/// without a word whenever the copy is rebuilt — the app updated, the account
/// was renamed, its colour changed. Making the arguments a property of the
/// account puts them in the script *before* it is signed, and in the
/// fingerprint, so they survive every rebuild and changing them causes one.
///
/// What is typed here ends up inside a `/bin/sh` script that runs every time
/// the account opens, so the rules are strict on purpose: the parser never
/// expands anything, every token is single-quoted on its way into the script
/// (`LaunchEngine.shellQuoted`), and anything a quoted word cannot carry
/// safely — a line break, a NUL — is refused rather than escaped.
enum LaunchArguments {

    static let maxCount = 16
    static let maxLength = 512

    enum ParseError: Error, Equatable {
        /// A `'` or `"` that is opened and never closed.
        case unterminatedQuote
        /// A `\` with nothing after it.
        case danglingEscape
        /// A line break, NUL, or any other control character.
        case controlCharacter
        case tooMany
        case tooLong
        /// An argument that would fight the isolation flag Double Bubble
        /// bakes in itself. The associated value is the flag's spelling.
        case reserved(String)
    }

    // MARK: Reserved flags

    /// Every flag `LaunchEngine` can bake into a launcher to keep an account's
    /// data apart. Passing one of these a second time, with a different value,
    /// is how an account ends up opening somebody else's profile.
    ///
    /// Read out of the knowledge base rather than listed, so an entry added
    /// there with a new spelling is reserved without anyone remembering to
    /// come here. `--user-data-dir` is named outright because it is also what
    /// `electronFlag`, the distinct-icon upgrade and the user's own override
    /// bake, none of which spell it in the registry.
    static let reservedFlags: [String] = {
        var flags = ["--user-data-dir"]
        for (_, descriptor) in AppKnowledgeBase.registry {
            switch descriptor.kind {
            case .configDir(let flag, _), .copyThenFlag(let flag, _):
                if !flags.contains(flag) { flags.append(flag) }
            case .electronUserDataDir, .jetbrainsVMOptions, .bundleCopy:
                break
            }
        }
        return flags
    }()

    /// The reserved flag this argument collides with, if any. Both shapes
    /// count: `--flag=value` and a bare `--flag` with the value after it.
    static func reservedFlag(in argument: String) -> String? {
        reservedFlags.first { argument == $0 || argument.hasPrefix($0 + "=") }
    }

    // MARK: Validation

    /// What is wrong with one argument, or `nil`.
    static func problem(with argument: String) -> ParseError? {
        if argument.unicodeScalars.contains(where: isForbidden) { return .controlCharacter }
        if argument.count > maxLength { return .tooLong }
        if let flag = reservedFlag(in: argument) { return .reserved(flag) }
        return nil
    }

    static func validate(_ arguments: [String]) -> ParseError? {
        if arguments.count > maxCount { return .tooMany }
        return arguments.lazy.compactMap(problem(with:)).first
    }

    /// What the launcher is actually given: the stored arguments, minus any
    /// that would not pass `validate`.
    ///
    /// The editor never stores an invalid list, but the library is a JSON file
    /// people can and do edit, and what is in it goes into a shell script. An
    /// argument that fails is dropped rather than repaired — there is no safe
    /// reading of `--user-data-dir=/elsewhere` or of a word with a line break
    /// in it.
    static func sanitized(_ arguments: [String]?) -> [String] {
        Array((arguments ?? []).filter { problem(with: $0) == nil }.prefix(maxCount))
    }

    /// The stored form: `nil` rather than an empty list, so an account nobody
    /// gave arguments to encodes exactly as it did before this existed.
    static func stored(_ arguments: [String]) -> [String]? {
        arguments.isEmpty ? nil : arguments
    }

    private static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        // C0, DEL and C1 controls, plus the two Unicode line breaks that are
        // not control characters but end a line all the same.
        scalar.properties.generalCategory == .control
            || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    // MARK: Parsing

    /// Splits what someone typed the way a shell would, without running any
    /// of it.
    ///
    /// Spaces and tabs separate arguments. `'…'` is literal. Inside `"…"` a
    /// backslash escapes `"`, `\`, `$` and `` ` `` and is otherwise kept;
    /// outside quotes it escapes whatever follows. Nothing is expanded: `$HOME`
    /// and `$(…)` are passed to the app as those characters.
    static func parse(_ text: String) -> Result<[String], ParseError> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        enum Quote { case none, single, double }
        var arguments: [String] = []
        var current = ""
        var inArgument = false
        var quote = Quote.none

        var iterator = text.makeIterator()
        while let character = iterator.next() {
            // Refused wherever it is, quoted or not — a tab between arguments
            // is the one control character that means something here.
            if character.unicodeScalars.contains(where: isForbidden),
               !(character == "\t" && quote == .none) {
                return .failure(.controlCharacter)
            }

            switch quote {
            case .single:
                if character == "'" { quote = .none } else { current.append(character) }

            case .double:
                if character == "\"" {
                    quote = .none
                } else if character == "\\" {
                    guard let next = iterator.next() else { return .failure(.danglingEscape) }
                    if next.unicodeScalars.contains(where: isForbidden) {
                        return .failure(.controlCharacter)
                    }
                    if !"\"\\$`".contains(next) { current.append("\\") }
                    current.append(next)
                } else {
                    current.append(character)
                }

            case .none:
                switch character {
                case " ", "\t":
                    if inArgument {
                        arguments.append(current)
                        current = ""
                        inArgument = false
                    }
                case "'":
                    quote = .single
                    inArgument = true
                case "\"":
                    quote = .double
                    inArgument = true
                case "\\":
                    guard let next = iterator.next() else { return .failure(.danglingEscape) }
                    if next.unicodeScalars.contains(where: isForbidden) {
                        return .failure(.controlCharacter)
                    }
                    current.append(next)
                    inArgument = true
                default:
                    current.append(character)
                    inArgument = true
                }
            }
        }

        guard quote == .none else { return .failure(.unterminatedQuote) }
        if inArgument { arguments.append(current) }

        if let problem = validate(arguments) { return .failure(problem) }
        return .success(arguments)
    }

    // MARK: Display

    /// The text that parses back into exactly these arguments.
    static func describe(_ arguments: [String]) -> String {
        arguments.map(displayQuoted).joined(separator: " ")
    }

    private static let bareCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-_=./:,@%+"))

    private static func displayQuoted(_ argument: String) -> String {
        if !argument.isEmpty,
           argument.unicodeScalars.allSatisfy(bareCharacters.contains) {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Messages

    @MainActor
    static func message(for error: ParseError) -> String {
        switch error {
        case .unterminatedQuote:
            return L("A quote is opened and never closed.")
        case .danglingEscape:
            return L("A backslash at the end has nothing to escape.")
        case .controlCharacter:
            return L("Arguments can’t contain line breaks or other control characters.")
        case .tooMany:
            return L("No more than \(maxCount) arguments.")
        case .tooLong:
            return L("An argument can’t be longer than \(maxLength) characters.")
        case .reserved(let flag):
            return L("\(flag) is set by Double Bubble to keep this account’s data separate, so it can’t be passed here.")
        }
    }
}
