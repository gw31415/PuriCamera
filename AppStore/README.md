# PuriCamera 0.2.1（41）｜iPhone 無料配布

日本語での初回提出用。App Store Connect の登録・審査提出・公開は別の操作です。

## 1　登録

| 欄 | 入力値・添付先 |
|---|---|
| プラットフォーム / 言語 | iOS（iPhone） / 日本語 |
| 名前 / サブタイトル | [名前](ja-JP/name.txt) / [サブタイトル](ja-JP/subtitle.txt) |
| Bundle ID / SKU案 | `dev.amas.PuriCamera.iOS` / `puricamera-ios` |
| 価格 / カテゴリ案 | 無料（0円） / 写真／ビデオ、エンターテインメント |
| 著作権者案 | [2026 Yuki Okugawa](copyright.txt)（権利者名を最終確認。© は自動表示） |
| 価格以外の設定 | アプリ内課金・広告・ログインなし。標準のApple使用許諾契約を想定 |
| 配信先 | 販売地域を選ぶ。EUは事業者区分と必要な公開情報を確認。MacとVision Pro向けのiPhone互換配布は実機確認まで外すことを推奨 |
| 年齢制限 | Appleの質問票で算出。子ども向け指定なし。アプリ内の投稿、チャット、任意のWeb閲覧、ギャンブル、暴力表現はなし。ローカルのモデル・背景の取込あり。最終ビルドで確認 |
| コンテンツ権利 | 他者の素材を含む。下記出典と利用条件を確認し、権利を有する旨を回答 |
| アクセシビリティ | VoiceOverなどは主要操作を実機で検証した項目だけ申告 |

## 2　ストア掲載

- [概要](ja-JP/description.txt)・[キーワード](ja-JP/keywords.txt)・[プロモーション用テキスト](ja-JP/promotional_text.txt)を各欄に貼る。初回はアップデート説明不要。
- [スクリーンショット](ja-JP/screenshots/)は6.9インチ枠に番号順で登録。実機で顔を動かしているプレビューを追加するときは、個人の背景・通知・ペアリング番号を写さない。動画プレビューは任意。
- [サポート](Support.md)と[プライバシーポリシー](../Phone/Privacy.txt)を一般公開し、[サポートURL案](ja-JP/support_url.txt)・[ポリシーURL案](ja-JP/privacy_url.txt)をログアウト状態で開いてから入力する。公開先は同じリポジトリの main /docs の GitHub Pages。日本語・英語の各ページとアプリ内の文書を合わせて更新する。GitHub Issuesは既存アプリと同じ公開窓口。AppleのサポートURL要件に合わせ、地域の法令に応じてメール等の実際に連絡可能な公開窓口も掲載する。審査専用の電話番号や私用アドレスをそのまま公開しない。
- アイコンは `PuriCamera.icon` からXcodeがビルドに収録。ストアで透明部分・縮小表示・見切れを確認。

## 3　申告と審査

1. [プライバシー・暗号・権利の回答根拠](Declarations.md)を最終バイナリと照合する。契約・税務・本人確認などはApp Store Connectで表示される要対応項目を確認。
2. Xcode Organizer で PuriCameraPhone の iOS Release アーカイブを選び、Validate App → Distribute App → App Store Connect。既に同じビルド番号をアップロード済みなら、番号を上げて作り直す。配布用IPAを使う場合はTransporterからアップロードする。両方は不要。
3. 処理完了後にビルドを選択。サインイン不要。審査担当者向けの実名・電話番号・メールは管理画面に直接記入する。[英語の審査メモ](ReviewNotes.txt)を貼り、Appleから動画を求められた場合のみ[デモ撮影手順](Demo.md)に従う。
4. 実機で新規インストール、権限拒否と再許可、表情追跡、音声同期、USB・LAN、同期データの削除を確認。特にWindows実機での動作を確認できるまでは対応表記を再検討する。
5. 初回は手動リリースを推奨。価格、対象地域、公開連絡先、画像、権利表記を確認してから審査に提出し、承認後に公開する。

## 再作成

リポジトリ直下で実行する。下記はローカル書き出しまでで、アップロードしない。

```sh
xcodegen generate
xcodebuild -project PuriCamera.xcodeproj -scheme PuriCameraPhone -configuration Release \
  -destination 'generic/platform=iOS' -archivePath .build/AppStore/PuriCamera.xcarchive archive
xcodebuild -exportArchive -archivePath .build/AppStore/PuriCamera.xcarchive \
  -exportOptionsPlist AppStore/ExportOptions.plist -exportPath .build/AppStore/export
```

Apple公式資料　[登録](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/) · [価格](https://developer.apple.com/help/app-store-connect/manage-app-pricing/set-a-price/) · [掲載項目](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information/) · [画像サイズ](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/) · [審査ガイドライン](https://developer.apple.com/app-store/review/guidelines/) · [EU事業者区分](https://developer.apple.com/help/app-store-connect/manage-compliance-information/manage-european-union-digital-services-act-trader-requirements/)
