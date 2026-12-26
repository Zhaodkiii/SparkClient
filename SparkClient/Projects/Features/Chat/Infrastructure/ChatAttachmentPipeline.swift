import Foundation

/// 附件下载管线：从持久化任务表消费 pending 行，经 ``FileTransferService`` 落盘到文件缓存。
/// **不**把 `file://` 写回消息里的 `ChatAttachment.url`（该字段保留远端 https）。
actor ChatAttachmentPipeline {
    private let repository: any ChatReplicaStore
    private let fileTransferService: FileTransferService
    private let logger: Logger

    init(
        repository: any ChatReplicaStore,
        fileTransferService: FileTransferService,
        logger: Logger = ConsoleLogger()
    ) {
        self.repository = repository
        self.fileTransferService = fileTransferService
        self.logger = logger
    }

    private var worker: Task<Void, Never>?
    private var requested = false
    private var epoch: UInt64 = 0

    func schedule() {
        requested = true
        guard worker == nil else { return }
        let token = epoch
        worker = Task(priority: .utility) {
            defer { if token == epoch { worker = nil } }
            guard let account = await repository.currentChatAccountID() else { return }
            var previous: Set<UUID> = []
            while token == epoch, !Task.isCancelled, requested {
                requested = false
                let jobs = await repository.loadPendingAttachmentDownloadJobs(limit: 16)
                let ids = Set(jobs.map(\.id))
                guard !ids.isEmpty, ids != previous else { return }
                previous = ids
                for job in jobs {
                    guard !Task.isCancelled, await repository.currentChatAccountID() == account else { return }
                    if !(await process(job, owner: account)) { return }
                }
                if jobs.count == 16, token == epoch { requested = true }
            }
        }
    }

    func stop() {
        epoch &+= 1
        worker?.cancel()
        worker = nil
        requested = false
    }

    /// Pause the queue on loss of connectivity. Foreground or a restored path
    /// reopens it, leaving every unsent job durable while offline.
    private func process(_ job: ChatAttachmentDownloadJobRecord, owner: Int64) async -> Bool {
        await repository.updateAttachmentDownloadJob(id: job.id, state: .processing, localFileURLString: nil)
        do {
            guard let file = job.attachmentSnapshot.managedFileRecordForDownload() else {
                throw URLError(.unsupportedURL)
            }
            try Task.checkCancellation()
            guard await repository.currentChatAccountID() == owner else { return false }
            let local: URL
            if let cached = await fileTransferService.cachedURL(file: file) {
                local = cached
            } else {
                try Task.checkCancellation()
                local = try await fileTransferService.download(file: file)
            }
            guard await repository.currentChatAccountID() == owner else { return false }
            await repository.updateAttachmentDownloadJob(
                id: job.id, state: .completed, localFileURLString: local.absoluteString
            )
        } catch {
            guard await repository.currentChatAccountID() == owner else { return false }
            logger.warning("聊天附件下载中断", module: .general)
            let code = (error as? URLError)?.code
            let interrupted = Task.isCancelled || code == .notConnectedToInternet || code == .networkConnectionLost
            await repository.updateAttachmentDownloadJob(
                id: job.id, state: interrupted ? .pending : .failed, localFileURLString: nil
            )
            return !interrupted
        }
        return true
    }
}
