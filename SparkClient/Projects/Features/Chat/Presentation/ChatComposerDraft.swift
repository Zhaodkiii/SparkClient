import Foundation
import UniformTypeIdentifiers

enum ChatComposerAttachmentSource: String, Codable, Sendable {
    case photoLibrary
    case camera
    case document
}

enum ChatComposerAttachmentKind: String, Codable, Equatable, Sendable {
    case image
    case pdf
    case file
}

struct ChatComposerAttachmentPreview: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: ChatComposerAttachmentSource
    let kind: ChatComposerAttachmentKind
    let data: Data
    let displayName: String
    let mimeType: String?
    let utTypeIdentifier: String?

    init(
        id: UUID = UUID(),
        source: ChatComposerAttachmentSource,
        kind: ChatComposerAttachmentKind = .image,
        data: Data,
        displayName: String,
        mimeType: String? = nil,
        utTypeIdentifier: String? = nil
    ) {
        self.id = id
        self.source = source
        self.kind = kind
        self.data = data
        self.displayName = displayName
        self.mimeType = mimeType
        self.utTypeIdentifier = utTypeIdentifier
    }

    var isImage: Bool {
        kind == .image
    }

    var isPDF: Bool {
        kind == .pdf
    }

    var resolvedUTType: UTType? {
        if let utTypeIdentifier,
           let type = UTType(utTypeIdentifier) {
            return type
        }
        if let mimeType,
           let type = UTType(mimeType: mimeType) {
            return type
        }
        let ext = (displayName as NSString).pathExtension
        if ext.isEmpty == false {
            return UTType(filenameExtension: ext)
        }
        return nil
    }

    var previewInput: FilePreviewInput {
        let ext = (displayName as NSString).pathExtension
        let suffix = ext.isEmpty ? (isImage ? "jpg" : "bin") : ext
        let fileName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "chat-attachment.\(suffix)"
            : displayName
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-composer-\(id.uuidString).\(suffix)")
        do {
            try data.write(to: tmp, options: [.atomic])
            return FilePreviewInput(
                id: id,
                fileURL: tmp,
                displayName: fileName,
                mimeType: mimeType,
                utTypeIdentifier: utTypeIdentifier
            )
        } catch {
            return FilePreviewInput(
                id: id,
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("chat-attachment-missing-\(id.uuidString)"),
                displayName: fileName,
                mimeType: mimeType,
                utTypeIdentifier: utTypeIdentifier
            )
        }
    }
}

enum ChatComposerAttachmentPhase: String, Equatable, Sendable {
    case pending
    case uploading
    case ocring
    case success
    case failed
}

struct ChatComposerPreparedAttachmentState: Equatable, Sendable {
    var phase: ChatComposerAttachmentPhase
    var progress: Double
    var prepared: ChatPreparedAttachment?
    var errorMessage: String?

    static let pending = ChatComposerPreparedAttachmentState(
        phase: .pending,
        progress: 0,
        prepared: nil,
        errorMessage: nil
    )
}

enum ChatConsultationMode: Equatable, Sendable {
    case symptoms, medicine, report

    var title: String {
        switch self {
        case .symptoms: return "AI 诊室"
        case .medicine: return "查药品"
        case .report: return "看报告"
        }
    }

    var symbol: String {
        switch self {
        case .symptoms: return "stethoscope"
        case .medicine: return "pills"
        case .report: return "doc.text.magnifyingglass"
        }
    }

    var hint: String {
        switch self {
        case .symptoms: return "描述哪里不舒服、持续多久"
        case .medicine: return "输入药名或提供药盒上的信息"
        case .report: return "可添加报告图片或 PDF，说明想了解的指标"
        }
    }

    func question(_ text: String) -> String {
        let request: String
        switch self {
        case .symptoms: request = "请帮我梳理症状，必要时逐项追问"
        case .medicine: request = "请核对药品信息，名称不明确时先向我确认"
        case .report: request = "请解读报告，标明对应的原始指标和单位"
        }
        return text.isEmpty ? request : request + "。\n" + text
    }
}

struct ChatComposerDraft: Equatable, Sendable {
    var consultationMode: ChatConsultationMode?
    var text: String = ""
    var attachments: [ChatComposerAttachmentPreview] = []
    var runtimeFlags: ChatComposerRuntimeFlags = ChatComposerRuntimeFlags()
    var isShowingAttachmentMenu = false
    var isShowingPhotoPicker = false
    var isShowingCamera = false
    var previewSelection: UUID?
    var pendingHealthResourceRefs: [HealthResourceRef] = []

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasVisualContent: Bool {
        trimmedText.isEmpty == false
            || attachments.isEmpty == false
            || pendingHealthResourceRefs.isEmpty == false
    }
}
