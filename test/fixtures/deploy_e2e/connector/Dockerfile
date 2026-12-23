# The stand-in of cloudflared on a host, tagged with its name there so that nothing dials Cloudflare: it keeps the
# tunnel's token as the real one does (TUNNEL_TOKEN_FILE), and passes a connection to the service its first line
# names, found on its own networks. The Cloudflare stand-in (test/support/stubs/cloudflare.py) sends it those, and
# reads the token from the file in this container to know which tunnel it serves. `pass` is run by the bash of the
# image below, which makes its connections.
ARG PG=postgres:17-alpine
FROM ${PG} AS postgres

FROM scratch
COPY --from=postgres / /
COPY run pass /app/
COPY cloudflared /usr/local/bin/
ENV PATH=/usr/local/bin:/usr/bin:/bin
LABEL symphony.e2e.connector=1
STOPSIGNAL SIGKILL
ENTRYPOINT ["/app/run"]
