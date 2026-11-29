#!/bin/bash
set -e

if [ -d ".git" ]; then
    git submodule sync --recursive || true
    git submodule update --init --recursive || true
fi

if [ ! -f "ag-bypass/ag" ] || [ ! -d "ag-bypass/core" ]; then
    echo "[*] Модуль ag-bypass отсутствует локально, скачивание с GitHub..."
    AG_REL_URL="https://github.com/Ferrddd/ag-bypass/releases/latest"
    AG_TAG="$(curl -fsSLI --connect-timeout 5 --max-time 10 -o /dev/null -w '%{url_effective}' "$AG_REL_URL" 2>/dev/null | awk -F/ '{print $NF}' || true)"
    [ -n "$AG_TAG" ] && [[ "$AG_TAG" =~ ^v?[0-9]+(\.[0-9]+)+ ]] || AG_TAG="v1.0.6"
    TMP_AG="$(mktemp -d)"
    mkdir -p ag-bypass
    if curl -fL --progress-bar --connect-timeout 10 --max-time 60 "https://github.com/Ferrddd/ag-bypass/releases/download/${AG_TAG}/ag-bypass-linux-macos.tar.gz" -o "${TMP_AG}/ag-bypass.tar.gz"; then
        tar -xzf "${TMP_AG}/ag-bypass.tar.gz" -C ag-bypass
    elif curl -fL --progress-bar --connect-timeout 10 --max-time 60 "https://github.com/Ferrddd/ag-bypass/archive/refs/tags/${AG_TAG}.tar.gz" -o "${TMP_AG}/ag-bypass.tar.gz"; then
        tar -xzf "${TMP_AG}/ag-bypass.tar.gz" --strip-components=1 -C ag-bypass
    fi
    rm -rf "$TMP_AG"
    if [ ! -f "ag-bypass/ag" ] || [ ! -d "ag-bypass/core" ]; then
        echo "[!] Не удалось загрузить модуль ag-bypass. Проверьте подключение к GitHub."
        exit 1
    fi
    chmod +x ag-bypass/ag
    echo "[✓] ag-bypass (${AG_TAG}) успешно загружен."
fi

if ! command -v podman >>/dev/null; then
    read -r -p "podman не установлен. Установить? [Y/n]" answer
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

    if command -v apt >>/dev/null; then
        sudo apt update
        sudo apt install podman -y

    elif command -v brew >>/dev/null; then
        brew install podman

    elif command -v pacman >>/dev/null; then
        sudo pacman -S podman --noconfirm

    else
        echo "Podman не установлен, пакетные менеджеры не найдены"
        echo "Установите Podman"
        exit 1
    fi
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
    if ! podman machine list --format "{{.Name}}" | grep -q "podman-machine-default"; then
        podman machine init
    fi
    podman machine start || true
fi

AG_BYPASS_VER="$(git -C ag-bypass describe --tags --exact-match 2>/dev/null || echo "v1.0.6")"
podman build --build-arg "AG_BYPASS_VERSION=${AG_BYPASS_VER}" -t agy-box -f Dockerfile .

mkdir -p ~/.local/bin
cat src/agy-c >~/.local/bin/agy-c

chmod +x ~/.local/bin/agy-c
