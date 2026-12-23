# Apple 向けの開発と検証

Mac 版は Homebrew でのインストールを推奨します。ターミナルで `brew install --cask gw31415/tap/puricamera` を実行すると、USB 接続用のツールも入ります。

[README](../README.md) · [Windows 向けの開発](../Windows/README.md) · [実機テスト](#実機テスト)

## iPhone にインストールする

Mac で Xcode 27.2 と XcodeGen を用意する。PuriCamera は iOS 17.4 以上、macOS 14.4 以上で Apple Silicon と Metal ツールチェーンを想定している。

1. [v0.2.1 のソースコード（ZIP）](https://github.com/gw31415/PuriCamera/archive/refs/tags/v0.2.1.zip)を展開する。ターミナルで展開先の `project.yml` があるフォルダに移動し、 `xcodegen generate` を実行し、`PuriCamera.xcodeproj` を Xcode で開く。
2. ターゲット `PuriCameraPhone` の「Signing & Capabilities」で自分の開発チームを選ぶ。必要に応じて自分のチームで署名できる Bundle ID に変更する。
3. TrueDepth 対応の iPhone 実機を接続し、スキーム `PuriCameraPhone` と接続した iPhone を選び、Run でインストールする。

## Mac と iPhone のビルド

- Scripts/build で署名なしビルド。
- Scripts/signed-build で開発署名付きビルド。必要時のみ -allowProvisioningUpdates を渡す。Mac 版を自分でビルドするときは、Mac アプリとカメラ拡張を同じチームで署名する。`project.yml` の Team、App Group、Bundle ID、`Camera/main.swift` の署名要件、`Host/CameraOut.swift` の拡張 ID を合わせる。配布版の Mac アプリと自分で署名した iPhone アプリの Team は異なっていてもよい。
- Xcodeで開く場合は xcodegen generate 後に PuriCamera.xcodeproj を開く。ビルドスクリプトはテスト、インストール、起動を行わない。
- USB利用にはHomebrew版libusbmuxdに含まれる /opt/homebrew/bin/iproxy を使う。

## Mac 版の配布

`main` に取り込んだコミットに **`vX.Y.Z`** 形式のタグを付けて push すると、[macOS release](https://github.com/gw31415/PuriCamera/actions/workflows/macos.yml) が動く。タグを付ける前に `project.yml` の本体とカメラ拡張の `MARKETING_VERSION`、`Windows/vcpkg.json` の `version-string` を同じ版にし、両方の `CURRENT_PROJECT_VERSION` を上げる。

```mermaid
flowchart LR
  T[タグ push] --> M[Mac arm64 ビルド] --> S[拡張 → 本体の順に署名] --> N[Apple 公証・チケット添付]
  N -->|ZIP と SHA-256| R[GitHub Release]
  T --> W[Windows x64 ビルド] -->|インストーラーと SHA-256| R
  R -->|Mac 版| B[brew install と署名検証] --> C[Cask の版と SHA-256 を更新]
```

- **公開前の確認**　Actions の「Run workflow」で `main` を選ぶ。署名・公証後、ランナー内の ZIP から Cask をインストールする。Release と tap は変更しない。
- **失敗時**　タグの実行を再実行すると、既に添付された Mac 版 ZIP を再利用する。[Cask](https://github.com/gw31415/homebrew-tap/blob/main/Casks/puricamera.rb) の巻き戻しと同じ版の差し替えは拒否する。
- **署名設定**　Apple の鍵と公証用資格情報は homebrew-tap で管理する。権限を変更したら [署名設定](https://github.com/gw31415/homebrew-tap/tree/main/notarize/puricamera) も見直す。本体の Developer ID プロファイル更新時は `base64 < 新しい.provisionprofile | gh secret set MACOS_PROVISION_PROFILE_BASE64` で登録する。
- **手元で公証する場合**　Developer ID Application 証明書を用意し、キーチェーンの公証用プロファイル名を `PURICAMERA_NOTARY_PROFILE` に指定して `Scripts/notarize-mac` を実行する。

## 実機テスト

[初回設定](guide.md#初回設定と確認手順)の後に次を試す。

1. Mac描画・ワイヤレスから順にiPhone描画・ワイヤレス、iPhone描画・USB、Mac描画・USBへ変更し、逆順も確認する。アプリでの再選択、映像の向き、マスク、口・左右の目、揺れ、暗転、切替時間を記録する。
2. iPhoneを未接続にしてプレビューを開始し、顔を隠して戻す。カメラの中断と「再試行」も確かめる。
3. 両端末でマイクの許可、拒否、入力の切り替えを確かめる。母音の学習と個人校正は適用、取り消し、削除を確かめる。
4. 無関係なFaceTime通話との併用、USBの抜き差し、Bluetoothマイクの切断、30分の連続使用での発熱と電力を確かめる。
5. カメラ利用者0、複数利用者、切替中の抜線、端末ロック、追跡喪失、Macアプリ終了を確認する。高負荷時は両方式のCPU、GPU、発熱、遅延を比較する。メニューの受信fpsはフレーム受信頻度で、撮影から表示までの遅延は別に測る。

## テスト

合成データなどで確かめる。アプリは起動しない。

```sh
Scripts/check-shared
Scripts/check-tracking
Scripts/check-pair
Scripts/check-speech
```

旧版との比較には [検証記録](verification.md) の `Scripts/check-replay` を使う。

FaceTimeとのカメラ併用、TrueDepth、OSの許可画面、USB、Bluetooth、消費電力は実機で確認が必要。テストの成功はこれらの動作を保証しない。

## 実装上の選択と制約

- Swift + [Purism Core](https://github.com/SakuraMotion/PurismCore) 1069334965522df5d0b791e97f01e26b19c45456 のC実装（MIT、Core/LICENSE、v5 ABI）。公式SDKは不要。両OSともMetal。物理演算は姿勢とphysics3の角度出力に合わせた独自の揺れ計算。公式ランタイムと描画・物理演算が異なることがある。
- iPhoneが最終パラメータを決定する。描画をMacにするとパラメータだけを転送し、iPhoneにするとVideoToolboxのH.264を転送する。開発版のMacでは既定でH.264短GOP、目標4Mbps。詳細設定で全IDRとHEVCを選択可能。旧形式は全IDR、8Mbps。
- 設計書の相互証明書方式をKeychainに保存するランダム128ビット鍵のTLS-PSKに変更。経路ごとに制御とデータを同じ長さ付きTCP接続で運ぶ。輻輳時の制御遅延は要実測。切替は新旧接続を並行稼働し、拡張が返す受理PTSとiPhoneのAckで確定する。永続的なSQLite台帳は使わず、接続UUID、拡張の世代、ホスト時刻と短い保持期限で古い画像を除く。USBの着脱はIOKit、ワイヤレスサービスの出入りはBonjour、カメラの使用とフレーム受理はCMIO通知で検出する。Mac は定期的な再試行を行わず、iPhone が起動時や接続の切断時に出す Bonjour 通知と USB の着脱をきっかけに接続する。新しい通知が古い接続の切断より先に届いたときは、その接続に一度だけ応答を求める。iPhone の更新後はアプリを前面で開く。すぐに再試行するには Mac の設定で「接続を再試行」を押す。
- 署名済みMacアプリからのCMIO sinkに限定し、sourceは固定UUIDで出力する。初回の比較番号は一時鍵から導出し、共有鍵を入力・送信しない。Scripts/check-pair で照合と接続方式の判定を確認できる。

## 実機での映像確認

Mac版の起動元は /Applications/PuriCamera.app を使う。初回はメニューバーの右クリックから「設定」を開いてカメラ拡張を有効化し、macOS側でも許可する。QuickTime Playerの「新規ムービー収録」でPuriCameraを選ぶと録画せずに確認できる。

仮想カメラのフレームを集計するには、プロジェクト直下で次を実行する。PuriCameraのUUIDだけを対象にしており、画像ファイルは保存しない。色数で待機画面とモデルを区別するため、顔の追跡精度は別途目視する。

```sh
mkdir -p .build
xcrun swiftc -O IPC/Video.swift Tools/CameraProbe/main.swift -o .build/watch
.build/watch 30
```

短い通信途絶中は拡張が最大3秒間、直前の有効な映像を保持する。停止や送信元終了では保持を解除する。受信時点で既に250ms以上古い入力は採用しない。

## iPhoneの回転補正（Build 7以降）

使用中に水平にした場合はジャイロで角度を維持し、起こした後は重力の投影が安定してから徐々に補正する。水平な状態で開始した場合は最初の顔の向きを基準にしてジャイロで追従する。端末の画面内の回転を重力の投影とジャイロで連続推定する。顔の撮影時刻に合わせて角度を補間し、端末の回転を除いた姿勢に対して正面の基準を適用する。配信中に端末を回しても正面基準は変えない。追跡開始時と「正面を再設定」の直後は30サンプルの間、正面を向く。

画面が水平に近いときはジャイロで相対変化を追う。水平のまま開始した場合は絶対角を特定できないため、一度端末を立ててから寝かせる。長時間水平のままだと誤差が蓄積しうる。画面を起こすと重力基準に滑らかに復帰する。

```sh
mkdir -p .build
xcrun swiftc Phone/Rotation.swift Tools/RotationCheck/main.swift -o .build/rotation-check
.build/rotation-check
```

Mac はプレビューと仮想カメラで個別に受信間隔を平滑化する。各キューは最大4件で、受信から115msを超えた待機データは破棄する。回線の揺れにより目標待ち時間を18〜64msで調整する。

### 通話中のアプリ更新

通常の更新には `Scripts/check-camera-update && Scripts/signed-build && Scripts/install-mac` を使う。Mac 本体を同じパスで原子的に入れ替えて再起動し、カメラ拡張には触れない。再接続まで待機画像になる場合がある。通話アプリのカメラ選択は PuriCamera 側から固定できない。

拡張のバージョンは project.yml の拡張ターゲットで独立管理する。端末・ストリームの UUID と拡張 ID は変更しない。拡張自体のリリース時だけ拡張のビルド番号を増やす。通話・配信を終了し、Mac 本体アプリを終了してから `open /Applications/PuriCamera.app --args --update-camera` で明示的に更新する。使用中または利用数を取得できない場合は保留し、自動再試行しない。終了後に再実行する。通常の有効化や `--activate-camera` では既存拡張の置換を承認しない。
