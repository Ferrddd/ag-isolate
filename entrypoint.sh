#!/bin/bash
set -e

AG_DIR="/agy/ag-bypass"
AG_VER_FILE="/agy/.ag_bypass_version"
CACHE_DIR="/agy/cache"
AGY_BIN="/root/.local/bin/agy"
RELEASES_LATEST_URL="https://github.com/Ferrddd/ag-bypass/releases/latest"
AGY_BASE_URL="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app"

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

    echo "[*] Скачивание ag-bypass ${tag}..."
    if curl -fL --progress-bar --connect-timeout 10 --max-time 60 "$asset_url" -o "$archive"; then
        tar -xzf "$archive" -C "$tmp_dir"
    else
        echo "[*] Архив релиза недоступен, скачивание исходников ${tag}..."
        if curl -fL --progress-bar --connect-timeout 10 --max-time 60 "$src_url" -o "$archive"; then
            tmp_src="${tmp_dir}/src"
            mkdir -p "$tmp_src"
            tar -xzf "$archive" --strip-components=1 -C "$tmp_src"
        else
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    extracted="${tmp_src:-$tmp_dir}"
    if [ ! -f "${extracted}/ag" ] || [ ! -d "${extracted}/core" ]; then
        rm -rf "$tmp_dir"
        return 1
    fi

    mkdir -p "$AG_DIR"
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
        if [ -f "${AG_DIR}/config.json" ]; then
            cp -f "${AG_DIR}/config.json" "${CACHE_DIR}/ag-bypass/config.json"
        fi
        printf '%s\n' "$tag" > "${CACHE_DIR}/ag-bypass/.ag_bypass_version"
    fi

    rm -rf "$tmp_dir"
    return 0
}

update_ag_bypass() {
    local cur_ver="v0.0.0"
    if [ -f "${AG_DIR}/ag" ] && [ -d "${AG_DIR}/core" ] && [ -f "$AG_VER_FILE" ]; then
        cur_ver="$(tr -d '[:space:]' < "$AG_VER_FILE")"
    fi

    if [ -f "${CACHE_DIR}/ag-bypass/.ag_bypass_version" ] && [ -f "${CACHE_DIR}/ag-bypass/ag" ] && [ -d "${CACHE_DIR}/ag-bypass/core" ]; then
        local cached_ver
        cached_ver="$(tr -d '[:space:]' < "${CACHE_DIR}/ag-bypass/.ag_bypass_version")"
        if version_gt "$cached_ver" "$cur_ver"; then
            echo "[*] Восстановление ag-bypass (${cached_ver}) из кэша..."
            mkdir -p "$AG_DIR"
            cp -f "${CACHE_DIR}/ag-bypass/ag" "${AG_DIR}/ag"
            chmod +x "${AG_DIR}/ag"
            rm -rf "${AG_DIR}/core"
            cp -rf "${CACHE_DIR}/ag-bypass/core" "${AG_DIR}/core"
            if [ ! -f "${AG_DIR}/config.json" ] && [ -f "${CACHE_DIR}/ag-bypass/config.json" ]; then
                cp -f "${CACHE_DIR}/ag-bypass/config.json" "${AG_DIR}/config.json"
            fi
            printf '%s\n' "$cached_ver" > "$AG_VER_FILE"
            cur_ver="$cached_ver"
        fi
    fi

    echo "[*] Проверка обновлений ag-bypass (текущая: ${cur_ver})..."
    local effective_url latest_tag
    effective_url="$(curl -fsSLI --connect-timeout 8 --max-time 12 -o /dev/null -w '%{url_effective}' "$RELEASES_LATEST_URL" 2>/dev/null || true)"
    latest_tag="${effective_url##*/}"
    if [[ "$latest_tag" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] && version_gt "$latest_tag" "$cur_ver"; then
        echo "[*] Найдена новая версия ag-bypass: ${cur_ver} -> ${latest_tag}"
        if install_ag_bypass_from_tar "$latest_tag"; then
            echo "[✓] ag-bypass обновлён до ${latest_tag}."
        else
            echo "[WARN] Не удалось обновить ag-bypass до ${latest_tag}, используется ${cur_ver}."
        fi
    elif [ ! -f "${AG_DIR}/ag" ]; then
        echo "[WARN] ag-bypass отсутствует; попытка загрузки v1.0.6..."
        install_ag_bypass_from_tar "v1.0.6" || true
    fi
}

restore_cached_agy() {
    if [ -x "${CACHE_DIR}/agy" ] && [ -x "$AGY_BIN" ]; then
        local cur_agy cached_agy
        cur_agy="$("$AGY_BIN" --version 2>/dev/null | head -n1 || true)"
        cached_agy="$("${CACHE_DIR}/agy" --version 2>/dev/null | head -n1 || true)"
        if [ -n "$cached_agy" ] && version_gt "$cached_agy" "$cur_agy"; then
            echo "[*] Восстановление Antigravity CLI ${cached_agy} из кэша..."
            cp -f "${CACHE_DIR}/agy" "${AGY_BIN}.tmp"
            chmod +x "${AGY_BIN}.tmp"
            mv -f "${AGY_BIN}.tmp" "$AGY_BIN"
        fi
    fi
}

_detect_agy_platform() {
    local arch="amd64"
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        arm64|aarch64) arch="arm64" ;;
    esac
    if [ -f /lib/libc.musl-x86_64.so.1 ] || [ -f /lib/libc.musl-aarch64.so.1 ] || ldd /bin/ls 2>&1 | grep -q musl; then
        echo "linux_${arch}_musl"
    else
        echo "linux_${arch}"
    fi
}

update_agy() {
    [ -x "$AGY_BIN" ] || return 1
    local cur_ver manifest_url manifest_json platform
    cur_ver="$("$AGY_BIN" --version 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    platform="$(_detect_agy_platform)"
    manifest_url="${AGY_BASE_URL}/manifests/${platform}.json"

    echo "[*] Проверка обновлений Antigravity CLI (текущая: ${cur_ver:-unknown})..."
    manifest_json="$(curl -fsSL --connect-timeout 5 --max-time 10 "$manifest_url" 2>/dev/null || true)"

    if [ -n "$manifest_json" ]; then
        local parsed new_ver dl_url expected_sha512
        parsed="$(python3 -c '
import json, sys
try:
    d = json.loads(sys.argv[1])
    print(d.get("version", ""))
    print(d.get("url", ""))
    print(d.get("sha512", ""))
except Exception:
    pass
' "$manifest_json" 2>/dev/null || true)"
        new_ver="$(printf '%s\n' "$parsed" | sed -n '1p')"
        dl_url="$(printf '%s\n' "$parsed" | sed -n '2p')"
        expected_sha512="$(printf '%s\n' "$parsed" | sed -n '3p')"

        if [ -n "$new_ver" ] && [ -n "$dl_url" ] && [ -n "$expected_sha512" ]; then
            if ! version_gt "$new_ver" "$cur_ver"; then
                echo "[✓] Antigravity CLI актуален (${cur_ver})."
                return 1
            fi

            echo "[*] Найдено обновление Antigravity CLI: ${cur_ver} -> ${new_ver}"
            local tmp_dir payload new_bin actual_sha512
            tmp_dir="$(mktemp -d)"
            payload="${tmp_dir}/agy_payload"
            echo "[*] Скачивание Antigravity CLI ${new_ver}..."
            if ! curl -fL --progress-bar --connect-timeout 10 --speed-time 30 --speed-limit 1024 --max-time 300 "$dl_url" -o "$payload"; then
                echo "[WARN] Ошибка скачивания Antigravity CLI ${new_ver}, остаётся ${cur_ver}."
                rm -rf "$tmp_dir"
                return 1
            fi

            echo "[*] Проверка контрольной суммы SHA-512..."
            actual_sha512="$(sha512sum "$payload" | cut -d' ' -f1 || true)"
            if [ "$actual_sha512" != "$expected_sha512" ]; then
                echo "[WARN] Контрольная сумма Antigravity CLI не совпала, обновление отменено."
                rm -rf "$tmp_dir"
                return 1
            fi

            if [[ "$dl_url" == *.tar.gz* ]]; then
                echo "[*] Распаковка Antigravity CLI..."
                mkdir -p "${tmp_dir}/ext"
                tar -xzf "$payload" -C "${tmp_dir}/ext"
                new_bin="$(find "${tmp_dir}/ext" -maxdepth 2 -type f \( -name antigravity -o -name agy \) | head -n1 || true)"
            else
                new_bin="$payload"
            fi

            if [ -z "$new_bin" ] || [ ! -f "$new_bin" ]; then
                echo "[WARN] Не найден бинарник в пакете обновления Antigravity CLI."
                rm -rf "$tmp_dir"
                return 1
            fi

            chmod +x "$new_bin"
            if [ -d "$CACHE_DIR" ]; then
                cp -f "$new_bin" "${CACHE_DIR}/agy.tmp"
                chmod +x "${CACHE_DIR}/agy.tmp"
                mv -f "${CACHE_DIR}/agy.tmp" "${CACHE_DIR}/agy"
            fi
            cp -f "$new_bin" "${AGY_BIN}.tmp"
            chmod +x "${AGY_BIN}.tmp"
            mv -f "${AGY_BIN}.tmp" "$AGY_BIN"
            rm -rf "$tmp_dir"
            echo "[✓] Antigravity CLI обновлён до ${new_ver}."
            return 0
        fi
    fi

    # Fallback: встроенный апдейтер, если манифест недоступен
    echo "[*] Манифест недоступен, запуск 'agy update'..."
    local pre_hash post_hash
    pre_hash="$(sha256sum "$AGY_BIN" | awk '{print $1}')"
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

# 1. Восстановление кэша agy, установка/автообновление ag-bypass и активация обхода
restore_cached_agy || true

mkdir -p "$AG_DIR"
update_ag_bypass || true
if [ -f "${AG_DIR}/ag" ]; then
    echo "[*] Активация ag-bypass..."
    cd "$AG_DIR"
    ./ag on || true
    cd /workspace
else
    echo "[WARN] ${AG_DIR}/ag не найден, обход не активирован."
fi

# 2. Проверка обновлений Antigravity CLI (с progress bar) и повторный патч при обновлении бинарника
if update_agy; then
    if [ -f "${AG_DIR}/ag" ]; then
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
