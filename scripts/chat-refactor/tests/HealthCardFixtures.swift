import Foundation
@testable import SparkClient

/// Synthetic payloads for the offline chat storage and rendering tests.
@MainActor
enum HealthCardFixtures {
    private static let day = "2026-01-01"
    private static let midnight: Int64 = 1_767_225_600
    private static let breakfast = Date(timeIntervalSince1970: Double(midnight + 8 * 3600))

    static func make() -> [ChatMessageBlock] {
        let steps = ChatHealthStepModel(dateRangeText: day, days: [
            .init(date: day, title: "1 月 1 日", totalSteps: 6_400, totalDistanceMeters: 5_000, hourly: [
                .init(hourText: "07:00", steps: 6_000, distanceMeters: 4_700),
                .init(hourText: "08:00", steps: 400, distanceMeters: 300)
            ])
        ])
        let energy = ChatHealthEnergyModel(dateRangeText: day, days: [
            .init(date: day, title: "1 月 1 日", basalEnergyKcal: 120, activeEnergyKcal: 320, hourly: [
                .init(hourText: "07:00", basalEnergyKcal: 60, activeEnergyKcal: 300),
                .init(hourText: "08:00", basalEnergyKcal: 60, activeEnergyKcal: 20)
            ])
        ])
        let intake = ChatHealthNutritionReadModel(dateRangeText: day, segments: [
            .init(label: "早餐", proteinGrams: 16, carbohydratesGrams: 48, fatGrams: 12, energyKilocalories: 364),
            .init(label: "午餐", proteinGrams: 28, carbohydratesGrams: 60, fatGrams: 16, energyKilocalories: 496)
        ])
        let meals = ChatNutritionCardsPayload(cards: [
            .init(date: breakfast, proteinGrams: 16, carbohydratesGrams: 48, fatGrams: 12,
                  energyKilocalories: 364, mealName: "早餐", sourceText: "牛奶燕麦", isWritten: true, writtenAt: breakfast),
            .init(date: breakfast.addingTimeInterval(14_400), proteinGrams: 28, carbohydratesGrams: 60,
                  fatGrams: 16, energyKilocalories: 496, mealName: "午餐", sourceText: "鸡肉蔬菜饭")
        ])
        let weather = WeatherResult(
            providerName: "模拟天气", locationName: "示例城市", latitude: 30, longitude: 120, legalPageURL: URL(string: "https://example.invalid/legal"),
            timeRange: "today", observedAt: breakfast, temperatureC: 12, feelsLikeC: 11, condition: "多云",
            humidityPercent: 65, windSpeedMS: 2, windDirectionDeg: 90, precipitationProbabilityPercent: 20,
            revision: .init(updatedAt: breakfast)
        )
        return [
            .init(kind: .healthCards, healthCards: [
                .init(title: "早餐", energyKilocalories: 364, proteinGrams: 16,
                      carbohydratesGrams: 48, fatGrams: 12, dateText: day)
            ]),
            .init(kind: .structuredHealthCards, structuredHealthCards: documents()),
            .init(kind: .sleepVisualization, sleepVisualization: sleep()),
            .init(kind: .stepVisualization, stepVisualization: steps),
            .init(kind: .energyVisualization, energyVisualization: energy),
            .init(kind: .nutritionReadVisualization, nutritionReadVisualization: intake),
            .init(kind: .weatherVisualization, weatherVisualization: weather),
            .init(kind: .nutritionCards, nutritionCards: meals),
            .init(kind: .workoutVisualization, workoutVisualization: workout()),
            .init(kind: .healthResourceReference, healthResourceReference: .init(
                resourceType: HealthResourceType.examinationReport.rawValue, resourceId: 101, memberId: 7, refIndex: 1
            )),
            .init(kind: .medicalRiskNotice, medicalRiskNotice: .init(
                riskLevel: .medium, title: "风险提示示例", message: "报告有一项待核对的数据。",
                recommendedAction: "核对报告原文", relatedReason: "识别结果不完整"
            )),
            .init(kind: .medicalDisclaimerCard, medicalDisclaimerCard: .makeStandard())
        ]
    }

    private static func sleep() -> ChatHealthSleepModel {
        let start = midnight - 3_600
        let end = midnight + 7 * 3_600
        let night = ChatHealthSleepModel.Day(
            date: day,
            summary: .init(totalSleepMinutes: 480, start: start, end: end, startText: "23:00", endText: "07:00"),
            timeline: [
                .init(stage: .deep, start: start, end: start + 7_200, startPercent: 0, widthPercent: 25,
                      startText: "23:00", endText: "01:00", vitals: nil),
                .init(stage: .core, start: start + 7_200, end: end - 7_200, startPercent: 25, widthPercent: 50,
                      startText: "01:00", endText: "05:00", vitals: nil),
                .init(stage: .rem, start: end - 7_200, end: end, startPercent: 75, widthPercent: 25,
                      startText: "05:00", endText: "07:00", vitals: nil)
            ],
            stages: .init(deep: 120, core: 240, rem: 120, awake: 0, unspecified: 0)
        )
        return .init(generatedAt: end, days: [night])
    }

    private static func workout() -> ChatHealthWorkoutModel {
        let start = midnight + 7 * 3_600
        let run = ChatHealthWorkoutModel.WorkoutSession(
            id: "fixture-run", activityTypeKey: "running", activityTypeName: "跑步",
            start: start, end: start + 1_800, startText: "07:00", endText: "07:30",
            elapsedSeconds: 1_800, trainingSeconds: 1_800, pausedSeconds: 0,
            distanceMeters: 4_700, activeEnergyKcal: 300, totalEnergyKcal: 330,
            averageHeartRateBpm: 130, heartRateSamples: [
                .init(timestamp: start, bpm: 110), .init(timestamp: start + 900, bpm: 145),
                .init(timestamp: start + 1_800, bpm: 135)
            ], events: [], route: []
        )
        return .init(generatedAt: start + 1_800, workouts: [run], notes: ["晨跑"])
    }

    private static func documents() -> StructuredHealthCardsBlob {
        let plan = MedicationPlanRecognitionDraft(medicineName: "示例药品", dosageForm: "片剂")
        let box = MedicineBoxRecognitionDraft(
            medicineName: "示例药品", medicineType: nil, brandName: nil, dosageForm: "片剂",
            strength: nil, doseUnit: nil, totalQuantity: "12", expireDate: nil, notes: nil, extra: nil, sortOrder: nil
        )
        let prescription = PrescriptionRecognitionDraft(institutionName: "示例医院", prescribedAt: day, medicationPlans: [plan])
        let report = MedicalReportRecognitionDraft(
            category: "检验", title: "检验报告", hospital: "示例医院", doctor: nil, content: "合成数据", date: day, details: []
        )
        let record = CaseRecognitionDraft(title: "复诊记录", summary: "合成数据", diagnosis: nil,
                                          hospitalName: "示例医院", ageAtVisit: nil, occurredAt: day)
        return StructuredHealthCardsBlob(
            medicationPlans: [.init(draftJson: json(plan), isSaved: false, memberId: 7, ossFileId: nil,
                                    displayName: "示例药品", specification: "片剂", dosageLine: nil)],
            medicineBoxes: [.init(draftJson: json(box), isSaved: true, memberId: 7, ossFileId: nil,
                                  displayName: "示例药品", specification: "片剂")],
            prescriptions: [.init(draftJson: json(prescription), isSaved: false, memberId: 7, ossFileId: nil,
                                  title: "处方", subtitle: "示例医院")],
            examReports: [.init(draftJson: json(report), isSaved: true, memberId: 7, ossFileId: nil,
                                title: report.title, hospital: report.hospital, dateText: day)],
            medicalCases: [.init(draftJson: json(record), isSaved: false, memberId: 7, ossFileId: nil,
                                 title: record.title, diagnosisLine: record.summary)]
        )
    }

    private static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder.default
        encoder.outputFormatting = .sortedKeys
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            preconditionFailure("Fixture failed to encode \(T.self) with error \(error)")
        }
    }
}
