# PuriCamera

個人開発用。TrueDepth対応iPhoneのARKit顔追跡から、MacのCore Media I/Oカメラへ720p/30fpsのアバター映像を送る。実写・マイク音声は転送しない。Macのアプリはメニューバーに常駐する。

## ビルド

Xcode 27.2、XcodeGen、iOS 17.4以上、macOS 14.4以上。Apple SiliconとMetalツールチェーンを想定。標準モデルは [Arch-chan](https://github.com/Speykious/arch-chan/tree/ed43dcf7e88d56f79d2e42fecb084bf6923f44e0/Live2D)（RavioliMavioli 作、Speykious 保存、CC0 1.0）。実行用データとライセンスを ArchChan/ に同梱している。

- Scripts/build で署名なしビルド。
- Scripts/signed-build で開発署名付きビルド。必要時のみ -allowProvisioningUpdates を渡す。別チームならproject.ymlのTeam、App Group、Bundle IDとCamera/main.swiftの署名要件、Host/CameraOut.swiftの拡張IDを合わせる。
- Xcodeで開く場合は xcodegen generate 後に PuriCamera.xcodeproj を開く。ビルドスクリプトはテスト、インストール、起動を行わない。
- USB利用にはHomebrew版libusbmuxdに含まれる /opt/homebrew/bin/iproxy を使う。

## 操作（Build 14）

iPhone と Mac の両方を更新する。Mac はメニューバーから顔入力・Live2D・モデル・設定を独立ウインドウで開く。iPhone は配信設定を展開する。Mac で設定を適用するには iPhone と接続しておく。

- **ライブプレビュー**　モデルアイコンを押すとその場で開始し、もう一度押すと停止する。プレビュー用にモデルを 640×360 で再描画する。仮想カメラ出力は 1280×720 のまま。Mac のプレビュー中は顔入力の数値も暗号化接続で送る。Mac のメニューを閉じるとそのプレビューを停止する。調整画面は独立したプレビューを使用する。
- **顔入力**　ARKit からモデルへ渡す前の補正。目の開きは 1 − まばたき値。左右別または共通の感度と閉眼・全開の基準を設定できる。顔入力はモデル共通。
- **Live2D**　モデルから得た全パラメータの名前・IDと値域で調整する。固定値が連動に優先する。調整中は専用プレビューで比較し、適用後に配信へ反映。設定は iPhone が管理し、Mac は接続時に更新を受け取る。
- **モデル**　標準モデルのほか、信頼できる配布元の利用許諾を得たモデルのみ使用する。ZIPFoundation 0.9.19 を SwiftPM で取得する。model3.json が一つ入ったフォルダか ZIP をMacで登録する。接続時と追加時にiPhoneにないモデルを自動転送し、検証後に選択可能になる。自動同期を切ると個別に転送できる。進行中の転送は完了まで続く。削除や逆方向の同期は行わない。相手側にモデルがない場合は iPhone で同梱モデルに戻して Mac から再接続する。現状、モデル固有の表情ファイル・モーション・任意の物理設定の完全再現には対応しない。

## 初回設定と確認手順

1. PuriCameraPhoneを実機にインストール。PuriCamera.appを /Applications に配置して起動し、メニューからカメラ拡張を有効化する。システム設定で許可する。署名とTeamの一致が必要。
2. 初回はワイヤレスで、両端の「ペアリング」を押す。90秒以内に両方の6桁が同じことを確認して、それぞれ「番号が一致」を押す。違う場合はキャンセルする。登録済みならこの操作は不要。登録は1対1。登録解除は操作した側の鍵のみ削除する。
3. iPhoneのアプリを前面で開くと、Macが自動で接続する。仮想カメラ、プレビュー、正面の再設定のいずれも使用していない間は顔追跡を休止する。iOSによるカメラ中断中は追跡できない。アプリがバックグラウンドに入ると送信を停止する。停止ボタンで止めた場合は「自動接続を再開」を押す。接続設定はMacに保存される。
   - 「自動」はUSB優先。信頼済みMacにデータケーブルでつなぐと有線、抜くとワイヤレスに移る。
   - 「ワイヤレス」はWi-Fi LANまたはピア間Wi-Fiで接続する。
   - 「USB」はケーブルがないときに無線に切り替えず待機する。接続がないときはMacで方式を変更できる。
4. Mac描画・ワイヤレスから順にiPhone描画・ワイヤレス、iPhone描画・USB、Mac描画・USBへ変更し、逆順も確認する。アプリでの再選択、映像の向き、マスク、口・左右の目、揺れ、暗転、切替時間を記録する。
5. カメラ利用者0、複数利用者、切替中の抜線、端末ロック、追跡喪失、Macアプリ終了を確認する。高負荷時は両方式のCPU、GPU、発熱、遅延を比較する。メニューの受信fpsはフレーム受信頻度で、撮影から表示までの遅延は別に測る。

## 実装上の選択と制約

- Swift + [Purism Core](https://github.com/SakuraMotion/PurismCore) 1069334965522df5d0b791e97f01e26b19c45456 のC実装（MIT、Core/LICENSE、v5 ABI）。公式SDKは不要。両OSともMetal。物理演算は姿勢とphysics3の角度出力に合わせた独自の揺れ計算。公式ランタイムと描画・物理演算が異なることがある。
- iPhoneが最終パラメータを決定する。描画をMacにするとパラメータだけを転送し、iPhoneにするとVideoToolboxのH.264を転送する。フレームを独立して捨てられるよう毎フレームIDR、目標8Mbps。JSONのBase64分も帯域を消費する。
- 設計書の相互証明書方式をKeychainに保存するランダム128ビット鍵のTLS-PSKに変更。経路ごとに制御とデータを同じ長さ付きTCP接続で運ぶ。輻輳時の制御遅延は要実測。切替は新旧接続を並行稼働し、拡張が返す受理PTSとiPhoneのAckで確定する。永続的なSQLite台帳は使わず、接続UUID、拡張の世代、ホスト時刻と短い保持期限で古い画像を除く。USBの着脱はIOKit、ワイヤレスサービスの出入りはBonjour、カメラの使用とフレーム受理はCMIO通知で検出する。定期再試行は行わない。端末が再検出されない場合はMacの「再接続」を押す。
- 署名済みMacアプリからのCMIO sinkに限定し、sourceは固定UUIDで出力する。初回の比較番号は一時鍵から導出し、共有鍵を入力・送信しない。Scripts/check-pair で照合と接続方式の判定を確認できる。

## 実機での映像確認

Mac版の起動元は /Applications/PuriCamera.app を使う。初回はメニューバーでカメラ拡張を有効化し、macOS側でも許可する。QuickTime Playerの「新規ムービー収録」でPuriCameraを選ぶと録画せずに確認できる。

仮想カメラのフレームを集計するには、プロジェクト直下で次を実行する。PuriCameraのUUIDだけを対象にしており、画像ファイルは保存しない。色数で待機画面とモデルを区別するため、顔の追跡精度は別途目視する。

```sh
mkdir -p .build
xcrun swiftc -O IPC/Video.swift Tools/CameraProbe/main.swift -o .build/watch
.build/watch 30
```

短い通信途絶中は拡張が最大3秒間、直前の有効な映像を保持する。停止や送信元終了では保持を解除する。受信時点で既に250ms以上古い入力は採用しない。

## iPhoneの回転補正（Build 7以降）

端末の画面内の回転を重力の投影とジャイロで連続推定する。顔の撮影時刻に合わせて角度を補間し、端末の回転を除いた姿勢に対して正面の基準を適用する。配信中に端末を回しても正面基準は変えない。追跡開始時と「正面を再設定」の直後は30サンプルの間、正面を向く。

画面が水平に近いときはジャイロで相対変化を追う。水平のまま開始した場合は絶対角を特定できないため、一度端末を立ててから寝かせる。長時間水平のままだと誤差が蓄積しうる。画面を起こすと重力基準に滑らかに復帰する。

```sh
mkdir -p .build
xcrun swiftc Phone/Rotation.swift Tools/RotationCheck/main.swift -o .build/rotation-check
.build/rotation-check
```
