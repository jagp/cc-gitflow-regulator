# The container an arm merges in: a CooperBench task image, minus everything
# that would give the answer away, plus the Agent SDK. Built by run.py from a
# context that holds only the feature patches and descriptions (no tests, no
# reference merge).
ARG TASK_IMAGE
ARG BASE_IMAGE

# Python and the SDK, built once and shared by every task. The optional "ca"
# secret is for networks whose proxy needs its own certificate (README.md).
FROM debian:bookworm-slim AS agent
COPY --from=astral/uv:0.9.5 /uv /usr/local/bin/uv
ARG SDK_VERSION
ENV UV_PYTHON_INSTALL_DIR=/opt/python
RUN --mount=type=secret,id=ca if [ -s /run/secrets/ca ]; then export SSL_CERT_FILE=/run/secrets/ca; fi; \
    uv venv -q --python 3.12 --managed-python /opt/agent \
 && uv pip install -q --python /opt/agent "claude-agent-sdk==${SDK_VERSION}"

FROM ${TASK_IMAGE} AS task
# Go's module cache lives here; make it exist in the other images too.
RUN mkdir -p /go

FROM ${BASE_IMAGE}
COPY --from=task /workspace /workspace
COPY --from=task /go /go
COPY --from=agent /opt /opt
COPY prepare.sh agent.py merge-git.sh /opt/bench/
COPY features /opt/features
RUN bash /opt/bench/prepare.sh && rm -rf /opt/features /opt/bench/prepare.sh /usr/local/bin/runner.sh
WORKDIR /workspace/repo
ENTRYPOINT []
