# Python and the Agent SDK for every task's container. Built once; run.py copies
# it into a Docker volume and mounts that read-only at /opt/cooperbench, so the
# benchmark's own images are used as they are. The optional "ca" secret is for
# networks whose proxy needs its own certificate (README.md).
FROM debian:bookworm-slim
COPY --from=astral/uv:0.9.5 /uv /usr/local/bin/uv
ARG SDK_VERSION
ENV UV_PYTHON_INSTALL_DIR=/opt/cooperbench/python
RUN --mount=type=secret,id=ca if [ -s /run/secrets/ca ]; then export SSL_CERT_FILE=/run/secrets/ca; fi; \
    uv venv -q --python 3.12 --managed-python /opt/cooperbench/agent \
 && uv pip install -q --python /opt/cooperbench/agent "claude-agent-sdk==${SDK_VERSION}"
