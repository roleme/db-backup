FROM golang:1.27 AS supercronic

RUN CGO_ENABLED=0 GOBIN=/out go install github.com/aptible/supercronic@v0.2.52

FROM golang:1.27 AS build

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/db-backup ./cmd/db-backup \
    && ln /out/db-backup /out/db-backup-run \
    && ln /out/db-backup /out/db-backup-heartbeat \
    && ln /out/db-backup /out/entrypoint

FROM debian:trixie-slim AS mariadb-dump
ARG APT_REFRESH=unset

RUN apt-get update \
    && apt-get install -y --no-install-recommends mariadb-client \
    && rm -rf /var/lib/apt/lists/*

FROM debian:trixie-slim AS pg-client
ARG APT_REFRESH=unset

COPY pgdg.asc /usr/share/keyrings/pgdg.asc
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && echo "deb [signed-by=/usr/share/keyrings/pgdg.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends postgresql-client-16 postgresql-client-18 \
    && rm -rf /var/lib/apt/lists/*

FROM debian:trixie-slim
ARG APT_REFRESH=unset

# The copied PGDG PostgreSQL 18 tools require a libpq from the same
# repository (Debian's older libpq lacks PQfullProtocolVersion).
COPY pgdg.asc /usr/share/keyrings/pgdg.asc
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && echo "deb [signed-by=/usr/share/keyrings/pgdg.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends libpq5 liblz4-1 libreadline8t64 libzstd1 mariadb-client-core procps sqlite3 tzdata zlib1g \
    && rm -rf /var/lib/apt/lists/*

COPY --from=pg-client /usr/lib/postgresql/16 /usr/lib/postgresql/16
COPY --from=pg-client /usr/lib/postgresql/18 /usr/lib/postgresql/18
RUN ln -s /usr/lib/postgresql/18/bin/psql /usr/local/bin/psql

COPY --from=mariadb-dump /usr/bin/mariadb-dump /usr/bin/mariadb-dump
COPY --from=supercronic /out/supercronic /usr/local/bin/supercronic
COPY --from=build /out/ /usr/local/bin/

COPY LICENSE.upstream NOTICE /usr/share/doc/db-backup/

VOLUME /backups

HEALTHCHECK --interval=5m --timeout=3s CMD ["/usr/local/bin/db-backup", "healthcheck"]

ENTRYPOINT ["/usr/local/bin/entrypoint"]
