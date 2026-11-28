import Foundation
import FilewiseCore
#if canImport(FoundationModels)
import FoundationModels
#endif

// 系统模型（Apple FoundationModels，随 OS 出厂的 ~3B 端侧模型）—— eligible Mac 的「免费 bonus 引擎」。
// 仅当 macOS 26+ / Apple Silicon / 用户开了 Apple Intelligence 时可用；否则一律落回内置 llama.cpp 3B。
// 价值：eligible Mac 上「本地大脑」无需下载 2GB 即就绪；精简版用户尤其受益。
// 注意：用户本机实测 availability=.deviceNotEligible（中国区），此路在本机不触发——本机生效的是回退路径。
//      故 FM 可用分支只能在 eligible Mac 上真测；这里靠「对真实 SDK 编译通过 + 铁回退」兜底正确性。
enum SystemModel {

    // 是否可用（macOS<26 或不 eligible/未开 Apple Intelligence → false）。同步属性，供路由/状态判断。
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    // 填一个「描述」槽，返回干净中文名（已 trim、空→nil）。任何不可用/报错 → nil，由上层回退到 llama.cpp / 正则。
    static func describe(_ instruction: String, snippet: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), case .available = SystemLanguageModel.default.availability {
            do {
                // 语言规则必须双向（原来只写了「中文内容必须用中文」，英文内容没规定 → 系统模型会按
                // @Guide 里写死的「中文文件名主体」把英文文档也起成中文名）。长度说法同样跟语言走。
                let session = LanguageModelSession {
                    "你是文件信息提取助手。只输出答案本身（公司名/标题/主题等真实内容），绝不解释、绝不复述问题。答案语言跟随内容语言：中文内容用中文，英文内容用英文、不要翻成中文；判断不了时用\(NameBudget.languageName)。长度控制在\(NameBudget.promptHint)。内容若乱码读不懂，name 返回空字符串。"  // loc:keep -- 发给模型的指令，不进翻译词表
                }
                let prompt = "\(instruction)\n内容片段：\n\(snippet.prefix(1500))"  // loc:keep -- 拼给模型的提示词正文
                let r = try await session.respond(to: prompt, generating: NameSlot.self)
                // @Guide 只是软约束，FM 可能给出超长/带结构字符的名字 → 补一道与 llama.cpp 路径 GBNF 等价的硬清洗：
                // 去掉会破坏文件名/JSON 的结构字符 + 限长，让两条引擎输出受同等护栏约束。
                // 上限走 NameBudget（跟语言）：写死 24 是按中文调的，英文名会被截在词中间。
                let cleaned = r.content.name
                    .components(separatedBy: CharacterSet(charactersIn: "\"\\{}:<>\n\r\t")).joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(NameBudget.maxChars)
                let name = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : name
            } catch {
                return nil   // .modelNotReady / guardrail 误拦 / 超 4K 窗 等 → 静默回退，绝不让系统模型问题影响命名
            }
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(macOS 26, *)
@Generable
struct NameSlot {
    // @Guide 是宏，description 只能收字面量、无法插值 → 这里保持语言中立，
    // 「用什么语言、多长」全部由 session 指令承担（那条是运行时字符串，能跟界面语言走）。
    @Guide(description: "简洁、信息密度高的文件名主体，语言跟随内容，不含日期、不含扩展名、不含标点符号")  // loc:keep -- 发给模型的字段说明
    var name: String
}
#endif
