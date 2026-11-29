FROM debian:trixie

ENV PATH="/root/.local/bin:${PATH}"
WORKDIR /agy

COPY --chmod=755 src/container-config.sh .
RUN ./container-config.sh
COPY --chmod=755 entrypoint.sh .

ARG AG_BYPASS_VERSION=v1.0.6
COPY ag-bypass ./ag-bypass
RUN if [ -f /agy/ag-bypass/ag ] && [ -d /agy/ag-bypass/core ]; then \
        printf '%s\n' "${AG_BYPASS_VERSION}" > /agy/.ag_bypass_version; \
    else \
        printf 'v0.0.0\n' > /agy/.ag_bypass_version; \
    fi

WORKDIR /workspace

ENTRYPOINT ["/agy/entrypoint.sh"]
CMD ["agy", "--dangerously-skip-permissions"]