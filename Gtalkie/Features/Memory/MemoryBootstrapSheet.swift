import SwiftUI
import UniformTypeIdentifiers

struct MemoryBootstrapSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var uploadedFiles: [IngestedMaterial] = []
    @State private var pastedNoteTitle: String = "个人自述与背景"
    @State private var pastedNoteContent: String = ""
    @State private var alsoSaveToNotebooks: Bool = true
    @State private var showFileImporter: Bool = false

    @State private var isGenerating: Bool = false
    @State private var isCommitting: Bool = false
    @State private var errorMessage: String?
    @State private var draft: InitialMemoryDraft?

    private var collectedMaterials: [IngestedMaterial] {
        var list = uploadedFiles
        let trimmedPaste = pastedNoteContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPaste.isEmpty {
            let t = pastedNoteTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            list.append(IngestedMaterial(
                title: t.isEmpty ? "个人自述" : t,
                fileExtension: "txt",
                mimeType: "text/plain",
                extractedText: trimmedPaste,
                binaryData: nil,
                fileSizeBytes: trimmedPaste.utf8.count
            ))
        }
        return list
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GtalkieTheme.canvas.ignoresSafeArea()

                if isGenerating {
                    generatingStateView
                } else if draft != nil {
                    reviewDraftView
                } else {
                    uploadMaterialsView
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(GtalkieTheme.secondary)
                }
                if draft != nil && !isGenerating {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("重选材料") {
                            draft = nil
                            errorMessage = nil
                        }
                        .foregroundStyle(GtalkieTheme.secondary)
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: DocumentIngestionService.supportedContentTypes,
                allowsMultipleSelection: true
            ) { result in
                handleFileImport(result)
            }
        }
    }

    // MARK: - Step 1: Upload Files or Paste Intro

    private var uploadMaterialsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
                    GtalkieAcousticMark(size: 18)

                    Text("初始记忆")
                        .font(GtalkieTheme.displayFont(size: 30, style: store.settings.fontStyle))
                        .foregroundStyle(GtalkieTheme.ink)
                }

                if !store.hasAPIKey {
                    HStack(spacing: 10) {
                        Text("需先配置 API 密钥")
                            .font(GtalkieTheme.uiFont(size: 13.5))
                            .foregroundStyle(GtalkieTheme.clay)
                        Spacer()
                        Button("去配置") {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                store.showSettingsSheet = true
                            }
                        }
                        .font(GtalkieTheme.uiFont(size: 13.5, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.ink)
                        .fixedSize()
                    }
                    .padding(12)
                    .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(GtalkieTheme.uiFont(size: 13))
                        .foregroundStyle(GtalkieTheme.errorRed)
                }

                // Multi-file upload card
                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Text("上传文档")
                                .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                .foregroundStyle(GtalkieTheme.ink)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                showFileImporter = true
                            } label: {
                                Label("选择文件", systemImage: "doc.badge.plus")
                                    .font(GtalkieTheme.uiFont(size: 13.5, weight: .medium))
                                    .foregroundStyle(GtalkieTheme.ink)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(GtalkieTheme.surfaceSunk, in: Capsule())
                            }
                        }

                        if uploadedFiles.isEmpty {
                            Text("PDF / Word / MD / TXT / 图片 / 音频")
                                .font(GtalkieTheme.uiFont(size: 13))
                                .foregroundStyle(GtalkieTheme.tertiary)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(uploadedFiles.enumerated()), id: \.element.id) { idx, f in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(f.title)
                                                .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                                                .foregroundStyle(GtalkieTheme.ink)
                                                .lineLimit(1)
                                            Text(f.badgeLabel)
                                                .font(GtalkieTheme.uiFont(size: 11.5).monospacedDigit())
                                                .foregroundStyle(GtalkieTheme.tertiary)
                                        }
                                        Spacer()
                                        Button {
                                            uploadedFiles.removeAll { $0.id == f.id }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 12))
                                                .foregroundStyle(GtalkieTheme.tertiary)
                                        }
                                    }
                                    .padding(.vertical, 8)
                                    if idx < uploadedFiles.count - 1 {
                                        Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                                    }
                                }
                            }
                        }
                    }
                }

                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("自述文本")
                            .font(GtalkieTheme.rowTitleFont(size: 15))
                            .foregroundStyle(GtalkieTheme.ink)

                        TextField("标题", text: $pastedNoteTitle)
                            .font(GtalkieTheme.uiFont(size: 14))
                            .padding(10)
                            .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        ZStack(alignment: .topLeading) {
                            if pastedNoteContent.isEmpty {
                                Text("粘贴或输入背景介绍…")
                                    .font(GtalkieTheme.uiFont(size: 14))
                                    .foregroundStyle(GtalkieTheme.tertiary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 12)
                            }
                            TextEditor(text: $pastedNoteContent)
                                .font(GtalkieTheme.uiFont(size: 14.5))
                                .foregroundStyle(GtalkieTheme.ink)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 120)
                                .padding(6)
                        }
                        .background(GtalkieTheme.surfaceSunk, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                Toggle("同时存入资料库", isOn: $alsoSaveToNotebooks)
                    .font(GtalkieTheme.uiFont(size: 15))
                    .foregroundStyle(GtalkieTheme.ink)
                    .tint(GtalkieTheme.clay)
                    .padding(.horizontal, 4)

                // Single near-black primary CTA
                Button {
                    Task { await runSynthesis() }
                } label: {
                    Text("生成初始记忆")
                        .font(GtalkieTheme.uiFont(size: 15.5, weight: .semibold))
                        .foregroundStyle(GtalkieTheme.ctaInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(
                            collectedMaterials.isEmpty ? GtalkieTheme.tertiary : GtalkieTheme.cta,
                            in: Capsule()
                        )
                }
                .disabled(collectedMaterials.isEmpty)
                .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    // MARK: - Step 2: Synthesizing State

    private var generatingStateView: some View {
        VStack(spacing: 18) {
            Spacer()
            GtalkieAcousticMark(size: 28)
            Text("正在生成初始记忆…")
                .font(GtalkieTheme.voiceFont(size: 17, style: store.settings.fontStyle))
                .foregroundStyle(GtalkieTheme.ink)
            ProgressView()
                .tint(GtalkieTheme.clay)
                .padding(.top, 6)
            Spacer()
        }
    }

    // MARK: - Step 3: Transparent Review, Tweak & Approve

    private var reviewDraftView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
                    GtalkieAcousticMark(size: 18)
                    Text("初始记忆草案")
                        .font(GtalkieTheme.displayFont(size: 26, style: store.settings.fontStyle))
                        .foregroundStyle(GtalkieTheme.ink)

                    if let rationale = draft?.rationale, !rationale.isEmpty {
                        Text(rationale)
                            .font(GtalkieTheme.voiceFont(size: 16, style: store.settings.fontStyle))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .lineSpacing(6)
                    }
                }

                // Editable Identity
                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("背景")
                            .font(GtalkieTheme.uiFont(size: 12.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        TextEditor(text: Binding(
                            get: { draft?.identity ?? "" },
                            set: { draft?.identity = $0 }
                        ))
                        .font(GtalkieTheme.voiceFont(size: 16, style: store.settings.fontStyle))
                        .foregroundStyle(GtalkieTheme.ink)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 84)
                    }
                }

                // Editable Preferences
                GtalkieArtifactCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("偏好")
                            .font(GtalkieTheme.uiFont(size: 12.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        TextEditor(text: Binding(
                            get: { draft?.preferences ?? "" },
                            set: { draft?.preferences = $0 }
                        ))
                        .font(GtalkieTheme.voiceFont(size: 16, style: store.settings.fontStyle))
                        .foregroundStyle(GtalkieTheme.ink)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 84)
                    }
                }

                // Active Focus preview with 1-tap remove
                if let focuses = draft?.activeFocus, !focuses.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("近期聚焦")
                            .font(GtalkieTheme.uiFont(size: 12.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        ForEach(Array(focuses.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.topic)
                                        .font(GtalkieTheme.rowTitleFont(size: 15.5))
                                        .foregroundStyle(GtalkieTheme.ink)
                                    Text(item.context)
                                        .font(GtalkieTheme.voiceFont(size: 14.5, style: store.settings.fontStyle))
                                        .foregroundStyle(GtalkieTheme.secondary)
                                }
                                Spacer()
                                Button {
                                    draft?.activeFocus.remove(at: idx)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                }
                            }
                            .padding(.vertical, 8)
                            if idx < focuses.count - 1 {
                                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                            }
                        }
                    }
                }

                // Evolving Views preview with 1-tap remove
                if let views = draft?.evolvingViews, !views.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("观点")
                            .font(GtalkieTheme.uiFont(size: 12.5))
                            .foregroundStyle(GtalkieTheme.tertiary)
                        ForEach(Array(views.enumerated()), id: \.offset) { idx, v in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(v.domain)
                                        .font(GtalkieTheme.rowTitleFont(size: 15))
                                        .foregroundStyle(GtalkieTheme.ink)
                                    Text(v.stance)
                                        .font(GtalkieTheme.voiceFont(size: 14.5, style: store.settings.fontStyle))
                                        .foregroundStyle(GtalkieTheme.secondary)
                                }
                                Spacer()
                                Button {
                                    draft?.evolvingViews.remove(at: idx)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12))
                                        .foregroundStyle(GtalkieTheme.tertiary)
                                }
                            }
                            .padding(.vertical, 8)
                            if idx < views.count - 1 {
                                Rectangle().fill(GtalkieTheme.hairline).frame(height: 0.5)
                            }
                        }
                    }
                }

                // Actions: Regenerate + ONE near-black Approve CTA
                VStack(spacing: 10) {
                    Button {
                        Task { await approveAndCommit() }
                    } label: {
                        HStack(spacing: 8) {
                            if isCommitting {
                                ProgressView().tint(GtalkieTheme.ctaInk).scaleEffect(0.85)
                            }
                            Text(isCommitting ? "正在保存…" : "同意并启用")
                                .font(GtalkieTheme.uiFont(size: 15.5, weight: .semibold))
                        }
                        .foregroundStyle(GtalkieTheme.ctaInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(GtalkieTheme.cta, in: Capsule())
                    }
                    .disabled(isCommitting)

                    Button {
                        Task { await runSynthesis() }
                    } label: {
                        Text("重新生成")
                            .font(GtalkieTheme.uiFont(size: 14, weight: .medium))
                            .foregroundStyle(GtalkieTheme.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(GtalkieTheme.surfaceSunk, in: Capsule())
                    }
                    .disabled(isCommitting)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    // MARK: - Actions

    private func runSynthesis() async {
        let mats = collectedMaterials
        guard !mats.isEmpty else { return }
        errorMessage = nil
        isGenerating = true
        defer { isGenerating = false }

        do {
            let result = try await store.memory.generateInitialMemoryDraft(
                materials: mats,
                settings: store.settings,
                quotaTracker: store.quotaTracker
            )
            draft = result
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func approveAndCommit() async {
        guard let currentDraft = draft else { return }
        isCommitting = true
        defer { isCommitting = false }

        await store.memory.commitInitialMemoryDraft(
            currentDraft,
            uploadedMaterials: collectedMaterials,
            alsoSaveToNotebooks: alsoSaveToNotebooks,
            settings: store.settings,
            quotaTracker: store.quotaTracker
        )
        store.updateSettings { $0.hasCompletedMemoryOnboarding = true }
        dismiss()
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        errorMessage = nil
        switch result {
        case .success(let urls):
            var errors: [String] = []
            for url in urls {
                do {
                    let ingested = try DocumentIngestionService.ingestFile(at: url)
                    uploadedFiles.append(ingested)
                } catch {
                    errors.append(error.localizedDescription)
                }
            }
            if !errors.isEmpty {
                errorMessage = errors.joined(separator: "\n")
            }
        case .failure(let err):
            errorMessage = "读取文件失败：\(err.localizedDescription)"
        }
    }
}
