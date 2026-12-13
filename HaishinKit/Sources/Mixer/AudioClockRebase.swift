import Foundation

/// 純決策：混音時鐘換手或來源時間跳躍時，是否要把播放頭移到新的位置。
///
/// 播放頭一旦前進，就不能被較早的來源位置拉回去；否則同一段已輸出的音訊會
/// 被 `advanceMix` 再混一次，造成重複、疊音或撕裂。只有初始化（目前位置仍為
/// 預設 0）或新位置明確在前方時才允許移動。
enum AudioClockRebase {
    /// - Parameters:
    ///   - current: 目前已輸出的播放頭位置。
    ///   - incoming: 新時鐘軌目前這幀的起始位置。
    /// - Returns: `true` 表示應把播放頭移到 `incoming`。
    static func shouldMove(current: Int64, incoming: Int64) -> Bool {
        if current == 0 {
            return incoming != 0
        }
        return incoming > current
    }

    /// 回傳套用規則後應使用的播放頭位置。
    static func resolvedSampleTime(current: Int64, incoming: Int64) -> Int64 {
        shouldMove(current: current, incoming: incoming) ? incoming : current
    }
}
