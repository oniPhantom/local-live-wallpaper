import Cocoa
import LiveWallpaperCore
import WebKit

// 壁紙・ログインウィンドウ共通の Safari 相当 UA(WebView 判定によるログイン拒否を避ける)
let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

// userContentController は handler を強参照するため、view 自身を直接渡すと循環参照になる
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

final class YouTubeView: WKWebView, WKScriptMessageHandler {
    // event: "playing" | "error" | "stalled" | "no-player-api", code: YT エラーコード(error 時のみ)
    var onPlayerEvent: ((String, Int) -> Void)?
    private lazy var shortsProbeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    init(frame: NSRect, videoID: String?, playlistID: String?, videoIDs: [String], volume: Int, startSeconds: Int?) {
        let config = WKWebViewConfiguration()
        config.allowsAirPlayForMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // 本物の watch ページを開き、CSS/JS を注入して動画だけを全画面表示する。
        // embed はログイン済みでもエラー 152 で拒否されるため watch 方式を採る
        let singleLoop = playlistID == nil && videoIDs.count <= 1
        config.userContentController.addUserScript(WKUserScript(
            source: Self.controlScript(volume: volume, singleLoop: singleLoop),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        super.init(frame: frame, configuration: config)
        configuration.userContentController.add(WeakScriptMessageHandler(delegate: self), name: "wallpaper")
        wantsLayer = true
        customUserAgent = safariUserAgent
        setValue(false, forKey: "drawsBackground")
        if let url = WatchURL.build(videoID: videoID, playlistID: playlistID, videoIDs: videoIDs, startSeconds: startSeconds) {
            load(URLRequest(url: url))
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let event = body["event"] as? String else {
            return
        }
        let code = (body["code"] as? NSNumber)?.intValue ?? 0
        onPlayerEvent?(event, code)
    }

    func setVolume(_ volume: Int) {
        evaluateJavaScript("setWallpaperVolume(\(min(100, max(0, volume))))")
    }

    func togglePlayback() {
        evaluateJavaScript("toggleWallpaperPlayback()")
    }

    func previousVideo() {
        evaluateJavaScript("previousWallpaperVideo()")
    }

    func nextVideo() {
        evaluateJavaScript("nextWallpaperVideo()")
    }

    func playVideo(at position: Int) {
        evaluateJavaScript("playWallpaperVideoAt(\(max(0, position)))")
    }

    func seek(to percent: Double) {
        let bounded = min(1.0, max(0.0, percent))
        evaluateJavaScript("seekWallpaperVideo(\(bounded))")
    }

    func setSubtitles(enabled: Bool) {
        evaluateJavaScript("setWallpaperSubtitles(\(enabled))")
    }

    func setQuality(_ quality: String) {
        let value = quality == "auto" || WallpaperSource.allowedQualities.contains(quality) ? quality : "hd1080"
        evaluateJavaScript("setWallpaperQuality('\(value)')")
    }

    func setExcludeShorts(enabled: Bool) {
        evaluateJavaScript("setWallpaperExcludeShorts(\(enabled))")
    }

    func pause() {
        evaluateJavaScript("pauseWallpaperVideo()")
    }

    func resume() {
        evaluateJavaScript("resumeWallpaperVideo()")
    }

    func readStatus(_ completion: @escaping ([String: Any]?) -> Void) {
        evaluateJavaScript("wallpaperVideoStatus()") { result, _ in
            completion(result as? [String: Any])
        }
    }

    func readQueue(_ completion: @escaping ([PlaylistQueueItem]) -> Void) {
        evaluateJavaScript("wallpaperPlaylistQueue()") { result, _ in
            let rows = result as? [[String: Any]] ?? []
            var items = rows.compactMap(PlaylistQueueItem.init)
            guard WallpaperSource.excludesShorts() else {
                completion(items)
                return
            }
            let cache = WallpaperSource.playlistCache()
            let knownVideoIDs = Set(cache?.videoIDs ?? [])
            let cachedShortIDs = cache?.shortVideoIDs ?? []
            for index in items.indices where cachedShortIDs.contains(items[index].videoID) {
                items[index].isShort = true
            }
            self.resolveShorts(in: items, knownVideoIDs: knownVideoIDs, completion: completion)
        }
    }

    private func resolveShorts(
        in items: [PlaylistQueueItem],
        knownVideoIDs: Set<String>,
        completion: @escaping ([PlaylistQueueItem]) -> Void
    ) {
        let unresolvedIDs = Set(items.filter {
            !$0.isShort && !knownVideoIDs.contains($0.videoID)
        }.map(\.videoID))
        guard !unresolvedIDs.isEmpty else {
            completion(items)
            return
        }
        let session = shortsProbeSession
        Task {
            let probe: @Sendable (String) async -> (String, Bool) = { videoID in
                guard let url = URL(string: "https://www.youtube.com/shorts/\(videoID)") else {
                    return (videoID, false)
                }
                var request = URLRequest(url: url)
                request.httpMethod = "HEAD"
                let response = try? await session.data(for: request).1
                return (videoID, WallpaperSource.isShortsResponseURL(response?.url))
            }
            let detectedIDs = await withTaskGroup(of: (String, Bool).self) { group in
                var pending = unresolvedIDs.makeIterator()
                for _ in 0..<min(8, unresolvedIDs.count) {
                    if let videoID = pending.next() {
                        group.addTask { await probe(videoID) }
                    }
                }
                var detected = Set<String>()
                while let (videoID, isShort) = await group.next() {
                    if isShort { detected.insert(videoID) }
                    if let nextVideoID = pending.next() {
                        group.addTask { await probe(nextVideoID) }
                    }
                }
                return detected
            }
            var resolved = items
            for index in resolved.indices where detectedIDs.contains(resolved[index].videoID) {
                resolved[index].isShort = true
            }
            await MainActor.run { completion(resolved) }
        }
    }

    private var lastFitRect: [Double] = []
    private var lastFitMode = ""

    func invalidateFit() {
        lastFitRect = []
        lastFitMode = ""
    }

    // video の実描画 rect(ビューポート座標・top-left 原点)を画面に合わせるよう、
    // WKWebView のレイヤーを拡大・平行移動する。CSS と違い動画レイヤーごと変形される
    func applyFit(status: [String: Any]) {
        guard let rectNumbers = status["rect"] as? [NSNumber], rectNumbers.count == 4 else {
            return
        }
        let rect = rectNumbers.map(\.doubleValue)
        guard rect[2] > 1, rect[3] > 1 else {
            return
        }
        let mode = WallpaperSource.fitMode()
        if rect == lastFitRect && mode == lastFitMode {
            return
        }
        lastFitRect = rect
        lastFitMode = mode
        guard let layer else {
            return
        }
        let width = Double(bounds.width)
        let height = Double(bounds.height)
        // contain: 動画全体が収まる倍率(FullHD は縦幅いっぱい)/ cover: 画面を埋める倍率
        let scale = mode == "cover"
            ? max(width / rect[2], height / rect[3])
            : min(width / rect[2], height / rect[3])
        // レイヤー座標は左下原点なので top-left 基準の rect を変換する
        let rectBottom = height - rect[1] - rect[3]
        let tx = (width - rect[2] * scale) / 2 - rect[0] * scale
        let ty = (height - rect[3] * scale) / 2 - rectBottom * scale
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = CGPoint(x: 0, y: 0)
        var transform = CATransform3DMakeTranslation(CGFloat(tx), CGFloat(ty), 0)
        transform = CATransform3DScale(transform, CGFloat(scale), CGFloat(scale), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = transform
        CATransaction.commit()
    }

    // watch ページに注入する操作 JS。ページ UI を隠して <video> を全画面固定にし、
    // movie_player (watch ページの player API) と <video> 要素で操作する
    private static func controlScript(volume: Int, singleLoop: Bool) -> String {
        let quality = WallpaperSource.maxQuality().map { "'\($0)'" } ?? "null"
        return """
        (function() {
          if (window.__wallpaperInstalled) return;
          window.__wallpaperInstalled = true;
          var everPlayed = false;
          var pendingVolume = \(min(100, max(0, volume)));
          var singleLoop = \(singleLoop);
          var maxQuality = \(quality);
          var excludeShorts = \(WallpaperSource.excludesShorts());
          var shortsByID = {};
          var checkingShortID = '';
          function notifyNative(payload) {
            try { window.webkit.messageHandlers.wallpaper.postMessage(payload); } catch (e) {}
          }
          function moviePlayer() { return document.getElementById('movie_player'); }
          function videoEl() { return document.querySelector('#movie_player video, video'); }
          function currentVideoID() {
            try {
              var p = moviePlayer();
              var data = p && p.getVideoData ? p.getVideoData() : null;
              return data && data.video_id ? String(data.video_id) : '';
            } catch (e) {
              return '';
            }
          }
          function advancePastShort(p) {
            var ids = [];
            try { ids = p && p.getPlaylist ? (p.getPlaylist() || []) : []; } catch (e) {}
            if (ids.length && ids.every(function(id) { return shortsByID[String(id)] === true; })) return;
            if (p && p.nextVideo) p.nextVideo();
          }
          function skipCurrentShort() {
            if (!excludeShorts) return false;
            var p = moviePlayer();
            var v = videoEl();
            var id = currentVideoID();
            if (!p || !v || !id) return false;
            if (shortsByID[id] === true) {
              v.pause();
              advancePastShort(p);
              return true;
            }
            if (shortsByID[id] === false) return false;
            if (checkingShortID === id) {
              v.pause();
              return true;
            }
            checkingShortID = id;
            v.pause();
            // ponytail: 公開APIにShorts判定がないため、/shorts URLの最終パスで判定する。
            fetch('/shorts/' + encodeURIComponent(id), {
              method: 'HEAD',
              redirect: 'follow',
              credentials: 'same-origin'
            }).then(function(response) {
              return new URL(response.url).pathname.indexOf('/shorts/') === 0;
            }).catch(function() {
              return false;
            }).then(function(isShort) {
              shortsByID[id] = isShort;
              checkingShortID = '';
              if (currentVideoID() !== id) return;
              if (!excludeShorts) {
                if (p.playVideo) p.playVideo();
                return;
              }
              if (isShort) {
                advancePastShort(p);
              } else if (p.playVideo) {
                p.playVideo();
              }
            });
            return true;
          }

          // ページ UI は隠して video だけ見せる。サイズ・位置は CSS では触らず、
          // native 側が video の実描画 rect を読んで WKWebView のレイヤーを変形して合わせる
          // (CSS で video を広げても WKWebView の動画レイヤーが追従せず崩れるため)
          var style = document.createElement('style');
          style.textContent = [
            'html, body { background: #000 !important; overflow: hidden !important; }',
            'ytd-app { visibility: hidden !important; }',
            '#movie_player video { visibility: visible !important; background: #000 !important; }'
          ].join('\\n');
          (document.head || document.documentElement).appendChild(style);

          // 音量変更は再生状態に影響させない(playVideo を呼ぶと一時停止中でも勝手に再生される)
          window.setWallpaperVolume = function(volume) {
            pendingVolume = volume;
            var p = moviePlayer();
            var v = videoEl();
            if (p && p.setVolume) {
              p.setVolume(volume);
              if (volume > 0) {
                if (p.unMute) p.unMute();
              } else if (p.mute) {
                p.mute();
              }
            } else if (v) {
              v.volume = Math.min(1, Math.max(0, volume / 100));
              v.muted = volume <= 0;
            }
          };
          window.pauseWallpaperVideo = function() {
            var p = moviePlayer();
            if (p && p.pauseVideo) { p.pauseVideo(); return; }
            var v = videoEl();
            if (v) v.pause();
          };
          window.resumeWallpaperVideo = function() {
            var p = moviePlayer();
            if (p && p.playVideo) { p.playVideo(); return; }
            var v = videoEl();
            if (v) v.play();
          };
          window.toggleWallpaperPlayback = function() {
            var v = videoEl();
            if (!v) return;
            if (v.paused || v.ended) {
              window.resumeWallpaperVideo();
            } else {
              window.pauseWallpaperVideo();
            }
          };
          window.previousWallpaperVideo = function() {
            var p = moviePlayer();
            if (p && p.previousVideo) p.previousVideo();
          };
          window.nextWallpaperVideo = function() {
            var p = moviePlayer();
            if (p && p.nextVideo) p.nextVideo();
          };
          window.playWallpaperVideoAt = function(position) {
            var p = moviePlayer();
            if (p && p.playVideoAt) p.playVideoAt(position);
          };
          // シークも再生状態は維持する(一時停止中なら止まったまま位置だけ動かす)
          window.seekWallpaperVideo = function(percent) {
            var v = videoEl();
            if (!v || !v.duration) return;
            v.currentTime = v.duration * Math.min(1, Math.max(0, percent));
          };
          window.setWallpaperSubtitles = function(enabled) {
            var p = moviePlayer();
            if (!p) return;
            if (enabled && p.loadModule) p.loadModule('captions');
            if (!enabled && p.unloadModule) p.unloadModule('captions');
          };
          window.setWallpaperQuality = function(q) {
            maxQuality = q === 'auto' ? null : q;
            var p = moviePlayer();
            if (!p || !p.setPlaybackQualityRange) return;
            try {
              if (q === 'auto') {
                p.setPlaybackQualityRange('auto');
              } else {
                p.setPlaybackQualityRange(q, q);
              }
            } catch (e) {}
          };
          window.setWallpaperExcludeShorts = function(enabled) {
            excludeShorts = !!enabled;
            var v = videoEl();
            if (excludeShorts && v && !v.paused) skipCurrentShort();
          };
          window.wallpaperPlaylistQueue = function() {
            var p = moviePlayer();
            var ids = [];
            var currentIndex = 0;
            try {
              ids = (p && p.getPlaylist ? p.getPlaylist() : []) || [];
              currentIndex = p && p.getPlaylistIndex ? p.getPlaylistIndex() : 0;
            } catch (e) {}

            var details = {};
            var domIDs = [];
            document.querySelectorAll('ytd-playlist-panel-video-renderer,ytd-playlist-video-renderer').forEach(function(row) {
              var anchor = row.querySelector('a#wc-endpoint,a#video-title,a[href*="watch?v="],a[href*="/shorts/"]');
              if (!anchor) return;
              var id = '';
              var shortPath = false;
              try {
                var url = new URL(anchor.href, location.origin);
                id = url.searchParams.get('v') || (url.pathname.indexOf('/shorts/') === 0 ? url.pathname.split('/')[2] : '');
                shortPath = url.pathname.indexOf('/shorts/') === 0;
              } catch (e) {}
              if (!id) return;
              if (!details[id]) domIDs.push(id);
              var titleNode = row.querySelector('#video-title');
              var title = ((titleNode && (titleNode.getAttribute('title') || titleNode.textContent)) || '').replace(/\\s+/g, ' ').trim();
              var data = '';
              try { data = JSON.stringify(row.data || {}); } catch (e) {}
              var shortBadge = row.querySelector('[overlay-style="SHORTS"],[aria-label*="Shorts"],[aria-label*="ショート"],yt-thumbnail-overlay-badge-view-model');
              var badgeText = ((shortBadge && shortBadge.textContent) || '').toLowerCase();
              var dataLower = data.toLowerCase();
              details[id] = {
                title: title,
                isShort: shortPath || dataLower.indexOf('shorts') >= 0 || data.indexOf('ショート') >= 0 ||
                  badgeText.indexOf('shorts') >= 0 || badgeText.indexOf('ショート') >= 0
              };
            });

            if (!ids.length) ids = domIDs;
            return ids.map(function(id, index) {
              var detail = details[id] || {};
              return {
                position: index,
                videoID: String(id),
                title: detail.title || String(id),
                isShort: !!detail.isShort,
                isCurrent: index === currentIndex
              };
            });
          };
          window.wallpaperVideoStatus = function() {
            var v = videoEl();
            var status = {progress: 0, playing: false};
            if (v && v.duration > 0) status.progress = v.currentTime / v.duration;
            if (v) {
              status.playing = !v.paused && !v.ended;
              status.currentTime = v.currentTime || 0;
              status.duration = (isFinite(v.duration) && v.duration > 0) ? v.duration : 0;
              // フィット検証用: video の実描画位置とビューポートサイズ
              var r = v.getBoundingClientRect();
              status.rect = [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)];
              status.viewport = [window.innerWidth, window.innerHeight];
            }
            // 再構築時に「同じ動画から再開」するため、再生中の動画 ID も返す
            try {
              var p = moviePlayer();
              if (p && p.getVideoData) {
                var d = p.getVideoData();
                if (d && d.video_id) status.videoId = String(d.video_id);
                if (d && d.title) status.title = String(d.title);
                if (d && d.author) status.author = String(d.author);
              }
            } catch (e) {}
            return status;
          };

          function watchVideo() {
            var v = videoEl();
            if (!v) {
              window.setTimeout(watchVideo, 500);
              return;
            }
            if (singleLoop) {
              v.loop = true;
            }
            v.addEventListener('playing', function() {
              everPlayed = true;
              if (skipCurrentShort()) return;
              notifyNative({event: 'playing', code: 0});
              window.setWallpaperVolume(pendingVolume);
              var p = moviePlayer();
              if (maxQuality && p && p.setPlaybackQualityRange) {
                try { p.setPlaybackQualityRange(maxQuality, maxQuality); } catch (e) {}
              }
            });
            // watch ページは音アリで自動再生されるので、初期音量を即適用する
            window.setWallpaperVolume(pendingVolume);
            v.play();
          }
          watchVideo();

          // エラー画面の検出
          var errorPoll = window.setInterval(function() {
            if (document.querySelector('.ytp-error')) {
              window.clearInterval(errorPoll);
              notifyNative({event: 'error', code: 0});
            }
          }, 3000);

          // movie_player API の健全性チェック: 一定時間内に setVolume 等が取得できなければ
          // DOM 構造の変更や読み込み失敗とみなしてネイティブへ明示的に通知する
          window.setTimeout(function() {
            var p = moviePlayer();
            if (!p || typeof p.setVolume !== 'function') {
              notifyNative({event: 'no-player-api', code: 0});
            }
          }, 15000);

          // 一定時間再生が始まらなければ失敗として通知
          window.setTimeout(function() {
            if (!everPlayed) notifyNative({event: 'stalled', code: 0});
          }, 45000);
        })();
        """
    }
}
