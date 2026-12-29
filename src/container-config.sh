#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    less \
    nodejs \
    openssh-client \
    patch \
    procps \
    python3 \
    sudo

# Antigravity CLI (agy) устанавливается при первом запуске контейнера в entrypoint.sh
# уже после инициализации ag-bypass (чтобы сборка образа не падала из-за геоблока antigravity.google).
mkdir -p /agy/image

cat >/etc/agy-gitignore <<'EOF'
id_ed25519
id_rsa
id_ecdsa
id_dsa
*.pem
*.key
*.p12
*.pfx
EOF
chmod 644 /etc/agy-gitignore

git config --system core.excludesFile /etc/agy-gitignore
git config --system core.hooksPath /agy/git-hooks

apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
