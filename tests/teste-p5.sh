#!/usr/bin/env bash
# P5: compra confirmada durante crash do Fidelity, reinício do IMDTravel e
# crédito exatamente uma vez depois da recuperação do Fidelity.
set -euo pipefail
cd "$(dirname "$0")/.."

for command in docker curl jq; do
    command -v "$command" >/dev/null || { echo "falta o comando: $command" >&2; exit 2; }
done

IMDTRAVEL="${IMDTRAVEL:-http://localhost:${IMDTRAVEL_HOST_PORT:-8080}}"
TMP="$(mktemp -d)"
trap 'docker compose start fidelity >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT

FLIGHT=''
DAY=''
for flight in IMD100 IMD200 IMD300; do
    for day in 01 02 03 04 05 06 07; do
        candidate="2026-12-$day"
        seats="$(docker compose exec -T airlineshub curl -fsS \
            "http://localhost:8080/flight?flight=$flight&day=$candidate" \
            | jq -r '.seatsAvailable')"
        if [ "$seats" -gt 0 ]; then FLIGHT="$flight"; DAY="$candidate"; break 2; fi
    done
done
[ -n "$FLIGHT" ] || { echo 'sem assentos disponíveis' >&2; exit 1; }

USER_ID="p5-$(date +%s)-$$"
CID="$USER_ID-buy"
docker compose stop fidelity >/dev/null

STATUS="$(curl -sS -o "$TMP/buy.json" -w '%{http_code}' --max-time 5 \
    -H 'Content-Type: application/json' -H "X-Correlation-Id: $CID" \
    -d "{\"flight\":\"$FLIGHT\",\"day\":\"$DAY\",\"user\":\"$USER_ID\"}" \
    "$IMDTRAVEL/buyTicket")"
[ "$STATUS" = 201 ] || { echo "compra: HTTP $STATUS" >&2; exit 1; }
jq -e '.degradations == ["bonus-deferred"] and (.transactionId | type == "string")' \
    "$TMP/buy.json" >/dev/null
TX="$(jq -r '.transactionId' "$TMP/buy.json")"
BONUS="$(jq -r '.bonus' "$TMP/buy.json")"

# A obrigação deve sobreviver ao reinício do orquestrador.
docker compose restart imdtravel >/dev/null
docker compose start fidelity >/dev/null

for _ in $(seq 1 40); do
    docker compose exec -T fidelity curl -fsS \
        "http://localhost:8080/points?user=$USER_ID" > "$TMP/points.json" 2>/dev/null || true
    COUNT="$(jq --arg cid "bonus:$TX" \
        '[.entries[]? | select(.cid == $cid)] | length' "$TMP/points.json" 2>/dev/null || echo 0)"
    [ "$COUNT" = 1 ] && break
    sleep 1
done

[ "$COUNT" = 1 ] || { echo 'bônus não foi creditado após recuperação' >&2; exit 1; }
jq -e --arg cid "bonus:$TX" --argjson bonus "$BONUS" \
    '[.entries[] | select(.cid == $cid and .bonus == $bonus)] | length == 1' \
    "$TMP/points.json" >/dev/null

# Outra rodada do worker não pode duplicar o crédito.
sleep "${OUTBOX_POLL_WAIT_S:-6}"
docker compose exec -T fidelity curl -fsS \
    "http://localhost:8080/points?user=$USER_ID" > "$TMP/points.json"
jq -e --arg cid "bonus:$TX" \
    '[.entries[] | select(.cid == $cid)] | length == 1' "$TMP/points.json" >/dev/null

echo "P5 ok: venda $TX, bônus $BONUS creditado uma vez após recuperação"
