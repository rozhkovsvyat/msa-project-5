#!/usr/bin/env bash
# Клиент задания 6: запускает загрузку отчёта склада запросом POST /imports и пишет итог строкой JSON.
#
# Клиент сам начинает трассу: создаёт trace id и id своего спана и передаёт их сервису в заголовке W3C traceparent
# (https://www.w3.org/TR/trace-context/). Сервис продолжает эту трассу, поэтому в Kibana по одному trace.id
# находятся и строки клиента, и строки сервиса: запрос, задание, шаги. После вызова клиент отправляет свой спан в Jaeger
# (OTLP/HTTP JSON), и в Jaeger трасса — одно дерево: спан клиента → запрос сервиса → задание → шаги.
#
# Запуск: docker compose --profile client run client <склад>/<ГГГГ-ММ-ДД>_<смена>.csv
# Код выхода: 0 — файл загружен или уже был загружен, 1 — сервис ответил ошибкой, 2 — сервис недоступен,
# 3 — нет ответа за TIMEOUT_SECONDS (загрузка могла продолжиться: проверить по trace.id), 4 — нет curl, jq или od,
# 64 — клиент запущен без objectId.
set -euo pipefail

for tool in curl jq od; do
	if ! command -v "$tool" > /dev/null 2>&1; then
		echo "import-client: нет программы $tool — нужны bash, curl, jq и coreutils" >&2
		exit 4
	fi
done

LOADER_URL="${LOADER_URL:-http://loader:8080}"
# Куда отправлять спан клиента — стандартная переменная OpenTelemetry. Пустая строка — не отправлять.
OTLP_TRACES_ENDPOINT="${OTEL_EXPORTER_OTLP_TRACES_ENDPOINT-http://jaeger:4318/v1/traces}"
# Синхронная загрузка 2 000 строк идёт ~1,5 с (задание 4, сценарий 12). Запас — на очередь в Tomcat и повторы чанков.
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-300}"
# Без objectId аварийно завершился бы сам bash (${1:?…}) с кодом, которого нет в таблице кодов выхода.
if [[ $# -lt 1 || -z "${1:-}" ]]; then
	echo "import-client: укажите objectId — путь файла в бакете: <склад>/<ГГГГ-ММ-ДД>_<смена>.csv" >&2
	exit 64
fi
OBJECT_ID="$1"

# Случайные байты в hex: 16 байт — trace id (32 символа), 8 байт — span id (16 символов).
hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

# W3C Trace Context запрещает id из одних нулей: такой заголовок сервис отбросил бы и начал свою трассу.
nonzero_hex() {
	local id
	while true; do
		id="$(hex "$1")"
		[[ "$id" =~ ^0+$ ]] || break
	done
	printf '%s' "$id"
}

TRACE_ID="$(nonzero_hex 16)"
SPAN_ID="$(nonzero_hex 8)"
# Версия 00, флаг 01 — «трасса записывается»: сервис не отбросит её при выборке.
TRACEPARENT="00-${TRACE_ID}-${SPAN_ID}-01"
PATH_IMPORTS="/imports"

# Строка лога по Elastic Common Schema — те же имена полей, что у сервиса (logging.structured.format.console=ecs).
# Аргументы: уровень, сообщение, затем пары имя=значение для jq (status, outcome, duration_ms).
log() {
	local level="$1" message="$2"
	shift 2
	jq -cn \
		--arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" \
		--arg level "$level" \
		--arg message "$message" \
		--arg trace "$TRACE_ID" \
		--arg span "$SPAN_ID" \
		--arg path "$PATH_IMPORTS" \
		--arg full "${LOADER_URL}${PATH_IMPORTS}" \
		--arg objectId "$OBJECT_ID" \
		"$@" \
		'{
			"@timestamp": $ts,
			"log": {"level": $level, "logger": "import-client"},
			"service": {"name": "import-client"},
			"message": $message,
			"trace.id": $trace,
			"span.id": $span,
			"url": {"path": $path, "full": $full},
			"http": ({"request": {"method": "POST"}} + (if $ARGS.named.status then {"response": {"status_code": ($ARGS.named.status | tonumber)}} else {} end)),
			"labels": ({"object_id": $objectId} + (if $ARGS.named.outcome then {"outcome": $ARGS.named.outcome} else {} end)),
			"ecs": {"version": "8.11"}
		}
		# event.duration по ECS — в наносекундах.
		+ (if $ARGS.named.duration_ms then {"event": {"duration": (($ARGS.named.duration_ms | tonumber) * 1000000)}} else {} end)'
}

# Спан клиента в Jaeger по OTLP/HTTP JSON (https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding):
# trace id и span id — hex-строки, как в traceparent; время — наносекунды Unix десятичной строкой (64-битные поля
# в OTLP JSON — строки). kind 3 — CLIENT, статус 2 — ERROR. Отправка best-effort: если Jaeger недоступен, клиент пишет
# WARN, а код выхода не меняется — загрузка от Jaeger не зависит.
# Аргументы: статус HTTP (пусто — ответа не было), итог сервиса, текст ошибки (пусто — успех).
send_span() {
	local http_status="$1" outcome="$2" error_message="$3" ended_ns span_json otlp_status otlp_code=0
	ended_ns="$(date +%s%N)"
	[[ -n "$OTLP_TRACES_ENDPOINT" ]] || return 0
	span_json="$(jq -cn \
		--arg trace "$TRACE_ID" --arg span "$SPAN_ID" \
		--arg start "$started_ns" --arg end "$ended_ns" \
		--arg full "${LOADER_URL}${PATH_IMPORTS}" --arg objectId "$OBJECT_ID" \
		--arg status "$http_status" --arg outcome "$outcome" --arg error "$error_message" \
		'{resourceSpans: [{
			resource: {attributes: [{key: "service.name", value: {stringValue: "import-client"}}]},
			scopeSpans: [{scope: {name: "import-client"}, spans: [{
				traceId: $trace, spanId: $span, name: "POST /imports", kind: 3,
				startTimeUnixNano: $start, endTimeUnixNano: $end,
				attributes: ([
					{key: "http.request.method", value: {stringValue: "POST"}},
					{key: "url.full", value: {stringValue: $full}},
					{key: "import.object_id", value: {stringValue: $objectId}}
				]
				+ (if $status != "" then [{key: "http.response.status_code", value: {intValue: $status}}] else [] end)
				+ (if $outcome != "" then [{key: "import.outcome", value: {stringValue: $outcome}}] else [] end)),
				status: (if $error != "" then {code: 2, message: $error} else {} end)
			}]}]
		}]}')"
	otlp_status="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
		--data "$span_json" "$OTLP_TRACES_ENDPOINT" 2> /dev/null)" || otlp_code=$?
	if [[ "$otlp_code" != 0 || "$otlp_status" != 2* ]]; then
		log WARN "Спан клиента не отправлен в Jaeger (${OTLP_TRACES_ENDPOINT}): curl ${otlp_code}, HTTP ${otlp_status:-нет ответа}. Загрузка и код выхода от этого не зависят"
	fi
}

log INFO "Запускаю загрузку файла ${OBJECT_ID}: POST ${LOADER_URL}${PATH_IMPORTS}, traceparent ${TRACEPARENT}"

elapsed_ms() { echo $(( ($(date +%s%N) - started_ns) / 1000000 )); }
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT
started_ns="$(date +%s%N)"
curl_code=0
status="$(curl -sS --max-time "$TIMEOUT_SECONDS" -o "$body_file" -w '%{http_code}' \
	-H "traceparent: ${TRACEPARENT}" \
	-H 'Content-Type: application/json' \
	--data "$(jq -cn --arg o "$OBJECT_ID" '{objectId: $o}')" \
	"${LOADER_URL}${PATH_IMPORTS}" 2>"${body_file}.err")" || curl_code=$?
if [[ "$curl_code" == 28 ]]; then
	# Тайм-аут curl: запрос дошёл или ещё в очереди, а загрузка идёт в потоке запроса и могла продолжиться.
	# Повторять вслепую не нужно: итог виден в логах сервиса по trace.id (повтор того же файла даст ALREADY_LOADED
	# или IN_PROGRESS).
	log ERROR "Нет ответа за ${TIMEOUT_SECONDS} с, загрузка могла продолжиться — проверить по trace.id ${TRACE_ID}" --arg duration_ms "$(elapsed_ms)"
	rm -f "${body_file}.err"
	send_span "" "" "нет ответа за ${TIMEOUT_SECONDS} с"
	exit 3
elif [[ "$curl_code" != 0 ]]; then
	log ERROR "Сервис загрузки недоступен: $(head -c 300 "${body_file}.err")" --arg duration_ms "$(elapsed_ms)"
	rm -f "${body_file}.err"
	send_span "" "" "сервис загрузки недоступен (curl ${curl_code})"
	exit 2
fi
rm -f "${body_file}.err"
duration_ms="$(elapsed_ms)"

outcome="$(jq -r '.outcome // "UNKNOWN"' "$body_file" 2>/dev/null || echo UNKNOWN)"
summary="$(jq -r '[.description, .detail] | map(select(. != null)) | join(", ")' "$body_file" 2>/dev/null || head -c 300 "$body_file")"
server_trace="$(jq -r '.traceId // ""' "$body_file" 2>/dev/null || true)"

if [[ "$status" == 2* ]]; then
	level=INFO
	code=0
else
	level=ERROR
	code=1
fi
message="Файл ${OBJECT_ID}: HTTP ${status}, ${outcome} — ${summary}, ${duration_ms} мс"
if [[ -n "$server_trace" && "$server_trace" != "$TRACE_ID" ]]; then
	# Сервис начал свою трассу, а не продолжил нашу: заголовок потерялся по дороге (прокси, другой формат).
	level=WARN
	message="${message}. Сервис ответил с другим trace id ${server_trace}: связать логи по trace.id не получится"
fi
log "$level" "$message" --arg status "$status" --arg outcome "$outcome" --arg duration_ms "$duration_ms"
if [[ "$code" == 0 ]]; then
	send_span "$status" "$outcome" ""
else
	send_span "$status" "$outcome" "HTTP ${status} ${outcome}"
fi
exit "$code"
