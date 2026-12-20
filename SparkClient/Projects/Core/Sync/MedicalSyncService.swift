import Foundation

enum MedicalSyncServiceError: Error, LocalizedError, Sendable {
    case notAuthenticated

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "当前未登录，无法执行云端同步。请先登录后再试。"
        }
    }
}

/// 医疗同步偏好与轻量远端预热（成员列表 ETag），不再拉取本地聚合快照。
/// 负责医疗模块同步配置管理、启动预热、手动立即同步、开关同步与优先级设置
@MainActor
final class MedicalSyncService {
    /// 同步偏好本地仓储：持久化读写同步开关、上次同步时间、初始化标记、同步优先级
    private let preferenceRepository: any MedicalSyncPreferenceRepository
    /// 医疗查询API：发起成员列表远端接口请求，用于预热缓存&ETag
    private let medicalQueryAPI: SparkMedicalQueryAPI

    init(
        preferenceRepository: any MedicalSyncPreferenceRepository,
        medicalQueryAPI: SparkMedicalQueryAPI
    ) {
        self.preferenceRepository = preferenceRepository
        self.medicalQueryAPI = medicalQueryAPI
    }

    func currentPreference() async -> MedicalSyncPreference {
        await preferenceRepository.loadPreference()
    }

    /// 首页已成功加载成员列表，直接更新同步标记，无需再次预热同一接口。
    func recordInitialMemberSync() async {
        var preference = await preferenceRepository.loadPreference()
        guard preference.isSyncEnabled else { return }
        preference.hasCompletedInitialUpload = true
        preference.lastSyncAt = Date()
        await preferenceRepository.savePreference(preference)
    }

    /// 开关同步总配置：开启时立即预热成员列表接口
    /// - Parameter enabled: true开启同步 / false关闭同步
    func setSyncEnabled(_ enabled: Bool) async throws {
        var preference = await preferenceRepository.loadPreference()
        // 配置无变更直接返回
        if preference.isSyncEnabled == enabled { return }

        preference.isSyncEnabled = enabled
        // 打开同步：触发一次远端成员预热
        if enabled {
            do {
                _ = try await medicalQueryAPI.listMembers()
                preference.hasCompletedInitialUpload = true
                preference.lastSyncAt = Date()
            } catch let authError as AuthTokenProviderError {
                // 无登录凭证抛出未登录业务异常
                if case .missingTokens = authError { throw MedicalSyncServiceError.notAuthenticated }
                if case .refreshFailed = authError { throw MedicalSyncServiceError.notAuthenticated }
                throw authError
            }
        }
        // 持久化最新配置
        await preferenceRepository.savePreference(preference)
    }

    /// 手动触发立即同步：拉取远端成员刷新ETag、更新同步时间
    func syncNow() async throws {
        var preference = await preferenceRepository.loadPreference()
        // 同步开关关闭，无法手动同步
        guard preference.isSyncEnabled else { return }

        do {
            _ = try await medicalQueryAPI.listMembers()
        } catch let authError as AuthTokenProviderError {
            // 未登录抛出业务异常
            if case .missingTokens = authError { throw MedicalSyncServiceError.notAuthenticated }
            if case .refreshFailed = authError { throw MedicalSyncServiceError.notAuthenticated }
            throw authError
        }
        // 更新同步时间落地存储
        preference.lastSyncAt = Date()
        await preferenceRepository.savePreference(preference)
    }

    /// 修改云端同步优先级配置，无变更则忽略保存
    /// - Parameter priority: 同步优先级枚举
    func setSyncPriority(_ priority: CloudSyncPriority) async {
        var preference = await preferenceRepository.loadPreference()
        guard preference.syncPriority != priority else { return }
        preference.syncPriority = priority
        await preferenceRepository.savePreference(preference)
    }
}
