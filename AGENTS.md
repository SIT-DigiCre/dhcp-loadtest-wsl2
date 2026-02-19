# AGENTS.md

## 目的
- このファイルは、`dhcp-loadtest-wsl2` で作業するコーディングエージェント向けの運用ガイドです。
- 本リポジトリは、WSL2 上で QEMU VM を使った DHCP 負荷試験を自動化します。
- KVM が使えない場合に備え、netns 内クライアント生成の Plan B も提供します。
- さらに、**外部DHCPモード (EXTERNAL_DHCP_MODE)** で、ホストネットワーク上の既存DHCPサーバーに対する負荷試験も可能です。
- 主な実装言語は Python / Bash / cloud-init YAML です。
- 現状はユニットテスト群ではなく、スモーク/E2E 実行が検証の中心です。

## Cursor / Copilot ルール確認
- `.cursor/rules/` は存在しません。
- `.cursorrules` は存在しません。
- `.github/copilot-instructions.md` は存在しません。
- したがって、エージェントは本ファイル・`README.md`・`Makefile`・既存コード規約を優先します。

## リポジトリ構成
- `host/run_vms.py`: VM 起動、tap 作成、QEMU 実行、シリアルログ解析、結果収集。
- `host/run_netns_clients.py`: Plan B（netns 内で DHCP クライアントを多数生成）。
- `host/collect_results.py`: `out/summary.json` と `out/summary.md` を生成。
- `host/setup_testnet.sh`: netns/bridge/dnsmasq/iperf3/任意 NAT を作成。
- `host/teardown_testnet.sh`: プロセス停止、NAT 解除、netns 削除。
- `host/common.sh`: 共通定数・共通関数。
- `guest/run_test.sh`: ゲスト内 DHCP/iperf 実行と結果 JSON 出力。
- `guest/user-data.tpl.yaml`: cloud-init テンプレート（プレースホルダ置換対象）。
- `out/`: 実行ログ・結果（gitignore 対象）。
- `images/`: ベースイメージ保存先（gitignore 対象）。

## 環境と前提条件
- `pyproject.toml` の Python 要件は `>=3.10` です。
- Python スクリプトは `uv run ...` で実行する前提です。
- ネットワーク作成/破棄は `sudo`（root 権限）が必要です。
- Ubuntu 依存パッケージは `README.md` を参照してください。
- 主な依存: `qemu-system-x86`, `qemu-utils`, `dnsmasq`, `iperf3`, `iproute2`, `cloud-image-utils`, `jq`, `isc-dhcp-client`, `iptables`。

## ビルド / 実行コマンド
- 本リポジトリにコンパイル型の build ステップはありません。
- 実運用上の build は「イメージ準備 + ネットワーク準備 + ワークロード実行」です。
- 主要コマンド:
```bash
make help
make image
make setup
make vms COUNT=2 LEASES_PER_VM=30 IPERF_SAMPLES=3 TIMEOUT_SEC=600
make smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=900
make planb CLIENTS=300 TIMEOUT_SEC=300
make planb-smoke CLIENTS=300 TIMEOUT_SEC=300
make smoke NAT=0
make ext-smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=600 EXTERNAL_DHCP_IFACE=eth0
```

## テストコマンド
- 現時点では `pytest` / `unittest` のテストツリーはありません。
- 検証はスモーク/受け入れテスト（E2E）で実施します。
- よく使う検証セット:
```bash
make smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=900
make planb-smoke CLIENTS=100 TIMEOUT_SEC=300
uv run python host/collect_results.py --out out
```

## 単一テストの実行（重要）
- 最速の VM 単体ケース（推奨）:
```bash
make smoke COUNT=1 LEASES_PER_VM=1 IPERF_SAMPLES=1 TIMEOUT_SEC=300
```
- 外部DHCPモードの最小テスト:
```bash
make ext-smoke COUNT=1 LEASES_PER_VM=1 IPERF_SAMPLES=1 TIMEOUT_SEC=300 EXTERNAL_DHCP_IFACE=eth0
```
- 手動ライフサイクルで 1VM 実行:
```bash
make setup
make vms COUNT=1 LEASES_PER_VM=1 IPERF_SAMPLES=1 TIMEOUT_SEC=300
make teardown
```
- Plan B で 1 クライアントのみ実行:
```bash
make setup
make planb CLIENTS=1 TIMEOUT_SEC=60
make teardown
```
- 直接スクリプト実行（1VM 相当）:
```bash
uv run python host/run_vms.py --count 1 --leases-per-vm 1 --iperf-samples 1 --timeout-sec 300 --clean
```

## Lint / Format / 静的チェック
- 現在、リポジトリに強制設定された formatter / linter 設定ファイルはありません。
- 最低限、以下を実行して構文健全性を確認します:
```bash
uv run python -m py_compile host/run_vms.py host/run_netns_clients.py host/collect_results.py
bash -n host/common.sh host/setup_testnet.sh host/teardown_testnet.sh host/fetch_debian_image.sh host/smoke_2vms.sh guest/run_test.sh
shellcheck host/*.sh guest/run_test.sh
```
- `shellcheck` は未導入環境もあるため任意ですが、利用可能なら実行を推奨します。
- 新たに ruff/black/mypy などを導入した場合は、本ファイルと `README.md` を更新してください。

## Python コーディング規約
- 既存スクリプト同様、先頭は shebang + `from __future__ import annotations` を維持します。
- 依存追加は慎重に行い、正当な理由がある場合のみ導入します。
- import は明示的に書き、可読性を優先し、ワイルドカード import は避けます。
- ファイル操作は `Path` を優先し、文字列連結でのパス生成を避けます。
- 関数シグネチャと複雑データには型ヒントを付けます。
- 型は `list[str]` / `dict[str, Any]` / `X | None` を優先します。
- まとまりのある状態データは `@dataclass` で表現します。
- 定数はファイル上部に `UPPER_SNAKE_CASE` で定義します。
- CLI は `argparse` を使い、フラグ名は kebab-case（例: `--timeout-sec`）にします。
- エントリポイントは `main() -> int` + `raise SystemExit(main())` 形式を維持します。
- subprocess 実行はヘルパー関数（`run(...)`）に寄せて一貫性を保ちます。
- 手動で `returncode` を扱う箇所では `check=False` を明示的に使います。
- テキスト/JSON 書き込みは `encoding="utf-8"` を指定し、末尾改行を維持します。
- netns/tap/QEMU のライフサイクル処理は副作用を明確にし、後始末を明示します。
- 深いネストより小さな補助関数への分割を優先します。

## 命名規約
- Python ファイル/モジュール: `snake_case.py`。
- Python 関数/変数: `snake_case`。
- クラス/データクラス: `PascalCase`。
- 定数: `UPPER_SNAKE_CASE`。
- CLI フラグ: kebab-case（argparse 属性は snake_case）。
- ランタイム識別子（`vm01`, `tap-vm01`, `vethc000`, `ns_testnet`, `br0`）は既存規則を維持します。

## エラーハンドリング規約
- 致命的エラーは `ERROR:` で始まる、実行者に行動可能な文言を出力します。
- 外部コマンド依存は早期に検証（`require_cmd` パターン）します。
- 引数ミス/依存不足/セットアップ不備では原則 non-zero（既存実装に合わせて `2` を多用）で終了します。
- 続行可能な劣化は `WARNING:` で通知（例: KVM 不可時の TCG フォールバック）。
- 解析用成果物（`fail.txt`, `qemu.err.txt` など）は削除せず残します。
- cleanup 経路は best-effort を許容（`check=False`, `|| true`）します。

## Bash コーディング規約
- すべてのスクリプトは `#!/usr/bin/env bash` と `set -euo pipefail` を基本とします。
- 変数展開は `"${VAR}"` で引用し、意図的な分割時のみ例外とします。
- 条件分岐は `[[ ... ]]`、引数解析は `case` を優先します。
- 反復ロジックは関数化し、`log` や `require_root` の既存パターンを継承します。
- 定数・環境変数デフォルトは大文字変数名で定義します。
- 冪等性を重視し、再実行に強い setup/teardown を維持します。
- ログは時刻付きで、運用者が次に取る行動を判断できる粒度にします。
- 既存の shellcheck 用コメント（`# shellcheck source=...`）は維持します。

## YAML・マーカー・出力契約
- `guest/user-data.tpl.yaml` の `{{...}}` プレースホルダ名は互換性維持のため変更しません。
- `RESULT_JSON_BEGIN` / `RESULT_JSON_END` は host 側パーサ依存のため必須です。
- `out/summary.md`, `out/summary.json`, `out/vmXX/result.json` の出力契約を維持します。
- `out/` 生成物や `images/` の巨大バイナリはコミットしません。

## 外部DHCPモード (EXTERNAL_DHCP_MODE)
- 環境変数 `EXTERNAL_DHCP_MODE=1` で有効化します。
- 環境変数 `EXTERNAL_DHCP_IFACE` でホスト側のネットワークインターフェース（例: eth0, wlan0）を指定します。
- 環境変数 `EXTERNAL_IPERF_SERVER` でiperf3サーバーIPを指定します（iperf実行時は必須）。
- このモードでは:
  - network namespace (`ns_testnet`) を作成せず、ホスト上に直接ブリッジ (`br-dhcptest`) を作成します。
  - 内部の dnsmasq は起動しません（ホストネットワークのDHCPサーバーを使用）。
  - iperf3サーバー:
    - `EXTERNAL_IPERF_SERVER` が設定されている場合、その値を使用します。
    - 設定されていない場合、iperfテストをスキップします。
  - VM の tap インターフェースをホスト上で作成し、`br-dhcptest` に接続します。
  - VMはホストネットワーク上の既存DHCPサーバーに対してリクエストを送信します。
- 主な使用例: 実環境のDHCPサーバーに対する負荷試験、同一LAN上のiperf3サーバーを用いたスループット計測。
- 注意: 本番ネットワークへの影響を考慮し、テスト環境での使用を推奨します。
- Plan B（netns内クライアント）は外部モードに対応していません。

## エージェント作業チェックリスト
- 変更は最小差分・目的集中で行い、既存挙動を不必要に変えません。
- フラグ/コマンド/出力契約を変更したら、ドキュメント（本ファイルと `README.md`）を更新します。
- 可能なら関連するスモークまたは単一ケースを 1 つ以上実行して検証します。
- 重い実行を省略した場合も、少なくとも構文チェックを実施し未検証範囲を明記します。
- 既存のユーザー向けメッセージ規約（`ERROR:`, `WARNING:`, 進捗ログ）を尊重します。
