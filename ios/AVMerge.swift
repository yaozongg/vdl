import Foundation
import AVFoundation

/// 把视频轨和音频轨无损合并（不重新编码，几秒完成）
func mergeAV(_ files: [URL], to out: URL) async throws {
    let comp = AVMutableComposition()
    let assets = files.map { AVURLAsset(url: $0) }
    guard let va = assets.first(where: { !$0.tracks(withMediaType: .video).isEmpty }),
          let vt = va.tracks(withMediaType: .video).first else {
        throw Msg("手机不支持这个视频格式，请用 Mac 下载")
    }
    let dur = va.duration
    let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
    try cv.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
    cv.preferredTransform = vt.preferredTransform
    if let aa = assets.first(where: { !$0.tracks(withMediaType: .audio).isEmpty }),
       let at = aa.tracks(withMediaType: .audio).first {
        let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try ca.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(dur, aa.duration)), of: at, at: .zero)
    }
    guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
        throw Msg("无法合并音视频")
    }
    ex.outputURL = out
    ex.outputFileType = .mp4
    await withCheckedContinuation { c in ex.exportAsynchronously { c.resume() } }
    guard ex.status == .completed else {
        throw Msg("合并音视频失败：" + (ex.error?.localizedDescription ?? "未知错误") + "（可改用 Mac 下载）")
    }
}
