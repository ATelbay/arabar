import Foundation

enum Provider: String, Codable, CaseIterable {
    case claude
    case codex
    case gemini
    case kimi
    case glm

    static let accountQuotaProviders: [Provider] = [.gemini, .kimi, .glm]

    var usesAccountQuota: Bool { Self.accountQuotaProviders.contains(self) }

    var displayName: String {
        switch self {
        case .claude: return "Anthropic"
        case .codex: return "OpenAI"
        case .gemini: return "Google"
        case .kimi: return "Moonshot"
        case .glm: return "Z.ai"
        }
    }

    var symbolName: String {
        switch self {
        case .claude: return "brain"
        case .codex: return "message.fill"
        case .gemini: return "sparkles"
        case .kimi: return "moon.fill"
        case .glm: return "square.stack.3d.up.fill"
        }
    }

    var logoAssetName: String? {
        switch self {
        case .claude: return "AnthropicLogo"
        case .codex: return "OpenAILogo"
        case .gemini: return "GoogleLogo"
        case .kimi, .glm: return nil
        }
    }
}
