# The fixture app of the deploys' end-to-end test: a site that asks an api, which reads Postgres, both shell
# scripts behind busybox's nc. PG is the postgres image the host has: copied whole, so its volume is not declared.
ARG PG=postgres:17-alpine
FROM ${PG} AS postgres

FROM scratch AS app
COPY --from=postgres / /
COPY serve answer migrate undo storage /app/
ARG VERSION
ARG MIGRATION="select 1"
ENV PATH=/usr/local/bin:/usr/bin:/bin VERSION=${VERSION} MIGRATION=${MIGRATION}
USER nobody
# Stopped with TERM: it takes no new connection and ends once the requests it has are answered (serve).
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=2s --timeout=5s --start-period=20s --start-interval=1s CMD wget -q -O /dev/null "http://127.0.0.1:${PORT}/health"
CMD ["/app/serve"]

FROM app AS site
ENV SERVICE=site PORT=3000

FROM app AS api
ENV SERVICE=api PORT=3001
