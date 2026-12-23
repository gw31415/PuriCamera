# App Store Connect 申告メモ

対象は iPhone 版 0.2.1（41）。以下はコードと同梱物からの回答案。公開者が提出時の構成・実際のデータ取扱いと照合する。

## App Privacy

**回答案は「このアプリからデータを収集しない」**。広告追跡なし。アプリは開発者のサーバーや分析サービスに情報を送らない。Appleの「収集」は開発者または第三者パートナーがリアルタイム処理に必要な期間を超えて利用できる状態かどうかで判断する。ユーザーの端末間では次の通信・保存がある。

| 何を使うか | 用途と保存先 | 停止・削除 |
|---|---|---|
| カメラ、ARKitの顔位置・表情・視線、端末の傾き | 表示と姿勢補正。実写や深度画像を保存・送信しない。Macでの処理時は動きの数値も送信 | カメラを不許可にする。個人校正の統計値は「表情」で削除 |
| マイク | 音声連動と任意の学習。生音を記録・転送しない。特徴量と学習結果を区別 | マイクをオフ。学習結果は「音声」で削除 |
| モデル、背景画像、調整値 | 選択したファイルと設定を端末内に保持し、登録したMacと同期。Windowsには背景込みの映像。PCごとの明示的な許可後のみモデル、背景、顔の動きを反映した数値も送信 | モデル管理、背景画像、各設定で削除・変更。同期先も確認 |
| 接続情報 | Bonjourによる検出、ペアリング鍵をキーチェーンで管理、同期用のアプリ内経過時間を送信 | Mac・Windowsごとに両端で解除 |

公開GitHub Issuesへの任意の投稿はアプリ内からの自動送信ではない。将来、解析SDK、開発者へのログ転送、クラウド同期などを追加するときは再判定する。

[Appleの収集定義](https://developer.apple.com/app-store/app-privacy-details/) · [App Privacyの設定](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/) · [審査基準5.1](https://developer.apple.com/app-store/review/guidelines/#privacy)

## Privacy Manifest

[アプリ本体](../Phone/PrivacyInfo.xcprivacy)とZIPFoundationのリソースバンドルをアーカイブで確認し、Organizerのプライバシーレポートと突き合わせる。

| カテゴリ | 理由コード | 使用箇所 |
|---|---|---|
| UserDefaults | CA92.1 | アプリ自身の選択、設定、同意状態 |
| FileTimestamp | C617.1 | Shared/Models.swift でアプリ領域のモデルの並べ替えと中断した取込の整理 |
| SystemBootTime | 35F9.1 | 顔・音声イベントの間隔、同期、処理時間。iPhoneの通信時刻はアプリ内の基準からの経過時間 |

[Appleの理由コード](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons)

## 輸出コンプライアンス

暗号の使用はあり。iOSのNetwork.frameworkのTLS、CryptoKitのCurve25519鍵共有、HKDF、HMAC、SHA-256を利用する。Shared/Enrollment.swift に独自のペアリング手順があり、暗号プリミティブはOS提供のもの。Windows用実装はiOSのバイナリに含めない。OS提供の暗号のみならAppleの提出書類は不要という区分が候補。ペアリング手順と配信地域も含めて公開者が判定する。免除を決め打ちするInfo.plist設定は入れていない。

[Appleの暗号関連書類一覧](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/)

## 権利資料

- [Purism Core](../Core/LICENSE) — Sakura Motion Project、MIT。互換ヘッダーを含む。公式のLive2D Cubism Coreバイナリではない。
- [ZIPFoundation 0.9.19](https://github.com/weichsel/ZIPFoundation/blob/0.9.19/LICENSE) — Thomas Zoechling、MIT。
- [Arch-chan](https://github.com/Speykious/arch-chan/tree/ed43dcf7e88d56f79d2e42fecb084bf6923f44e0/Live2D) — RavioliMavioli、[CC0 1.0](../ArchChan/LICENSE.md)。モデルやテクスチャの出典と権利範囲を公開前に確認する。
- [アプリに同梱する表示文](../Phone/Notices.txt)。アプリ名・アイコン・掲載画像の権利も確認する。利用者が取り込んだ第三者モデルを掲載画像に使わない。
