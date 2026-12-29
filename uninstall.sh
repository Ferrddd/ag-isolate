#!/bin/bash
set -euo pipefail

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ag-isolate"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/ag-isolate"
LOCK_DIR="${DATA_DIR}/.agy-c.lock"
LAUNCHER_PATH="${HOME}/.local/bin/agy-c"

load_settings_conf() {
    local conf_file="$1" line key val
    [ -f "$conf_file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        key="${key//[[:space:]]/}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ "$val" == \"*\" && "${#val}" -ge 2 ]]; then
            val="${val#\"}"
            val="${val%\"}"
        elif [[ "$val" == \'*\' && "${#val}" -ge 2 ]]; then
            val="${val#\'}"
            val="${val%\'}"
        fi
        case "$key" in
            AGY_IMAGE|AGY_CONTAINER_NAME)
                if [ -z "${!key:-}" ]; then
                    printf -v "$key" '%s' "$val"
                fi
                ;;
        esac
    done < "$conf_file"
}

load_settings_conf "${CONFIG_DIR}/settings.conf"

IMAGE_NAME="${AGY_IMAGE:-agy-box}"
CONTAINER_NAME="${AGY_CONTAINER_NAME:-agy-main}"

normalize_img_id() {
    local id="${1:-}"
    printf '%s' "${id#sha256:}"
}

check_no_active_sessions() {
    local lock_pid="" lock_ws="" r_name="" r_state="" c_state=""
    if [ -r "${LOCK_DIR}/pid" ]; then
        lock_pid="$(tr -d '[:space:]' < "${LOCK_DIR}/pid" 2>/dev/null || true)"
        lock_ws="$(cat "${LOCK_DIR}/workspace" 2>/dev/null || true)"
        if [[ "$lock_pid" =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
            echo "[!] Обнаружена активная сессия agy-c (PID: ${lock_pid}${lock_ws:+, директория: ${lock_ws}})." >&2
            echo "    Закройте активную сессию перед удалением ag-isolate." >&2
            return 1
        fi
    fi

    while IFS='|' read -r r_name r_state; do
        [ -n "$r_name" ] || continue
        case "$r_state" in
            running|paused|restarting)
                echo "[!] Контейнер ${r_name} сейчас активен (статус: ${r_state})." >&2
                echo "    Закройте активную сессию agy-c перед удалением ag-isolate." >&2
                return 1
                ;;
        esac
    done < <(podman ps -a --filter "label=ag-isolate.managed=true" --format '{{.Names}}|{{.State}}' 2>/dev/null || true)

    if podman container exists "$CONTAINER_NAME" 2>/dev/null; then
        c_state="$(podman container inspect --format '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || true)"
        case "$c_state" in
            running|paused|restarting)
                echo "[!] Контейнер ${CONTAINER_NAME} сейчас активен (статус: ${c_state})." >&2
                echo "    Закройте активную сессию agy-c перед удалением ag-isolate." >&2
                return 1
                ;;
        esac
    fi
    return 0
}

remove_container_and_layers() {
    local cname="$1" base_id="${2:-}"
    local c_img="" c_img_norm="" base_norm=""
    local ancestors=() line="" anc="" anc_norm=""

    c_img="$(podman container inspect --format '{{.Image}}' "$cname" 2>/dev/null || true)"
    c_img_norm="$(normalize_img_id "$c_img")"
    base_norm="$(normalize_img_id "$base_id")"

    if [ -n "$c_img_norm" ] && [ "$c_img_norm" != "$base_norm" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] && ancestors+=("$line")
        done < <(podman history --format '{{.ID}}' --no-trunc "$c_img" 2>/dev/null || true)
    fi

    podman rm -f "$cname" >/dev/null

    if [ "${#ancestors[@]}" -gt 0 ]; then
        for anc in "${ancestors[@]}"; do
            anc_norm="$(normalize_img_id "$anc")"
            [ -n "$anc_norm" ] || continue
            case "$anc_norm" in
                \<missing\>|missing) continue ;;
            esac
            if [ -n "$base_norm" ] && [ "$anc_norm" = "$base_norm" ]; then
                continue
            fi
            podman rmi "$anc" >/dev/null 2>&1 || true
        done
    elif [ -n "$c_img_norm" ] && [ "$c_img_norm" != "$base_norm" ]; then
        podman rmi "$c_img" >/dev/null 2>&1 || true
    fi
}

echo ""
echo "=========================================================="
echo "              Удаление ag-isolate"
echo "=========================================================="
echo "Будут удалены следующие компоненты:"
echo "  • Все управляемые контейнеры (включая ${CONTAINER_NAME}) и их промежуточные слои"
echo "  • Временные снимки (localhost/ag-isolate-snap-*) и образ ${IMAGE_NAME}"
echo "  • Тома Podman: agy-cache-data, agy-gemini-data, agy-config-data"
echo "  • Лаунчер: ${LAUNCHER_PATH}"
echo ""

if ! read -r -p "Продолжить удаление ag-isolate? [y/N] " confirm_ans; then
    echo ""
    echo "Удаление отменено."
    exit 0
fi
case "${confirm_ans:-N}" in
    [Yy]*|[Дд]*) ;;
    *)
        echo "Удаление отменено."
        exit 0
        ;;
esac

wipe_data=0
if read -r -p "Также удалить настройки (${CONFIG_DIR}: ag-bypass.json, settings.conf, SSH-ключ) и данные (${DATA_DIR}: .gemini, авторизация)? [y/N] " wipe_ans; then
    case "${wipe_ans:-N}" in
        [Yy]*|[Дд]*) wipe_data=1 ;;
        *) wipe_data=0 ;;
    esac
else
    echo ""
    wipe_data=0
fi

if command -v podman >/dev/null 2>&1; then
    if ! check_no_active_sessions; then
        exit 1
    fi

    base_id="$(podman image inspect --format '{{.Id}}' "$IMAGE_NAME" 2>/dev/null || true)"
    managed_containers=()
    found_main=0

    while IFS= read -r c_name; do
        [ -n "$c_name" ] || continue
        managed_containers+=("$c_name")
        [ "$c_name" = "$CONTAINER_NAME" ] && found_main=1
    done < <(podman ps -a --filter "label=ag-isolate.managed=true" --format '{{.Names}}' 2>/dev/null || true)

    if [ "$found_main" -eq 0 ] && podman container exists "$CONTAINER_NAME" 2>/dev/null; then
        managed_containers+=("$CONTAINER_NAME")
    fi

    for c_name in "${managed_containers[@]+"${managed_containers[@]}"}"; do
        remove_container_and_layers "$c_name" "$base_id"
        echo "[✓] Удалён контейнер: ${c_name}"
    done

    while IFS= read -r snap_img; do
        [ -n "$snap_img" ] || continue
        if podman rmi -f "$snap_img" >/dev/null 2>&1; then
            echo "[✓] Удалён снимок образа: ${snap_img}"
        fi
    done < <(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^localhost/ag-isolate-snap-' || true)

    if podman image exists "$IMAGE_NAME" 2>/dev/null; then
        if podman rmi -f "$IMAGE_NAME" >/dev/null 2>&1; then
            echo "[✓] Удалён образ: ${IMAGE_NAME}"
        else
            echo "[WARN] Не удалось удалить образ: ${IMAGE_NAME}" >&2
        fi
    fi

    while IFS= read -r dangling_img; do
        [ -n "$dangling_img" ] || continue
        podman rmi "$dangling_img" >/dev/null 2>&1 || true
    done < <(podman images --filter "dangling=true" --filter "label=ag-isolate.image=true" --format '{{.ID}}' 2>/dev/null || true)

    for vol in agy-cache-data agy-gemini-data agy-config-data; do
        if podman volume exists "$vol" 2>/dev/null; then
            if podman volume rm "$vol" >/dev/null 2>&1 || podman volume rm -f "$vol" >/dev/null 2>&1; then
                echo "[✓] Удалён том: ${vol}"
            else
                echo "[WARN] Не удалось удалить том: ${vol}" >&2
            fi
        fi
    done
else
    echo "[i] Podman не установлен — очистка контейнеров, образов и томов пропущена."
fi

if [ "$wipe_data" -eq 1 ]; then
    if [ -n "$CONFIG_DIR" ] && [ "$CONFIG_DIR" != "/" ] && [ "$CONFIG_DIR" != "$HOME" ] && [ -e "$CONFIG_DIR" ]; then
        rm -rf "$CONFIG_DIR"
        echo "[✓] Удалён каталог настроек: ${CONFIG_DIR}"
    fi
    if [ -n "$DATA_DIR" ] && [ "$DATA_DIR" != "/" ] && [ "$DATA_DIR" != "$HOME" ] && [ -e "$DATA_DIR" ]; then
        rm -rf "$DATA_DIR"
        echo "[✓] Удалён каталог данных: ${DATA_DIR}"
    fi
else
    rm -rf "$LOCK_DIR" "${LOCK_DIR}.reclaim" 2>/dev/null || true
    echo "[i] Настройки (${CONFIG_DIR}) и данные (${DATA_DIR}) сохранены."
fi

if [ -e "$LAUNCHER_PATH" ] || [ -L "$LAUNCHER_PATH" ]; then
    rm -f "$LAUNCHER_PATH"
    echo "[✓] Удалён лаунчер: ${LAUNCHER_PATH}"
fi

echo ""
echo "[✓] Удаление ag-isolate завершено."
