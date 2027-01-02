# Pinned by digest (not just the floating "3.14-slim" tag) for reproducible
# builds — Renovate (see renovate.json) keeps this current.
FROM python:3.14-slim@sha256:f184ac0582d6fbb935f7398493e0e2dc0a378afb0ee0ce9fe9cf42529e419f76

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl openssh-client sshpass vim-tiny less \
    && ln -s /usr/bin/vim.tiny /usr/local/bin/vi \
    && rm -rf /var/lib/apt/lists/*

ARG TARGETARCH
ARG OPENTOFU_VERSION=1.13.14
ARG OPENTOFU_SHA256_AMD64=6edc1135bf241ebed97821e0e818fdc0ce4e374e1650af6591002811b3a8b09c
ARG OPENTOFU_SHA256_ARM64=e266cf6a58b8e03c4ea49c1a8e56b764864f95ce2235cfbd56bf67478bf112fa

RUN arch="${TARGETARCH:-$(dpkg --print-architecture)}" \
    && case "$arch" in \
         amd64) sha256="${OPENTOFU_SHA256_AMD64}" ;; \
         arm64) sha256="${OPENTOFU_SHA256_ARM64}" ;; \
         *) echo "Unsupported architecture: ${arch}" >&2; exit 1 ;; \
       esac \
    && curl -fsSL "https://github.com/opentofu/opentofu/releases/download/v${OPENTOFU_VERSION}/tofu_${OPENTOFU_VERSION}_linux_${arch}.tar.gz" -o /tmp/tofu.tar.gz \
    && echo "${sha256}  /tmp/tofu.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/tofu.tar.gz -C /usr/local/bin tofu \
    && chmod 0755 /usr/local/bin/tofu \
    && rm -f /tmp/tofu.tar.gz \
    && tofu version

RUN pip install --no-cache-dir --default-timeout=60 ansible==15.1.0 ansible-lint==26.11.1

WORKDIR /ansible

COPY requirements.yml .
RUN ansible-galaxy collection install -r requirements.yml

# Repo is mounted at /ansible at runtime — no ENTRYPOINT so we can call
# both `ansible` and `ansible-playbook` explicitly via the Makefile.
