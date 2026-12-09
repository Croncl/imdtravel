#!/usr/bin/env bash
#
# executar.sh — Parte 3: roda o IMDTravel de uma tag com as quatro falhas ligadas e mede.
#
# Uso:
#   ./evidencias/executar.sh BASELINE
#   ./evidencias/executar.sh FAULT-TOLERANT
#
# Os parâmetros (p e ttlSec das falhas, compras, intervalo entre compras...) vêm de
# evidencias/parametros.env e são os mesmos para as duas versões. Para uma rodada curta
# de calibração, sobrescreva no terminal: COMPRAS=20 ./evidencias/executar.sh BASELINE
# (rodadas assim vão para evidencias/calibracao/, não sobrescrevem as oficiais).
#
# O que o script faz:
#   1. extrai o código do IMDTravel da tag pedida (git archive) — nenhum código é editado;
#   2. derruba tudo e apaga os volumes: dependências recriadas e registro de vendas vazio;
#   3. sobe as dependências (imagem parte2) com as quatro falhas ligadas e o IMDTravel da tag;
#   4. dispara COMPRAS compras em ritmo fixo (uma a cada INTERVALO_MS), espalhadas pelos 21 pares;
#   5. espera ESPERA_FINAL_S (o outbox da FAULT-TOLERANT credita bônus pendentes);
#   6. coleta /sales, /health, estoque de cada par, pontos de cada usuário e os logs;
#   7. calcula o resumo e recorta do log os trechos que mostram cada mecanismo agindo;
#   8. derruba o ambiente (MANTER=1 deixa no ar para inspeção).
#
# Saída em evidencias/<VERSAO>/:
#   compras.csv        uma linha por compra (status, tempo, degradações)
#   compras.jsonl      o mesmo, com o corpo completo da resposta
#   sales.json         GET /sales do IMDTravel
#   health.json        GET /health do IMDTravel
#   estoque.json       assentos restantes de cada (voo, dia) no AirlinesHub
#   pontos.json        GET /points de cada usuário no Fidelity
#   logs/<svc>.jsonl   log JSON de cada serviço
#   trechos.txt        trechos de log por X-Correlation-Id: um por mecanismo / status
#   resumo.json        as medidas da tabela de comparação
#   resumo.txt         o mesmo, legível
#
# Requer: git, docker compose, curl, jq.

set -euo pipefail

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
cd "$RAIZ"

VERSAO="${1:-}"
case "$VERSAO" in
    BASELINE|FAULT-TOLERANT) ;;
    *) sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
for dep in git docker curl jq; do
    command -v "$dep" >/dev/null || { echo "falta o comando: $dep" >&2; exit 2; }
done
git rev-parse -q --verify "refs/tags/$VERSAO" >/dev/null \
    || { echo "a tag $VERSAO não existe (git fetch --tags)" >&2; exit 2; }

# Parâmetros: o arquivo, com sobrescrita opcional pelo ambiente.
declare -A SOBRESCRITO=()
for v in $(grep -oE '^[A-Z_]+' evidencias/parametros.env); do
    [ -n "${!v:-}" ] && SOBRESCRITO[$v]="${!v}"
done
set -a
# shellcheck source=parametros.env
. evidencias/parametros.env
for v in "${!SOBRESCRITO[@]}"; do printf -v "$v" '%s' "${SOBRESCRITO[$v]}"; done
set +a

if [ "${#SOBRESCRITO[@]}" -gt 0 ]; then
    SAIDA="evidencias/calibracao/$VERSAO"
else
    SAIDA="evidencias/$VERSAO"
fi
export VERSAO
export IMDTRAVEL_SRC="$RAIZ/evidencias/.build/$VERSAO"
export P3_PORTA="${P3_PORTA:-18080}"
URL="http://localhost:$P3_PORTA"
DC=(docker compose -p imdtravel-p3 -f evidencias/docker-compose.yml)
RUN="$(date +%Y%m%d%H%M%S)"
PREFIXO="$( [ "$VERSAO" = BASELINE ] && echo bl || echo ft )-$RUN"

titulo() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
linha()  { printf '   %s\n' "$*"; }

titulo "IMDTravel $VERSAO ($(git rev-parse --short "$VERSAO^{commit}")) com as quatro falhas ligadas"
linha "Tempo    GET /flight   p=$FAULT_FLIGHT_P  ttl=${FAULT_FLIGHT_TTL_SEC}s"
linha "Omissão  POST /sell    p=$FAULT_SELL_P  ttl=${FAULT_SELL_TTL_SEC}s"
linha "Resposta GET /convert  p=$FAULT_CONVERT_P  ttl=${FAULT_CONVERT_TTL_SEC}s"
linha "Crash    POST /bonus   p=$FAULT_BONUS_P  ttl=${FAULT_BONUS_TTL_SEC}s"
linha "$COMPRAS compras, uma a cada $INTERVALO_MS ms, prazo ${PRAZO_MS} ms, espera final ${ESPERA_FINAL_S}s"
[ "${#SOBRESCRITO[@]}" -gt 0 ] && linha "parâmetros sobrescritos (${!SOBRESCRITO[*]}): saída em $SAIDA"

# --- 1. código da tag --------------------------------------------------------------------
titulo "Extraindo imd-travel/ da tag $VERSAO"
rm -rf "$IMDTRAVEL_SRC"
mkdir -p "$IMDTRAVEL_SRC"
git archive "$VERSAO" imd-travel | tar -x --strip-components=1 -C "$IMDTRAVEL_SRC"
linha "$IMDTRAVEL_SRC"

# --- 2 e 3. estado limpo e subida --------------------------------------------------------
titulo "Estado limpo: derrubando o ambiente e apagando os volumes"
"${DC[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
titulo "Subindo dependências (parte2, falhas ligadas) e IMDTravel $VERSAO"
mkdir -p evidencias/.build
if ! "${DC[@]}" up -d --build --wait > "evidencias/.build/up-$VERSAO.log" 2>&1; then
    tail -20 "evidencias/.build/up-$VERSAO.log" >&2
    echo "a subida falhou (log completo em evidencias/.build/up-$VERSAO.log)" >&2
    exit 1
fi
linha "pronto"
curl -sf --max-time 5 "$URL/health" >/dev/null \
    || { echo "o IMDTravel não responde em $URL/health" >&2; exit 1; }
INICIO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

rm -rf "$SAIDA"
mkdir -p "$SAIDA/compras" "$SAIDA/logs"

# --- 4. compras --------------------------------------------------------------------------
titulo "Compras ($COMPRAS, uma a cada $INTERVALO_MS ms)"
T0="$(date +%s%3N)"
comprar() {
    local i="$1" voos=(IMD100 IMD200 IMD300)
    local voo="${voos[$(( i % 3 ))]}"
    local dia="2026-12-0$(( (i / 3) % 7 + 1 ))"
    local user="${PREFIXO}-u$(( i % 10 ))" cid="${PREFIXO}-$i"
    local corpo="$SAIDA/compras/$i.body" inicio fim r codigo
    inicio="$(date +%s%3N)"
    r="$(curl -s --max-time "$CURL_MAX_TIME" -o "$corpo" -w '%{http_code}' \
        -X POST "$URL/buyTicket" -H 'Content-Type: application/json' \
        -H "X-Correlation-Id: $cid" \
        -d "{\"flight\":\"$voo\",\"day\":\"$dia\",\"user\":\"$user\"}" || true)"
    fim="$(date +%s%3N)"
    codigo="$(( 10#${r:-000} ))"   # 000 = sem resposta → 0
    jq -nc --argjson i "$i" --arg cid "$cid" --arg voo "$voo" --arg dia "$dia" \
        --arg user "$user" --argjson st "$codigo" --argjson ms "$(( fim - inicio ))" \
        --argjson t "$(( inicio - T0 ))" --rawfile b "$corpo" \
        '{i:$i, cid:$cid, flight:$voo, day:$dia, user:$user, inicioMs:$t, status:$st, ms:$ms,
          corpo:($b | fromjson? // (if $b == "" then null else $b end))}' \
        > "$SAIDA/compras/$i.json"
    rm -f "$corpo"
    printf '.'
}
# Ritmo fixo de chegada: a compra i sai em T0 + (i-1) × INTERVALO_MS, sem esperar as anteriores.
# As duas versões recebem a mesma carga no mesmo tempo, por mais lenta que seja a resposta.
for i in $(seq 1 "$COMPRAS"); do
    alvo=$(( T0 + (i - 1) * INTERVALO_MS ))
    agora="$(date +%s%3N)"
    [ "$alvo" -gt "$agora" ] && sleep "$(awk -v ms=$(( alvo - agora )) 'BEGIN{printf "%.3f", ms/1000}')"
    comprar "$i" &
done
wait
echo
linha "compras disparadas em $(( ($(date +%s%3N) - T0) / 1000 ))s"

jq -s 'sort_by(.i)[]' -c "$SAIDA"/compras/*.json > "$SAIDA/compras.jsonl"
rm -rf "$SAIDA/compras"
{
    echo "i,cid,flight,day,user,inicio_ms,status,tempo_ms,degradations,erro"
    jq -r '[.i, .cid, .flight, .day, .user, .inicioMs, .status, .ms,
            ((.corpo.degradations? // []) | join("|")),
            ((if (.corpo|type) == "object" then (.corpo.reason // .corpo.error // "") else "" end)
              | tostring | gsub(","; ";"))] | @csv' "$SAIDA/compras.jsonl"
} > "$SAIDA/compras.csv"

# --- 5. espera ---------------------------------------------------------------------------
titulo "Esperando ${ESPERA_FINAL_S}s antes de contar (mesma espera nas duas versões)"
sleep "$ESPERA_FINAL_S"

# --- 6. coleta ---------------------------------------------------------------------------
titulo "Coletando /sales, estoque, pontos e logs"
curl -s --max-time 10 "$URL/sales" > "$SAIDA/sales.json"
curl -s --max-time 10 "$URL/health" > "$SAIDA/health.json" || true

# Uma leitura dentro do container, que pode cair numa janela de falha: tenta de novo.
ler() {  # ler <serviço> <caminho>
    local t
    for t in $(seq 1 30); do
        if "${DC[@]}" exec -T "$1" curl -sf --max-time 15 \
                -H "X-Correlation-Id: ${PREFIXO}-leitura" "http://localhost:8080$2" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    echo null
}
{
    for voo in IMD100 IMD200 IMD300; do for d in 1 2 3 4 5 6 7; do
        ler airlineshub "/flight?flight=$voo&day=2026-12-0$d"; echo
    done; done
} | jq -s 'map(select(. != null) | {flight, day, seatsAvailable})' > "$SAIDA/estoque.json"
{
    for u in 0 1 2 3 4 5 6 7 8 9; do ler fidelity "/points?user=${PREFIXO}-u$u"; echo; done
} | jq -s 'map(select(. != null))' > "$SAIDA/pontos.json"

for svc in imdtravel airlineshub exchange fidelity; do
    "${DC[@]}" logs --no-log-prefix --since "$INICIO" "$svc" 2>/dev/null \
        | jq -cR 'fromjson? // empty' > "$SAIDA/logs/$svc.jsonl"
done

# --- 7. resumo ---------------------------------------------------------------------------
titulo "Resumo"
LUGARES=$(( 3 * 7 * 20 ))
jq -n \
    --arg versao "$VERSAO" --arg commit "$(git rev-parse --short "$VERSAO^{commit}")" \
    --arg inicio "$INICIO" --arg maquina "$(uname -srm); $(nproc) CPUs; $(free -g | awk '/Mem/{print $2}') GB" \
    --argjson prazo "$PRAZO_MS" --argjson lugares "$LUGARES" \
    --argjson parametros "$(jq -n 'env | with_entries(select(.key | test("^(FAULT_|COMPRAS|INTERVALO_MS|CURL_MAX_TIME|PRAZO_MS|ESPERA_FINAL_S)")))')" \
    --slurpfile compras "$SAIDA/compras.jsonl" \
    --slurpfile sales "$SAIDA/sales.json" \
    --slurpfile estoque "$SAIDA/estoque.json" \
    --slurpfile pontos "$SAIDA/pontos.json" \
    --slurpfile im "$SAIDA/logs/imdtravel.jsonl" \
    --slurpfile ah "$SAIDA/logs/airlineshub.jsonl" \
    --slurpfile ex "$SAIDA/logs/exchange.jsonl" \
    --slurpfile fi "$SAIDA/logs/fidelity.jsonl" '
    def pct(p): sort | if length == 0 then null else .[((length * p) | ceil) - 1] end;
    def invalida:
        (.rate | type) != "number" or .rate < 5 or .rate > 6
        or (.valueBRL | type) != "number" or .valueBRL <= 0
        or (.valueUSD | type) != "number" or .valueUSD <= 0
        or (((.valueBRL - .valueUSD * .rate) | fabs) > 0.01);
    # Janelas abertas pelas compras (e pelo outbox); as leituras da coleta, no fim, não contam.
    def janelas: map(select(.event == "falha.disparada"
                            and ((.cid // "") | endswith("-leitura") | not)));
    ($compras) as $c
    | ($sales[0] | if type == "array" then . else (.sales? // []) end) as $vendas
    | ($c | map(select(.status != 0)) | map(.ms)) as $tempos
    | ($estoque[0] | map(.seatsAvailable) | add // 0) as $restantes
    | ($lugares - $restantes) as $consumidos
    | ($pontos[0] | map(.entries) | add // []) as $creditos
    | {
        versao: $versao, commit: $commit, inicio: $inicio, maquina: $maquina,
        parametros: $parametros,
        comprasTentadas: ($c | length),
        duracaoDasComprasS: (($c | map(.inicioMs + .ms) | max) / 1000 | round),
        concorrenciaMaxima: ($c | map([.inicioMs, 1], [.inicioMs + .ms, -1]) | sort
            | reduce .[] as $e ({n: 0, max: 0}; .n += $e[1] | .max = ([.max, .n] | max)) | .max),
        comprasConcluidas201: ($c | map(select(.status == 201)) | length),
        respostasPorCodigo: ($c | group_by(.status)
            | map({key: (if .[0].status == 0 then "sem resposta" else (.[0].status | tostring) end),
                   value: length}) | from_entries),
        tempoMs: {
            medio: (if ($tempos | length) > 0 then ($tempos | add / length | round) else null end),
            p95: ($tempos | pct(0.95)),
            maximo: ($tempos | max)
        },
        comprasAlemDoPrazo: ($c | map(select(.status == 0 or .ms > $prazo)) | length),
        vendasEmSales: ($vendas | length),
        vendasComValorInvalido: ($vendas | map(select(invalida)) | length),
        vendasNaoConfirmadas: ($vendas | map(select(.confirmed == false)) | length),
        estoqueLido: "\($estoque[0] | length) de 21 pares",
        assentosConsumidos: $consumidos,
        assentosSemVendaRegistrada: ([$consumidos - ($vendas | length), 0] | max),
        sellRecebidosPeloAirlineshub: ($ah | map(select(.event == "requisicao.recebida" and .path == "/sell")) | length),
        maxSellPorCompra: ($ah | map(select(.event == "requisicao.recebida" and .path == "/sell"))
            | group_by(.cid) | map(length) | max // 0),
        bonusDevidos: $consumidos,
        bonusCreditados: ($creditos | length),
        bonusCreditadosEmDuplicidade: ($creditos | group_by(.cid)
            | map(select(length > 1) | length - 1) | add // 0),
        degradacoes: ($c | map(.corpo.degradations? // [] | .[]) | group_by(.) | map({key: .[0], value: length}) | from_entries),
        janelasDeFalha: {
            "Tempo (/flight)":     ($ah | janelas | map(select(.tipo == "tempo"))   | length),
            "Omissão (/sell)":     ($ah | janelas | map(select(.tipo == "omissao")) | length),
            "Resposta (/convert)": ($ex | janelas | length),
            "Crash (/bonus)":      ($fi | janelas | length)
        },
        eventosDoImdtravel: ($im | map(.event) | map(select(test("^(call\\.|http\\.request|log$)") | not))
            | group_by(.) | map({key: .[0], value: length}) | from_entries)
      }' > "$SAIDA/resumo.json"

jq -r '
    "versão                                   \(.versao) (\(.commit))",
    "máquina                                  \(.maquina)",
    "",
    "compras tentadas                         \(.comprasTentadas) em \(.duracaoDasComprasS)s (máximo de \(.concorrenciaMaxima) simultâneas)",
    "compras concluídas (201)                 \(.comprasConcluidas201)",
    "respostas por código                     \(.respostasPorCodigo | to_entries | map("\(.key): \(.value)") | join(", "))",
    "tempo de resposta (médio / p95 / máximo) \(.tempoMs.medio) / \(.tempoMs.p95) / \(.tempoMs.maximo) ms",
    "compras além do prazo (\(.parametros.PRAZO_MS) ms)          \(.comprasAlemDoPrazo)",
    "vendas em /sales                         \(.vendasEmSales) (não confirmadas: \(.vendasNaoConfirmadas))",
    "vendas com valor inválido em /sales      \(.vendasComValorInvalido)",
    "assentos consumidos no AirlinesHub       \(.assentosConsumidos) (estoque lido: \(.estoqueLido))",
    "assentos sem venda registrada            \(.assentosSemVendaRegistrada)",
    "POST /sell recebidos (máximo por compra) \(.sellRecebidosPeloAirlineshub) (\(.maxSellPorCompra))",
    "bônus devidos × creditados               \(.bonusDevidos) × \(.bonusCreditados) (duplicados: \(.bonusCreditadosEmDuplicidade))",
    "",
    "janelas de falha abertas                 \(.janelasDeFalha | to_entries | map("\(.key) \(.value)") | join(", "))",
    "degradações declaradas                   \(.degradacoes | to_entries | map("\(.key) \(.value)") | join(", ") | if . == "" then "-" else . end)",
    "eventos do IMDTravel                     \(.eventosDoImdtravel | to_entries | map("\(.key) \(.value)") | join(", "))"
' "$SAIDA/resumo.json" | tee "$SAIDA/resumo.txt" | sed 's/^/   /'

# --- 7b. trechos de log por X-Correlation-Id --------------------------------------------
# head e break fecham o pipe cedo de propósito: aqui pipefail/errexit derrubariam o script.
set +eo pipefail
cat "$SAIDA"/logs/*.jsonl | jq -sc 'sort_by(.ts)[]' > "$SAIDA/logs/todos.jsonl"
formatar() {  # linhas JSON → texto: hora, serviço, cid, evento e campos úteis
    jq -r '[ .ts[11:23], .svc, (.cid // "-"), .event,
             (if .ms != null and .ms != 0 then "ms=\(.ms)" else empty end),
             (to_entries | map(select(.key | IN("ts","svc","cid","event","ms","level","logger","msg") | not))
               | map("\(.key)=\(.value | tostring | .[0:80])") | join(" ")) ]
           | map(select(. != "")) | join("  ")'
}
caminho() {  # todas as linhas de um cid, de todos os serviços
    jq -c --arg cid "$1" 'select(.cid == $cid)' "$SAIDA/logs/todos.jsonl" | formatar | sed 's/^/   /'
}
{
    echo "Trechos de log da execução $VERSAO ($INICIO). Um X-Correlation-Id por linha de evidência."
    mostrados=" "
    for ev in rate.rejected price.rejected sell.unconfirmed price.from_cache rate.from_cache \
              bonus.deferred bonus.uncertain bonus.reconciled bonus.retry_after_recovery bonus.delivered; do
        # a primeira compra com esse evento que ainda não apareceu num trecho anterior
        cid="$(jq -r --arg ev "$ev" 'select(.event == $ev and .cid != "-") | .cid' \
                 "$SAIDA/logs/imdtravel.jsonl" | while read -r c; do
                     case "$mostrados" in *" $c "*) ;; *) echo "$c"; break ;; esac
                 done)"
        if [ -z "$cid" ]; then
            jq -e --arg ev "$ev" 'select(.event == $ev)' "$SAIDA/logs/imdtravel.jsonl" >/dev/null \
                && { echo; echo "== $ev — ver o trecho acima"; }
            continue
        fi
        mostrados="$mostrados$cid "
        echo; echo "== $ev — caminho da compra $cid"
        caminho "$cid"
    done
    if jq -e 'select(.event | test("^cb\\."))' "$SAIDA/logs/imdtravel.jsonl" >/dev/null 2>&1; then
        echo; echo "== Circuit Breaker — mudanças de estado (primeiras 12)"
        jq -c 'select(.event | test("^cb\\."))' "$SAIDA/logs/imdtravel.jsonl" | head -12 | formatar | sed 's/^/   /'
    fi
    # P2: venda gravada em /sales com valor inválido (esperado só na BASELINE)
    cid="$(jq -r '(if type == "array" then . else [] end)[]
        | select((.rate | type) != "number" or .rate < 5 or .rate > 6
                 or (.valueBRL | type) != "number" or .valueBRL <= 0)
        | .correlationId' "$SAIDA/sales.json" | head -1)"
    if [ -n "$cid" ]; then
        echo; echo "== Venda gravada com valor inválido (P2) — $cid"
        echo "   em /sales: $(jq -c --arg c "$cid" '.[] | select(.correlationId == $c)' "$SAIDA/sales.json")"
        caminho "$cid"
    fi
    # P3/P4: /sell que vendeu e não respondeu (Omissão) — o que o IMDTravel fez com isso
    cid="$(jq -r 'select(.event == "resposta.omitida" and .path == "/sell") | .cid' \
             "$SAIDA/logs/airlineshub.jsonl" | head -1)"
    if [ -n "$cid" ]; then
        c="$(jq -c --arg c "$cid" 'select(.cid == $c)' "$SAIDA/compras.jsonl")"
        echo; echo "== /sell vendeu e não respondeu (Omissão) — $cid, status $(echo "$c" | jq -r .status)"
        echo "   resposta: $(echo "$c" | jq -c .corpo | cut -c1-240)"
        echo "   em /sales: $(jq -c --arg c "$cid" '(if type == "array" then . else [] end)[] | select(.correlationId == $c)' "$SAIDA/sales.json" | grep . || echo 'nenhuma venda registrada')"
        caminho "$cid"
    fi
    echo; echo "== Uma compra de cada status HTTP"
    for st in $(jq -r '.status' "$SAIDA/compras.jsonl" | sort -u); do
        c="$(jq -c --argjson st "$st" 'select(.status == $st)' "$SAIDA/compras.jsonl" | head -1)"
        cid="$(echo "$c" | jq -r .cid)"
        echo; echo "-- status $st: $cid em $(echo "$c" | jq -r .ms) ms"
        echo "   resposta: $(echo "$c" | jq -c .corpo | cut -c1-240)"
        caminho "$cid"
    done
} > "$SAIDA/trechos.txt"
linha "trechos de log em $SAIDA/trechos.txt"

set -eo pipefail

# --- 8. fim ------------------------------------------------------------------------------
if [ "${MANTER:-0}" = 1 ]; then
    linha "ambiente mantido no ar (projeto imdtravel-p3, porta $P3_PORTA)"
else
    "${DC[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    linha "ambiente derrubado"
fi
linha "saídas em $SAIDA/"
