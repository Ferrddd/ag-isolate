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

curl -fsSL --connect-timeout 15 --retry 3 https://antigravity.google/cli/install.sh | bash
mkdir -p /agy/image
mv -f /root/.local/bin/agy /agy/image/agy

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
