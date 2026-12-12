#!/usr/bin/env bash
#
# comparar.sh — junta os resumos das duas execuções na tabela da seção 3.3 da especificação.
#
# Uso:
#   ./evidencias/comparar.sh              usa evidencias/BASELINE e evidencias/FAULT-TOLERANT
#   ./evidencias/comparar.sh calibracao   usa evidencias/calibracao/...
#
# Saída: a tabela alinhada na tela e, em Markdown, em <pasta>/comparacao.md.

set -euo pipefail
cd "$(dirname "$0")"
PASTA="${1:-.}"
BL="$PASTA/BASELINE/resumo.json"
FT="$PASTA/FAULT-TOLERANT/resumo.json"
for f in "$BL" "$FT"; do
    [ -f "$f" ] || { echo "falta $f: rode ./evidencias/executar.sh antes" >&2; exit 2; }
done

jq -rn --slurpfile b "$BL" --slurpfile f "$FT" '
    $b[0] as $B | $f[0] as $F
    | def codigos(r): r.respostasPorCodigo | to_entries | map("\(.key): \(.value)") | join(", ");
      def tempos(r): "\(r.tempoMs.medio) / \(r.tempoMs.p95) / \(r.tempoMs.maximo)";
      def lin(nome; a; b): "| \(nome) | \(a) | \(b) |";
    "| Medida | BASELINE (\($B.commit)) | FAULT-TOLERANT (\($F.commit)) |",
    "|---|---|---|",
    lin("Compras tentadas"; $B.comprasTentadas; $F.comprasTentadas),
    lin("Compras concluídas (201)"; $B.comprasConcluidas201; $F.comprasConcluidas201),
    lin("Respostas por código"; codigos($B); codigos($F)),
    lin("Tempo de resposta (ms): médio / p95 / máximo"; tempos($B); tempos($F)),
    lin("Compras que passaram do prazo (\($B.parametros.PRAZO_MS) ms)"; $B.comprasAlemDoPrazo; $F.comprasAlemDoPrazo),
    lin("Vendas com valor inválido em `/sales`"; $B.vendasComValorInvalido; $F.vendasComValorInvalido),
    lin("Assentos consumidos sem venda registrada"; $B.assentosSemVendaRegistrada; $F.assentosSemVendaRegistrada),
    lin("Bônus devidos × creditados"; "\($B.bonusDevidos) × \($B.bonusCreditados)"; "\($F.bonusDevidos) × \($F.bonusCreditados)"),
    "",
    "| Contexto | BASELINE | FAULT-TOLERANT |",
    "|---|---|---|",
    lin("Assentos consumidos / vendas em `/sales`"; "\($B.assentosConsumidos) / \($B.vendasEmSales)"; "\($F.assentosConsumidos) / \($F.vendasEmSales) (não confirmadas: \($F.vendasNaoConfirmadas))"),
    lin("`POST /sell` recebidos (máximo por compra)"; "\($B.sellRecebidosPeloAirlineshub) (\($B.maxSellPorCompra))"; "\($F.sellRecebidosPeloAirlineshub) (\($F.maxSellPorCompra))"),
    lin("Bônus creditados em duplicidade"; $B.bonusCreditadosEmDuplicidade; $F.bonusCreditadosEmDuplicidade),
    lin("Janelas de falha abertas"; ($B.janelasDeFalha | to_entries | map("\(.key) \(.value)") | join(", ")); ($F.janelasDeFalha | to_entries | map("\(.key) \(.value)") | join(", "))),
    "",
    "Parâmetros (iguais nas duas): \($B.parametros | to_entries | sort_by(.key) | map("`\(.key)=\(.value)`") | join(" ")). Máquina: \($B.maquina)."
    + (if ($B.parametros != $F.parametros) then "\n\n**ATENÇÃO: os parâmetros das duas execuções são diferentes — a comparação não vale.**" else "" end)
' > "$PASTA/comparacao.md"

# Na tela, a mesma comparação em colunas alinhadas (o Markdown fica no arquivo).
tabela() { column -t -s '|' -o '   '; }
echo
jq -rn --slurpfile b "$BL" --slurpfile f "$FT" '
    $b[0] as $B | $f[0] as $F
    | def codigos(r): r.respostasPorCodigo | to_entries | map("\(.key): \(.value)") | join(", ");
      def tempos(r): "\(r.tempoMs.medio) / \(r.tempoMs.p95) / \(r.tempoMs.maximo)";
      def lin(nome; a; b): "\(nome)|\(a)|\(b)";
    lin("MEDIDA"; "BASELINE (\($B.commit))"; "FAULT-TOLERANT (\($F.commit))"),
    lin("Compras tentadas"; $B.comprasTentadas; $F.comprasTentadas),
    lin("Compras concluídas (201)"; $B.comprasConcluidas201; $F.comprasConcluidas201),
    lin("Respostas por código"; codigos($B); codigos($F)),
    lin("Tempo de resposta (ms): médio / p95 / máx."; tempos($B); tempos($F)),
    lin("Compras além do prazo (\($B.parametros.PRAZO_MS) ms)"; $B.comprasAlemDoPrazo; $F.comprasAlemDoPrazo),
    lin("Vendas com valor inválido em /sales"; $B.vendasComValorInvalido; $F.vendasComValorInvalido),
    lin("Assentos consumidos sem venda registrada"; $B.assentosSemVendaRegistrada; $F.assentosSemVendaRegistrada),
    lin("Bônus devidos × creditados"; "\($B.bonusDevidos) × \($B.bonusCreditados)"; "\($F.bonusDevidos) × \($F.bonusCreditados)"),
    lin(" "; " "; " "),
    lin("CONTEXTO"; " "; " "),
    lin("Assentos consumidos / vendas em /sales"; "\($B.assentosConsumidos) / \($B.vendasEmSales)"; "\($F.assentosConsumidos) / \($F.vendasEmSales) (\($F.vendasNaoConfirmadas) não confirmadas)"),
    lin("POST /sell recebidos (máximo por compra)"; "\($B.sellRecebidosPeloAirlineshub) (\($B.maxSellPorCompra))"; "\($F.sellRecebidosPeloAirlineshub) (\($F.maxSellPorCompra))"),
    lin("Bônus creditados em duplicidade"; $B.bonusCreditadosEmDuplicidade; $F.bonusCreditadosEmDuplicidade),
    ($B.janelasDeFalha | keys_unsorted[]) as $k
    | lin("Janelas de falha: \($k)"; $B.janelasDeFalha[$k]; ($F.janelasDeFalha[$k] // 0))
' | tabela | awk 'NR == 1 { print; s = $0; gsub(/./, "-", s); print s; next } { print }'
echo
echo "Parâmetros iguais nas duas execuções: $(jq -r '.parametros | to_entries | sort_by(.key) | map("\(.key)=\(.value)") | join(" ")' "$BL")" | fold -s -w 100
jq -e --slurpfile f "$FT" '.parametros == $f[0].parametros' "$BL" >/dev/null \
    || echo "ATENÇÃO: os parâmetros das duas execuções são diferentes — a comparação não vale."
[ "$PASTA" = . ] && md=evidencias/comparacao.md || md="evidencias/$PASTA/comparacao.md"
echo "Tabela em Markdown: $md"
