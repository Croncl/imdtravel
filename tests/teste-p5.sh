#!/usr/bin/env bash
# P5: venda confirmada com Fidelity indisponível, persistência do outbox SQLite,
# recuperação automática e crédito único após reinício do IMDTravel.
# Cobre pending (Fidelity já parado) e uncertain (crash durante POST /bonus).
# Uso: ./tests/teste-p5.sh (requer imagens construídas, docker compose, curl e jq)
set -u
cd "$(dirname "$0")/.."

for dep in docker curl jq; do
    command -v "$dep" >/dev/null 2>&1 || { echo "falta o comando: $dep" >&2; exit 2; }
done
for var in $(env | grep -o '^FAULT_[A-Z_]*'); do unset "$var"; done

IMDTRAVEL="${IMDTRAVEL:-http://localhost:${IMDTRAVEL_HOST_PORT:-8080}}"
VOO=IMD200
DIA=2026-12-05
EXEC="p5-$(date +%s)-$$"
TMP="$(mktemp -d)"
PASSOU=0
FALHOU=0

confere() {
    if [ "$2" = 1 ]; then
        PASSOU=$((PASSOU + 1)); printf '  ok %s\n' "$1"
    else
        FALHOU=$((FALHOU + 1)); printf '  FALHOU %s — %s\n' "$1" "$3"
    fi
}

esperar_imdtravel() {
    for _ in $(seq 1 30); do
        curl -fsS --max-time 2 "$IMDTRAVEL/health" >/dev/null 2>&1 && return 0
        sleep 1
    done
    echo 'o IMDTravel não ficou saudável' >&2
    return 1
}

reiniciar_imdtravel() {
    docker compose restart imdtravel >/dev/null 2>&1 && esperar_imdtravel
}

restaurar() {
    docker compose up -d --no-deps --no-build --wait airlineshub exchange fidelity >/dev/null 2>&1
    reiniciar_imdtravel >/dev/null 2>&1
    rm -rf "$TMP"
}
trap restaurar EXIT

subir_limpo() {
    docker compose up -d --no-deps --no-build --force-recreate --wait \
        airlineshub exchange fidelity >"$TMP/up.log" 2>&1 \
        || { cat "$TMP/up.log" >&2; exit 1; }
    reiniciar_imdtravel || exit 1
}

comprar() {
    local resultado
    resultado="$(curl -sS -o "$TMP/$NOME.json" -w '%{http_code} %{time_total}' \
        --max-time 5 -X POST "$IMDTRAVEL/buyTicket" \
        -H 'Content-Type: application/json' -H "X-Correlation-Id: $EXEC-$NOME" \
        -d "{\"flight\":\"$VOO\",\"day\":\"$DIA\",\"user\":\"$EXEC-$NOME\"}")" \
        || { echo "curl falhou em $NOME" >&2; exit 1; }
    read -r STATUS TEMPO <<< "$resultado"
    MS="$(LC_ALL=C awk -v t="$TEMPO" 'BEGIN { printf "%.0f", t * 1000 }')"
    TX="$(jq -r '.transactionId // empty' "$TMP/$NOME.json")"
    BONUS="$(jq -r '.bonus // empty' "$TMP/$NOME.json")"
    USER_ID="$EXEC-$NOME"
    printf '  %-12s HTTP %s em %sms  %s\n' "$NOME" "$STATUS" "$MS" \
        "$(jq -c '{transactionId, bonus, degradations}' "$TMP/$NOME.json" 2>/dev/null)"
    confere 'compra confirmada em menos de 5s com bonus-deferred' \
        "$([ "$STATUS" = 201 ] && [ "$MS" -lt 5000 ] && [ -n "$TX" ] && \
            jq -e '.degraded == true and .degradations == ["bonus-deferred"]' \
                "$TMP/$NOME.json" >/dev/null && echo 1 || echo 0)" \
        "HTTP $STATUS, ${MS}ms"
    [ "$STATUS" = 201 ] && [ -n "$TX" ] \
        || { echo 'sem venda confirmada para verificar o outbox' >&2; exit 1; }
}

# O Node do container já inclui node:sqlite; não exige sqlite3 no host.
outbox() {
    docker compose exec -T -e TEST_TX="$TX" imdtravel node -e '
      const { DatabaseSync } = require("node:sqlite");
      const db = new DatabaseSync("/data/outbox.sqlite");
      const row = db.prepare(`SELECT transaction_id, original_cid, bonus_cid,
        user, bonus, state, attempts, delivered_at FROM bonus_outbox
        WHERE transaction_id = ?`).get(process.env.TEST_TX);
      console.log(JSON.stringify(row ?? null));
      db.close();
    ' 2>/dev/null
}

confere_outbox() {
    local estado="$1" linha
    linha="$(outbox)"
    printf '  SQLite: %s\n' "$linha"
    confere "obrigação $estado para a venda e o usuário corretos" \
        "$(jq -e --arg tx "$TX" --arg cid "$EXEC-$NOME" --arg u "$USER_ID" \
            --argjson b "$BONUS" --arg s "$estado" \
            '.transaction_id == $tx and .original_cid == $cid and
             .bonus_cid == ("bonus:" + $tx) and .user == $u and
             .bonus == $b and .state == $s' <<< "$linha" >/dev/null 2>&1 \
            && echo 1 || echo 0)" "$linha"
}

ler_pontos() {
    docker compose exec -T imdtravel curl -fsS --max-time 2 \
        "http://fidelity:8080/points?user=$USER_ID" \
        > "$TMP/points.json" 2>/dev/null
}

esperar_credito() {
    local count=0
    for _ in $(seq 1 45); do
        if ler_pontos; then
            count="$(jq --arg cid "bonus:$TX" --argjson b "$BONUS" \
                '[.entries[]? | select(.cid == $cid and .bonus == $b)] | length' \
                "$TMP/points.json" 2>/dev/null)"
            [ "$count" = 1 ] && break
        fi
        sleep 1
    done
    confere 'crédito correto apareceu em GET /points após recuperação' \
        "$([ "$count" = 1 ] && echo 1 || echo 0)" "$count entradas"
    [ "$count" = 1 ] || return 1
    confere_outbox delivered
    sleep 6 # mais uma rodada do worker (OUTBOX_POLL_MS padrão: 5000)
    ler_pontos || { echo 'GET /points falhou após recuperação' >&2; return 1; }
    count="$(jq --arg cid "bonus:$TX" \
        '[.entries[]? | select(.cid == $cid)] | length' "$TMP/points.json")"
    confere 'crédito continuou único após outra rodada do worker' \
        "$([ "$count" = 1 ] && echo 1 || echo 0)" "$count entradas"
}

echo '== Fidelity parado antes do POST /bonus: pending =='
subir_limpo
NOME=parado
docker compose stop fidelity >/dev/null || exit 1
comprar
confere_outbox pending
reiniciar_imdtravel || exit 1
confere_outbox pending
docker compose start fidelity >/dev/null || exit 1
esperar_credito || exit 1

echo '== Crash durante o POST /bonus: uncertain e conciliação =='
subir_limpo
NOME=crash
env FAULT_BONUS_P=1 FAULT_BONUS_TTL_SEC=10 docker compose up -d --no-deps \
    --no-build --force-recreate --wait fidelity >"$TMP/up.log" 2>&1 \
    || { cat "$TMP/up.log" >&2; exit 1; }
reiniciar_imdtravel || exit 1 # limpa o DNS após recriar o Fidelity
comprar
confere_outbox uncertain
reiniciar_imdtravel || exit 1
confere_outbox uncertain
# Sem desligar p=1, cada reenvio dispara outro crash; a recuperação exige
# recriar apenas o Fidelity sem a falha e renovar o DNS no IMDTravel.
docker compose up -d --no-deps --no-build --wait fidelity >"$TMP/up.log" 2>&1 \
    || { cat "$TMP/up.log" >&2; exit 1; }
reiniciar_imdtravel || exit 1
esperar_credito || exit 1

printf '\nP5: %d verificações passaram; %d falharam.\n' "$PASSOU" "$FALHOU"
[ "$FALHOU" -eq 0 ]
