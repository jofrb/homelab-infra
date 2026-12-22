# Pinned by digest (not just the floating "3.14-slim" tag) for reproducible
# builds — Renovate (see renovate.json) keeps this current.
FROM python:3.14-slim@sha256:f184ac0582d6fbb935f7398493e0e2dc0a378afb0ee0ce9fe9cf42529e419f76

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-client sshpass vim-tiny less \
    && ln -s /usr/bin/vim.tiny /usr/local/bin/vi \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir --default-timeout=60 ansible==15.1.0 ansible-lint==26.11.1

WORKDIR /ansible

COPY requirements.yml .
RUN ansible-galaxy collection install -r requirements.yml

# Repo is mounted at /ansible at runtime — no ENTRYPOINT so we can call
# both `ansible` and `ansible-playbook` explicitly via the Makefile.
