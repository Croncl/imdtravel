#!/usr/bin/env bash
#
# teste-p2-p4.sh — demonstra P2 (nenhum valor inválido), P3 (no máximo um assento
# por compra) e P4 (resposta honesta) nas condições do ./cenario.sh, que é a
# referência: mesmos parâmetros de falha, mesmo (voo, dia), compras sobrepostas (uma
# a cada INTERVALO s, sem esperar a anterior) e o mesmo balanço
# (assentos consumidos × vendas em /sales × bônus no Fidelity).
#
# Uso:  ./tests/teste-p2-p4.sh
#       ./tests/teste-p2-p4.sh | tee tests/evidencia-p2-p4.txt
#       INTERVALO=2 ./tests/teste-p2-p4.sh
#
# Cenários (p, ttlSec como no cenario.sh):
#   normal            5 × 201, degradations=[]; balanço 5/5/5
#   tempo (1, 3)      balanço fecha (assentos = vendas = bônus)
#   omissao (1, 5)    5 × 200 sell-unconfirmed; balanço 5/5/5, vendas confirmed=false;
#                     cada cid chega ao /sell no máximo 1 vez (P3)
#   resposta (1, 0)   nenhum 201, todas 503 do convert; balanço 0/0/0, nenhum /sell (P2)
#   resposta (0.5, 0) toda venda com rate em [5, 6] e valueBRL = valueUSD × rate (P2)
#   crash (1, 10)     5 × 201 bonus-deferred; assentos = vendas = 5. Bônus só
#                     informado: o reenvio depois que o Fidelity volta é o P5.
#   4 falhas juntas   /sell por cid ≤ 1; assentos = vendas
# Em todos: resposta antes de 5000ms (P1).
#
# Requer: docker compose, curl, jq. O sistema já construído (docker compose build).

set -u
cd "$(dirname "$0")/.."

IMDTRAVEL="${IMDTRAVEL:-http://localhost:${IMDTRAVEL_HOST_PORT:-8080}}"
INTERVALO="${INTERVALO:-1}"
PRAZO_MS=5000
VOO="IMD200"
DIA="2026-12-05"

for dep in docker curl jq; do
    command -v "$dep" >/dev/null 2>&1 || { echo "falta o comando: $dep" >&2; exit 2; }
done

# Nenhuma falha herdada do terminal: só as de cada cenário.
for v in $(env | grep -o '^FAULT_[A-Z_]*'); do unset "$v"; done

TMP="$(mktemp -d)"
EXEC="$(date +%s)"
PASSOU=0
FALHOU=0

verde()    { printf '\033[32m%s\033[0m' "$1"; }
vermelho() { printf '\033[31m%s\033[0m' "$1"; }
secao()    { printf '\n== %s\n' "$1"; }
bool()     { if "$@"; then echo 1; else echo 0; fi; }

# confere "descrição" "condição verdadeira?" (0/1) "detalhe se falhar"
confere() {
    if [ "$2" = 1 ]; then
        PASSOU=$((PASSOU + 1)); printf '  %s %s\n' "$(verde ok)" "$1"
    else
        FALHOU=$((FALHOU + 1)); printf '  %s %s — %s\n' "$(vermelho FALHOU)" "$1" "$3"
    fi
}

reiniciar_imdtravel() {
    docker compose restart imdtravel >/dev/null 2>&1
    docker compose up -d --no-deps --wait imdtravel >/dev/null 2>&1
}

desligar_falhas() {
    docker compose up -d --wait --no-build airlineshub exchange fidelity >/dev/null 2>&1
    reiniciar_imdtravel
}
trap 'desligar_falhas; rm -rf "$TMP"' EXIT

# subir_com "FAULT_X_P=1 ..." — como o cenario.sh: recria as três dependências já com
# a falha (estoque cheio) e reinicia o IMDTravel (breakers fechados, cache de DNS limpo).
subir_com() {
    # shellcheck disable=SC2086
    if ! env $1 docker compose up -d --wait --no-build --force-recreate \
            airlineshub exchange fidelity >"$TMP/up.log" 2>&1; then
        # O Crash derruba o Fidelity: o --wait pode acusar unhealthy. Só falha se não subiu.
        docker compose ps --status running fidelity | grep -q fidelity \
            || { cat "$TMP/up.log" >&2; exit 1; }
    fi
    reiniciar_imdtravel
    ASSENTOS_ANTES="$(docker compose exec -T airlineshub printenv CATALOG_SEATS | tr -d '\r')"
    LIMITE_LOG="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    sleep 1
}

# compras <prefixo> <n> — dispara n compras para um usuário novo, uma a cada INTERVALO s,
# sem esperar a anterior (como o cenario.sh). Resultado em $TMP/<prefixo>.status
# ("cid status ms") e corpos em $TMP/<cid>.json.
compras() {
    local pre="$1" n="$2" i cid
    USUARIO="$EXEC$pre"
    for i in $(seq 1 "$n"); do
        cid="$EXEC-$pre-$i"
        (
            r="$(curl -s -o "$TMP/$cid.json" -w '%{http_code} %{time_total}' --max-time 60 \
                -X POST "$IMDTRAVEL/buyTicket" \
                -H 'Content-Type: application/json' -H "X-Correlation-Id: $cid" \
                -d "{\"flight\":\"$VOO\",\"day\":\"$DIA\",\"user\":\"$USUARIO\"}")"
            LC_ALL=C awk -v c="$cid" '{ printf "%s %s %d\n", c, $1, $2 * 1000 }' \
                <<< "$r" > "$TMP/$cid.res"
        ) &
        [ "$i" -lt "$n" ] && sleep "$INTERVALO"
    done
    wait
    : > "$TMP/$pre.status"
    for i in $(seq 1 "$n"); do
        cid="$EXEC-$pre-$i"
        cat "$TMP/$cid.res" >> "$TMP/$pre.status"
        read -r _ status ms < "$TMP/$cid.res"
        printf '  compra %2d: HTTP %s em %5dms  %s\n' "$i" "$status" "$ms" \
            "$(jq -c 'if .error then {dependency, reason}
                      else {transactionId, rate, degradations} end' "$TMP/$cid.json" 2>/dev/null)"
    done
    confere "P1: todas responderam antes de ${PRAZO_MS}ms" \
        "$(awk -v p="$PRAZO_MS" '$2 == "000" || $3 >= p { r = 1 } END { print r ? 0 : 1 }' \
            "$TMP/$pre.status")" "alguma passou do prazo"
}

conta_status() { awk -v s="$2" '$2 == s' "$TMP/$1.status" | wc -l | tr -d ' '; }

# corpos <prefixo> <filtro jq> — quantas respostas do prefixo satisfazem o filtro
corpos() { jq -s "[.[] | select($2)] | length" "$TMP"/"$EXEC"-"$1"-*.json; }

# balanco [crash] — como o cenario.sh: assentos consumidos, vendas do usuário em /sales,
# bônus do usuário no Fidelity. Preenche CONSUMIDOS, VENDAS, BONUS e $TMP/vendas.json.
balanco() {
    if [ "${1:-}" = crash ]; then
        echo "  esperando o Fidelity voltar para contar os bônus..."
        for _ in $(seq 1 45); do
            docker compose exec -T imdtravel curl -sf --max-time 2 \
                http://fidelity:8080/health >/dev/null 2>&1 && break
            sleep 1
        done
    fi
    local depois
    depois="$(docker compose exec -T airlineshub curl -s --max-time 60 \
        "http://localhost:8080/flight?flight=$VOO&day=$DIA" < /dev/null | jq -r '.seatsAvailable')"
    CONSUMIDOS=$(( ASSENTOS_ANTES - depois ))
    curl -s "$IMDTRAVEL/sales" | jq -c --arg u "$USUARIO" '[.[] | select(.user == $u)]' \
        > "$TMP/vendas.json"
    VENDAS="$(jq length "$TMP/vendas.json")"
    BONUS="$(docker compose exec -T imdtravel curl -s --max-time 5 \
        "http://fidelity:8080/points?user=$USUARIO" < /dev/null | jq -r '.entries | length' 2>/dev/null)"
    [ -z "$BONUS" ] && BONUS="?"
    echo "  balanço: assentos consumidos $CONSUMIDOS / vendas em /sales $VENDAS / bônus $BONUS"
}

# quantas vezes, no máximo, um cid do prefixo chegou ao POST /sell do AirlinesHub
max_sell_por_cid() {
    docker compose logs airlineshub --no-log-prefix --since "$LIMITE_LOG" 2>/dev/null \
        | grep '"event":"requisicao.recebida"' | grep '"path":"/sell"' \
        | grep -o "\"cid\":\"$EXEC-$1-[0-9]*\"" | sort | uniq -c \
        | awk 'BEGIN { m = 0 } $1 > m { m = $1 } END { print m }'
}

total_sell() {
    docker compose logs airlineshub --no-log-prefix --since "$LIMITE_LOG" 2>/dev/null \
        | grep '"event":"requisicao.recebida"' | grep '"path":"/sell"' \
        | grep -c "\"cid\":\"$EXEC-$1-"
}

log_imdtravel_tem() {
    docker compose logs imdtravel --no-log-prefix --since "$LIMITE_LOG" 2>/dev/null | grep -q "$1"
}

# ------------------------------------------------------------------ normal

secao "normal — sem falha"
subir_com ""
compras normal 5
balanco
confere "P4: 5 × 201 com degraded=false e degradations=[]" \
    "$(bool [ "$(corpos normal '.degraded == false and .degradations == []')" = 5 ])" \
    "$(conta_status normal 201) compras 201"
confere "balanço 5/5/5" \
    "$(bool [ "$CONSUMIDOS/$VENDAS/$BONUS" = "5/5/5" ])" "$CONSUMIDOS/$VENDAS/$BONUS"

# ------------------------------------------------------------------ tempo

secao "tempo — FAULT_FLIGHT_P=1 FAULT_FLIGHT_TTL_SEC=3"
subir_com "FAULT_FLIGHT_P=1 FAULT_FLIGHT_TTL_SEC=3"
compras tempo 5
balanco
confere "balanço fecha: assentos = vendas = bônus" \
    "$([ "$CONSUMIDOS" = "$VENDAS" ] && [ "$VENDAS" = "$BONUS" ] && echo 1 || echo 0)" \
    "$CONSUMIDOS/$VENDAS/$BONUS"

# ------------------------------------------------------------------ omissão (P3 + P4)

secao "omissao — FAULT_SELL_P=1 FAULT_SELL_TTL_SEC=5"
subir_com "FAULT_SELL_P=1 FAULT_SELL_TTL_SEC=5"
compras omissao 5
balanco
confere "P4: nenhuma compra deu 201 (nenhuma venda foi confirmada)" \
    "$(bool [ "$(conta_status omissao 201)" = 0 ])" "$(conta_status omissao 201) compras 201"
confere "P4: 5 × 200 com sell-unconfirmed e transactionId=null" \
    "$([ "$(conta_status omissao 200)" = 5 ] && [ "$(corpos omissao \
        '.degraded == true and (.degradations | index("sell-unconfirmed")) and .transactionId == null')" = 5 ] \
        && echo 1 || echo 0)" "$(conta_status omissao 200) compras 200"
confere "P3: cada cid chegou ao /sell no máximo 1 vez" \
    "$(bool [ "$(max_sell_por_cid omissao)" -le 1 ])" "máximo $(max_sell_por_cid omissao)"
confere "P3: assentos consumidos = /sell recebidos ($(total_sell omissao))" \
    "$(bool [ "$CONSUMIDOS" = "$(total_sell omissao)" ])" "$CONSUMIDOS assentos"
confere "balanço 5/5/5 (venda incerta registrada e com bônus)" \
    "$(bool [ "$CONSUMIDOS/$VENDAS/$BONUS" = "5/5/5" ])" "$CONSUMIDOS/$VENDAS/$BONUS"
confere "P4: as vendas incertas estão em /sales com confirmed=false" \
    "$(bool [ "$(jq '[.[] | select(.confirmed == false and .transactionId == null)] | length' \
        "$TMP/vendas.json")" = 5 ])" "marca ausente"
confere "P4: log registrou sell.unconfirmed" \
    "$(bool log_imdtravel_tem '"event":"sell.unconfirmed"')" "sem sell.unconfirmed"

# ------------------------------------------------------------------ resposta (P2)

secao "resposta — FAULT_CONVERT_P=1 FAULT_CONVERT_TTL_SEC=0"
subir_com "FAULT_CONVERT_P=1 FAULT_CONVERT_TTL_SEC=0"
compras resposta 5
balanco
confere "P2: nenhuma compra deu 201 com taxa errada" \
    "$(bool [ "$(conta_status resposta 201)" = 0 ])" "$(conta_status resposta 201) compras 201"
confere "P2: todas 503 do convert (invalid-response ou circuit-open)" \
    "$(bool [ "$(corpos resposta '.dependency == "convert"')" = 5 ])" "nem todas"
confere "P2: nenhum POST /sell enviado — balanço 0/0/0" \
    "$(bool [ "$(total_sell resposta)/$CONSUMIDOS/$VENDAS/$BONUS" = "0/0/0/0" ])" \
    "/sell $(total_sell resposta), balanço $CONSUMIDOS/$VENDAS/$BONUS"
confere "P2: log registrou rate.rejected" \
    "$(bool log_imdtravel_tem '"event":"rate.rejected"')" "sem rate.rejected"

secao "resposta em metade das vezes — FAULT_CONVERT_P=0.5 FAULT_CONVERT_TTL_SEC=0"
subir_com "FAULT_CONVERT_P=0.5 FAULT_CONVERT_TTL_SEC=0"
compras resposta50 10
balanco
confere "P2: toda venda gravada tem rate numérico em [5.0, 6.0]" \
    "$(jq '[.[] | select((.rate | type) != "number" or .rate < 5 or .rate > 6)] | length == 0' \
        "$TMP/vendas.json" | sed 's/true/1/;s/false/0/')" "venda com taxa fora da faixa"
confere "P2: todo valueBRL = valueUSD × rate (±0,01) — a conta do cenario.sh" \
    "$(jq '[.[] | select(((.valueUSD * .rate) - .valueBRL) | fabs > 0.01)] | length == 0' \
        "$TMP/vendas.json" | sed 's/true/1/;s/false/0/')" "valueBRL inconsistente"
confere "balanço fecha: assentos = vendas = bônus" \
    "$([ "$CONSUMIDOS" = "$VENDAS" ] && [ "$VENDAS" = "$BONUS" ] && echo 1 || echo 0)" \
    "$CONSUMIDOS/$VENDAS/$BONUS"

# ------------------------------------------------------------------ crash (P4)

secao "crash — FAULT_BONUS_P=1 FAULT_BONUS_TTL_SEC=10"
subir_com "FAULT_BONUS_P=1 FAULT_BONUS_TTL_SEC=10"
compras crash 5
balanco crash
confere "P4: 5 × 201 — venda confirmada, o Fidelity não derruba a compra" \
    "$(bool [ "$(conta_status crash 201)" = 5 ])" "$(conta_status crash 201) de 5"
confere "P4: todas com degradations=[\"bonus-deferred\"]" \
    "$(bool [ "$(corpos crash '.degradations == ["bonus-deferred"]')" = 5 ])" "sem bonus-deferred"
confere "assentos = vendas = 5" \
    "$(bool [ "$CONSUMIDOS/$VENDAS" = "5/5" ])" "$CONSUMIDOS/$VENDAS"
echo "  (bônus: $BONUS de 5 — o reenvio depois que o Fidelity volta é o P5)"

# ------------------------------------------------------------------ 4 falhas juntas (P3)

secao "as quatro falhas juntas"
subir_com "FAULT_FLIGHT_P=0.3 FAULT_FLIGHT_TTL_SEC=3 FAULT_SELL_P=0.5 FAULT_SELL_TTL_SEC=3 \
FAULT_CONVERT_P=0.3 FAULT_CONVERT_TTL_SEC=0 FAULT_BONUS_P=0.3 FAULT_BONUS_TTL_SEC=5"
compras juntas 10
balanco
confere "P3: cada cid chegou ao /sell no máximo 1 vez" \
    "$(bool [ "$(max_sell_por_cid juntas)" -le 1 ])" "máximo $(max_sell_por_cid juntas)"
confere "P3: assentos consumidos = vendas registradas" \
    "$(bool [ "$CONSUMIDOS" = "$VENDAS" ])" "$CONSUMIDOS assentos, $VENDAS vendas"
confere "P4: vendas = compras 201 + compras 200" \
    "$(bool [ "$VENDAS" = "$(( $(conta_status juntas 201) + $(conta_status juntas 200) ))" ])" \
    "$VENDAS vendas"

# ------------------------------------------------------------------ resumo

printf '\n== Resumo: %s, %s\n' "$(verde "$PASSOU passaram")" \
    "$([ "$FALHOU" = 0 ] && echo "0 falharam" || vermelho "$FALHOU falharam")"
[ "$FALHOU" = 0 ]
