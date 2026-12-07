import Foundation

/// Classifies the frontmost macOS application (and optional window title) into
/// the canonical v7 `<app>` style category (`experiments/v7/eval/SPEC.md` §2.2).
public enum VeloraAppCategoryClassifier {
    private static let chatBundlePrefixes: [String] = [
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.tinyspeck.slackmacgap",
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.apple.MobileSMS",
        "ru.keepcoder.Telegram",
        "org.telegram.desktop",
        "com.hnc.Discord",
        "net.whatsapp.WhatsApp",
        "com.microsoft.teams",
        "com.facebook.archon",
        "com.linear",
        "us.zoom.xos",
    ]

    private static let emailBundlePrefixes: [String] = [
        "com.apple.mail",
        "com.readdle.smartemail",
        "com.mimestream.Mimestream",
        "com.superhuman.electron",
        "com.microsoft.Outlook",
        "org.mozilla.thunderbird",
        "com.freron.MailMate",
        "com.postbox-inc.postbox",
    ]

    private static let docBundlePrefixes: [String] = [
        "notion.id",
        "md.obsidian",
        "com.apple.Notes",
        "com.apple.iWork.Pages",
        "com.microsoft.Word",
        "com.lukilabs.lukiapp", // Craft
        "net.shinyfrog.bear",
        "abnerworks.Typora",
        "com.ulyssesapp.mac",
        "com.evernote.Evernote",
        "com.logseq.logseq",
        "com.apple.TextEdit",
    ]

    private static let codeBundlePrefixes: [String] = [
        "com.apple.dt.Xcode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "dev.warp.Warp-Stable",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.jetbrains.",
        "com.sublimetext.",
        "com.github.GitHubClient",
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
    ]

    private static let searchBundlePrefixes: [String] = [
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred",
        "com.apple.Spotlight",
    ]

    private static let browserBundlePrefixes: [String] = [
        "com.apple.Safari",
        "com.google.Chrome",
        "company.thebrowser.Browser", // Arc
        "company.thebrowser.dia",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
    ]

    /// Resolves the canonical `<app>` category for a bundle identifier and
    /// window title, honoring user-configured overrides first.
    public static func classify(
        bundleIdentifier: String?,
        windowTitle: String = "",
        overrides: [String: VeloraAppCategory] = [:]
    ) -> VeloraAppCategory {
        let rawBundle = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawBundle.isEmpty {
            if let exact = overrides[rawBundle] {
                return exact
            }
            let lower = rawBundle.lowercased()
            if let ciMatch = overrides.first(where: { $0.key.lowercased() == lower })?.value {
                return ciMatch
            }
            if matchesAny(lower, prefixes: codeBundlePrefixes) { return .code }
            if matchesAny(lower, prefixes: chatBundlePrefixes) { return .chat }
            if matchesAny(lower, prefixes: emailBundlePrefixes) { return .email }
            if matchesAny(lower, prefixes: docBundlePrefixes) { return .doc }
            if matchesAny(lower, prefixes: searchBundlePrefixes) { return .search }

            if matchesAny(lower, prefixes: browserBundlePrefixes) {
                return classifyBrowserWindow(windowTitle: windowTitle)
            }
        }
        return .general
    }

    private static func classifyBrowserWindow(windowTitle: String) -> VeloraAppCategory {
        let title = windowTitle.lowercased()
        guard !title.isEmpty else { return .general }

        if containsAny(title, keywords: ["gmail", "outlook", "proton mail", "fastmail", "inbox -", "收件箱", "写邮件", "foxmail"]) {
            return .email
        }
        if containsAny(title, keywords: ["slack", "feishu", "lark", "飞书", "discord", "telegram", "whatsapp", "messenger", "teams", "wechat"]) {
            return .chat
        }
        if containsAny(title, keywords: ["github", "gitlab", "pull request", "stack overflow", "localhost:", "127.0.0.1", "leetcode", "linear"]) {
            return .code
        }
        if containsAny(title, keywords: ["google docs", "notion", "confluence", "云文档", "飞书文档", "语雀", "dropbox paper", "coda", "overleaf", "craft"]) {
            return .doc
        }
        if containsAny(title, keywords: ["google search", "- google 搜索", "- google", "perplexity", "bing", "duckduckgo", "百度一下"]) {
            return .search
        }
        return .general
    }

    private static func matchesAny(_ loweredBundle: String, prefixes: [String]) -> Bool {
        prefixes.contains { loweredBundle.hasPrefix($0.lowercased()) }
    }

    private static func containsAny(_ loweredText: String, keywords: [String]) -> Bool {
        keywords.contains { loweredText.contains($0) }
    }
}
