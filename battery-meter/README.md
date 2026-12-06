# BatteryMeter

メニューバーに「電池アイコン＋残量%／残り稼働時間（2段）」を表示する macOS アプリ。

## 表示仕様
- 上段：残量 %
- 下段：バッテリー駆動中は残り稼働時間（`4h42m`）、計算中は `計算中`（充電中は `⚡︎計算中`）
  - 充電中：満充電までの時間（`⚡︎1h12m`）／満充電：`満充電`
  - 電源接続中だが充電されず放電している（低出力のモバイルバッテリー等）：プラグマーク＋残り稼働時間（電池アイコンは稲妻なし）
  - 電源接続中で放電もしていない（最適化充電の保留等）：`接続中`
- macOS が時間を返さない場合（スリープ復帰・電源抜き差しの直後は1〜2分ほど返さない）は次の順で代わりの値を使う
  1. AppleSmartBattery の `AvgTimeToEmpty` / `AvgTimeToFull`（有効なら即時。メニューに「バッテリーの平均値」と表示）
  2. AppleSmartBattery の電流値（直近2分の平均、30秒分たまるまでは「計算中」）と残り容量から自前で推定（メニューに「電流値から推定」と表示）
- 更新：電源状態の変化を IOKit 通知で即時反映＋5秒ごとの定期更新
- 電池アイコンの中身は残量 % に比例した長さで描く（外枠は SF Symbol `battery.0percent`、中身は自前描画）。充電中・満充電は中央に稲妻を重ねる
- 低電力モードが有効なときは電池アイコンを黄色で表示する（文字はメニューバーのライト/ダークに合わせた色）
- お出かけモードが有効なときは電池アイコンの左に人のマーク（`figure.walk`）を表示する
- クリックで詳細・低電力モードの切替・お出かけモードの切替・バッテリー設定・ログイン時に起動の切替・終了

## 低電力モードの切替
- メニューの「低電力モード」で `pmset -a lowpowermode 0|1` を実行する（電源・バッテリー両方の設定を変更。「バッテリー使用時のみ」等の設定は上書きされる）
- pmset には root 権限が必要なため、初回のみ管理者パスワードを求め、この2コマンドだけをパスワードなしで実行できる設定を `/etc/sudoers.d/batterymeter-lowpower` に追加する。以降は `sudo -n` で即時に切り替わる
- 設定の削除：`sudo rm /etc/sudoers.d/batterymeter-lowpower`
- コントロールセンター等で切り替えた場合も通知で即時反映する

## お出かけモードの切替
- フタを閉じてもスリープしないモード。Remote Control（~/remote-control-setup）でスマホから操作するときに使う
- メニューの「お出かけモード（フタを閉じてもスリープしない）」で `pmset -a disablesleep 0|1` を実行する
- 低電力モードと同じ方式で、初回のみ管理者パスワードを求め、この2コマンドだけをパスワードなしで実行できる設定を `/etc/sudoers.d/batterymeter-odekake` に追加する
- 状態は `pmset -g` の `SleepDisabled` を5秒ごとに読み直すため、ターミナルの `odekake on|off` やスマホから切り替えた場合も反映される
- 設定の削除：`sudo rm /etc/sudoers.d/batterymeter-odekake`
- 注意：オンの間はバッグの中でも動き続けるため、熱と電池残量に注意し、使い終わったらオフにする

## ビルド・インストール
```
./build.sh install   # build/ に作成 → /Applications に上書き → 起動
```
初回起動時にログイン項目へ自動登録する（メニューから切替可）。

## 標準のバッテリーアイコンを戻す／消す
- 消す：`defaults -currentHost write com.apple.controlcenter Battery -int 8 && killall ControlCenter`
- 戻す：`defaults -currentHost write com.apple.controlcenter Battery -int 2 && killall ControlCenter`
  （システム設定 → コントロールセンター → バッテリー からも変更可）
