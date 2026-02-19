# dhcp-loadtest-wsl2

WSL2 (Ubuntu 推奨) 上で、DHCP の払い出し負荷試験（複数リース取得）と iperf3 の簡易計測を自動化します。

このディレクトリには以下が入っています。

- `host/`: WSL2 ホスト側で実行するスクリプト群
- `guest/`: cloud-init で VM に注入する設定・ゲスト側テストスクリプト
- `images/`: Debian cloud image を配置（`debian-base.qcow2`）
- `out/`: ログと結果（`summary.md` など）

## 事前チェック（WSL2）

Windows 側:

- `wsl.exe -l -v` で対象ディストリが `VERSION 2` であること

systemd 有効化（Ubuntu 推奨）:

- `/etc/wsl.conf` に以下を追加（無ければ作成）

  ```ini
  [boot]
  systemd=true
  ```

- Windows 側で `wsl.exe --shutdown` → WSL 再起動

WSL2 側（Ubuntu）:

- KVM の可否:

  ```bash
  ls -l /dev/kvm || true
  egrep -c '(vmx|svm)' /proc/cpuinfo
  ```

`/dev/kvm` が無い場合は QEMU が TCG（ソフトエミュ）になり遅いです。
この場合、`host/run_vms.py` は自動で VM 台数を縮退します。重い場合は Plan B（VMなし）を使ってください。

## 依存パッケージ（Ubuntu 例）

```bash
sudo apt-get update
sudo apt-get install -y \
  qemu-system-x86 qemu-utils \
  dnsmasq iperf3 \
  cloud-image-utils genisoimage \
  jq iproute2 bridge-utils \
  isc-dhcp-client \
  iptables

# KVM が使えるなら
sudo apt-get install -y qemu-kvm
```

## 使い方

`uv` を使うので、基本は `cd dhcp-loadtest-wsl2` してから実行してください（`pyproject.toml` を拾うため）。

### Makefile（推奨）

一連の流れ（イメージ取得→setup→実行→teardown）をまとめて回します。

利用できるターゲット・変数の確認:

```bash
cd dhcp-loadtest-wsl2
make help
```

2VM スモーク（まずはこれ）:

```bash
cd dhcp-loadtest-wsl2
make smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=900
```

本番（KVM 推奨: 10VM×30=300 リース）:

```bash
cd dhcp-loadtest-wsl2
make smoke COUNT=10 LEASES_PER_VM=30 IPERF_SAMPLES=5 TIMEOUT_SEC=900
```

テストネットを立てたまま手動ステップで回す:

```bash
cd dhcp-loadtest-wsl2
make setup
make vms COUNT=2 LEASES_PER_VM=30 IPERF_SAMPLES=3 TIMEOUT_SEC=900
make teardown
```

Plan B（VM を使わず netns 内で多数クライアントを生成）:

```bash
cd dhcp-loadtest-wsl2
make planb-smoke CLIENTS=300 TIMEOUT_SEC=300
```

NAT 無効化（VM から `apt-get` しない/できる必要がない場合のみ）:

```bash
cd dhcp-loadtest-wsl2
make smoke NAT=0
```

### スクリプト直叩き（uv run）

1) テストネット作成（sudo 必須）:

```bash
cd dhcp-loadtest-wsl2
sudo ./host/setup_testnet.sh
```

デフォルトで NAT uplink も設定します（VM 初回起動時に `apt-get install` するため）。NAT を切る場合:

```bash
cd dhcp-loadtest-wsl2
TESTNET_ENABLE_NAT=0 sudo ./host/setup_testnet.sh
```

2) Debian cloud image を配置:

- `images/debian-base.qcow2`

未配置ならダウンロード:

```bash
cd dhcp-loadtest-wsl2
./host/fetch_debian_image.sh
```

3) VM 実行（例）:

```bash
cd dhcp-loadtest-wsl2
uv run python host/run_vms.py --count 2 --leases-per-vm 30 --iperf-samples 3 --timeout-sec 900 --clean
```

4) 片付け:

```bash
cd dhcp-loadtest-wsl2
sudo ./host/teardown_testnet.sh
```

## 出力

- `out/summary.md`
- `out/summary.json`
- `out/vm01/result.json`（VMごと）
- `out/dnsmasq.log`, `out/dnsmasq.leases`, `out/iperf3.log`

## よくある詰まりポイント

### "止まった" ように見える

初回起動は VM 内で `apt-get install` が走るため時間がかかります。
それでも長時間止まる/失敗する場合は `out/vm01/serial.log` を確認してください。

### /dev/kvm はあるが権限が無い

以下のようなメッセージが出る場合があります。

```
NOTE: /dev/kvm exists but current user cannot open it.
```

この場合でも `run_vms.py` は KVM を使うために QEMU を root で起動します。
ユーザ権限で KVM を使えるようにするなら `kvm` グループへ追加してください。

```bash
sudo usermod -aG kvm $USER
newgrp kvm
```
## 外部DHCPサーバーの負荷試験（EXTERNAL_DHCP_MODE）

デフォルトでは内部の dnsmasq に対してテストしますが、**ホストネットワーク上の既存DHCPサーバー**に対して負荷試験を行うことも可能です。

### ⚠️ 警告

**この機能は本番ネットワークに影響を与える可能性があります！**

- VMがホストネットワークに直接接続されます
- ホストネットワークのDHCPサーバーに大量のリクエストが送信されます
- 実行前にネットワーク管理者の許可を得てください
- テスト用の隔離されたネットワークでの使用を推奨します

### 使い方

1) ホストネットワークのインターフェース名を確認:

```bash
ip link show
# 例: eth0, wlan0, enp0s3 など
```

2) 外部モードでスモークテスト（2VM、少量リース）:

```bash
cd dhcp-loadtest-wsl2
make ext-smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=600 EXTERNAL_DHCP_IFACE=eth0
```

3) 本格テスト:

```bash
cd dhcp-loadtest-wsl2
make ext-smoke COUNT=10 LEASES_PER_VM=30 IPERF_SAMPLES=3 TIMEOUT_SEC=900 EXTERNAL_DHCP_IFACE=eth0
```

### 手動ステップ実行

```bash
# セットアップ（ブリッジ作成とホストネットワーク接続）
sudo env EXTERNAL_DHCP_MODE=1 EXTERNAL_DHCP_IFACE=eth0 ./host/setup_testnet.sh

# VM実行
EXTERNAL_DHCP_MODE=1 uv run python host/run_vms.py --count 2 --leases-per-vm 5 --iperf-samples 1 --timeout-sec 600 --clean

# 片付け
sudo ./host/teardown_testnet.sh
```

### 外部モードの制約と機能

- ホストネットワークのDHCPサーバーを使用します
- iperf3 スループットテストには、環境変数 `EXTERNAL_IPERF_SERVER` でサーバーIPの明示的な指定が必要です
  - 指定しない場合、iperfテストをスキップします
  - サーバーを起動する場合: `iperf3 -s`
- Plan B（netns内クライアント）は外部モードに対応していません

### 使用例

```bash
# iperf3サーバーIPを指定して実行
make ext-smoke COUNT=2 LEASES_PER_VM=5 IPERF_SAMPLES=1 TIMEOUT_SEC=600 \
  EXTERNAL_DHCP_IFACE=eth0 EXTERNAL_IPERF_SERVER=192.168.1.100
```
- Plan B（netns内クライアント）は外部モードに対応していません
- NAT設定は無視されます（ホストネットワークに直接接続するため）
