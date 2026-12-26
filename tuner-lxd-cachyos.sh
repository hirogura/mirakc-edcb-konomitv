#!/bin/bash
# =============================================================
# KonomiTV LXD セットアップスクリプト (ホスト側・CachyOS/Arch用)
# オリジナル tuner-lxd.sh (Ubuntu用) を CachyOS 向けに修正したもの。
# 主な差分:
#   - snap linger チェックを廃止し、pacman による前提パッケージ導入に置換
#   - px4_drv の .deb + apt 導入を、ソースtarball + DKMS 導入に置換
#     (CachyOS/Arch には .deb が使えないため。ファームウェア・udev rules は
#      DKMS の POST_INSTALL で自動導入される)
#   - grep -oP を使わず sed で USB ID を抽出 (grep -P 非依存)
# コンテナ側 (Ubuntu) の手順はオリジナルと同一。
#
# 利用方法:
#   bash tuner-lxd-cachyos.sh
# =============================================================
set -euo pipefail

MOUNT_PATH="/opt/lxd-data"
# チューナードライバ(ソースtarball) のダウンロードキャッシュ先 (ローカル保持のみ・push しない)
DRIVER_DIR="/opt/lxd-data/konomitv-backup"

# GitHub リポジトリ (環境変数で上書き可能)
REPO_OWNER="${REPO_OWNER:-hirogura}"
REPO_NAME="${REPO_NAME:-mirakc-edcb-konomitv}"
REPO_BRANCH="${REPO_BRANCH:-main}"
REPO_RAW="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"
INSTALL_SCRIPT_URL="${REPO_RAW}/install-mirakc-edcb-konomitv.sh"

# ============================================================
# ユーティリティ
# ============================================================
ask_yn() {
    local prompt="$1"
    local default="${2:-Y}"
    local hint
    if [ "$default" = "Y" ]; then
        hint="Y/n"
    else
        hint="y/N"
    fi
    while true; do
        read -rp "${prompt} [${hint}]: " ans
        ans="${ans:-$default}"
        case "${ans,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *) echo "  y または n で答えてください。" ;;
        esac
    done
}

# ============================================================
# 0. 前提パッケージの確認 (CachyOS/Arch用・snap linger の代わり)
# ============================================================
echo "=== 前提パッケージの確認 (pacman) ==="
if ! command -v pacman &>/dev/null; then
    echo "ERROR: pacman が見つかりません。このスクリプトは CachyOS/Arch 系専用です。"
    echo "  Ubuntu の場合は tuner-lxd.sh を使ってください。"
    exit 1
fi
sudo pacman -S --needed --noconfirm base-devel dkms git curl usbutils unzip wget clang llvm lld
if [ ! -d "/lib/modules/$(uname -r)/build" ]; then
    echo "WARNING: 現在のカーネル ($(uname -r)) に対応するヘッダが見つかりません。"
    echo "  CachyOS の標準カーネルなら以下で導入できます:"
    echo "    sudo pacman -S --needed linux-cachyos-headers"
    echo "  LTS カーネルなら linux-cachyos-lts-headers、linux-zen なら linux-zen-headers 等、"
    echo "  使用中のカーネルに合った *-headers を導入してください。"
    if ask_yn "linux-cachyos-headers を今すぐインストールしますか？" "N"; then
        sudo pacman -S --needed --noconfirm linux-cachyos-headers
    else
        echo "  ヘッダなしではドライバのビルドができません。中断します。"
        exit 1
    fi
fi
echo ""

# スナップショット作成 (Incus は snapshot create、LXD は snapshot)
snapshot_container() {
    if command -v incus >/dev/null 2>&1; then
        lxc snapshot create "$1" "$2"
    else
        lxc snapshot "$1" "$2"
    fi
}

# ============================================================
# 1. チューナードライバのインストール (ソース + DKMS)
# ============================================================

if ask_yn "チューナードライバ (px4_drv) をインストールしますか？"; then
    echo ""
    echo "=== チューナードライバのインストール (DKMS) ==="
    mkdir -p "$DRIVER_DIR"

    echo "  最新バージョンを確認中..."
    DRIVER_VERSION=$(curl -s https://api.github.com/repos/tsukumijima/px4_drv/releases/latest | grep '"tag_name"' | sed 's/.*"v\([^"]*\)".*/\1/')
    if [ -z "$DRIVER_VERSION" ]; then
        echo "ERROR: 最新バージョンの取得に失敗しました。ネットワークを確認してください。"
        exit 1
    fi
    DRIVER_TARBALL="${DRIVER_DIR}/px4_drv-v${DRIVER_VERSION}.tar.gz"
    DRIVER_URL="https://github.com/tsukumijima/px4_drv/archive/refs/tags/v${DRIVER_VERSION}.tar.gz"
    SRC_DIR="/usr/src/px4_drv-${DRIVER_VERSION}"
    echo "  ネット上の最新版: $(basename "$DRIVER_TARBALL")"

    EXISTING_TARBALL=$(ls "${DRIVER_DIR}"/px4_drv-v*.tar.gz 2>/dev/null | head -n1 || true)

    if [ -n "$EXISTING_TARBALL" ]; then
        echo "  ダウンロード済みのドライバが見つかりました: $(basename "$EXISTING_TARBALL")"
        if [ "$EXISTING_TARBALL" = "$DRIVER_TARBALL" ]; then
            echo "  → ローカルのファイルは最新バージョンと一致しています。"
            if ask_yn "ダウンロード済みの$(basename "$EXISTING_TARBALL")を使用しますか？"; then
                : # DRIVER_TARBALL は既に正しい値（ローカルと同じパス）なのでそのまま使用
            else
                echo "  再ダウンロードします..."
                curl -L -o "${DRIVER_TARBALL}" "${DRIVER_URL}"
                chmod 644 "${DRIVER_TARBALL}"
            fi
        else
            echo "  → ネット上に新しいバージョン ($(basename "$DRIVER_TARBALL")) が公開されています。"
            if ask_yn "新しいバージョンをネットから取得しますか？（いいえの場合は古いローカル版を使用）"; then
                curl -L -o "${DRIVER_TARBALL}" "${DRIVER_URL}"
                chmod 644 "${DRIVER_TARBALL}"
            else
                echo "  ローカルの旧バージョンを使用します: $(basename "$EXISTING_TARBALL")"
                DRIVER_TARBALL="$EXISTING_TARBALL"
                DRIVER_VERSION=$(basename "$DRIVER_TARBALL" | sed 's/^px4_drv-v\(.*\)\.tar\.gz$/\1/')
                SRC_DIR="/usr/src/px4_drv-${DRIVER_VERSION}"
            fi
        fi
    else
        echo "  ローカルにファイルが無いため、ネットから取得します。"
        curl -L -o "${DRIVER_TARBALL}" "${DRIVER_URL}"
        chmod 644 "${DRIVER_TARBALL}"
    fi

    echo "  ソースを ${SRC_DIR} に展開中..."
    WORK_DIR=$(mktemp -d)
    tar -xzf "$DRIVER_TARBALL" -C "$WORK_DIR"
    # tarball 内のトップディレクトリ名は px4_drv-<version> のはず。念のため検出する
    EXTRACTED_DIR=$(ls -d "$WORK_DIR"/px4_drv-* 2>/dev/null | head -n1 || true)
    if [ -z "$EXTRACTED_DIR" ]; then
        echo "ERROR: tarball 内に px4_drv-* ディレクトリが見つかりません。"
        rm -rf "$WORK_DIR"
        exit 1
    fi

    # 既存の px4_drv (別バージョン含む) が DKMS 登録済みなら外す
    INSTALLED_VERSIONS=$(dkms status 2>/dev/null | sed -n 's|^px4_drv/\([^, :]*\).*|\1|p' | sort -u || true)
    for v in $INSTALLED_VERSIONS; do
        echo "  既存の px4_drv/${v} を DKMS から外します..."
        sudo dkms remove "px4_drv/${v}" --all || true
        if [ "$v" != "$DRIVER_VERSION" ]; then
            sudo rm -rf "/usr/src/px4_drv-${v}"
        fi
    done
    sudo rm -rf "$SRC_DIR"
    sudo cp -a "$EXTRACTED_DIR" "$SRC_DIR"
    rm -rf "$WORK_DIR"

    # CachyOS の標準カーネルは clang + LTO でビルドされているため、
    # そのまま make すると gcc が clang 専用フラグを解釈できず失敗する。
    # clang ビルドのカーネル相手には LLVM=1 を付けてビルドさせる。
    # (実機検証: 素の make は -mretpoline-external-thunk 等で失敗、
    #  LLVM=1 では px4_drv.ko が正常にビルドできることを確認済み)
    if grep -q "clang" /proc/version; then
        echo "  clang ビルドのカーネルを検出: dkms.conf に LLVM=1 を追加します..."
        sudo sed -i 's|make KVER=${kernelver}|make KVER=${kernelver} LLVM=1|' "$SRC_DIR/dkms.conf"
        grep "^MAKE=" "$SRC_DIR/dkms.conf"
    fi

    echo "  DKMS に登録・ビルド中 (数分かかる場合があります)..."
    sudo dkms add "px4_drv/${DRIVER_VERSION}"
    sudo dkms install "px4_drv/${DRIVER_VERSION}"
    sudo udevadm control --reload-rules 2>/dev/null || true
    sudo udevadm trigger 2>/dev/null || true
    sudo modprobe -r px4_drv 2>/dev/null || true
    sudo modprobe px4_drv
    echo "  ドライバ インストール完了 (px4_drv ${DRIVER_VERSION})"
    echo "  削除する場合: sudo dkms remove px4_drv/${DRIVER_VERSION} --all && sudo rm -rf ${SRC_DIR} && sudo modprobe -r px4_drv"
else
    echo "  ドライバインストールをスキップします"
fi
echo ""

# ============================================================
# 2. コンテナ名の入力
# ============================================================
read -rp "作成するLXDコンテナ名を入力してください [konomitv]: " CONTAINER
CONTAINER="${CONTAINER:-konomitv}"
echo "  コンテナ名: ${CONTAINER}"
echo ""

# ============================================================
# 3. Tailscale authkey の入力
# ============================================================
if ask_yn "Tailscale の authkey がありますか？"; then
    read -rsp "authkey を入力してください（tskeyから入力。入力は非表示）: " TS_AUTHKEY
    echo ""
    USE_TS_AUTHKEY=true
else
    USE_TS_AUTHKEY=false
fi
echo ""

# ============================================================
# 4. コンテナ作成・マウント・ID マッピング
# ============================================================
echo "=== コンテナ '${CONTAINER}' を作成 ==="
if lxc info "$CONTAINER" &>/dev/null; then
    echo "  コンテナは既に存在します"
else
    # Incus には ubuntu: リモートが無いため images: リモートを使う
    if command -v incus >/dev/null 2>&1; then
        lxc launch images:ubuntu/26.04 "$CONTAINER"
    else
        lxc launch ubuntu:26.04 "$CONTAINER"
    fi
fi

echo ""
echo "=== ${MOUNT_PATH} の確認・作成 ==="
if [ ! -d "$MOUNT_PATH" ]; then
    sudo mkdir -p "$MOUNT_PATH"
    echo "  ${MOUNT_PATH} を作成しました"
else
    echo "  ${MOUNT_PATH} は既に存在します"
fi

TV_DIR="${MOUNT_PATH}/tv"
if [ ! -d "$TV_DIR" ]; then
    sudo mkdir -p "$TV_DIR"
    echo "  ${TV_DIR} を作成しました"
else
    echo "  ${TV_DIR} は既に存在します"
fi
sudo chown 1000:1000 "$TV_DIR"
sudo chmod 755 "$TV_DIR"
echo "  録画フォルダ所有者: 1000:1000  パーミッション: 755"

echo ""
echo "=== ホストの ${MOUNT_PATH} をコンテナにマウント ==="
if lxc config device show "$CONTAINER" 2>/dev/null | grep -q "opt-lxd-data"; then
    echo "  opt-lxd-data は登録済み"
else
    lxc config device add "$CONTAINER" opt-lxd-data disk source="$MOUNT_PATH" path="$MOUNT_PATH"
fi

echo ""
echo "=== ID マッピング設定 ==="
lxc config set "$CONTAINER" raw.idmap "both 1000 1000"

echo ""
echo "=== コンテナを再起動 ==="
lxc restart "$CONTAINER"
sleep 3

# ============================================================
# 5. コンテナ内セットアップ (apt / sudo / Tailscale)
#    ※コンテナは Ubuntu のため apt のまま (ホストの pacman とは無関係)
# ============================================================
echo ""
echo "=== コンテナ内セットアップ ==="
lxc exec "${CONTAINER}" -- bash -euo pipefail << 'INNER'
apt update
apt upgrade -y
apt install -y curl sudo
curl -fsSL https://tailscale.com/install.sh | sh
INNER

# ============================================================
# 6. Tailscale 起動
# ============================================================
echo ""
echo "=== Tailscale を起動 ==="
if [ "$USE_TS_AUTHKEY" = true ]; then
    lxc exec "${CONTAINER}" -- tailscale up --authkey="${TS_AUTHKEY}"
else
    echo "  authkeyがないため、手動認証を行ってください。"
    lxc exec "${CONTAINER}" -- tailscale up || true
fi
TS_IP=$(lxc exec "${CONTAINER}" -- tailscale ip -4 2>/dev/null || echo "取得中...")
echo "  Tailscale IP: ${TS_IP}"

# ============================================================
# 7. TailscaleOK スナップショット
# ============================================================
echo ""
if ask_yn "スナップショット 'TailscaleOK' を作成しますか？"; then
    echo "=== コンテナを停止中 ==="
    lxc stop "${CONTAINER}"
    echo "=== スナップショット 'TailscaleOK' を作成中 ==="
    snapshot_container "${CONTAINER}" TailscaleOK
    echo "  スナップショット 'TailscaleOK' を作成しました"
    echo "=== コンテナを起動中 ==="
    lxc start "${CONTAINER}"
    sleep 3
fi

# ============================================================
# 8. USB チューナーパススルー
# ============================================================
DO_TUNER_PASS=false
if ask_yn "USB チューナーをコンテナにパススルーしますか？"; then
    DO_TUNER_PASS=true

    echo ""
    echo "=== USB チューナーを検出中 ==="
    LSUSB_LINE=$(lsusb | grep -i "ISDBT2056" || true)
    if [ -z "$LSUSB_LINE" ]; then
        echo "  警告: ISDBT2056 デバイスが見つかりません。パススルーをスキップします。"
        DO_TUNER_PASS=false
    else
        echo "  検出: $LSUSB_LINE"
        IDS=$(echo "$LSUSB_LINE" | sed -n 's/.*ID \([0-9a-fA-F]\{4\}:[0-9a-fA-F]\{4\}\).*/\1/p')
        VENDOR_ID=$(echo "$IDS" | cut -d: -f1)
        PRODUCT_ID=$(echo "$IDS" | cut -d: -f2)
        echo "  vendorid : $VENDOR_ID"
        echo "  productid: $PRODUCT_ID"

        if lxc config device show "$CONTAINER" 2>/dev/null | grep -q "usb-tuner"; then
            echo "  usb-tuner は登録済みのため上書きします"
            lxc config device remove "$CONTAINER" usb-tuner
        fi
        lxc config device add "$CONTAINER" usb-tuner usb \
            vendorid="$VENDOR_ID" \
            productid="$PRODUCT_ID"
        echo "  usb-tuner を追加しました"

        echo ""
        echo "=== isdb2056video デバイスを検出中 ==="
        ISDB_DEVS=$(ls /dev/isdb2056video* 2>/dev/null || true)
        if [ -z "$ISDB_DEVS" ]; then
            echo "  警告: /dev/isdb2056video* が見つかりません。スキップします。"
        else
            IDX=0
            for DEV in $ISDB_DEVS; do
                NAME="isdb2056-${IDX}"
                echo "  追加: $DEV ($NAME)"
                if lxc config device show "$CONTAINER" 2>/dev/null | grep -q "^${NAME}:"; then
                    lxc config device remove "$CONTAINER" "$NAME"
                fi
                lxc config device add "$CONTAINER" "$NAME" unix-char \
                    source="$DEV" path="$DEV"
                IDX=$(( IDX + 1 ))
            done
        fi
    fi
fi

# ============================================================
# 9. コンテナ内チューナー確認
# ============================================================
if [ "$DO_TUNER_PASS" = true ]; then
    echo ""
    echo "=== コンテナ内チューナー確認 ==="
    lxc exec "${CONTAINER}" -- bash -c '
        ISDB_DEVS=$(ls /dev/isdb2056video* 2>/dev/null || true)
        if [ -z "$ISDB_DEVS" ]; then
            echo "  NG: /dev/isdb2056video* が見つかりません"
        else
            for DEV in $ISDB_DEVS; do
                chmod 666 "$DEV" 2>/dev/null
                echo "  OK: $DEV"
            done
        fi
    '
fi

# ============================================================
# 10. TunerOK スナップショット
# ============================================================
echo ""
if ask_yn "スナップショット 'TunerOK' を作成しますか？"; then
    echo "=== コンテナを停止中 ==="
    lxc stop "${CONTAINER}"
    echo "=== スナップショット 'TunerOK' を作成中 ==="
    snapshot_container "${CONTAINER}" TunerOK
    echo "  スナップショット 'TunerOK' を作成しました"
    echo "=== コンテナを起動中 ==="
    lxc start "${CONTAINER}"
    sleep 3
fi

# ============================================================
# 11. インストールスクリプトを GitHub から取得して実行
# ============================================================
echo ""
echo "=== インストールスクリプトを GitHub から取得中 ==="
echo "  取得元: $INSTALL_SCRIPT_URL"
if ! lxc exec "${CONTAINER}" -- bash -s -- "$INSTALL_SCRIPT_URL" << 'FETCH'
set -e
URL="$1"
curl -fsSL -o /root/install-mirakc-edcb-konomitv.sh "$URL"
chmod +x /root/install-mirakc-edcb-konomitv.sh
echo "  取得完了: /root/install-mirakc-edcb-konomitv.sh"
FETCH
then
    echo "ERROR: インストールスクリプトの取得に失敗しました。"
    echo "  ネットワーク・GitHub への接続を確認してください。"
    echo "  手動で取得する場合:"
    echo "    lxc exec ${CONTAINER} -- curl -fsSL -o /root/install-mirakc-edcb-konomitv.sh $INSTALL_SCRIPT_URL"
    echo "    lxc exec ${CONTAINER} -- chmod +x /root/install-mirakc-edcb-konomitv.sh"
fi

echo ""
if ask_yn "取得したインストールスクリプトを今すぐ実行しますか？"; then
    echo "=== インストールスクリプトを実行中 ==="
    echo "  (B-CASキーの貼り付けなど、対話式の入力が必要です)"
    if lxc exec "${CONTAINER}" -- bash /root/install-mirakc-edcb-konomitv.sh; then
        echo ""
        echo "=== インストールスクリプトが正常に完了しました ==="
    else
        echo ""
        echo "WARNING: インストールスクリプトがエラーで終了しました。"
        echo "  コンテナ内で再実行できます:"
        echo "    lxc exec ${CONTAINER} -- bash /root/install-mirakc-edcb-konomitv.sh"
    fi
    echo ""
    echo "コンテナ内に入るには: lxc exec ${CONTAINER} bash"
else
    echo "コンテナ内でシェルを開始します。"
    echo "インストールスクリプトを実行してください:"
    echo "  bash ~/install-mirakc-edcb-konomitv.sh"
    echo ""
    exec lxc exec "${CONTAINER}" -- bash
fi
