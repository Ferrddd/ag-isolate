FROM debian:trixie-slim

LABEL ag-isolate.image="true"

ENV PATH="/agy/cache/bin:/root/.local/bin:${PATH}"
WORKDIR /agy

COPY --chmod=755 src/git-pre-commit /agy/git-hooks/pre-commit
COPY --chmod=755 src/container-config.sh /agy/container-config.sh
RUN /agy/container-config.sh && rm -f /agy/container-config.sh

COPY --chmod=755 entrypoint.sh /agy/entrypoint.sh

ARG AG_BYPASS_VERSION=v1.1.1
COPY ag-bypass /agy/image/ag-bypass
RUN if [ -f /agy/image/ag-bypass/ag ] && [ -d /agy/image/ag-bypass/core ]; then \
        chmod +x /agy/image/ag-bypass/ag && \
        printf '%s\n' "${AG_BYPASS_VERSION}" > /agy/image/.ag_bypass_version; \
    else \
        printf 'v0.0.0\n' > /agy/image/.ag_bypass_version; \
    fi

WORKDIR /root

ENTRYPOINT ["/agy/entrypoint.sh"]
CMD ["agy", "--dangerously-skip-permissions"]
