# Pinned by digest (not just the floating "3.12-slim" tag) for reproducible
# builds — Renovate (see renovate.json) keeps this current.
FROM python:3.12-slim@sha256:d348349087e79cfc52b4a3eda389c62ff9cee8f71f01cafb9e0f4e3e7eb70c14

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-client sshpass vim-tiny less \
    && ln -s /usr/bin/vim.tiny /usr/local/bin/vi \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir --default-timeout=60 ansible==14.7.0 ansible-lint==26.11.1

WORKDIR /ansible

COPY requirements.yml .
RUN ansible-galaxy collection install -r requirements.yml

# Repo is mounted at /ansible at runtime — no ENTRYPOINT so we can call
# both `ansible` and `ansible-playbook` explicitly via the Makefile.
