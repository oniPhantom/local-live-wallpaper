import Cocoa
import LiveWallpaperCore

struct PlaylistQueueItem: Equatable {
    let position: Int
    let videoID: String
    let title: String
    var isShort: Bool
    let isCurrent: Bool

    init?(_ row: [String: Any]) {
        guard let rawID = row["videoID"] as? String,
              let videoID = WallpaperSource.sanitizeID(rawID) else {
            return nil
        }
        position = (row["position"] as? NSNumber)?.intValue ?? 0
        self.videoID = videoID
        title = ((row["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        isShort = (row["isShort"] as? NSNumber)?.boolValue ?? false
        isCurrent = (row["isCurrent"] as? NSNumber)?.boolValue ?? false
    }
}

// 壁紙プレイヤー(YouTubeView / LocalVideoView)の共通インターフェイス。
// AppDelegate はソース種別を意識せず、このプロトコル越しに再生制御・状態読み取りを行う
protocol WallpaperPlayerView: NSView {
    // event: "playing" | "error" | "stalled" | "no-player-api"(code はエラーコード)
    var onPlayerEvent: ((String, Int) -> Void)? { get set }

    func setVolume(_ volume: Int)
    func pause()
    func resume()
    func togglePlayback()
    // プレイリスト非対応のソース(単一ローカルファイル)では no-op
    func previousVideo()
    func nextVideo()
    func playVideo(at position: Int)
    func seek(to percent: Double)
    // YouTube 固有機能。非対応のソースでは no-op
    func setSubtitles(enabled: Bool)
    func setQuality(_ quality: String)
    func setExcludeShorts(enabled: Bool)
    // fit-mode 変更時に呼ばれる。次の applyFit で新モードを適用させる
    func invalidateFit()
    func applyFit(status: [String: Any])
    // progress / playing / currentTime / duration を返す(取得不能時は nil)
    func readStatus(_ completion: @escaping ([String: Any]?) -> Void)
    // YouTube の再生キュー。単一ローカル動画では空配列を返す
    func readQueue(_ completion: @escaping ([PlaylistQueueItem]) -> Void)
}

// YouTubeView は既に全メソッドを持つため宣言のみで適合する
extension YouTubeView: WallpaperPlayerView {}
