#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR"

TMP_AG=""
trap '[ -n "$TMP_AG" ] && rm -rf "$TMP_AG"' EXIT

if [ -d ".git" ]; then
    git submodule sync --recursive || true
    git submodule update --init --recursive || true
fi

if [ ! -f "ag-bypass/ag" ] || [ ! -d "ag-bypass/core" ]; then
    echo "[*] Модуль ag-bypass отсутствует локально, скачивание с GitHub..."
    AG_REL_URL="https://github.com/Ferrddd/ag-bypass/releases/latest"
    EFFECTIVE_URL="$(curl -fsSLI --connect-timeout 5 --max-time 10 -o /dev/null -w '%{url_effective}' "$AG_REL_URL" 2>/dev/null || true)"
    AG_TAG="${EFFECTIVE_URL##*/}"
    if [[ ! "$AG_TAG" =~ ^v?[0-9]+(\.[0-9]+)+$ ]]; then
        AG_TAG="v1.1.1"
    fi

    TMP_AG="$(mktemp -d)"
    mkdir -p ag-bypass
    if curl -fL --progress-bar --connect-timeout 10 --max-time 60 "https://github.com/Ferrddd/ag-bypass/releases/download/${AG_TAG}/ag-bypass-linux-macos.tar.gz" -o "${TMP_AG}/ag-bypass.tar.gz"; then
        tar -xzf "${TMP_AG}/ag-bypass.tar.gz" -C ag-bypass
    elif curl -fL --progress-bar --connect-timeout 10 --max-time 60 "https://github.com/Ferrddd/ag-bypass/archive/refs/tags/${AG_TAG}.tar.gz" -o "${TMP_AG}/ag-bypass.tar.gz"; then
        tar -xzf "${TMP_AG}/ag-bypass.tar.gz" --strip-components=1 -C ag-bypass
    fi
    rm -rf "$TMP_AG"
    TMP_AG=""

    if [ ! -f "ag-bypass/ag" ] || [ ! -d "ag-bypass/core" ]; then
        echo "[!] Не удалось загрузить модуль ag-bypass. Проверьте подключение к GitHub." >&2
        exit 1
    fi
    chmod +x ag-bypass/ag
    echo "[✓] ag-bypass (${AG_TAG}) успешно загружен."
fi

if ! command -v podman >/dev/null 2>&1; then
    if ! read -r -p "podman не установлен. Установить? [Y/n] " answer; then
        echo ""
        echo "Установка прервана"
        exit 1
    fi
    case "${answer:-Y}" in
        [Nn]*)
            echo "Установка прервана"
            exit 1
            ;;
        [Yy]*)
            ;;
        *)
            echo "Нераспознанный ответ. Установка прервана."
            exit 1
            ;;
    esac

    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y podman
    elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y podman
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm podman
    elif command -v brew >/dev/null 2>&1; then
        brew install podman
    else
        echo "[!] Пакетный менеджер не распознан. Установите Podman вручную." >&2
        exit 1
    fi
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
    if [ -z "$(podman machine list --format '{{.Name}}' 2>/dev/null)" ]; then
        podman machine init
    fi
    if ! podman machine list --format '{{.Running}}' 2>/dev/null | grep -q 'true'; then
        podman machine start || true
    fi
fi

cleanup_dangling_isolate_images() {
    local img_id=""
    while IFS= read -r img_id; do
        [ -n "$img_id" ] || continue
        podman rmi "$img_id" >/dev/null 2>&1 || true
    done < <(podman images --filter "dangling=true" --filter "label=ag-isolate.image=true" --format '{{.ID}}' 2>/dev/null || true)
}

AG_BYPASS_VER="$(git -C ag-bypass describe --tags --exact-match 2>/dev/null || echo "v1.1.1")"
OLD_BASE_ID="$(podman image inspect --format '{{.Id}}' agy-box 2>/dev/null || true)"
podman build --rm --force-rm --label "ag-isolate.image=true" --build-arg "AG_BYPASS_VERSION=${AG_BYPASS_VER}" -t agy-box -f Dockerfile .
NEW_BASE_ID="$(podman image inspect --format '{{.Id}}' agy-box 2>/dev/null || true)"
if [ -n "$OLD_BASE_ID" ] && [ "${OLD_BASE_ID#sha256:}" != "${NEW_BASE_ID#sha256:}" ]; then
    podman rmi "$OLD_BASE_ID" >/dev/null 2>&1 || true
fi
cleanup_dangling_isolate_images

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ag-isolate"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/ag-isolate"
AGY_AGENT_HOME="${DATA_DIR}/home"

mkdir -p "$CONFIG_DIR/ssh" "$AGY_AGENT_HOME/.gemini" "$AGY_AGENT_HOME/.config/antigravity"
chmod 700 "$CONFIG_DIR" "$CONFIG_DIR/ssh" "$DATA_DIR" "$AGY_AGENT_HOME"
rm -rf "$CONFIG_DIR/.runtime"

if [ ! -f "$CONFIG_DIR/ag-bypass.json" ] && [ -f "ag-bypass/config.json" ]; then
    install -m 600 ag-bypass/config.json "$CONFIG_DIR/ag-bypass.json"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import json, sys
p = sys.argv[1]
with open(p, encoding="utf-8") as f:
    data = json.load(f)
if isinstance(data, dict):
    data["max_hosts_ips"] = 1
    with open(p, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
' "$CONFIG_DIR/ag-bypass.json" 2>/dev/null || true
    fi
    chmod 600 "$CONFIG_DIR/ag-bypass.json"
    echo "[✓] Создан конфиг SNI/DNS на хосте: $CONFIG_DIR/ag-bypass.json"
elif [ -f "$CONFIG_DIR/ag-bypass.json" ]; then
    echo "[i] Сохранён существующий конфиг SNI/DNS: $CONFIG_DIR/ag-bypass.json"
fi

if [ ! -f "$CONFIG_DIR/settings.conf" ]; then
    (
        umask 077
        cat >"$CONFIG_DIR/settings.conf" <<'EOF'
# Глобальные настройки ag-isolate
# Раскомментируйте нужные параметры для переопределения значений по умолчанию:

# AGY_CONTAINER_NAME=agy-main
# AGY_MEMORY=8g
# AGY_CPUS=4
# AGY_PIDS_LIMIT=500
# AGY_UPDATE_TTL=21600
# AGY_NO_UPDATE_CHECK=0
EOF
    )
    echo "[✓] Создан файл настроек: $CONFIG_DIR/settings.conf"
fi

migrate_legacy_volume() {
    local vol_name="$1" target_dir="$2"
    podman volume exists "$vol_name" 2>/dev/null || return 0

    echo "[*] Перенос данных из старого тома ${vol_name} с побайтовой сверкой..."
    mkdir -p "$target_dir"
    if podman run --rm \
        --entrypoint /bin/sh \
        -v "${vol_name}:/src:ro" \
        -v "${target_dir}:/dst:z" \
        agy-box \
        -c '
            set -eu
            cp -a /src/. /dst/
            sync
            cd /src
            find . \( -type f -o -type l \) -exec sh -c '\''
                for p do
                    diff -q --no-dereference "/src/$p" "/dst/$p" >/dev/null || exit 1
                done
            '\'' _ {} +
        ' >/dev/null; then
        echo "[✓] Данные тома ${vol_name} перенесены и проверены побайтово."
        return 0
    fi
    echo "[WARN] Не удалось подтвердить побайтовый перенос тома ${vol_name}. Исходный том сохранён." >&2
    return 1
}

MIGRATED_VOLS=()
if migrate_legacy_volume "agy-gemini-data" "$AGY_AGENT_HOME/.gemini"; then
    podman volume exists "agy-gemini-data" 2>/dev/null && MIGRATED_VOLS+=("agy-gemini-data") || true
fi
if migrate_legacy_volume "agy-config-data" "$AGY_AGENT_HOME/.config/antigravity"; then
    podman volume exists "agy-config-data" 2>/dev/null && MIGRATED_VOLS+=("agy-config-data") || true
fi

mkdir -p "$HOME/.local/bin"
install -m 755 src/agy-c "$HOME/.local/bin/agy-c"
echo "[✓] Лаунчер установлен: $HOME/.local/bin/agy-c"

if [[ ":${PATH}:" != *":$HOME/.local/bin:"* ]]; then
    echo "[i] Добавьте $HOME/.local/bin в переменную PATH вашей оболочки."
fi

EXISTING_CONTAINERS="$(podman ps -a --filter "label=ag-isolate.managed=true" --format '{{.Names}}|{{.State}}' 2>/dev/null || true)"
if [ -n "$EXISTING_CONTAINERS" ] && [ -t 0 ]; then
    echo ""
    echo "Найдены существующие контейнеры ag-isolate:"
    while IFS='|' read -r cname cstate; do
        [ -n "$cname" ] && printf '  - %s (%s)\n' "$cname" "${cstate:-unknown}"
    done <<< "$EXISTING_CONTAINERS"

    if read -r -p "Удалить остановленные контейнеры, чтобы при следующем запуске agy-c использовался единый контейнер из нового образа (установленные вручную пакеты будут сброшены)? [y/N] " rebuild_ans; then
        case "${rebuild_ans:-N}" in
            [Yy]*)
                NEW_BASE_ID="$(podman image inspect --format '{{.Id}}' agy-box 2>/dev/null || true)"
                NEW_BASE_NORM="${NEW_BASE_ID#sha256:}"
                while IFS='|' read -r cname cstate; do
                    [ -n "$cname" ] || continue
                    if [ "$cstate" = "running" ] || [ "$cstate" = "paused" ] || [ "$cstate" = "restarting" ]; then
                        echo "[!] Контейнер ${cname} сейчас активен (${cstate}), пропущен."
                        continue
                    fi
                    meta="$(podman container inspect --format '{{.Image}}' "$cname" 2>/dev/null || true)"
                    c_img="$meta"
                    c_img_norm="${c_img#sha256:}"
                    ancestors="$(podman history --format '{{.ID}}' --no-trunc "$c_img" 2>/dev/null || true)"
                    podman rm -f "$cname" >/dev/null
                    if [ -n "$c_img_norm" ] && [ "$c_img_norm" != "$NEW_BASE_NORM" ]; then
                        while IFS= read -r anc; do
                            anc_norm="${anc#sha256:}"
                            [ -n "$anc_norm" ] || continue
                            case "$anc_norm" in
                                \<missing\>|missing) continue ;;
                            esac
                            if [ -n "$NEW_BASE_NORM" ] && [ "$anc_norm" = "$NEW_BASE_NORM" ]; then
                                continue
                            fi
                            podman rmi "$anc" >/dev/null 2>&1 || true
                        done <<< "$ancestors"
                    fi
                    echo "[✓] Контейнер ${cname} удалён (при запуске agy-c будет создан единый контейнер)."
                done <<< "$EXISTING_CONTAINERS"
                ;;
            *)
                echo "[i] Существующие контейнеры сохранены (для пересоздания единого контейнера: agy-c --reset, для очистки старых: agy-c --prune)."
                ;;
        esac
    fi
fi

for vname in "${MIGRATED_VOLS[@]+"${MIGRATED_VOLS[@]}"}"; do
    if podman volume rm "$vname" >/dev/null 2>&1; then
        echo "[✓] Старый том ${vname} удалён."
    fi
done

cleanup_dangling_isolate_images
