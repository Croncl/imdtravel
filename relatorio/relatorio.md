---
instituicao: UNIVERSIDADE FEDERAL DO RIO GRANDE DO NORTE
centro: INSTITUTO METRÓPOLE DIGITAL
titulo: IMDTRAVEL: TOLERÂNCIA A FALHAS
subtitulo: Explicação e demonstração dos mecanismos
natureza: Relatório apresentado à disciplina DIM0534 – Tópicos Especiais em Engenharia de Software IV, do Instituto Metrópole Digital da Universidade Federal do Rio Grande do Norte, como parte da avaliação do projeto IMDTravel (Parte 3).
autor: Cristovão Lacerda Cronje
autor: Matheus Gabriel Souto de Lira Freitas
autor: Tiago Rodrigues dos Santos
cidade: Natal
ano: 2026
---

# Resumo

Este relatório apresenta a Parte 3 do projeto IMDTravel, desenvolvido na disciplina DIM0534. O IMDTravel é um serviço de compra de passagens aéreas que depende de três outros serviços (AirlinesHub, Exchange e Fidelity), sujeitos a falhas de tempo, de resposta, de omissão e de *crash*. Explicamos os sete mecanismos de tolerância a falhas implementados na Parte 2 (timeout com prazo total, *circuit breaker*, validação dos valores recebidos, chamada única à venda, resposta honesta, *outbox* do bônus e cache de preço e taxa), relacionando cada um a um padrão do catálogo de Hanmer, à falha que trata e à propriedade que garante. Em seguida, executamos a versão sem proteção (BASELINE) e a versão tolerante (FAULT-TOLERANT) com as quatro falhas ligadas ao mesmo tempo, usando o mesmo script e os mesmos parâmetros, com 120 compras em cada execução. Ao contrário da BASELINE, a versão tolerante não teve compras além do prazo, valores inválidos gravados, assentos sem registro, respostas 500 nem bônus perdidos. O custo foi um número maior de compras recusadas com 503, principalmente pelo *circuit breaker* da venda, cujo tempo de reabertura se mostrou longo para janelas de falha de 5 segundos.

**Palavras-chave:** tolerância a falhas; microsserviços; *circuit breaker*; padrões de projeto.

# Sumário

## 1 Introdução

O IMDTravel é um sistema de compra de passagens aéreas. Uma compra (`POST /buyTicket`) depende de três serviços, chamados sempre na mesma ordem, e cada chamada está sujeita a um tipo de falha, como mostra a [[fig-deps]].

Figura[fig-deps]: Dependências chamadas em uma compra e a falha de cada uma

```
cliente ──POST /buyTicket──► IMDTravel ──1. GET  /flight ──► AirlinesHub   falha: Tempo
                                       ──2. GET  /convert──► Exchange      falha: Resposta
                                       ──3. POST /sell   ──► AirlinesHub   falha: Omissão
                                       ──4. POST /bonus  ──► Fidelity      falha: Crash
```

O projeto foi feito em três partes, resumidas no [[q-partes]].

Quadro[q-partes]: As três partes do projeto

| Parte | O que foi feito | Resultado |
|---|---|---|
| 1 | O IMDTravel escrito como se tudo sempre funcionasse: sem try/catch, validação, cache ou retry. | tag BASELINE |
| 2 | Falhas injetadas nas dependências (Tempo, Resposta, Omissão e Crash) e o IMDTravel tornado tolerante a elas, para garantir as propriedades P1 a P7. | tag FAULT-TOLERANT |
| 3 | A demonstração: explicar cada mecanismo de tolerância a falhas, mostrando no código como funciona, e provar, executando as duas versões com todas as falhas ligadas, que a versão tolerante tolera de fato o que a outra não tolera. | este relatório, o script `evidencias/executar.sh` e as saídas em `evidencias/` |

Nesta parte o IMDTravel não muda: implementamos apenas a forma de executar e medir as duas versões, que são executadas com o mesmo procedimento e os mesmos parâmetros.

O restante do relatório está organizado da seguinte forma. A Seção 2 lista os mecanismos e mostra como eles convivem no caminho de uma compra. A Seção 3 explica cada mecanismo. A Seção 4 descreve o procedimento de execução. A Seção 5 compara as duas versões e mostra cada mecanismo em ação nos logs. A Seção 6 avalia o que melhorou e o que não melhorou como esperado, e a Seção 7 conclui o relatório.

## 2 Os mecanismos e a visão de conjunto

O IMDTravel da versão FAULT-TOLERANT tem sete mecanismos de tolerância a falhas, listados no [[q-mec]]. Os nomes dos padrões seguem o catálogo de Hanmer (2007); o *Circuit Breaker* é descrito por Nygard (2018). As propriedades P1 a P7 são as definidas na especificação da Parte 2.

Quadro[q-mec]: Mecanismos, padrões, falhas tratadas e propriedades garantidas

| Mecanismo | Padrão (Hanmer, 2007) | Falha tratada | Propriedades |
|---|---|---|---|
| M1 Timeout com cancelamento e prazo total | Watchdog + Realistic Threshold | Tempo (e Omissão) | P1 |
| M2 Circuit Breaker por endpoint | Circuit Breaker (Nygard, 2018) + Leaky Bucket Counter | todas, quando persistentes | P7, P1 |
| M3 Validação dos valores recebidos | Complete Parameter Checking + Error Containment Barrier | Resposta | P2 |
| M4 Chamada única ao `/sell` | Limit Retries (limite zero) | Omissão | P3 |
| M5 Resposta honesta | Fault Correlation + Marked Data | Omissão (e Crash) | P4 |
| M6 Outbox e conciliação do bônus | Queue for Resources + Deferrable Work + Acknowledgement | Crash | P5 |
| M7 Cache de preço e taxa | Expansive Automatic Controls + Marked Data | Tempo e Resposta | P6 |

### 2.1 Como os mecanismos convivem no caminho de uma compra

A [[fig-caminho]] mostra o caminho de uma compra na versão FAULT-TOLERANT e o ponto em que cada mecanismo age.

Figura[fig-caminho]: Caminho de uma compra e a ordem em que os mecanismos agem

```
POST /buyTicket ── começa o prazo total da compra (M1: BUY_DEADLINE_MS = 4500 ms)
 │
 ├─ 1. GET /flight    timeout min(1000 ms, prazo restante) (M1) · breaker "flight" (M2)
 │                    preço validado: número finito > 0 (M3)
 │                    falhou? → último preço válido do (voo, dia), ≤ 1 h (M7, price-from-cache)
 │                             sem preço recente → 503, nada vendido
 │
 ├─ 2. GET /convert   timeout min(1000 ms, prazo restante) (M1) · breaker "convert" (M2)
 │                    taxa validada DENTRO do breaker: número em [5,0 ; 6,0] (M3)
 │                    falhou ou inválida? → última taxa válida, ≤ 60 s (M7, rate-from-cache)
 │                             sem taxa recente → 503, nada vendido
 │
 ├─ barreira final: taxa e valueBRL válidos antes do /sell, de /sales e da resposta (M3)
 │
 ├─ 3. POST /sell     UMA chamada, sem retry (M4) · timeout 2000 ms (M1) · breaker "sell" (M2)
 │                    201          → venda confirmada
 │                    sent = true  → pode ter vendido: sell-unconfirmed, resposta 200 (M5)
 │                    sent = false → com certeza não vendeu: 503 (M5)
 │
 ├─ 4. outbox         grava a obrigação do bônus em SQLite ANTES do POST /bonus (M6)
 │    POST /bonus     timeout 1000 ms · breaker "bonus"; falhou → bonus-deferred (M6)
 │
 ├─ grava em /sales com confirmed = true/false (M5)
 └─ resposta: 201 (confirmada) · 200 (sell-unconfirmed) · 503 (nada vendido) · nunca 500
                 + degraded / degradations (M5, M7)

em segundo plano: o worker do outbox reenvia os bônus pendentes e confere os incertos
                  por GET /points antes de reenviar (M6)
```

A ordem importa em três pontos:

- **A validação vem antes do `/sell`.** O `/convert` é chamado antes do `/sell`; por isso uma taxa inválida nunca custa um assento.
- **O `/sell` é o ponto irreversível.** Antes dele, qualquer falha pode responder 503 com a certeza de que nada foi vendido. Depois dele, a compra não falha mais: ou é confirmada, ou é declarada incerta.
- **O bônus não está no caminho crítico.** A obrigação é durável antes da primeira tentativa, e uma falha do Fidelity nunca vira erro da compra.

## 3 Explicação de cada mecanismo

Para cada mecanismo, apresentamos uma ficha (nome e padrão, falha tratada, funcionamento e localização no código), o trecho de código principal, os parâmetros com a justificativa dos valores e as limitações. Os caminhos de arquivo são relativos a `imd-travel/src/`.

### 3.1 M1 – Timeout com cancelamento e prazo total

Quadro: Ficha do mecanismo M1

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Timeout com cancelamento da chamada e prazo total da compra. Hanmer: *Watchdog* + *Realistic Threshold*. |
| Falha tratada | **Tempo** no `GET /flight` (a resposta só chega no fim da janela de falha) e a espera sem fim causada pela **Omissão** do `/sell`. Garante a **P1 – Prazo total**. |
| Como funciona | Cada chamada tem um limite próprio. Ao estourar, um `AbortController` cancela o pedido HTTP (a conexão é fechada, não fica pendurada). Como as quatro chamadas são sequenciais, o limite por chamada sozinho não garante a P1: a compra tem um prazo total, e cada chamada usa no máximo `min(limite próprio, tempo que resta do prazo)`. Se o prazo já acabou, a chamada nem é feita. |
| Onde está no código | `utils/http-client.ts:62-85`; prazo em `tickets/tickets.service.ts:61-63`; limites em `clients/*.service.ts`. |

Código: Cálculo do tempo disponível para cada chamada

```ts
const start = Date.now();
const budget = Math.min(timeoutMs, (deadline ?? Infinity) - start);
if (budget <= 0) {
  throw new DependencyError(name, 'timeout', `${name}: prazo da compra esgotado`, false);
}
const controller = new AbortController();
const timer = setTimeout(() => controller.abort(), budget);
```

Fonte: `imd-travel/src/utils/http-client.ts`, linhas 62 a 69.

Tabela: Parâmetros do mecanismo M1

| Parâmetro | Valor | Justificativa |
|---|---|---|
| `BUY_DEADLINE_MS` | 4500 | A P1 exige no máximo 5000 ms; 500 ms de folga para o processamento local e a gravação em `/sales`. |
| `FLIGHT_TIMEOUT_MS`, `CONVERT_TIMEOUT_MS` | 1000 | Respondem em poucos ms quando sadios; 1 s deixa prazo para as chamadas seguintes. |
| `SELL_TIMEOUT_MS` | 2000 | O `/sell` normal leva de 300 a 900 ms; mais do dobro de margem. |
| `BONUS_TIMEOUT_MS` | 1000 | O Crash recusa a conexão na hora; o limite cobre o Fidelity pausado. |

No pior caso, até o `/sell` são 1000 + 1000 + 2000 = 4000 ms, abaixo do prazo de 4500 ms.

**Limitações.** O timeout não distingue uma dependência lenta de uma morta: uma venda normal que demore mais de 2 s seria tratada como incerta. O prazo total limita o tempo de resposta, mas não faz a compra dar certo: sem cache, a resposta é 503.

### 3.2 M2 – Circuit Breaker por endpoint

Quadro: Ficha do mecanismo M2

| Aspecto | Descrição |
|---|---|
| Nome e padrão | *Circuit Breaker* (biblioteca *opossum*), um por endpoint: `flight`, `convert`, `sell`, `bonus`. Nygard (2018); Hanmer: *Leaky Bucket Counter* (conta erros numa janela para separar falha persistente de transitória). |
| Falha tratada | Qualquer uma das quatro, quando **persistente**. Garante a **P7 – Falha rápida e volta sozinha** e ajuda a P1. |
| Como funciona | **Fechado:** as chamadas passam e os erros são contados numa janela móvel. **Aberto:** com pelo menos 5 chamadas na janela e 50% delas com erro, o breaker abre e a chamada falha na hora, **sem chamar a dependência** (`sent = false`). **Meio-aberto:** depois de 10 s, deixa passar uma chamada de teste; se der certo, fecha; se falhar, volta a abrir. Respostas 404 e 409 não contam como erro. Os eventos `cb.open`, `cb.halfOpen` e `cb.close` aparecem no log. |
| Onde está no código | `utils/circuit-breaker.ts:28-58`. |

Código: Configuração do circuit breaker

```ts
const cb = new CircuitBreaker<A, R>(fn, {
  name,
  timeout: false,                         // o timeout real é o do http-client
  volumeThreshold: CB_VOLUME_THRESHOLD,
  rollingCountTimeout: CB_ROLLING_WINDOW_MS,
  errorThresholdPercentage: CB_ERROR_THRESHOLD_PCT,
  resetTimeout: CB_RESET_TIMEOUT_MS,
  errorFilter: (err) => err instanceof HttpException,  // 404/409 não contam
});
...
if (code === 'EOPENBREAKER') {
  throw new DependencyError(name, 'circuit-open', `${name}: circuito aberto`, false);
}
```

Fonte: `imd-travel/src/utils/circuit-breaker.ts`, linhas 32 a 40 e 52 a 54.

Tabela: Parâmetros do mecanismo M2

| Parâmetro | Valor | Justificativa |
|---|---|---|
| `CB_VOLUME_THRESHOLD` | 5 | Com 10, o breaker nunca abria: 10 timeouts de 1 s não cabiam na janela. |
| `CB_ERROR_THRESHOLD_PCT` | 50 | Metade das chamadas com erro indica falha persistente. |
| `CB_ROLLING_WINDOW_MS` | 20000 | Maior que o tempo de juntar as amostras no pior caso (5 × 1 s). |
| `CB_RESET_TIMEOUT_MS` | 10000 | Da ordem das janelas de falha da Parte 2 (10 a 15 s); no máximo uma chamada de teste a cada 10 s. |

**Limitações.** Um breaker aberto recusa também as compras que dariam certo, até a chamada de teste. O tempo de reabertura (10 s) foi escolhido para as janelas da Parte 2; com janelas de 5 s, como nesta execução, o circuito fica aberto mais tempo do que a falha dura (ver a Seção 6.2).

### 3.3 M3 – Validação dos valores recebidos

Quadro: Ficha do mecanismo M3

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Hanmer: *Complete Parameter Checking* + *Error Containment Barrier*. |
| Falha tratada | **Resposta**: o Exchange devolve 200 com taxa zero, negativa, absurda ou não numérica. Garante a **P2 – Nenhum valor inválido**. |
| Como funciona | A taxa só é aceita se for `number`, finita e dentro de [5,0 ; 6,0], a faixa do contrato do Exchange; o preço, se for número finito positivo. O cliente do Exchange rejeita a taxa (evento `rate.rejected`) **dentro** do breaker, então uma corrupção persistente abre o circuito do `convert`. O orquestrador confere de novo `rate` e `valueBRL` antes do `/sell`, de `/sales` e da resposta. Com a taxa rejeitada, a compra usa a última taxa válida (M7) ou responde 503 antes do `/sell`. |
| Onde está no código | `utils/validate.ts:10-17`, `clients/exchange.service.ts:17-31`, `clients/airlineshub.service.ts:33-36`; barreira em `tickets/tickets.service.ts:115-129`. |

Código: Validação da taxa de câmbio

```ts
// utils/validate.ts
export function isValidRate(x: unknown, min = RATE_MIN, max = RATE_MAX): x is number {
  return typeof x === 'number' && Number.isFinite(x) && x >= min && x <= max;
}

// clients/exchange.service.ts — dentro do breaker "convert"
if (!isValidRate(data?.rate)) {
  log('rate.rejected', cid, 0, { rateRecebido: data?.rate ?? null });
  throw new DependencyError('convert', 'invalid-response', ...);
}
```

Fonte: `imd-travel/src/utils/validate.ts`, linhas 10 a 12, e `imd-travel/src/clients/exchange.service.ts`, linhas 22 a 29.

Tabela: Parâmetros do mecanismo M3

| Parâmetro | Valor | Justificativa |
|---|---|---|
| `RATE_MIN` | 5.0 | Limite inferior do contrato do Exchange (`EXCHANGE_MIN`). |
| `RATE_MAX` | 6.0 | Limite superior do contrato do Exchange (`EXCHANGE_MAX`). |

**Limitações.** Uma taxa errada mas dentro da faixa (5,9 quando a real é 5,5) passa. A checagem se apoia no contrato do Exchange; se a faixa real mudar, a variável precisa mudar junto.

### 3.4 M4 – Chamada única ao `/sell`

Quadro: Ficha do mecanismo M4

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Hanmer: *Limit Retries* com limite **zero** (semântica *at-most-once*). |
| Falha tratada | **Omissão**: o `/sell` vende o assento e não responde. Como o `/sell` não é idempotente, reenviar venderia outro assento. Garante a **P3 – No máximo um assento por compra**. |
| Como funciona | O `/sell` é chamado em um único ponto do `TicketsService`. Não há retry no axios, no breaker nem no orquestrador, e nenhum caminho de erro o chama de novo. Com o circuito aberto, nada é enviado. |
| Onde está no código | `clients/airlineshub.service.ts:41-54`, `tickets/tickets.service.ts:131-135`. |

Código: A única chamada ao /sell

```ts
// 3. Vende o assento — UMA única chamada (P3). Nenhum caminho abaixo
//    chama sell() de novo: o POST /sell não é idempotente.
let sellData: SellResult | null = null;
try {
  sellData = await this.airlinesHub.sell(flight, day, cid, deadline);
```

Fonte: `imd-travel/src/tickets/tickets.service.ts`, linhas 131 a 135.

**Parâmetros.** Nenhum: o limite de retentativas é fixo em zero.

**Limitações.** Se o `/sell` falha **antes** de ser enviado (conexão recusada, circuito aberto), o cliente recebe 503 e precisa tentar de novo por conta própria. Não há reconciliação com o AirlinesHub: a venda omitida não aparece no `/sales` dele.

### 3.5 M5 – Resposta honesta

Quadro: Ficha do mecanismo M5

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Hanmer: *Fault Correlation* (decidir pelo sintoma se o pedido pode ter chegado) + *Marked Data* (marcar a resposta e o registro). |
| Falha tratada | **Omissão** do `/sell` (e o Crash do Fidelity, que não pode derrubar a compra). Garante a **P4 – Resposta honesta**. |
| Como funciona | O erro de dependência carrega o campo `sent`. Conexão recusada, DNS, circuito aberto ou prazo esgotado antes de enviar: `sent = false`, com certeza não vendeu, e a resposta é **503**. Timeout depois de enviar, conexão cortada ou 5xx: `sent = true`, pode ter vendido; a compra vira `sell-unconfirmed`, responde **200** e é gravada em `/sales` com `confirmed: false` e `transactionId: null`. Venda confirmada responde **201**. Toda resposta traz `degraded` e `degradations`, e nenhuma é 500. |
| Onde está no código | `utils/http-client.ts:25-41` e `79-94`, `tickets/tickets.service.ts:136-150` e `171-180`, `tickets/tickets.controller.ts:41-43`. |

Código: Decisão entre 503 e 200 pelo sintoma do erro

```ts
// utils/http-client.ts — o sintoma decide se o pedido pode ter chegado
const code = (err as { code?: string }).code;
const sent = !(code && NOT_CONNECTED.has(code));   // ECONNREFUSED, ENOTFOUND, ...

// tickets/tickets.service.ts
if (!(err instanceof DependencyError) || !err.sent) throw err;   // → 503
degradations.push('sell-unconfirmed');                           // → 200

// tickets/tickets.controller.ts
res.status(result.confirmed ? 201 : 200);
```

Fonte: `imd-travel/src/utils/http-client.ts`, linhas 86 e 87; `imd-travel/src/tickets/tickets.service.ts`, linhas 141 e 142; `imd-travel/src/tickets/tickets.controller.ts`, linha 43.

Quadro: Códigos de resposta da compra na versão FAULT-TOLERANT

| Status | Quando | `degradations` |
|---|---|---|
| 201 | Venda confirmada pelo AirlinesHub | `[]`, ou `price-from-cache`, `rate-from-cache`, `bonus-deferred` |
| 200 | `/sell` enviado sem resposta: não se sabe se vendeu | `sell-unconfirmed`, possivelmente com outras |
| 503 | Falha antes do `/sell`, ou `/sell` não enviado: nada vendido | corpo `{ error, dependency, reason }` |

**Parâmetros.** Os mesmos do M1 (`SELL_TIMEOUT_MS` decide quando uma venda vira incerta).

**Limitações.** A venda incerta é tratada como feita (bônus creditado, registro em `/sales`), porque pelo modelo de falhas a Omissão sempre vende. Se essa hipótese não valer, fica uma venda incerta a mais em `/sales`, marcada com `confirmed: false`.

### 3.6 M6 – Outbox e conciliação do bônus

Quadro: Ficha do mecanismo M6

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Hanmer: *Queue for Resources* (obrigações aguardam no outbox) + *Deferrable Work* (a compra termina sem esperar o bônus) + *Acknowledgement* (crédito incerto é conferido antes de reenviar). |
| Falha tratada | **Crash** do Fidelity. Garante a **P5 – O Fidelity não é essencial**. |
| Como funciona | Cada venda gera uma obrigação durável em SQLite **antes** do primeiro `POST /bonus`. Se o POST falha antes de enviar, o crédito fica `pending` e é reenviado depois; se pode ter chegado, fica `uncertain` e o worker consulta `GET /points` antes de reenviar, para não creditar duas vezes. O worker roda a cada 5 s e retoma após reinício do IMDTravel. O bônus leva o mesmo `X-Correlation-Id` da compra. |
| Onde está no código | `outbox/outbox.service.ts:40-49` (enfileira e tenta), `75-116` (conciliação) e `150-187` (envio); `tickets/tickets.service.ts:182-193`. |

Código: Estados do crédito no outbox

```ts
// Persistir o estado incerto antes de enviar evita duplicação se o processo
// morrer entre o POST e a atualização do SQLite.
this.store.markSending(current.transactionId);
...
const definitelyNotSent = err instanceof DependencyError && !err.sent;
if (definitelyNotSent) this.store.markPending(...);    // reenvia depois
else                   this.store.markUncertain(...);  // confere /points antes
```

Fonte: `imd-travel/src/outbox/outbox.service.ts`, linhas 150 a 152 e 166 a 180.

Tabela: Parâmetros do mecanismo M6

| Parâmetro | Valor | Justificativa |
|---|---|---|
| `OUTBOX_DB_PATH` | `/data/outbox.sqlite` | No volume persistente, junto do registro de vendas. |
| `OUTBOX_POLL_MS` | 5000 | Intervalo entre buscas por créditos pendentes. |
| `OUTBOX_RETRY_MS` | 5000 | Intervalo mínimo até nova tentativa ou conciliação. |
| `OUTBOX_BATCH_SIZE` | 25 | Limita o trabalho de cada rodada do worker. |

**Limitações.** A fila não tem limite global de tamanho. A conciliação supõe o modelo de Crash: depois da recuperação, o pedido anterior terminou e `/points` mostra todos os créditos. Para falhas arbitrárias, sem chave de idempotência no Fidelity, a entrega "exatamente uma vez" não é garantida.

### 3.7 M7 – Cache de preço e taxa

Quadro: Ficha do mecanismo M7

| Aspecto | Descrição |
|---|---|
| Nome e padrão | Hanmer: *Expansive Automatic Controls* (caminho alternativo pelo cache) + *Marked Data* (a resposta declara o uso do cache). |
| Falha tratada | **Tempo** no `/flight` e **Resposta** no `/convert`. Garante a **P6 – Compra possível sob Tempo e Resposta**. |
| Como funciona | O IMDTravel guarda em memória só respostas válidas: o preço por (voo, dia) e a última taxa. Se `/flight` ou `/convert` falhar, inclusive por circuito aberto ou taxa rejeitada, a compra usa o dado ainda dentro da idade máxima e marca `price-from-cache` ou `rate-from-cache`. A idade é contada desde a leitura válida; usar o cache não a renova. Sem dado recente, a resposta é 503 antes do `/sell`. |
| Onde está no código | `tickets/quote-cache.service.ts:40-49`, `tickets/tickets.service.ts:84-91` e `106-113`. |

Código: Uso da taxa em cache quando o /convert falha

```ts
} catch (err) {
  if (!(err instanceof DependencyError)) throw err;
  const cached = this.quoteCache.getRate();
  if (!cached) throw err;                 // sem taxa recente → 503
  rateData = cached.value;
  degradations.push('rate-from-cache');
```

Fonte: `imd-travel/src/tickets/tickets.service.ts`, linhas 106 a 112.

Tabela: Parâmetros do mecanismo M7

| Parâmetro | Valor | Justificativa |
|---|---|---|
| `PRICE_CACHE_MAX_AGE_MS` | 3 600 000 (1 h) | O preço de (voo, dia) é determinístico. |
| `RATE_CACHE_MAX_AGE_MS` | 60 000 (60 s) | A taxa varia devagar (até ±0,3% a cada 10 s); em 60 s o erro máximo é pequeno. |

**Limitações.** O cache é em memória e começa vazio a cada reinício: o primeiro acesso a um par (voo, dia) durante uma falha de Tempo responde 503. A taxa em cache pode estar até 60 s defasada.

## 4 Procedimento de execução

### 4.1 Ferramenta

Usamos um script shell versionado no repositório, `evidencias/executar.sh`, que depende de `docker compose`, `curl` e `jq`. O mesmo script roda as duas versões; só muda o argumento, sem editar código ([[c-cmd]]).

Código[c-cmd]: Comandos da execução comparativa

```
./evidencias/executar.sh BASELINE
./evidencias/executar.sh FAULT-TOLERANT
./evidencias/comparar.sh          # gera evidencias/comparacao.md
```

Fonte: elaborado pelos autores.

Para cada versão, o script:

1. extrai o código do IMDTravel da tag escolhida (`git archive`), sem mexer na árvore de trabalho;
2. derruba o ambiente anterior e apaga os volumes: dependências recriadas, vendas, outbox, estoque e pontos zerados;
3. sobe as dependências na imagem `parte2` com as **quatro falhas ligadas** ao mesmo tempo;
4. dispara 120 compras, uma a cada 500 ms, sem esperar a anterior, o que dá mais de uma compra simultânea e o mesmo ritmo nas duas versões, por mais lenta que seja a resposta;
5. espera 60 s (para o outbox terminar) e coleta `/sales`, o estoque, os pontos e os logs dos quatro serviços;
6. calcula o resumo e separa um trecho de log por mecanismo, seguindo o `X-Correlation-Id` nos quatro serviços.

### 4.2 Parâmetros

Os parâmetros ficam em `evidencias/parametros.env` e são idênticos nas duas versões; o `comparar.sh` avisa se divergirem. A [[t-exec]] lista os valores usados.

Tabela[t-exec]: Parâmetros da execução comparativa

| Parâmetro | Valor |
|---|---|
| Falhas: Tempo (`/flight`), Omissão (`/sell`), Resposta (`/convert`), Crash (`/bonus`) | todas ligadas |
| `p` de cada falha (`FAULT_*_P`) | 0,1 |
| `ttlSec` de cada falha (`FAULT_*_TTL_SEC`) | 5 s |
| Compras por execução (`COMPRAS`) | 120 |
| Intervalo entre compras (`INTERVALO_MS`) | 500 ms (120 compras em cerca de 60 s) |
| Prazo total para contar compras atrasadas (`PRAZO_MS`) | 5000 ms |
| Espera final antes de contar os bônus (`ESPERA_FINAL_S`) | 60 s |
| Imagens das dependências | tag `parte2` |
| Catálogo | 3 voos × 7 dias, 20 assentos por par |

Com `p = 0,1` e janelas de 5 s, cada falha abriu de 3 a 7 janelas por execução: a falha acontece várias vezes, mas não deixa as dependências fora do ar o tempo todo. Com `p = 0,3`, as duas versões falham em quase tudo e o cache da P6 nunca aquece.

### 4.3 Ambiente e saídas

As duas execuções rodaram na mesma máquina: Linux 6.12 x86_64, 16 CPUs e 41 GB de RAM. As saídas ficam em `evidencias/<VERSAO>/`: `compras.csv` (uma linha por compra), `sales.json`, `estoque.json`, `pontos.json`, `logs/*.jsonl`, `resumo.txt` e `trechos.txt`.

## 5 Comparação e evidências

### 5.1 Comparação das duas versões

A [[t-comp]] traz as medidas exigidas pela especificação, e a [[t-ctx]], dados de contexto que ajudam a interpretá-las.

Tabela[t-comp]: Comparação das duas versões com as quatro falhas ligadas

| Medida | BASELINE | FAULT-TOLERANT |
|---|---|---|
| Compras tentadas | 120 | 120 |
| Compras concluídas (201) | 17 | 19 |
| Respostas por código | 201: 17 · 500: 103 | 201: 19 · 200: 25 · 503: 76 |
| Tempo de resposta (ms): médio / p95 / máximo | 3642 / 9060 / 10057 | 886 / 2033 / 3032 |
| Compras que passaram do prazo total (5000 ms) | 36 | 0 |
| Vendas com valor inválido em `/sales` | 11 | 0 |
| Assentos consumidos sem venda registrada | 103 | 0 |
| Bônus devidos × bônus creditados | 120 × 17 | 44 × 44 |

Fonte: `evidencias/comparacao.md`.

Tabela[t-ctx]: Dados de contexto das duas execuções

| Contexto | BASELINE | FAULT-TOLERANT |
|---|---|---|
| Assentos consumidos / vendas em `/sales` | 120 / 17 | 44 / 44 (25 não confirmadas) |
| `POST /sell` recebidos (máximo por compra) | 120 (1) | 44 (1) |
| Bônus creditados em duplicidade | 0 | 0 |
| Janelas de falha abertas | Tempo 6 · Omissão 6 · Resposta 7 · Crash 5 | Tempo 6 · Omissão 3 · Resposta 3 · Crash 7 |
| Degradações declaradas | – | `bonus-deferred` 33 · `rate-from-cache` 28 · `sell-unconfirmed` 25 · `price-from-cache` 15 |

Fonte: `evidencias/comparacao.md` e `evidencias/FAULT-TOLERANT/resumo.txt`.

Na BASELINE, as 103 respostas 500 aconteceram todas **depois** do `/sell`: 70 por Omissão do próprio `/sell` e 33 por Crash do Fidelity no `/bonus`. Em todas, o assento foi vendido e a compra não foi registrada. Na FAULT-TOLERANT, as 76 respostas 503 se dividem em 38 com o circuito do `sell` aberto, 19 com o circuito do `flight` aberto e 19 com timeout no `flight` sem preço em cache. Todas aconteceram **antes** de qualquer `/sell` ser enviado, e nenhuma consumiu assento.

### 5.2 Ligação entre as diferenças e os mecanismos

O [[q-dif]] associa cada diferença observada ao mecanismo que a explica.

Quadro[q-dif]: Diferenças entre as versões e o mecanismo que explica cada uma

| Diferença | Mecanismo que a explica |
|---|---|
| 36 → 0 compras além do prazo; máximo de 10,1 s → 3,0 s | **M1** (timeout com cancelamento e prazo total) e **M2** (o circuito aberto responde em cerca de 1 ms) |
| 11 → 0 vendas com valor inválido | **M3** (a taxa inválida é rejeitada antes do `/sell`) |
| 103 → 0 assentos consumidos sem venda registrada | **M5** (a venda incerta é registrada com `confirmed: false`) e **M6** (o Crash do Fidelity não derruba a compra) |
| 103 × 500 → 0 × 500; 25 × 200 `sell-unconfirmed` | **M5** (o sintoma decide entre 200 e 503; nunca 500) |
| Bônus: 17 de 120 → 44 de 44 | **M6** (outbox e conciliação); **M5** (o Crash do Fidelity não derruba a compra) |
| 34 compras concluídas com dado em cache | **M7** (preço e taxa recentes durante as falhas de Tempo e Resposta) |
| No máximo um `/sell` por compra | **M4** (nas duas versões: a BASELINE também não fazia retry) |

### 5.3 Os mecanismos em ação

Os trechos a seguir foram retirados de `evidencias/BASELINE/trechos.txt`, `evidencias/FAULT-TOLERANT/trechos.txt` e dos logs em `evidencias/<VERSAO>/logs/`. Cada trecho segue um `X-Correlation-Id` pelos serviços; os identificadores foram abreviados (`ft-…-2`, `bl-…-29`).

#### 5.3.1 M1: timeout no /flight

Na FAULT-TOLERANT (compra `ft-…-2`), a janela de Tempo segura a resposta por 5 s; o IMDTravel cancela em 1 s e responde 503.

Listagem: Timeout no /flight na versão FAULT-TOLERANT

```
17:58:13.000  airlineshub  ft-…-2  falha.aplicada  ms=5000  tipo=tempo
17:58:13.998  imdtravel    ft-…-2  call.flight     ms=1002  error=timeout
17:58:13.999  imdtravel    ft-…-2  http.request    ms=1003  status=503
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt`.

Na BASELINE, a compra mais lenta (`bl-…-29`) esperou o `/flight` por 5010 ms, caiu em seguida numa Omissão do `/sell` e terminou em 10 042 ms, com resposta 500.

Listagem: A compra mais lenta da versão BASELINE

```
17:55:23.873  airlineshub  bl-…-29  falha.aplicada    ms=5000   /flight
17:55:28.880  imdtravel    bl-…-29  call.flight       ms=5010
17:55:29.570  airlineshub  bl-…-29  falha.aplicada    ms=4316   /sell
17:55:33.886  airlineshub  bl-…-29  resposta.omitida  ms=4997   /sell
17:55:33.912  imdtravel    bl-…-29  http.request      ms=10042  status=500
```

Fonte: `evidencias/BASELINE/logs/todos.jsonl`.

#### 5.3.2 M2: o circuito abre, falha rápido e fecha sozinho

Listagem: Ciclo do circuit breaker do flight na versão FAULT-TOLERANT

```
17:58:15.501  imdtravel  cb.open      dependency=flight
17:58:16.000  imdtravel  ft-…-8  http.request  ms=0  status=503   ← circuito aberto, sem chamar o AirlinesHub
17:58:25.501  imdtravel  cb.halfOpen  dependency=flight
17:58:26.004  imdtravel  cb.close     dependency=flight
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt` e `evidencias/FAULT-TOLERANT/logs/imdtravel.jsonl`.

Na execução, as 19 compras recusadas com o circuito do `flight` aberto responderam em 12 ms, em média; as 19 que esperaram o timeout do `flight`, em 1014 ms.

#### 5.3.3 M3: taxa inválida

Na BASELINE, a compra `bl-…-12` recebeu a taxa `-5.5053` e foi gravada em `/sales` com `"valueBRL":-2199.37`. Na FAULT-TOLERANT, a falha de Resposta é rejeitada e a compra segue com a taxa em cache:

Listagem: Taxa absurda rejeitada na versão FAULT-TOLERANT

```
17:58:23.012  exchange   ft-…-22  falha.corrupcao  variante=absurdo rateReal=5.5187 rateEnviado=5.5187E+6
17:58:23.016  imdtravel  ft-…-22  rate.rejected    rateRecebido=5518700
17:58:23.016  imdtravel  ft-…-22  rate.from_cache  ageMs=10477
17:58:23.748  imdtravel  ft-…-22  call.sell        status=201
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt`.

#### 5.3.4 M4 e M5: Omissão do /sell

Na BASELINE, a compra `bl-…-1` respondeu **500** e não ficou registrada em `/sales`, mas o assento foi vendido:

Listagem: Omissão do /sell na versão BASELINE

```
17:55:14.907  airlineshub  bl-…-1  resposta.omitida  statusOmitido=201
17:55:14.914  imdtravel    bl-…-1  http.request      ms=5048  status=500
```

Fonte: `evidencias/BASELINE/trechos.txt`.

Na FAULT-TOLERANT, a mesma falha (compra `ft-…-34`) resulta em um único `/sell`, timeout em 2 s, resposta **200** com `sell-unconfirmed`, venda registrada com `confirmed: false` e bônus creditado:

Listagem: Omissão do /sell na versão FAULT-TOLERANT

```
17:58:29.860  airlineshub  ft-…-34  falha.aplicada    endpoint=/sell tipo=omissao
17:58:31.003  imdtravel    ft-…-34  call.sell         ms=2000  error=timeout
17:58:31.003  imdtravel    ft-…-34  sell.unconfirmed  reason=timeout
17:58:31.015  imdtravel    ft-…-34  http.request      ms=2017  status=200
17:58:31.512  airlineshub  ft-…-34  resposta.omitida  statusOmitido=201
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt`.

#### 5.3.5 M6: bônus adiado e entregue depois

Na compra `ft-…-64`, o Fidelity cai durante o `POST /bonus` (`socket hang up`, `sent = true`): o crédito fica `uncertain` e a compra responde 201 com `bonus-deferred`. O worker confere `GET /points`, não encontra o crédito e, com o Fidelity de volta, libera o reenvio; a primeira tentativa cai numa nova janela de Crash e a seguinte encontra o circuito do `bonus` aberto. O bônus é entregue 42 s depois da compra:

Listagem: Bônus incerto, conferido e entregue pelo outbox

```
17:58:45.391  imdtravel  ft-…-64  call.bonus                  error=socket hang up sent=true
17:58:45.392  imdtravel  ft-…-64  bonus.deferred              state=uncertain
17:58:45.393  imdtravel  ft-…-64  http.request                status=201
17:58:52.447  imdtravel  ft-…-64  bonus.uncertain             detail=crédito ainda não encontrado
17:59:02.438  imdtravel  ft-…-64  bonus.retry_after_recovery
17:59:07.444  imdtravel  ft-…-64  bonus.deferred              state=pending (ECONNREFUSED)
17:59:17.443  imdtravel  ft-…-64  bonus.deferred              state=pending (circuito aberto)
17:59:27.455  imdtravel  ft-…-64  bonus.delivered
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt`.

No fim, foram 44 bônus devidos e 44 creditados, nenhum em duplicidade, com sete janelas de Crash.

#### 5.3.6 M7: compra com preço em cache

Na mesma compra `ft-…-64`, o `/flight` estoura o timeout e a compra segue com o preço do mesmo voo e dia, lido 32 s antes:

Listagem: Preço em cache após timeout no /flight

```
17:58:45.000  imdtravel  ft-…-64  call.flight       ms=1000  error=timeout
17:58:45.000  imdtravel  ft-…-64  price.from_cache  ageMs=32477
17:58:45.378  imdtravel  ft-…-64  call.sell         status=201
```

Fonte: `evidencias/FAULT-TOLERANT/trechos.txt`.

## 6 Avaliação

### 6.1 O que melhorou

- **P1 – Prazo total.** Nenhuma compra passou de 5000 ms (contra 36 na BASELINE); o pior tempo caiu de 10,1 s para 3,0 s.
- **P2 – Nenhum valor inválido.** Nenhuma venda com valor inválido em `/sales` (contra 11). Na BASELINE, 11 das 17 vendas registradas tinham valor errado.
- **P3 – No máximo um assento por compra.** Mantida: no máximo um `/sell` por compra. Além disso, na FAULT-TOLERANT todo assento consumido tem venda registrada (44 = 44), contra 103 assentos sem registro na BASELINE.
- **P4 – Resposta honesta.** Nenhuma resposta 500. As 25 compras incertas responderam 200 e declararam `sell-unconfirmed`; todas as 25 de fato venderam o assento, o que confirma a hipótese do modelo de falhas.
- **P5 – O Fidelity não é essencial.** Todos os 44 bônus devidos foram creditados, nenhum em duplicidade, mesmo com sete janelas de Crash; 33 compras concluíram com `bonus-deferred`.
- **P6 – Compra possível sob Tempo e Resposta.** Trinta e quatro compras usaram preço ou taxa em cache e foram concluídas, declarando a degradação.

Se contarmos só as vendas **válidas e registradas**, a BASELINE fez 6 (17 menos 11 inválidas) e a FAULT-TOLERANT, 44.

### 6.2 O que não melhorou como esperado, e por quê

- **Poucas respostas 201 (17 → 19) e 76 respostas 503.** A FAULT-TOLERANT recusou 63% das compras. Metade dessas recusas (38) veio do **circuito do `sell` aberto**. Durante uma janela de Omissão, as vendas estouram o timeout e o circuito abre; ele só testa de novo depois de 10 s (`CB_RESET_TIMEOUT_MS`), o dobro da janela de falha desta execução (5 s). Se a chamada de teste cai em outra janela, o circuito reabre por mais 10 s. Ele protege a P3 e a P4 (aberto, nada é enviado, então nada fica incerto), mas recusa compras que teriam dado certo. Um tempo de reabertura da ordem da janela de falha (5 s) devolveria parte dessas compras; o valor de 10 s foi calibrado na Parte 2 para janelas de 10 a 15 s.
- **19 compras com timeout no `/flight` sem preço em cache.** O cache começa vazio e é por par (voo, dia): nos primeiros segundos, ou para um par ainda não consultado, uma janela de Tempo não tem alternativa e a compra responde 503. É a limitação declarada do M7 (Seção 3.7).
- **A P3 já valia na BASELINE.** A BASELINE também não fazia retry, então o máximo de um `/sell` por compra não é uma diferença entre as versões. O que muda é o que acontece depois da Omissão: a BASELINE perde o registro do assento, e a FAULT-TOLERANT o registra como incerto.

## 7 Conclusão

Com as quatro falhas ligadas ao mesmo tempo, a versão FAULT-TOLERANT cumpriu as propriedades que a BASELINE violava: nenhuma resposta além do prazo, nenhum valor inválido gravado, nenhum assento sem registro, nenhuma resposta 500 e nenhum bônus perdido. O custo foi disponibilidade: mais compras recusadas com 503, sempre antes do `/sell` e sem consumir assento, principalmente pelo circuito do `sell`.

Como trabalho futuro, o tempo de reabertura do circuito poderia ser ajustado à duração das janelas de falha, e o cache de preço poderia ser aquecido na subida do serviço, o que reduziria as duas principais fontes de respostas 503 observadas.

# Referências

HANMER, Robert S. **Patterns for fault tolerant software**. Chichester: John Wiley & Sons, 2007.

NODESHIFT. **Opossum**: a Node.js circuit breaker. [*S. l.*], 2026. Disponível em: https://github.com/nodeshift/opossum. Acesso em: 12 dez. 2026.

NYGARD, Michael T. **Release it!**: design and deploy production-ready software. 2. ed. Raleigh: The Pragmatic Bookshelf, 2018.

UNIVERSIDADE FEDERAL DO RIO GRANDE DO NORTE. Instituto Metrópole Digital. **Projeto IMDTravel**: especificações das Partes 1, 2 e 3. Natal: UFRN, 2026. Material da disciplina DIM0534 – Tópicos Especiais em Engenharia de Software IV.
