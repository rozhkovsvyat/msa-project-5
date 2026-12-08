# Клиент задания 6: bash, curl и jq. coreutils — ради date с миллисекундами (%3N): в busybox его нет.
FROM alpine:3.24
RUN apk add --no-cache bash curl jq coreutils
# COPY --chmod нужен BuildKit: в Docker 23+ и Docker Desktop он включён по умолчанию. Со старым сборщиком
# (DOCKER_BUILDKIT=0) флаг не поддерживается — тогда COPY без --chmod и RUN chmod 755.
COPY --chmod=755 import-client.sh /usr/local/bin/import-client.sh
# Свой пользователь: клиенту не нужны права root.
USER nobody
ENTRYPOINT ["/usr/local/bin/import-client.sh"]
