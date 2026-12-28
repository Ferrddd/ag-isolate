#!/bin/bash
set -euo pipefail

CACHE_DIR="/agy/cache"
SHARED_BIN_DIR="${CACHE_DIR}/bin"
AGY_BIN="${SHARED_BIN_DIR}/agy"
AGY_VER_FILE="${SHARED_BIN_DIR}/.agy_version"
AGY_PATCH_STAT_FILE="${SHARED_BIN_DIR}/.agy_patched_stat"
AG_DIR="${CACHE_DIR}/ag-bypass"
AG_VER_FILE="${AG_DIR}/.ag_bypass_version"
BYPASS_CFG_STAMP_FILE="/agy/.bypass_cfg_sha256"
HOST_CONFIG_DIR="/agy/host-config"
RUNTIME_BYPASS_CFG="/run/ag-bypass.json"
RELEASES_LATEST_URL="https://github.com/Ferrddd/ag-bypass/releases/latest"
UPDATE_TTL="${AGY_UPDATE_TTL:-21600}"
REMOTE_CHECK_OK=0

export PATH="${SHARED_BIN_DIR}:/root/.local/bin:${PATH}"

prepare_ag_bypass_config() {
    local src_cfg=""
    if [ -f "${HOST_CONFIG_DIR}/ag-bypass.json" ]; then
        src_cfg="${HOST_CONFIG_DIR}/ag-bypass.json"
    elif [ -f "${AG_DIR}/config.json" ]; then
        src_cfg="${AG_DIR}/config.json"
    fi
    [ -n "$src_cfg" ] || return 0

    mkdir -p /run
    local tmp_cfg="${RUNTIME_BYPASS_CFG}.tmp.$$"
    if python3 -c '
import json, sys
src, dst, cache_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, encoding="utf-8") as f:
    data = json.load(f)
if not isinstance(data, dict):
    raise ValueError("config must be a JSON object")
data["max_hosts_ips"] = 1
if isinstance(data.get("healthcheck"), dict):
    data["healthcheck"]["max_hosts_ips"] = 1
if not str(data.get("sni_cache_path") or "").strip():
    data["sni_cache_path"] = cache_path
with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
    f.write("\n")
' "$src_cfg" "$tmp_cfg" "${CACHE_DIR}/sni_cache.json" 2>/dev/null; then
        mv -f "$tmp_cfg" "$RUNTIME_BYPASS_CFG"
        export AG_CONFIG="$RUNTIME_BYPASS_CFG"
    else
        rm -f "$tmp_cfg"
        export AG_CONFIG="$src_cfg"
    fi
}

normalize_ver() {
    local raw="${1:-}"
    if [[ "$raw" =~ ([0-9]+(\.[0-9]+)*) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '0'
    fi
}

version_gt() {
    local v1 v2
    v1="$(normalize_ver "${1:-}")"
    v2="$(normalize_ver "${2:-}")"
    [ "$v1" != "$v2" ] && dpkg --compare-versions "$v1" gt "$v2"
}

get_bin_stat() {
    stat -c '%Y:%s' "$1" 2>/dev/null || true
}

get_file_sha256() {
    [ -f "$1" ] || return 0
    sha256sum "$1" 2>/dev/null | cut -d' ' -f1 || true
}

read_bin_version() {
    local bin_path="$1" meta_file="$2" cur_stat saved_stat saved_ver ver
    [ -x "$bin_path" ] || return 0
    cur_stat="$(get_bin_stat "$bin_path")"
    if [ -n "$cur_stat" ] && [ -f "$meta_file" ]; then
        IFS=' ' read -r saved_stat saved_ver < "$meta_file" || true
        if [ "$cur_stat" = "${saved_stat:-}" ] && [ -n "${saved_ver:-}" ]; then
            printf '%s' "$saved_ver"
            return 0
        fi
    fi
    ver="$("$bin_path" --version 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    if [ -n "$ver" ] && [ -n "$cur_stat" ]; then
        printf '%s %s\n' "$cur_stat" "$ver" > "$meta_file" 2>/dev/null || true
    fi
    printf '%s' "$ver"
}

setup_host_git_and_ssh() {
    local host_gitconfig="${HOST_CONFIG_DIR}/gitconfig"
    if [ -f "$host_gitconfig" ]; then
        if ! git config --system --get-all include.path 2>/dev/null | grep -Fxq "$host_gitconfig"; then
            git config --system --add include.path "$host_gitconfig" 2>/dev/null || true
        fi
    else
        git config --system --unset-all include.path "$host_gitconfig" 2>/dev/null || true
    fi

    local src_key="${HOST_CONFIG_DIR}/ssh/id_ed25519"
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    if [ -f "$src_key" ]; then
        cp -f "$src_key" /root/.ssh/id_ed25519
        chmod 600 /root/.ssh/id_ed25519
        if [ -f "${src_key}.pub" ]; then
            cp -f "${src_key}.pub" /root/.ssh/id_ed25519.pub
            chmod 644 /root/.ssh/id_ed25519.pub
        fi
        cat >/root/.ssh/config <<'EOF'
Host *
    ForwardAgent no
    IdentitiesOnly yes
    IdentityFile /root/.ssh/id_ed25519
    StrictHostKeyChecking accept-new
EOF
        chmod 600 /root/.ssh/config
    else
        rm -f /root/.ssh/id_ed25519 /root/.ssh/id_ed25519.pub /root/.ssh/config
    fi
}

copy_ag_bypass_tree() {
    local src="$1" dst="$2" ver="$3" ver_file="$4"
    mkdir -p "$dst"
    cp -f "${src}/ag" "${dst}/ag"
    chmod +x "${dst}/ag"
    rm -rf "${dst}/core.new"
    cp -rf "${src}/core" "${dst}/core.new"
    rm -rf "${dst}/core"
    mv -f "${dst}/core.new" "${dst}/core"
    if [ ! -f "${dst}/config.json" ] && [ -f "${src}/config.json" ]; then
        cp -f "${src}/config.json" "${dst}/config.json"
    fi
    printf '%s\n' "$ver" > "$ver_file"
}

init_shared_runtime() {
    mkdir -p "$SHARED_BIN_DIR"

    # Миграция старого расположения /agy/cache/agy -> /agy/cache/bin/agy без копирования
    if [ -x "${CACHE_DIR}/agy" ] && [ ! -x "$AGY_BIN" ]; then
        mv -f "${CACHE_DIR}/agy" "$AGY_BIN"
        rm -f "${CACHE_DIR}/.agy_version"
    fi

    local img_agy="/agy/image/agy"
    [ -x "$img_agy" ] || img_agy="/root/.local/bin/agy"
    if [ -x "$img_agy" ]; then
        local img_agy_ver cur_agy_ver
        img_agy_ver="$(read_bin_version "$img_agy" /agy/.image_agy_version)"
        cur_agy_ver="$(read_bin_version "$AGY_BIN" "$AGY_VER_FILE")"
        if [ ! -x "$AGY_BIN" ] || version_gt "$img_agy_ver" "$cur_agy_ver"; then
            echo "[*] Инициализация общего бинарника Antigravity CLI (${img_agy_ver})..."
            local tmp_agy
            tmp_agy="$(mktemp "${SHARED_BIN_DIR}/.agy.XXXXXX")"
            cp -f "$img_agy" "$tmp_agy"
            chmod 755 "$tmp_agy"
            mv -f "$tmp_agy" "$AGY_BIN"
            rm -f "$AGY_VER_FILE" "$AGY_PATCH_STAT_FILE"
            read_bin_version "$AGY_BIN" "$AGY_VER_FILE" >/dev/null
        fi
    fi

    local img_ag="/agy/image/ag-bypass"
    local img_ag_ver_file="/agy/image/.ag_bypass_version"
    if [ ! -d "$img_ag" ]; then
        img_ag="/agy/ag-bypass"
        img_ag_ver_file="/agy/.ag_bypass_version"
    fi
    if [ -f "${img_ag}/ag" ] && [ -d "${img_ag}/core" ]; then
        local img_bver cur_bver="v0.0.0"
        img_bver="$(tr -d '[:space:]' < "$img_ag_ver_file" 2>/dev/null || printf 'v0.0.0')"
        [ -f "$AG_VER_FILE" ] && cur_bver="$(tr -d '[:space:]' < "$AG_VER_FILE" 2>/dev/null || printf 'v0.0.0')"
        if [ ! -f "${AG_DIR}/ag" ] || [ ! -d "${AG_DIR}/core" ] || version_gt "$img_bver" "$cur_bver"; then
            copy_ag_bypass_tree "$img_ag" "$AG_DIR" "$img_bver" "$AG_VER_FILE"
        fi
    fi
}

install_ag_bypass_from_tar() {
    local tag="$1" tmp_dir tmp_src="" extracted archive
    tmp_dir="$(mktemp -d)"
    archive="${tmp_dir}/ag-bypass.tar.gz"
    local asset_url="https://github.com/Ferrddd/ag-bypass/releases/download/${tag}/ag-bypass-linux-macos.tar.gz"
    local src_url="https://github.com/Ferrddd/ag-bypass/archive/refs/tags/${tag}.tar.gz"

    echo "[*] Скачивание ag-bypass ${tag}..."
    if curl -fL --progress-bar --connect-timeout 10 --max-time 60 "$asset_url" -o "$archive"; then
        tar -xzf "$archive" -C "$tmp_dir" || { rm -rf "$tmp_dir"; return 1; }
    elif curl -fL --progress-bar --connect-timeout 10 --max-time 60 "$src_url" -o "$archive"; then
        tmp_src="${tmp_dir}/src"
        mkdir -p "$tmp_src"
        tar -xzf "$archive" --strip-components=1 -C "$tmp_src" || { rm -rf "$tmp_dir"; return 1; }
    else
        rm -rf "$tmp_dir"
        return 1
    fi

    extracted="${tmp_src:-$tmp_dir}"
    if [ ! -f "${extracted}/ag" ] || [ ! -d "${extracted}/core" ]; then
        rm -rf "$tmp_dir"
        return 1
    fi

    copy_ag_bypass_tree "$extracted" "$AG_DIR" "$tag" "$AG_VER_FILE"
    rm -rf "$tmp_dir"
    return 0
}

update_ag_bypass() {
    local cur_ver="v0.0.0"
    if [ -f "${AG_DIR}/ag" ] && [ -d "${AG_DIR}/core" ] && [ -f "$AG_VER_FILE" ]; then
        cur_ver="$(tr -d '[:space:]' < "$AG_VER_FILE")"
    fi

    echo "[*] Проверка обновлений ag-bypass (текущая: ${cur_ver})..."
    local effective_url latest_tag
    effective_url="$(curl -fsSLI --connect-timeout 6 --max-time 10 -o /dev/null -w '%{url_effective}' "$RELEASES_LATEST_URL" 2>/dev/null || true)"
    latest_tag="${effective_url##*/}"
    if [[ "$latest_tag" =~ ^v?[0-9]+(\.[0-9]+)+$ ]]; then
        REMOTE_CHECK_OK=1
        if version_gt "$latest_tag" "$cur_ver"; then
            echo "[*] Найдена новая версия ag-bypass: ${cur_ver} -> ${latest_tag}"
            if install_ag_bypass_from_tar "$latest_tag"; then
                echo "[✓] ag-bypass обновлён до ${latest_tag}."
            else
                echo "[WARN] Не удалось обновить ag-bypass до ${latest_tag}, используется ${cur_ver}."
            fi
        fi
    fi
}

update_agy() {
    [ -x "$AGY_BIN" ] || return 1
    local cur_ver pre_stat post_stat new_ver
    cur_ver="$(read_bin_version "$AGY_BIN" "$AGY_VER_FILE")"
    echo "[*] Проверка обновлений Antigravity CLI (текущая: ${cur_ver:-unknown})..."

    pre_stat="$(get_bin_stat "$AGY_BIN")"
    "$AGY_BIN" update || true
    post_stat="$(get_bin_stat "$AGY_BIN")"

    if [ -n "$post_stat" ] && [ "$pre_stat" != "$post_stat" ]; then
        REMOTE_CHECK_OK=1
        rm -f "$AGY_VER_FILE" "$AGY_PATCH_STAT_FILE"
        new_ver="$(read_bin_version "$AGY_BIN" "$AGY_VER_FILE")"
        echo "[✓] Antigravity CLI обновлён до ${new_ver:-новой версии}."
        return 0
    fi
    return 1
}

ensure_ag_bypass() {
    local force_full="${1:-0}"
    if [ ! -f "${AG_DIR}/ag" ]; then
        echo "[WARN] ${AG_DIR}/ag не найден, обход не активирован."
        return 0
    fi

    prepare_ag_bypass_config

    local cur_stat patched_stat active_cfg_file cur_cfg_sha saved_cfg_sha
    cur_stat="$(get_bin_stat "$AGY_BIN")"
    patched_stat="$(cat "$AGY_PATCH_STAT_FILE" 2>/dev/null || true)"
    active_cfg_file="${AG_CONFIG:-${AG_DIR}/config.json}"
    cur_cfg_sha="$(get_file_sha256 "$active_cfg_file")"
    saved_cfg_sha="$(cat "$BYPASS_CFG_STAMP_FILE" 2>/dev/null || true)"

    if [ -n "$cur_cfg_sha" ] && [ -n "$saved_cfg_sha" ] && [ "$cur_cfg_sha" != "$saved_cfg_sha" ]; then
        echo "[*] Обнаружено изменение конфигурации SNI/DNS, применение новых настроек..."
        force_full=1
    fi

    if [ "$force_full" -eq 0 ] \
        && [ -n "$cur_stat" ] \
        && [ "$cur_stat" = "$patched_stat" ] \
        && { [ -z "$cur_cfg_sha" ] || [ "$cur_cfg_sha" = "$saved_cfg_sha" ]; } \
        && [ -f /etc/profile.d/antigravity.sh ] \
        && grep -q '^# BEGIN AG_BYPASS' /etc/hosts 2>/dev/null; then
        local check_out
        check_out="$(cd "$AG_DIR" && ./ag check 2>&1 || true)"
        [ -n "$check_out" ] && printf '%s\n' "$check_out"
        if printf '%s\n' "$check_out" | grep -qE '\[(HEALTHY|HEALED)\]'; then
            return 0
        fi
        echo "[*] Узел требует повторной инициализации, запуск полного './ag on'..."
    fi

    echo "[*] Активация ag-bypass..."
    if (cd "$AG_DIR" && ./ag on); then
        cur_stat="$(get_bin_stat "$AGY_BIN")"
        if [ -n "$cur_stat" ]; then
            printf '%s\n' "$cur_stat" > "$AGY_PATCH_STAT_FILE" 2>/dev/null || true
        fi
        if [ -n "$cur_cfg_sha" ]; then
            printf '%s\n' "$cur_cfg_sha" > "$BYPASS_CFG_STAMP_FILE" 2>/dev/null || true
        fi
    else
        echo "[WARN] Не удалось активировать ag-bypass."
    fi
    return 0
}

get_healthcheck_interval_sec() {
    local cfg_file="${AG_CONFIG:-${AG_DIR}/config.json}"
    local mins
    mins="$(python3 -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
    hc = d.get("healthcheck") or {}
    m = int(hc.get("interval_minutes") or 2)
    print(m if m >= 1 else 2)
except Exception:
    print(2)
' "$cfg_file" 2>/dev/null || printf '2')"
    [[ "$mins" =~ ^[0-9]+$ ]] || mins=2
    printf '%s' $((mins * 60))
}

start_background_healthcheck() {
    [ -f "${AG_DIR}/ag" ] || return 0
    local pid_file="/run/agy-healthcheck.pid"
    if [ -f "$pid_file" ]; then
        local existing_pid
        existing_pid="$(cat "$pid_file" 2>/dev/null || true)"
        if [ -n "$existing_pid" ] && kill -0 "$existing_pid" 2>/dev/null; then
            return 0
        fi
    fi

    prepare_ag_bypass_config
    local interval_sec
    interval_sec="$(get_healthcheck_interval_sec)"

    (
        exec </dev/null >/dev/null 2>&1 8>&- 9>&-
        trap 'exit 0' TERM INT HUP
        while :; do
            sleep "$interval_sec" &
            wait $! || exit 0
            prepare_ag_bypass_config
            (cd "$AG_DIR" && ./ag check -q) || true
        done
    ) &
    printf '%s\n' "$!" > "$pid_file" 2>/dev/null || true
}

should_check_updates() {
    if [ "${AGY_FORCE_UPDATE:-0}" = "1" ] || [ ! -f "${AG_DIR}/ag" ]; then
        return 0
    fi
    local stamp_file="${CACHE_DIR}/last_update_check"
    [ -f "$stamp_file" ] || return 0
    local now last_ts
    last_ts="$(tr -d '[:space:]' < "$stamp_file" 2>/dev/null || printf '0')"
    [[ "$last_ts" =~ ^[0-9]+$ ]] || return 0
    now="$(date +%s)"
    [ $((now - last_ts)) -ge "$UPDATE_TTL" ]
}

mark_updates_checked() {
    date +%s > "${CACHE_DIR}/last_update_check" 2>/dev/null || true
}

init_container() {
    mkdir -p "$CACHE_DIR"
    setup_host_git_and_ssh

    exec 8>"${CACHE_DIR}/.shared.lock"
    flock 8
    init_shared_runtime
    if should_check_updates; then
        update_ag_bypass || true
        ensure_ag_bypass 0
        if update_agy; then
            echo "[*] Повторный патч обновлённого Antigravity CLI..."
            ensure_ag_bypass 1
        fi
        if [ "$REMOTE_CHECK_OK" -eq 1 ]; then
            mark_updates_checked
        fi
    else
        flock -u 8
        exec 8>&-
        ensure_ag_bypass 0
        start_background_healthcheck
        return 0
    fi
    flock -u 8
    exec 8>&-

    start_background_healthcheck
}

get_boot_token() {
    local ctime="" start_ticks=""
    ctime="$(stat -c '%.9Y' /proc/1 2>/dev/null || stat -c '%Y' /proc/1 2>/dev/null || true)"
    start_ticks="$(sed -n 's/.*) //p' /proc/1/stat 2>/dev/null | awk '{print $20}' 2>/dev/null || true)"
    if [ -n "$ctime" ] || [ -n "$start_ticks" ]; then
        printf '%s:%s' "$ctime" "$start_ticks"
    fi
}

cleanup_stale_runtime() {
    local cur_sid="${AGY_SESSION_ID:-}" f
    rm -f /run/agy-healthcheck.pid "$RUNTIME_BYPASS_CFG"
    if [ -d /run/agy-sessions ]; then
        for f in /run/agy-sessions/*; do
            [ -e "$f" ] || continue
            if [ -n "$cur_sid" ] && [ "$f" = "/run/agy-sessions/${cur_sid}" ]; then
                continue
            fi
            rm -f "$f"
        done
    fi
}

if [ "$#" -eq 0 ]; then
    set -- agy --dangerously-skip-permissions
fi

if [ -n "${AGY_SESSION_ID:-}" ]; then
    mkdir -p /run/agy-sessions
    printf '%s\n' "$$" > "/run/agy-sessions/${AGY_SESSION_ID}"
fi

mkdir -p /run
exec 9>/run/agy-init.lock
flock 9
boot_token="$(get_boot_token)"
cur_boot_token="$(cat /run/agy-initialized 2>/dev/null || true)"
if [ -z "$boot_token" ] || [ "$cur_boot_token" != "$boot_token" ]; then
    cleanup_stale_runtime
    init_container
    printf '%s\n' "${boot_token:-1}" > /run/agy-initialized
elif [ "${AGY_FORCE_UPDATE:-0}" = "1" ]; then
    init_container
else
    setup_host_git_and_ssh
    prepare_ag_bypass_config
fi
flock -u 9
exec 9>&-

if [ -f /etc/profile.d/antigravity.sh ]; then
    # shellcheck disable=SC1091
    . /etc/profile.d/antigravity.sh || true
fi

if [ -n "${AGY_WORKDIR:-}" ] && [ -d "$AGY_WORKDIR" ]; then
    cd "$AGY_WORKDIR"
fi

exec "$@"
