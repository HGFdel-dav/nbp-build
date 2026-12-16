    // Captured from the initial worktree before this finishing pass.
    // Reference evidence only, never compiled as the production implementation.
    private static func manualAddress(_ text: String) -> String {
        let bareHost = #"^(?:[A-Za-z0-9.-]+|\[[A-Fa-f0-9:.]+\])(?::[0-9]+)?[/?#]"#
        if text.contains("://"), text.range(of: bareHost, options: .regularExpression) == nil {
            return text
        }
        return "https://" + text
    }
