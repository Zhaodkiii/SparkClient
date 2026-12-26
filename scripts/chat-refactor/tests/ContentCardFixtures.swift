import Foundation
@testable import SparkClient

@MainActor
enum ContentCardFixtures {
    static func make() -> [ChatMessageBlock] {
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        let notes = "集合地点为示例公园南门，沿湖边步道行至观景台。"
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("步行记录.txt")
        do {
            try notes.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            preconditionFailure("Failed to create local attachment: \(error)")
        }
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let payloads: [ChatMessageBlockPayload] = [
            .text(markdown),
            .error("发送失败。请检查网络连接，然后重试。"),
            .translatedText("Meet at the south gate and follow the lakeside path to the lookout."),
            .knowledgeCards([
                .init(title: "步行路线", content: notes),
                .init(title: "随身清单", content: "- 水杯\n- 遮阳帽\n- 雨伞", showsSaveAndCopy: false)
            ]),
            .mapRoute(.init(
                locations: [
                    .init(name: "示例公园南门", latitude: 0.001, longitude: 0.001),
                    .init(name: "观景台", latitude: 0.007, longitude: 0.005)
                ],
                routes: [.init(summary: "湖边步道", distance: "800 米", duration: "12 分钟", mode: "walking")]
            )),
            .events([
                .init(type: "event", title: "步行集合", dateText: "周六 09:00", location: "南门", notes: notes),
                .init(type: "reminder", title: "整理步行记录", dateText: "周六 18:00")
            ]),
            .captureCard(.init(cardType: .reportPhoto, status: .pending, createdAt: date, updatedAt: date)),
            .html("<article><h2>周末步行</h2><p>\(notes)</p><ul><li>南门</li><li>观景台</li></ul></article>"),
            .imageGallery([.init(type: .image, text: pixel), .init(type: .image, text: pixel)]),
            .fileAttachments([.init(type: .file, url: file, text: notes)])
        ]
        return payloads.enumerated().map { index, payload in
            .fromPayload(payload, id: UUID(), orderKey: Double(index), createdAt: date, updatedAt: date)
        }
    }

    private static let markdown = (1...16).map { week in
        """
        ## 第 \(week) 周步行记录

        **本周回顾**　从公园南门出发，经过湖边步道和林荫路，到观景台集合。🌿
        沿途有几处岔路，队伍在木桥旁停留，等大家到齐再出发。

        | 日期 | 里程 | 时长 |
        | --- | ---: | ---: |
        | 周三 | 1.2 km | 20 min |
        | 周六 | 0.8 km | 12 min |

        1. 出发前确认集合时间。
        2. 在地图上标记 **返程入口**。
        3. 返回后补充 `week-\(week)` 的记录。

        > 备注：如果下雨，改在室内集合。

        ```json
        {"week": \(week), "walks": 2}
        ```
        """
    }.joined(separator: "\n\n")
}
