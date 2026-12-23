# <img src="docs/images/puricamera.png" width="52" alt=""> PuriCamera

PuriCamera は iPhone で表情や顔の向きを読み取り、Live2D アバターを動かす仮想カメラです。Mac や Windows の通話・配信アプリで使えます。

| 正面を向く | 首を傾ける |
| :---: | :---: |
| ![正面を向いた標準モデルの Arch-chan](docs/images/arch-chan-front.png) | ![首を傾けた Arch-chan](docs/images/arch-chan-tilt.png) |

[サポート](https://gw31415.github.io/PuriCamera/) · [プライバシー](https://gw31415.github.io/PuriCamera/privacy/) · [リリース一覧](https://github.com/gw31415/PuriCamera/releases) · [操作ガイド](docs/guide.md) · [Mac・iPhone のビルド](docs/development.md) · [Windows のビルド](Windows/README.md)

## まず iPhone で試す

TrueDepth カメラを搭載した iPhone（iOS 17.4 以上）が必要です。iPhone アプリは [Mac の Xcode から実機にインストール](docs/development.md#iphone-にインストールする)します。Windows に配信する場合もこの手順が必要です。

[<img src="docs/images/iphone-guide.png" width="141" alt="iPhoneへのインストール手順を開くQRコード">](https://github.com/gw31415/PuriCamera/blob/main/docs/development.md)

[インストール手順を開く](https://github.com/gw31415/PuriCamera/blob/main/docs/development.md) · [パソコン版の入手先](https://gw31415.github.io/PuriCamera/)

1. アプリを開いてカメラの使用を許可します。ペアリングやマイクの許可は不要です。
2. 画面を見ながらまばたきをしたり、口を開けたりしてアバターの動きを確認します。
3. 普段のカメラ位置で正面を見て「正面を再設定」を押します。

## 通話や配信で使う

```mermaid
flowchart LR
    phone["iPhone<br/>顔の動きを追跡"] -->|USB または LAN| pc["Mac または Windows<br/>仮想カメラ PuriCamera"]
    pc -->|1280 × 720・30 fps| call["通話・配信アプリ"]
```

### 1. 配信先を準備する

**Mac では [Homebrew](https://brew.sh/ja/) を推奨します。** ターミナルで次のコマンドを実行すると、USB 接続に必要な `libusbmuxd` も一緒に入ります。

```sh
brew install --cask gw31415/tap/puricamera
```

Homebrew を使わない場合は、下表の ZIP を利用できます。

| | Mac | Windows |
| --- | --- | --- |
| 対応環境 | Apple Silicon、macOS 14.4 以上 | Windows 11 x64 |
| 手動ダウンロード | [PuriCamera-macos-arm64.zip](https://github.com/gw31415/PuriCamera/releases/download/v0.2.1/PuriCamera-macos-arm64.zip) | [PuriCameraSetup.exe](https://github.com/gw31415/PuriCamera/releases/download/v0.2.1/PuriCameraSetup.exe) |
| 手動インストール | ZIP を展開し、アプリを `/Applications` に移動 | インストーラーを実行 |
| USB に必要なもの | Homebrew 版は自動導入。手動なら `brew install libusbmuxd` | Apple デバイスアプリ |
| ワイヤレス | 同じ Wi-Fi またはピア間 Wi-Fi | 同一 LAN。PC は有線でも可 |
| アバターを描画する端末 | Mac または iPhone | iPhone |

[GitHub Releases](https://github.com/gw31415/PuriCamera/releases) で配布ファイルを確認してください。Windows 版の実機動作は未確認です。OBS、Python、.NET は不要です。

Mac で初めて起動したら、メニューバーのカメラを右クリックし、「設定…」→「カメラ拡張を有効にする」を選びます。macOS のシステム設定でも許可してください。

以前の Mac 版から更新する場合、通常の起動では既存のカメラ拡張が維持されます。同梱された新しいカメラ拡張を反映するには、通話・配信アプリと PuriCamera を終了し、ターミナルで次を実行してください。カメラが使用中または状態不明の場合、拡張の更新は保留されます。

```sh
open /Applications/PuriCamera.app --args --update-camera
```

### 2. iPhone とペアリングする

USB を使う場合は iPhone をデータケーブルで接続し、接続先のコンピュータを信頼します。

開発版では Mac と Windows を自動判別します。iPhone と PC の両方を同じ開発版に更新してください。公開版 v0.2.1 では先に iPhone の「配信先」を選びます。

| 端末 | ペアリングの開始場所 |
| --- | --- |
| iPhone | 設定 →「ペアリング済みのPC」→「PCを追加」 |
| Mac | メニューバーのカメラを右クリック →「ペアリング…」→「ペアリング」 |
| Windows | PuriCamera を起動 →「ペアリング」 |

**両方の画面に同じ6桁の番号が表示された場合だけ、90秒以内に双方で承認してください。** 番号が違う場合はキャンセルします。

Mac 同士や Windows 同士も複数登録できます。「接続先」が「自動」のときは配信中の PC を維持し、仮想カメラを使用中の PC、USB 接続、前回の接続先の順で優先します。同時に配信するのは1台です。

「接続先」で特定の PC に固定すると、その PC がオフラインの間もほかには接続しません。各 PC の「…」から名前の変更や個別削除ができます。接続先の Mac とはモデル・背景・設定も同期するため、信頼できる PC だけを登録してください。

### 3. 通話アプリでカメラを選ぶ

iPhone で PuriCamera を前面に開いたまま、通話アプリのカメラを「PuriCamera」に切り替えます。Mac では QuickTime Player の「新規ムービー収録」でも録画せずに確認できます。

「自動」は USB を優先します。ケーブルを抜くと、利用できるワイヤレス接続に切り替わります。

## アバターの調整

| したいこと | 設定 |
| --- | --- |
| 背景を変える | [背景画像](docs/guide.md#背景画像) |
| 自分のモデルを使う | [モデル管理 → モデルを追加](docs/guide.md#モデル) |
| うつむいたときに口が開くのを直す | [表情 → 個人校正](docs/guide.md#個人校正と任意の推定) |
| 声に合わせて口を動かす | [音声](docs/guide.md#マイク) · [母音の学習](docs/guide.md#母音の学習) |

> [!NOTE]
> 実写とマイク音声は保存も送信もしません。Mac と iPhone の間では設定に応じて顔の動きの数値や音声の特徴量を送信し、モデルや設定を同期します。Mac と Windows のどちらも、ペアリング時に許可すると描画用のモデル、背景、表情の数値を受け取ります。[保存とプライバシー](docs/guide.md#保存とプライバシー)

標準モデルは RavioliMavioli 作の [Arch-chan](https://github.com/Speykious/arch-chan/tree/ed43dcf7e88d56f79d2e42fecb084bf6923f44e0/Live2D) です。Speykious が保存したデータを [CC0 1.0](ArchChan/LICENSE.md) で同梱しています。

[実機テスト](docs/development.md#実機テスト) · [過去の検証記録](docs/verification.md) · [Windows 接続設計](docs/windows-transport.md) · [表情と音声の設計案](docs/expression-audio.md)
