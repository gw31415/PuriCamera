# PuriCamera Windows 試用版（build 39）

Windows 11 x64 で iPhone が描画した 1280×720、30fps のアバター映像を OBS Virtual Camera に送る受信プログラムです。Windows 実機での動作と性能は未確認です。

## 初回の準備

1. Windows に Python 3.13 x64（Python Launcher を含む）と OBS Studio（仮想カメラを含む）をインストールします。USB を使う場合は Apple デバイスアプリもインストールし、データケーブルで接続して iPhone でこの PC を信頼します。
2. ZIP を書き込み可能な場所に展開します。PuriCamera.cmd を開くと初回のみ同じフォルダ内に .venv を作り、必要なパッケージをインターネットから取得します。OBS の「仮想カメラ開始」は押さず、別の配信元も終了しておきます。
3. iPhone で PuriCamera の歯車 →「配信と接続」→「配信先」を Windows に変更し、「Windowsとのペアリング」で開始します。iPhone は前面に保ってください。
4. PC で「1. Pair iPhone」を選択。両画面の番号が同じ場合だけ PC に同じ6桁を入力して Enter、iPhone で「番号が同じです」を押します。両方で成功を確認します。異なる場合は Esc で中止してください。
5. 「2. Stream - Auto」で配信を開始し、通話アプリで「OBS Virtual Camera」を選択。USB が利用可能なら優先し、抜くと同一 LAN への復帰を試みます。「3」は USB 固定、「4」は LAN 固定です。

PC 側は Ctrl+C で配信を終了します。通話を終了しただけでは送信は続きます。Windows は映像専用で、表情や背景、マイクの設定は iPhone 側で行います。実写とマイク音声は送りません。Mac に戻すには配信を終了してから iPhone の配信先を Mac に戻します。登録は Mac と Windows で各1台、同時配信は1台です。

## 登録とトラブル対応

- Windows の鍵はユーザー別 DPAPI で保護し、%LOCALAPPDATA%\PuriCamera\phone.dpapi に保存します。「5」は PC 側の鍵だけを削除します。iPhone では配信先を確認してからその端末の登録を解除します。再登録は選択先の鍵を置き換えます。
- 複数の USB 端末が表示される場合は対象だけを接続してください。LAN 登録を明示する場合は PowerShell で次を実行できます。初回の依存関係の準備は先に PuriCamera.cmd で済ませてください。

```powershell
.\.venv\Scripts\python.exe puricamera.py pair --route lan
.\.venv\Scripts\python.exe puricamera.py run --route auto
```

- LAN は同一 IPv4 サブネットが対象です。iPhone のローカルネットワーク権限、PC のプライベートネットワークでの mDNS、端末間通信の許可を確認してください。インターネット側へのポート開放は不要です。
- USB の検出には PC 上の Apple Mobile Device Service を使います。登録時は TCP 49723、配信時は TCP 49722 を使用します。認証エラーの場合は iPhone の配信先を確認し、PC で配信を開始し直します。
- 黒画面になった場合は iPhone が前面にあるか、PC に「配信中」と出ているかを確認してください。映像が3秒途絶えると出力プロセスは黒画面に切り替えます。
