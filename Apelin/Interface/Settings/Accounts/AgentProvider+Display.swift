import ApelinProtocol
import UIKit

extension AgentProvider {
    private var displayInfo: (name: String, iconName: String, summary: String) {
        switch self {
        case .githubCopilot: (String(localized: "GitHub Copilot"), "ProviderGitHubCopilot", String(localized: "Sign in with the GitHub account that has your Copilot subscription."))
        case .anthropicOAuth: (String(localized: "Claude Code"), "ProviderClaude", String(localized: "Sign in with your Claude Pro or Max plan."))
        case .anthropic: (String(localized: "Anthropic API"), "ProviderAnthropicAPI", String(localized: "Use an API key from the Anthropic Console."))
        case .openAICompatible, .openAICompatibleEndpoint: (String(localized: "OpenAI-Compatible API"), "ProviderOpenAICompatible", String(localized: "Use an endpoint that supports the OpenAI Chat Completions or Responses API."))
        case .openAICodex: (String(localized: "ChatGPT Codex"), "ProviderChatGPTCodex", String(localized: "Sign in with your ChatGPT Plus or Pro plan."))
        case .cursor: (String(localized: "Cursor"), "ProviderCursor", String(localized: "Sign in with your Cursor subscription."))
        case .devin: (String(localized: "Devin"), "ProviderDevin", String(localized: "Sign in with your Devin or Windsurf subscription."))
        case .kiro: (String(localized: "Kiro"), "ProviderKiro", String(localized: "Sign in to Kiro with AWS Builder ID, Google or GitHub."))
        case .qoder: (String(localized: "Qoder"), "ProviderQoder", String(localized: "Sign in with your qoder.com subscription."))
        case .qoderCN: (String(localized: "Qoder CN"), "ProviderQoderCN", String(localized: "Sign in with your qoder.cn subscription."))
        case .workBuddy: (String(localized: "WorkBuddy"), "ProviderWorkBuddy", String(localized: "Sign in to WorkBuddy with your CodeBuddy China plan."))
        case .workBuddyAI: (String(localized: "WorkBuddy AI"), "ProviderWorkBuddyAI", String(localized: "Sign in to WorkBuddy AI with your CodeBuddy international plan."))
        case .trae: (String(localized: "Trae CN"), "ProviderTrae", String(localized: "Sign in with your Trae CN account in the browser."))
        case .traeIntl: (String(localized: "Trae"), "ProviderTrae", String(localized: "Sign in with your Trae account in the browser."))
        case .raccoon: (String(localized: "Raccoon"), "ProviderRaccoon", String(localized: "Sign in with your Raccoon account in the browser."))
        case .kimiCoding: (String(localized: "Kimi For Coding"), "ProviderKimi", String(localized: "Sign in with your Kimi coding plan."))
        case .kimiCodingGlobal: (String(localized: "Kimi For Coding Global"), "ProviderKimi", String(localized: "Sign in with your kimi.ai coding plan."))
        case .xai: (String(localized: "Grok"), "ProviderGrok", String(localized: "Sign in with your SuperGrok or X Premium subscription."))
        case .googleAIUltra: (String(localized: "Google AI Ultra"), "ProviderGoogleAI", String(localized: "Sign in with your Google AI Ultra plan."))
        case .zai: (String(localized: "Z.ai Coding Plan"), "ProviderZai", String(localized: "Sign in to Z.ai to get an API key for your GLM Coding Plan."))
        case .zaiCodingCN: (String(localized: "BigModel Coding Plan"), "ProviderBigModel", String(localized: "Sign in to bigmodel.cn to get an API key for your GLM Coding Plan."))
        case .openRouter: (String(localized: "OpenRouter"), "ProviderOpenRouter", String(localized: "Sign in to OpenRouter for a new key, or use a key you have."))
        case .openAI: (String(localized: "OpenAI API"), "ProviderOpenAIAPI", String(localized: "Use an API key from the OpenAI platform."))
        case .google: (String(localized: "Google AI Studio"), "ProviderGoogleAI", String(localized: "Use a Gemini API key from Google AI Studio."))
        case .deepSeek: (String(localized: "DeepSeek"), "ProviderDeepSeek", String(localized: "Use an API key from the DeepSeek platform."))
        case .fireworksNexus: (String(localized: "Fireworks Nexus"), "ProviderFireworks", String(localized: "Use an API key from your Fireworks Nexus coding plan."))
        case .openCodeGo: (String(localized: "OpenCode Go"), "ProviderOpenCode", String(localized: "Use an API key from the OpenCode Console with a Go subscription."))
        case .openCodeZen: (String(localized: "OpenCode Zen"), "ProviderOpenCode", String(localized: "Use an API key from the OpenCode Console with pay-as-you-go billing."))
        }
    }

    var displayName: String {
        displayInfo.name
    }

    var icon: UIImage? {
        UIImage(named: displayInfo.iconName)
    }

    var signInSummary: String {
        displayInfo.summary
    }
}

extension AgentSignInMethod {
    var switchTitle: String {
        switch self {
        case .apiKey: String(localized: "Use API Key")
        case .browser: String(localized: "Use Web Sign-In")
        case .deviceCode: String(localized: "Use Sign-In Code")
        }
    }
}

extension AgentSignInField {
    var title: String {
        switch self {
        case .apiKey: String(localized: "API Key")
        case .baseURL: String(localized: "Base URL")
        case .defaultModel: String(localized: "Model")
        case .callbackURL: String(localized: "Redirect Address")
        case .apiFormat: String(localized: "API Format")
        }
    }
}

extension AgentOpenAICompatibleAPI {
    var title: String {
        switch self {
        case .chatCompletions: String(localized: "Chat Completions")
        case .responses: String(localized: "Responses")
        }
    }
}
