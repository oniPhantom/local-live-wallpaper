# プライバシーポリシー / Privacy Policy

Live Wallpaper(macOS アプリおよび Chrome 拡張)は、
ユーザーのデータを独自サーバーへ収集・送信しません。

- 再生 URL・音量などの設定は、すべてローカル
  (`~/Library/Application Support/LiveWallpaper/`)にのみ保存されます
- Chrome 拡張が読み取るのは、ユーザーが「壁紙にする」操作をした
  YouTube ページの URL と playlist の動画 ID のみで、
  ローカルの Native Messaging host にだけ渡されます
- 独自サーバーへの送信・解析・トラッキングはありません
- YouTube へのログイン情報(cookie)は macOS 標準の WebKit データストアに
  保存され、アプリ外に送信されることはありません
- ユーザーがYouTube側の再生リスト削除を実行した場合に限り、OAuth認証と
  YouTube Data APIへの一覧取得・削除リクエストをGoogleへ送信します。更新トークンは
  macOSキーチェーンに保存されます

---

Live Wallpaper (the macOS app and Chrome extension) does not collect or send
user data to project-owned servers. All settings are stored locally. The Chrome
extension only reads the URL / playlist video IDs of the YouTube page you
explicitly act on, and passes them to the local Native Messaging host.
When you explicitly remove an item from the original YouTube playlist, the app
uses Google OAuth and the YouTube Data API; its refresh token is stored in the
macOS Keychain. There is no analytics or tracking.
