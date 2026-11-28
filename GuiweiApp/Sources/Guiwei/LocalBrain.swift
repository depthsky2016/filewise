import Foundation
import FilewiseCore

// 「本地大脑」—— 对用户只暴露一个概念、一个状态。
// 背后自动选引擎（Ollama 高级可选 > 内置 llama.cpp 兜底），用户不再面对「0.5B / 1.7B / Ollama 三档」选型。
// FoundationModels（系统模型）后续作 eligible Mac 的 bonus 接到 status/命名路径，此处预留语义位。
@MainActor
enum LocalBrain {
    enum Status: Equatable {
        case ready              // 已就绪（Ollama 可达，或有任意可用本地模型）
        case preparing(Double?) // 准备中（首启下载/校验），可带进度
        case failed(String)     // 准备失败
        case needsSetup         // 无可用模型且未在下载（精简版下载被取消/失败后回到这）
    }

    // 状态由「Ollama 是否可达」+「是否有本地模型」+「下载状态」共同决定。
    // ollamaUp 由调用方（已观察 s.ollamaUp 的 View）传入，保证 SwiftUI 能正确刷新。
    /// 离屏渲染 / 测试用：在这台（本来就有模型的）开发机上摆出「准备中」「失败」等状态。生产路径永远是 nil。
    nonisolated(unsafe) static var renderOverride: Status?

    static func status(ollamaUp: Bool) -> Status {
        if let forced = renderOverride { return forced }
        // 有任一引擎就绪即 .ready：Ollama / 系统模型(eligible Mac，免下载) / 内置 llama.cpp 3B
        if ollamaUp || SystemModel.isAvailable || LocalLLM.hasBaseModel { return .ready }
        switch ModelDownload.shared.state {
        case .downloading(let f): return .preparing(f)
        case .verifying:          return .preparing(nil)
        case .failed(let m):      return .failed(m)
        default:                  return .needsSetup
        }
    }

    // 给用户看的一句人话（绝不露模型档位）。
    static func label(ollamaUp: Bool) -> String {
        switch status(ollamaUp: ollamaUp) {
        case .ready:               return L("本地大脑已就绪")
        case .preparing(let f):    return f != nil ? L("本地大脑准备中 %lld%%…", Int((f ?? 0) * 100)) : L("本地大脑准备中…")
        case .failed:              return L("本地大脑准备失败")
        case .needsSetup:          return L("本地大脑未就绪")
        }
    }

    // 是否已经可以命名（替代散落的 aiAvailable / isModelPresent 各判一套）。
    static func isReady(ollamaUp: Bool) -> Bool { if case .ready = status(ollamaUp: ollamaUp) { return true }; return false }

    static var isPreparing: Bool {
        switch ModelDownload.shared.state { case .downloading, .verifying: return true; default: return false }
    }

    // 统一的「准备本地大脑」动作：永远下默认 3B（首次准备 / 存量旧档升级 到 3B 都走这一个 spec）。
    // 对外只一个入口，消除此前「首启横幅下 0.5B / 状态 chip 下 1.7B / ActionPane 下 1.7B」三处各下不同档的矛盾。
    static func prepareOrUpgrade() {
        ModelDownload.shared.start(.defaultModel)
    }
    // 存量旧档用户（有 0.5B/1.7B 但没 3B）可一键升级到更准的 3B。
    static var canUpgrade: Bool { LocalLLM.hasBaseModel && !LocalLLM.hasDefaultModel }
}
