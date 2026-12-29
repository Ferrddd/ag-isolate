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
AGY_INSTALL_HOST="antigravity.google"
AGY_INSTALL_URL="https://antigravity.google/cli/install.sh"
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

clear_antigravity_install_hosts() {
    [ -f /etc/hosts ] || return 0
    python3 -c '
import errno, os, re
from pathlib import Path

p = Path("/etc/hosts")
try:
    real_p = p.resolve()
    raw = real_p.read_text(encoding="utf-8")
except Exception:
    raise SystemExit(0)

cleaned = re.sub(
    r"(?m)^# BEGIN AG_INSTALL_BYPASS\n(?:.*?\n)?# END AG_INSTALL_BYPASS\n?",
    "",
    raw,
    flags=re.DOTALL,
)
cleaned = re.sub(r"(?m)^# (?:BEGIN|END) AG_INSTALL_BYPASS\r?\n?", "", cleaned)
if cleaned == raw:
    raise SystemExit(0)

if cleaned and not cleaned.endswith("\n"):
    cleaned += "\n"

st = real_p.stat()
tmp = real_p.with_name(f"{real_p.name}.{os.getpid()}.tmp")
try:
    try:
        tmp.write_text(cleaned, encoding="utf-8")
        try:
            os.chmod(tmp, st.st_mode & 0o7777)
            os.chown(tmp, st.st_uid, st.st_gid)
        except Exception:
            pass
        os.replace(tmp, real_p)
    except OSError as e:
        if e.errno in (errno.EBUSY, errno.EXDEV, errno.EPERM, errno.EACCES, errno.EROFS):
            real_p.write_text(cleaned, encoding="utf-8")
            try:
                os.chmod(real_p, st.st_mode & 0o7777)
                os.chown(real_p, st.st_uid, st.st_gid)
            except Exception:
                pass
        else:
            raise
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except Exception:
            pass
' 2>/dev/null || true
}

set_antigravity_install_hosts() {
    local ip="${1:-}" host="${2:-$AGY_INSTALL_HOST}"
    [ -n "$ip" ] && [ -n "$host" ] && [ -f /etc/hosts ] || return 1
    python3 -c '
import errno, os, re, sys
from pathlib import Path

ip, host = sys.argv[1].strip(), sys.argv[2].strip()
if not ip or not host:
    raise SystemExit(1)

p = Path("/etc/hosts")
real_p = p.resolve()
raw = real_p.read_text(encoding="utf-8")
cleaned = re.sub(
    r"(?m)^# BEGIN AG_INSTALL_BYPASS\n(?:.*?\n)?# END AG_INSTALL_BYPASS\n?",
    "",
    raw,
    flags=re.DOTALL,
)
cleaned = re.sub(r"(?m)^# (?:BEGIN|END) AG_INSTALL_BYPASS\r?\n?", "", cleaned)
block = f"# BEGIN AG_INSTALL_BYPASS\n{ip}\t{host}\n# END AG_INSTALL_BYPASS\n"

m = re.search(r"(?m)^# BEGIN AG_BYPASS\b", cleaned)
if m:
    idx = m.start()
    prefix = cleaned[:idx]
    if prefix and not prefix.endswith("\n"):
        prefix += "\n"
    updated = prefix + block + cleaned[idx:]
else:
    if cleaned and not cleaned.endswith("\n"):
        cleaned += "\n"
    updated = cleaned + block

st = real_p.stat()
tmp = real_p.with_name(f"{real_p.name}.{os.getpid()}.tmp")
try:
    try:
        tmp.write_text(updated, encoding="utf-8")
        try:
            os.chmod(tmp, st.st_mode & 0o7777)
            os.chown(tmp, st.st_uid, st.st_gid)
        except Exception:
            pass
        os.replace(tmp, real_p)
    except OSError as e:
        if e.errno in (errno.EBUSY, errno.EXDEV, errno.EPERM, errno.EACCES, errno.EROFS):
            real_p.write_text(updated, encoding="utf-8")
            try:
                os.chmod(real_p, st.st_mode & 0o7777)
                os.chown(real_p, st.st_uid, st.st_gid)
            except Exception:
                pass
        else:
            raise
finally:
    if tmp.exists():
        try:
            tmp.unlink()
        except Exception:
            pass
' "$ip" "$host" 2>/dev/null
}

resolve_antigravity_sni_ips() {
    prepare_ag_bypass_config
    python3 -c '
from concurrent.futures import ThreadPoolExecutor, as_completed
import http.client
import os
import socket
import ssl
import sys
import time
import urllib.parse

ag_dir, cfg_path, target_host, install_url = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

BLOCK_REDIRECT_MARKERS = (
    "/sorry", "unsupported", "unavailable", "not-available", "blocked", "region",
)
BLOCK_BODY_MARKERS = (
    "not available in your country",
    "user location is not supported",
    "failed_precondition",
    "region is not supported",
    "access denied",
    "cloudflare",
    "ddos-guard",
)
SCRIPT_MARKERS = ("curl", "agy", "install", "download", "sh")


class _SNIHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host, port=None, timeout=4.0, connect_ip=None):
        super().__init__(host, port=port, timeout=timeout)
        self._connect_ip = connect_ip

    def connect(self):
        target = (self._connect_ip or self.host, self.port)
        self.sock = socket.create_connection(target, self.timeout, self.source_address)
        if getattr(self, "_tunnel_host", None):
            self._tunnel()
        ctx = ssl.create_default_context()
        ctx.check_hostname = True
        ctx.verify_mode = ssl.CERT_REQUIRED
        self.sock = ctx.wrap_socket(self.sock, server_hostname=self.host)


def probe_install(connect_ip, timeout=4.0):
    cur_url = install_url
    t0 = time.monotonic()
    for _ in range(6):
        parsed = urllib.parse.urlsplit(cur_url)
        if parsed.scheme.lower() != "https" or not parsed.hostname:
            return False, 0.0
        host = parsed.hostname
        port = parsed.port or 443
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        pin_ip = connect_ip if host.lower() == target_host.lower() else None
        conn = None
        try:
            conn = _SNIHTTPSConnection(host, port=port, timeout=timeout, connect_ip=pin_ip)
            conn.request(
                "GET",
                path,
                headers={
                    "Host": host,
                    "User-Agent": "ag-isolate/1.3",
                    "Accept": "text/plain, */*",
                    "Connection": "close",
                },
            )
            resp = conn.getresponse()
            status = resp.status
            if status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location") or ""
                if not loc:
                    return False, 0.0
                next_url = urllib.parse.urljoin(cur_url, loc)
                next_lower = next_url.lower()
                if any(m in next_lower for m in BLOCK_REDIRECT_MARKERS):
                    return False, 0.0
                cur_url = next_url
                continue
            if status != 200:
                return False, 0.0
            ctype = (resp.getheader("Content-Type") or "").lower()
            if "text/html" in ctype:
                return False, 0.0
            raw = resp.read(65536)
            lat = (time.monotonic() - t0) * 1000.0
            body = raw.decode("utf-8", errors="replace")
            body_stripped = body.lstrip()
            body_lower = body_stripped.lower()
            if body_lower.startswith(("<!doctype", "<html")):
                return False, 0.0
            if any(m in body_lower for m in BLOCK_BODY_MARKERS):
                return False, 0.0
            if body_stripped.startswith("#!") or (
                "antigravity" in body_lower and any(tok in body_lower for tok in SCRIPT_MARKERS)
            ):
                return True, lat
            return False, 0.0
        except Exception:
            return False, 0.0
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
    return False, 0.0


ok, _ = probe_install(None, timeout=4.0)
if ok:
    print("DIRECT")
    raise SystemExit(0)

if not os.path.isdir(ag_dir):
    raise SystemExit(1)

sys.path.insert(0, ag_dir)
try:
    from core import network, system
    from core.config import Config
except Exception:
    raise SystemExit(1)

try:
    cfg = Config(cfg_path if cfg_path and os.path.isfile(cfg_path) else None)
except Exception:
    raise SystemExit(1)

raw_cands = []
try:
    for ip, _ in system.get_active_entries():
        raw_cands.append(ip)
except Exception:
    pass

try:
    dns_cands, _ = network.get_candidate_ips(cfg, target_host)
    raw_cands.extend(dns_cands)
except Exception:
    pass

cands, _ = network.filter_non_google_ips(raw_cands)
if not cands:
    raise SystemExit(1)

try:
    timeout = max(float(getattr(cfg, "check_timeout", 2.5) or 2.5), 4.0)
except Exception:
    timeout = 4.0

working = []
with ThreadPoolExecutor(max_workers=min(len(cands), 20)) as ex:
    futs = {ex.submit(probe_install, ip, timeout): ip for ip in cands}
    for fut in as_completed(futs):
        ip = futs[fut]
        try:
            res_ok, lat = fut.result()
        except Exception:
            res_ok, lat = False, 0.0
        if res_ok:
            working.append((ip, lat))

if not working:
    raise SystemExit(1)

working.sort(key=lambda item: item[1])
try:
    cache_path = getattr(cfg, "sni_cache_path", None)
    if cache_path:
        network.record_sni_cache(
            cache_path,
            {ip: ["verified"] for ip, _ in working},
            domain=target_host,
            mark_ok=True,
        )
except Exception:
    pass

for ip, _ in working[:5]:
    print(ip)
' "$AG_DIR" "${AG_CONFIG:-${AG_DIR}/config.json}" "$AGY_INSTALL_HOST" "$AGY_INSTALL_URL"
}

install_agy() {
    mkdir -p "$SHARED_BIN_DIR"
    prepare_ag_bypass_config

    local routes=() route=""
    while IFS= read -r route; do
        [ -n "$route" ] && routes+=("$route")
    done < <(resolve_antigravity_sni_ips 2>/dev/null || true)

    if [ "${#routes[@]}" -eq 0 ]; then
        echo "[WARN] Не найден рабочий SNI-узел для ${AGY_INSTALL_HOST}, попытка прямой установки..."
        routes=("DIRECT")
    fi

    trap 'clear_antigravity_install_hosts || true' INT TERM
    local installed=0
    for route in "${routes[@]}"; do
        rm -f /root/.local/bin/agy
        if [ "$route" = "DIRECT" ]; then
            echo "[*] Установка Antigravity CLI (прямое подключение к ${AGY_INSTALL_HOST})..."
            if curl -fsSL --connect-timeout 15 --retry 2 "$AGY_INSTALL_URL" | bash; then
                installed=1
            fi
        else
            echo "[*] Установка Antigravity CLI через SNI ${route} (${AGY_INSTALL_HOST})..."
            if set_antigravity_install_hosts "$route" "$AGY_INSTALL_HOST"; then
                if curl -fsSL --connect-timeout 15 --retry 2 "$AGY_INSTALL_URL" | bash; then
                    installed=1
                fi
                clear_antigravity_install_hosts || true
            else
                echo "[WARN] Не удалось обновить /etc/hosts для временного маршрута ${route}."
            fi
        fi

        if [ "$installed" -eq 1 ]; then
            local src_bin="/root/.local/bin/agy"
            [ -x "$src_bin" ] || src_bin="$(type -P agy 2>/dev/null || true)"
            if [ -n "$src_bin" ] && [ -x "$src_bin" ]; then
                if [ "$src_bin" != "$AGY_BIN" ]; then
                    local tmp_agy
                    tmp_agy="$(mktemp "${SHARED_BIN_DIR}/.agy.XXXXXX")"
                    cp -f "$src_bin" "$tmp_agy"
                    chmod 755 "$tmp_agy"
                    mv -f "$tmp_agy" "$AGY_BIN"
                    rm -f "$src_bin"
                fi
                rm -f "$AGY_VER_FILE" "$AGY_PATCH_STAT_FILE"
                local new_ver
                new_ver="$(read_bin_version "$AGY_BIN" "$AGY_VER_FILE")"
                REMOTE_CHECK_OK=1
                trap - INT TERM
                echo "[✓] Antigravity CLI (${new_ver:-установлен}) готов."
                return 0
            fi
            installed=0
        fi
    done

    clear_antigravity_install_hosts || true
    trap - INT TERM
    echo "[!] Не удалось установить Antigravity CLI с ${AGY_INSTALL_URL}." >&2
    echo "    Проверьте список SNI/DNS в ~/.config/ag-isolate/ag-bypass.json и повторите запуск." >&2
    return 1
}

update_agy() {
    [ -x "$AGY_BIN" ] || return 1
    local cur_ver pre_stat post_stat new_ver routes_first="" used_bypass=0
    cur_ver="$(read_bin_version "$AGY_BIN" "$AGY_VER_FILE")"
    echo "[*] Проверка обновлений Antigravity CLI (текущая: ${cur_ver:-unknown})..."

    routes_first="$(resolve_antigravity_sni_ips 2>/dev/null | head -n1 || true)"
    if [ -n "$routes_first" ] && [ "$routes_first" != "DIRECT" ]; then
        if set_antigravity_install_hosts "$routes_first" "$AGY_INSTALL_HOST"; then
            used_bypass=1
            trap 'clear_antigravity_install_hosts || true' INT TERM
        fi
    fi

    pre_stat="$(get_bin_stat "$AGY_BIN")"
    "$AGY_BIN" update || true
    post_stat="$(get_bin_stat "$AGY_BIN")"

    if [ "$used_bypass" -eq 1 ]; then
        clear_antigravity_install_hosts || true
        trap - INT TERM
    fi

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
    local need_install_agy=0 do_updates=0
    [ ! -x "$AGY_BIN" ] && need_install_agy=1
    should_check_updates && do_updates=1
    if [ "$do_updates" -eq 1 ] || [ "$need_install_agy" -eq 1 ]; then
        if [ "$do_updates" -eq 1 ]; then
            update_ag_bypass || true
        fi
        ensure_ag_bypass 0
        if [ ! -x "$AGY_BIN" ]; then
            if install_agy; then
                echo "[*] Патч установленного Antigravity CLI..."
                ensure_ag_bypass 1
            fi
        elif [ "$do_updates" -eq 1 ]; then
            if update_agy; then
                echo "[*] Повторный патч обновлённого Antigravity CLI..."
                ensure_ag_bypass 1
            fi
        fi
        if [ "$do_updates" -eq 1 ] && [ "$REMOTE_CHECK_OK" -eq 1 ]; then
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
    clear_antigravity_install_hosts || true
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
