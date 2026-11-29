#!/bin/bash
set -e

AG_DIR="/agy/ag-bypass"
AG_VER_FILE="/agy/.ag_bypass_version"
CACHE_DIR="/agy/cache"
AGY_BIN="/root/.local/bin/agy"
RELEASES_LATEST_URL="https://github.com/Ferrddd/ag-bypass/releases/latest"

version_gt() {
    python3 -c '
import re, sys
def parse(v):
    nums = [int(x) for x in re.findall(r"\d+", v or "")]
    return tuple(nums) if nums else (0,)
sys.exit(0 if parse(sys.argv[1]) > parse(sys.argv[2]) else 1)
' "$1" "$2"
}

install_ag_bypass_from_tar() {
    local tag="$1"
    local tmp_dir tmp_src="" extracted
    tmp_dir="$(mktemp -d)"
    local archive="${tmp_dir}/ag-bypass.tar.gz"
    local asset_url="https://github.com/Ferrddd/ag-bypass/releases/download/${tag}/ag-bypass-linux-macos.tar.gz"
    local src_url="https://github.com/Ferrddd/ag-bypass/archive/refs/tags/${tag}.tar.gz"

    if curl -fsSL --connect-timeout 5 --max-time 20 "$asset_url" -o "$archive" 2>/dev/null; then
        tar -xzf "$archive" -C "$tmp_dir"
    elif curl -fsSL --connect-timeout 5 --max-time 20 "$src_url" -o "$archive" 2>/dev/null; then
        tmp_src="${tmp_dir}/src"
        mkdir -p "$tmp_src"
        tar -xzf "$archive" --strip-components=1 -C "$tmp_src"
    else
        rm -rf "$tmp_dir"
        return 1
    fi

    extracted="${tmp_src:-$tmp_dir}"
    if [ ! -f "${extracted}/ag" ] || [ ! -d "${extracted}/core" ]; then
        rm -rf "$tmp_dir"
        return 1
    fi

    cp -f "${extracted}/ag" "${AG_DIR}/ag"
    chmod +x "${AG_DIR}/ag"
    rm -rf "${AG_DIR}/core"
    cp -rf "${extracted}/core" "${AG_DIR}/core"
    if [ ! -f "${AG_DIR}/config.json" ] && [ -f "${extracted}/config.json" ]; then
        cp -f "${extracted}/config.json" "${AG_DIR}/config.json"
    fi
    printf '%s\n' "$tag" > "$AG_VER_FILE"

    if [ -d "$CACHE_DIR" ]; then
        mkdir -p "${CACHE_DIR}/ag-bypass"
        cp -f "${AG_DIR}/ag" "${CACHE_DIR}/ag-bypass/ag"
        rm -rf "${CACHE_DIR}/ag-bypass/core"
        cp -rf "${AG_DIR}/core" "${CACHE_DIR}/ag-bypass/core"
        printf '%s\n' "$tag" > "${CACHE_DIR}/ag-bypass/.ag_bypass_version"
    fi

    rm -rf "$tmp_dir"
    return 0
}

update_ag_bypass() {
    local cur_ver="v0.0.0"
    if [ -f "$AG_VER_FILE" ]; then
        cur_ver="$(tr -d '[:space:]' < "$AG_VER_FILE")"
    fi

    if [ -f "${CACHE_DIR}/ag-bypass/.ag_bypass_version" ] && [ -f "${CACHE_DIR}/ag-bypass/ag" ] && [ -d "${CACHE_DIR}/ag-bypass/core" ]; then
        local cached_ver
        cached_ver="$(tr -d '[:space:]' < "${CACHE_DIR}/ag-bypass/.ag_bypass_version")"
        if version_gt "$cached_ver" "$cur_ver"; then
            cp -f "${CACHE_DIR}/ag-bypass/ag" "${AG_DIR}/ag"
            chmod +x "${AG_DIR}/ag"
            rm -rf "${AG_DIR}/core"
            cp -rf "${CACHE_DIR}/ag-bypass/core" "${AG_DIR}/core"
            printf '%s\n' "$cached_ver" > "$AG_VER_FILE"
            cur_ver="$cached_ver"
        fi
    fi

    local effective_url latest_tag
    effective_url="$(curl -fsSLI --connect-timeout 3 --max-time 5 -o /dev/null -w '%{url_effective}' "$RELEASES_LATEST_URL" 2>/dev/null || true)"
    latest_tag="${effective_url##*/}"
    if [[ "$latest_tag" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] && version_gt "$latest_tag" "$cur_ver"; then
        echo "[*] Найдена новая версия ag-bypass: ${cur_ver} -> ${latest_tag}, обновление..."
        if install_ag_bypass_from_tar "$latest_tag"; then
            echo "[✓] ag-bypass обновлён до ${latest_tag}."
        else
            echo "[WARN] Не удалось обновить ag-bypass до ${latest_tag}, используется ${cur_ver}."
        fi
    fi
}

restore_cached_agy() {
    if [ -x "${CACHE_DIR}/agy" ] && [ -x "$AGY_BIN" ]; then
        local cur_agy cached_agy
        cur_agy="$("$AGY_BIN" --version 2>/dev/null | head -n1 || true)"
        cached_agy="$("${CACHE_DIR}/agy" --version 2>/dev/null | head -n1 || true)"
        if [ -n "$cached_agy" ] && version_gt "$cached_agy" "$cur_agy"; then
            cp -f "${CACHE_DIR}/agy" "${AGY_BIN}.tmp"
            chmod +x "${AGY_BIN}.tmp"
            mv -f "${AGY_BIN}.tmp" "$AGY_BIN"
        fi
    fi
}

update_agy() {
    [ -x "$AGY_BIN" ] || return 1
    local pre_hash post_hash
    pre_hash="$(sha256sum "$AGY_BIN" | awk '{print $1}')"
    echo "[*] Проверка обновлений Antigravity CLI..."
    "$AGY_BIN" update || true
    post_hash="$(sha256sum "$AGY_BIN" | awk '{print $1}')"
    if [ "$pre_hash" != "$post_hash" ]; then
        if [ -d "$CACHE_DIR" ]; then
            cp -f "$AGY_BIN" "${CACHE_DIR}/agy.tmp"
            chmod +x "${CACHE_DIR}/agy.tmp"
            mv -f "${CACHE_DIR}/agy.tmp" "${CACHE_DIR}/agy"
        fi
        return 0
    fi
    return 1
}

# 1. Проверка и автообновление ag-bypass, восстановление кэша agy и активация обхода
restore_cached_agy || true

if [ -d "$AG_DIR" ]; then
    update_ag_bypass || true
    echo "[*] Активация ag-bypass..."
    cd "$AG_DIR"
    ./ag on || true
    cd /workspace
fi

# 2. Проверка обновлений Antigravity CLI и повторный патч при обновлении бинарника
if update_agy; then
    if [ -d "$AG_DIR" ]; then
        echo "[*] Повторный патч обновлённого Antigravity CLI..."
        cd "$AG_DIR"
        ./ag on || true
        cd /workspace
    fi
fi

if [ -f /etc/profile.d/antigravity.sh ]; then
    # shellcheck disable=SC1091
    . /etc/profile.d/antigravity.sh || true
fi

# Передача управления команде (по умолчанию agy --dangerously-skip-permissions)
exec "$@"
