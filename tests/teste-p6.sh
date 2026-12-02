#!/usr/bin/env bash
# P6: com preço/taxa válidos já em cache, falhas de Tempo e Resposta permitem
# compras marcadas. Uma taxa vencida impede a compra antes do POST /sell.
# Uso: ./tests/teste-p6.sh (requer imagens já construídas, docker compose, curl e jq)
set -u
cd "$(dirname "$0")/.."

for dep in docker curl jq; do
    command -v "$dep" >/dev/null 2>&1 || { echo "falta o comando: $dep" >&2; exit 2; }
done

for var in $(env | grep -o '^FAULT_[A-Z_]*'); do unset "$var"; done

IMDTRAVEL="${IMDTRAVEL:-http://localhost:${IMDTRAVEL_HOST_PORT:-8080}}"
VOO=IMD200
DIA=2026-12-05
RATE_MAX_AGE_MS=30000
TMP="$(mktemp -d)"
EXEC="p6-$(date +%s)-$$"
PASSOU=0
FALHOU=0

confere() {
    if [ "$2" = 1 ]; then
        PASSOU=$((PASSOU + 1)); printf '  ok %s\n' "$1"
    else
        FALHOU=$((FALHOU + 1)); printf '  FALHOU %s — %s\n' "$1" "$3"
    fi
}

restaurar() {
    docker compose up -d --no-deps --no-build --wait airlineshub exchange fidelity >/dev/null 2>&1
    docker compose up -d --no-deps --no-build --force-recreate --wait imdtravel >/dev/null 2>&1
    rm -rf "$TMP"
}
trap restaurar EXIT

subir_limpo() {
    docker compose up -d --no-deps --no-build --force-recreate --wait \
        airlineshub exchange fidelity >"$TMP/up.log" 2>&1 \
        || { cat "$TMP/up.log" >&2; exit 1; }
    RATE_CACHE_MAX_AGE_MS="$RATE_MAX_AGE_MS" docker compose up -d --no-deps \
        --no-build --force-recreate --wait imdtravel >"$TMP/up.log" 2>&1 \
        || { cat "$TMP/up.log" >&2; exit 1; }
}

ligar_falha() {
    local servico="$1"
    shift
    env "$@" docker compose up -d --no-deps --no-build --force-recreate \
        --wait "$servico" >"$TMP/up.log" 2>&1 \
        || { cat "$TMP/up.log" >&2; exit 1; }
}

comprar() {
    local nome="$1" cid="$EXEC-$1" usuario="$EXEC-$1" resultado
    resultado="$(curl -sS -o "$TMP/$nome.json" -w '%{http_code} %{time_total}' \
        --max-time 5 -X POST "$IMDTRAVEL/buyTicket" \
        -H 'Content-Type: application/json' -H "X-Correlation-Id: $cid" \
        -d "{\"flight\":\"$VOO\",\"day\":\"$DIA\",\"user\":\"$usuario\"}")" \
        || { echo "curl falhou em $nome" >&2; exit 1; }
    read -r STATUS TEMPO <<< "$resultado"
    MS="$(LC_ALL=C awk -v t="$TEMPO" 'BEGIN { printf "%.0f", t * 1000 }')"
    printf '  %-12s HTTP %s em %sms  %s\n' "$nome" "$STATUS" "$MS" \
        "$(jq -c 'if .error then {dependency, reason} else {valueUSD, rate, rateAsOf, degradations} end' \
            "$TMP/$nome.json" 2>/dev/null)"
}

echo '== Tempo no AirlinesHub, com preço aquecido =='
subir_limpo
comprar aquecer-preco
[ "$STATUS" = 201 ] || { echo 'não foi possível aquecer o cache de preço' >&2; exit 1; }
PRECO="$(jq -r '.valueUSD' "$TMP/aquecer-preco.json")"
ligar_falha airlineshub FAULT_FLIGHT_P=1 FAULT_FLIGHT_TTL_SEC=3

PRICE_FALLBACK=0
for i in 1 2 3 4 5; do
    comprar "tempo-$i"
    confere "compra $i confirmada em menos de 5s, com o preço válido" \
        "$([ "$STATUS" = 201 ] && [ "$MS" -lt 5000 ] && \
            jq -e --argjson p "$PRECO" '.valueUSD == $p' "$TMP/tempo-$i.json" >/dev/null \
            && echo 1 || echo 0)" "HTTP $STATUS, ${MS}ms"
    if jq -e '.degraded == true and (.degradations | index("price-from-cache"))' \
        "$TMP/tempo-$i.json" >/dev/null 2>&1; then
        PRICE_FALLBACK=$((PRICE_FALLBACK + 1))
    fi
done
confere 'ao menos uma compra usou price-from-cache' \
    "$([ "$PRICE_FALLBACK" -gt 0 ] && echo 1 || echo 0)" "total $PRICE_FALLBACK"

echo '== Resposta inválida do Exchange, com taxa aquecida =='
subir_limpo
comprar aquecer-taxa
[ "$STATUS" = 201 ] || { echo 'não foi possível aquecer o cache de taxa' >&2; exit 1; }
TAXA="$(jq -r '.rate' "$TMP/aquecer-taxa.json")"
AS_OF="$(jq -r '.rateAsOf' "$TMP/aquecer-taxa.json")"
AQUECIDO_EM="$(date +%s)"
ligar_falha exchange FAULT_CONVERT_P=1 FAULT_CONVERT_TTL_SEC=0

for i in 1 2 3; do
    comprar "resposta-$i"
    confere "compra $i confirmada com taxa válida e rateAsOf original" \
        "$([ "$STATUS" = 201 ] && [ "$MS" -lt 5000 ] && \
            jq -e --argjson r "$TAXA" --arg a "$AS_OF" \
              '.degraded == true and (.degradations | index("rate-from-cache")) and
               .rate == $r and .rateAsOf == $a and .rate >= 5 and .rate <= 6' \
              "$TMP/resposta-$i.json" >/dev/null && echo 1 || echo 0)" "HTTP $STATUS, ${MS}ms"
done

# A idade é contada desde a resposta válida, inclusive enquanto o cache é usado.
RESTANTE=$(( (RATE_MAX_AGE_MS / 1000) + 2 - ($(date +%s) - AQUECIDO_EM) ))
[ "$RESTANTE" -gt 0 ] && sleep "$RESTANTE"
LIMITE_LOG="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
comprar taxa-vencida
confere 'taxa vencida: 503 do convert' \
    "$([ "$STATUS" = 503 ] && jq -e '.dependency == "convert"' \
        "$TMP/taxa-vencida.json" >/dev/null && echo 1 || echo 0)" "HTTP $STATUS"
SELLS="$(docker compose logs airlineshub --no-log-prefix --since "$LIMITE_LOG" 2>/dev/null \
    | grep '"event":"requisicao.recebida"' | grep '"path":"/sell"' \
    | grep -c "\"cid\":\"$EXEC-taxa-vencida\"" || true)"
confere 'taxa vencida: nenhum POST /sell' \
    "$([ "$SELLS" = 0 ] && echo 1 || echo 0)" "$SELLS POST /sell"

printf '\nP6: %d verificações passaram; %d falharam.\n' "$PASSOU" "$FALHOU"
[ "$FALHOU" -eq 0 ]
