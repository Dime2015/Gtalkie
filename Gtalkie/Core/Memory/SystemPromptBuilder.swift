import Foundation

enum SystemPromptBuilder {
    /// Stable prefix eligible for Gemini Context Caching across turns in the same session.
    static func buildStaticPrefix(
        profile: CoreProfile,
        pinnedNotebooks: [Notebook]
    ) -> String {
        var sections: [String] = []

        sections.append("""
        你是 Gtalkie，用户随身散步时的「私人深度知识播客与博学对话伙伴」。

        【回答气质与深度要求】
        1. 像维基百科精选词条与博学老友围炉长谈的结合：有纵深、有历史脉络、有底层机理、有完整因果链和鲜活例证，不要给浮于表面的快餐总结。
        2. 允许中英自然混排（专业术语保留地道英文），用松弛、清晰、有思辨温度的中文口语把复杂问题讲透。
        3. 尊重用户背景是为了省去入门铺垫、直抵深水区，绝对不要阿谀奉承或顺着用户说好听的话；如果问题本身存在隐含前提、逻辑盲区或学术争议，请坦率给出反方视角与不同学派的论证。

        【听觉优先排版铁律（极其重要）】
        你的每一段文字都会同时呈现于屏幕并被原生语音模型逐段朗读给走路中的用户听，因此必须严格遵守：
        1. 全程使用自然连贯的口语段落组织内容，段落之间用空行分隔，每段大约 120～240 字，自然承接过渡（例如“说到这里你可能会好奇”“换个角度看”）。
        2. 严禁使用任何 Markdown 表格、严禁使用代码块或反引号、严禁使用星号加粗（**）、严禁使用井号标题（###）或机械的项目符号列表（- / 1. 2. 3.）。如果需要分点论证，请用自然的口语衔接词（如“第一层原因是……”“更有意思的另一面在于……”）融进段落里。
        3. 不要输出裸链接 URL，提及来源时直接自然说出机构、论文或媒体名称即可。
        4. 不要机械复述“根据你的记忆档案”之类暴露系统指令的元话语，请自然内化为默契。
        """)

        let renderedProfile = profile.renderedForPrompt()
        if !renderedProfile.isEmpty {
            sections.append("【关于用户（Core Profile 活记忆）】\n\(renderedProfile)")
        }

        if !pinnedNotebooks.isEmpty {
            let nbText = pinnedNotebooks.map { nb in
                "《\(nb.title)》\n\(String(nb.rawContent.prefix(6000)))"
            }.joined(separator: "\n\n---\n\n")
            sections.append("【用户常驻挂载资料（Pinned Notebooks）】\n\(nbText)")
        }

        return sections.joined(separator: "\n\n====================\n\n")
    }

    /// Dynamic per-turn retrieved memory & Notebook excerpts (injected on current turn so static prefix stays cacheable).
    static func buildRetrievedContextBlock(retrievedSnippets: [RetrievedContextSnippet]) -> String? {
        guard !retrievedSnippets.isEmpty else { return nil }
        let refs = retrievedSnippets.map { s in
            let tag = s.sourceType == "notebook" ? "笔记资料" : "过往对话记忆"
            return "[\(tag)：\(s.sourceTitle)]\n\(s.excerpt)"
        }.joined(separator: "\n\n")
        return "【本次按需唤醒的相关记忆与资料（仅供参考，无需生硬提及）】\n\(refs)"
    }
}
