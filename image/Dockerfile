# The vsh box: claude + codex + pi, git + gh, python via uv. No gcloud or terraform: in the
# infra box Google Cloud goes through gcp-broker on the host.
#   vsh image   (docker build + docker save | msb image load)
FROM node:22-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
        git ca-certificates curl python3 python3-venv jq less \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

RUN npm install -g @anthropic-ai/claude-code @openai/codex @earendil-works/pi-coding-agent && npm cache clean --force

WORKDIR /root
