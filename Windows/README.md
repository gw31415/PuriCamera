# PuriCamera for Windows 11 x64 · 0.2.1

[Releases](https://github.com/gw31415/PuriCamera/releases) の **PuriCameraSetup.exe** が Windows 用インストーラーです。iPhone で描画したアバター映像を受信して、Windows の仮想カメラに出力します。OBS、Python、.NET は不要です。

| 接続方法 | 準備 |
| --- | --- |
| USB | Apple デバイスアプリをインストール。データケーブルをつなぎ、iPhone で PC を信頼する |
| 同一 LAN | 同じ IPv4 サブネットの Wi-Fi または有線 LAN に接続。端末間通信と mDNS を許可する |
| 自動 | 両方を準備。USB を優先し、抜線時は LAN へ切り替える |

## 利用手順

1. インストーラーでアプリとカメラソースを登録し、スタートメニューから PuriCamera を起動します。登録には管理者権限が必要です。
2. 開発版では iPhone と Windows の両方を更新します。iPhone の設定で「PCを追加」を押します。OS の指定は不要です。PC 側も「ペアリング」を選び、同じ6桁の番号を確認して双方で承認します。USB が複数台ある場合は対象の1台だけを接続します。
3. 「接続と設定」で自動（USB優先）、USBのみ、同一LANのみを選びます。通話アプリでは PuriCamera を選択します。プレビューを閉じるとトレイに常駐します。終了と登録解除はトレイの右クリックから操作します。

鍵の保存場所は既存の Windows 試用版と共通の %LOCALAPPDATA%\PuriCamera\phone.dpapi です。Mac の登録は保持されます。以前の受信アプリは先に終了してください。自動接続先は1台です。

## 配布ファイルの確認

同じ Release から `PuriCameraSetup.exe.sha256` も保存し、ダウンロード先の PowerShell で次を実行します。`True` はファイルのハッシュが一致したことを示します。

```powershell
(Get-FileHash .\PuriCameraSetup.exe -Algorithm SHA256).Hash -eq ((Get-Content .\PuriCameraSetup.exe.sha256 -Raw) -split '\s+')[0]
```

## GitHub Actions

[Windows installer](https://github.com/gw31415/PuriCamera/actions/workflows/windows.yml) は MSVC で EXE と DLL をビルドし、Inno Setup でパッケージ化します。サイレントインストール、バイナリのハッシュ、カメラの COM 登録、アンインストール後の登録解除を確認します。実際の iPhone との接続、プレビュー、通話アプリでの映像は実機で確認してください。

| 実行方法 | 成果物 |
| --- | --- |
| **Run workflow** で `main` を選択 | Actions の `PuriCamera-Windows-x64` に保存。Release の変更なし |
| `v0.2.1` 形式のタグを push、またはそのタグで手動実行 | 同じタグの Release にインストーラーと SHA-256 を添付 |

タグの番号は `vcpkg.json` の `version-string` に合わせます。タグで再実行すると同名の Windows ファイルを差し替えます。

## コンパイル前の検査

x64 Native Tools Command Prompt、Visual Studio 2022 以降の C++ ツール、Windows SDK 10.0.22621 以降を想定しています。OpenSSL 3 の PSK 対応ヘッダー、nlohmann-json と pugixml を用意し、Windows ディレクトリで次を実行します。既存ヘッダーを使う場合はその include フォルダを渡します。

```bat
check-msvc.cmd out\vcpkg_installed\x64-windows-static\include
```

MSVC /Zs は翻訳単位を検査し、オブジェクトを生成しません。Mac からはリポジトリ直下で Scripts/check-windows を使用します。WIN_DEPS は llvm/bin、nlohmann/json.hpp、pugixml.hpp と pugiconfig.hpp、mfvirtualcamera.h を含むフォルダです。コンパイラは CXX_WINDOWS、Windows 用の構成済み OpenSSL include は OPENSSL_WINDOWS で指定できます。

## 配布版を作成する場合

Windows ディレクトリで vcpkg の x64-windows-static、CMake 3.25 以上と Inno Setup 6.3 以上を使います。アプリ本体を一般ユーザーとして起動できるよう、管理者権限を必要とする COM 登録はインストーラーで行います。

```bat
cmake -S . -B out -A x64 -DCMAKE_TOOLCHAIN_FILE="%VCPKG_ROOT%/scripts/buildsystems/vcpkg.cmake" -DVCPKG_TARGET_TRIPLET=x64-windows-static
cmake --build out --config Release
cmake --install out --config Release --prefix stage
iscc install.iss
```

Windows 実機では初回登録、既存鍵の読込、USB の抜き差し、非使用時の pause、通話開始時の resume、切断後の黒画面、カメラ設定での列挙、終了とアンインストールを確認します。プレビューは Direct3D 11、カメラ出力は NV12 1280×720 30fps です。現在のカメラソースはローカルコンソールセッションを対象にしています。

## 開発版のPC描画

ペアリング時に iPhone で転送内容と番号を確認し、「番号を確認して送信を許可」を押します。映像のみに戻す場合は「設定」→「ペアリング済みのPC」で接続先の「…」を開きます。許可は登録先ごとに保持します。再ペアリング時は再度許可が必要です。

「自動」では許可後、配信中のモデルの MOC、テクスチャ、背景をメモリに読み込み、準備ができると表情の数値を受け取って Direct3D 11 で描画します。ファイルの転送が認められる素材に限って使用してください。「モデル転送を停止して映像のみに戻す」で許可を取り消せます。許可の有無にかかわらず、実写やマイクの音声は転送しません。同期中や描画が重い場合は iPhone の映像に戻ります。Windows の映像経路は H.264 全キーフレームと TCP/TLS です。
