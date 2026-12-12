# IMDTravel — Tolerância a Falhas

Projeto da disciplina DIM0534 - Tópicos Especiais em Engenharia de Software IV (DIMAp/UFRN).

Sistema de venda de passagens aéreas, feito em três partes:

- **Parte 1:** versão sem tolerância a falhas (tag `BASELINE`).
- **Parte 2:** falhas injetadas nas dependências e tolerância a falhas no IMDTravel (tag `FAULT-TOLERANT`).
- **Parte 3:** a demonstração: explicação de cada mecanismo e execução das duas versões com todas as falhas ligadas. Resultado no [relatório](relatorio/relatorio.pdf) ([versão editável em Word](relatorio/relatorio.docx)) e no vídeo.

## Equipe

- Cristovão Lacerda Cronje
- Matheus Gabriel Souto de Lira Freitas
- Tiago Rodrigues dos Santos

## Linguagem e framework

- **IMDTravel**: TypeScript + [NestJS 12](https://nestjs.com) (Node.js 24), em [`imd-travel/`](imd-travel/), no padrão controller + service:
  - `tickets/` — `POST /buyTicket` (orquestra as 4 chamadas em ordem)
  - `sales/` — `GET /sales` (registro local em `/data/sales.jsonl`, volume `sales-data`)
  - `health/` — `GET /health` (verifica se o diretório de vendas é gravável)
  - `clients/` — chamadas ao AirlinesHub, Exchange e Fidelity
  - `outbox/` — créditos de bônus duráveis em SQLite e worker de reenvio/conciliação
  - `utils/` — client HTTP com axios (timeout com cancelamento, sem retry), circuit breaker e validação dos valores recebidos
  - `common/` — log JSON por linha (`ts, svc, cid, event, ms`) e middleware de `X-Correlation-Id`
- **AirlinesHub, Exchange, Fidelity**: imagens prontas `gibeonufrn/imdtravel-*:parte2` nesta etapa; a tag `baseline` é usada na Parte 1.

A versão da tag BASELINE foi escrita como se tudo sempre funcionasse: nenhum try/catch, validação, fallback, cache ou retry. As estratégias da Parte 2 estão descritas abaixo.

## Como rodar

```
docker compose up -d --build --wait
curl -H 'Content-Type: application/json' -d '{"flight":"IMD100","day":"2026-12-01","user":"ana"}' http://localhost:8080/buyTicket
./testes.sh --com-falhas
```

## Catálogo de voos

3 voos × 7 dias (`2026-12-01` a `2026-12-07`), 20 assentos por par. Preço = base + 12,25 × dia.

| Voo    | Preço em 2026-12-01 | Preço em 2026-12-07 |
| ------ | ------------------- | ------------------- |
| IMD100 | US$ 350,50          | US$ 424,00          |
| IMD200 | US$ 420,50          | US$ 494,00          |
| IMD300 | US$ 510,50          | US$ 584,00          |

Taxa de câmbio inicial 5,50, variação de até ±0,3% a cada 10 s, entre 5,00 e 6,00.

## Testes realizados

- Funcional: `./testes.sh --com-falhas`.
  - Na tag `BASELINE` (Parte 1): [`tests/evidencia-referencia.txt`](tests/evidencia-referencia.txt) (sem falhas, 40/40) e [`tests/evidencia-testes-com-falhas.txt`](tests/evidencia-testes-com-falhas.txt) (com o Fidelity parado, a compra devolvia 500).
  - Na versão FAULT-TOLERANT (Parte 2): [`tests/evidencia-testes-fault-tolerant.txt`](tests/evidencia-testes-fault-tolerant.txt) (45/45).
  - O `testes.sh` é o script de referência do professor. As seções 1 a 6 estão iguais às da tag `BASELINE`, inclusive a checagem de que o `X-Correlation-Id` chega ao Fidelity na chamada 4. Só a seção 7 (opcional, `--com-falhas`) mudou: na BASELINE ela esperava 500 com o Fidelity parado; agora espera 201 com `bonus-deferred` e o bônus creditado uma única vez depois que o Fidelity volta (P5).

---

# Parte 2 — Tolerância a falhas

Ponto de partida (BASELINE sob as 4 falhas injetadas): [`tests/evidencia-baseline-sob-falha.txt`](tests/evidencia-baseline-sob-falha.txt).

## Tabela de rastreabilidade

| Propriedade | Padrão (catálogo Hanmer) | Detalhe |
| --- | --- | --- |
| **P1** — Prazo total ≤ 5000 ms | Watchdog + Realistic Threshold | [→](#p1--prazo-total--5000-ms) |
| **P2** — Nenhum valor inválido | Complete Parameter Checking + Error Containment Barrier | [→](#p2--nenhum-valor-inválido) |
| **P3** — ≤ 1 assento por compra | Limit Retries (limite zero) | [→](#p3---1-assento-por-compra) |
| **P4** — Resposta honesta | Fault Correlation + Marked Data | [→](#p4--resposta-honesta) |
| **P5** — Fidelity não essencial | Queue for Resources + Deferrable Work + Acknowledgement | [→](#p5--fidelity-não-essencial) |
| **P6** — Compra sob Tempo e Resposta | Expansive Automatic Controls + Marked Data | [→](#p6--compra-sob-tempo-e-resposta) |
| **P7** — Falha rápida e volta sozinha | Circuit Breaker (Nygard) + Leaky Bucket Counter | [→](#p7--falha-rápida-e-volta-sozinha) |

### P1 — Prazo total ≤ 5000 ms

- **Estratégia:** **Timeout** com cancelamento da chamada (AbortController) e prazo total da compra (_deadline_); limites por dependência. Hanmer: _Watchdog_ + _Realistic Threshold_.
- **Código:** [`utils/http-client.ts`](imd-travel/src/utils/http-client.ts), [`tickets/tickets.service.ts`](imd-travel/src/tickets/tickets.service.ts) (deadline), `clients/*.service.ts` (limites).
- **Teste:** [`tests/teste-p1-p7.sh`](tests/teste-p1-p7.sh) partes A1–A3 → [`tests/evidencia-p1-p7.txt`](tests/evidencia-p1-p7.txt).

### P2 — Nenhum valor inválido

- **Estratégia:** Hanmer: **Complete Parameter Checking** (taxa tem de ser número finito em [`RATE_MIN`, `RATE_MAX`]; preço número finito > 0) + **Error Containment Barrier** (o client rejeita; o orquestrador barra de novo antes do `/sell`, de `/sales` e da resposta). Taxa inválida conta como erro no Circuit Breaker.
- **Código:** [`utils/validate.ts`](imd-travel/src/utils/validate.ts), [`clients/exchange.service.ts`](imd-travel/src/clients/exchange.service.ts), `getFlight` em [`clients/airlineshub.service.ts`](imd-travel/src/clients/airlineshub.service.ts), barreira em [`tickets/tickets.service.ts`](imd-travel/src/tickets/tickets.service.ts).
- **Teste:** [`tests/teste-p2-p4.sh`](tests/teste-p2-p4.sh) resposta e resposta 50% → [`tests/evidencia-p2-p4.txt`](tests/evidencia-p2-p4.txt); [`validate.spec.ts`](imd-travel/src/utils/validate.spec.ts), [`tickets.service.spec.ts`](imd-travel/src/tickets/tickets.service.spec.ts).

### P3 — ≤ 1 assento por compra

- **Estratégia:** Hanmer: **Limit Retries** com limite **zero** para o `POST /sell`, que não é idempotente (semântica _at-most-once_): uma única chamada, nenhum retry no client, no breaker ou no orquestrador, e nenhuma "nova tentativa para descobrir". Circuito aberto não envia nada.
- **Código:** `sell` em [`clients/airlineshub.service.ts`](imd-travel/src/clients/airlineshub.service.ts) e [`tickets/tickets.service.ts`](imd-travel/src/tickets/tickets.service.ts).
- **Teste:** [`tests/teste-p2-p4.sh`](tests/teste-p2-p4.sh) omissao e 4 falhas juntas (`/sell` por `cid` no log do AirlinesHub ≤ 1; assentos consumidos = `/sell` recebidos); [`tickets.service.spec.ts`](imd-travel/src/tickets/tickets.service.spec.ts).

### P4 — Resposta honesta

- **Estratégia:** Hanmer: **Fault Correlation** (pelo sintoma — recusa, timeout, conexão cortada — decide se o `/sell` pode ter chegado ao AirlinesHub: campo `sent` do `DependencyError`) + **Marked Data** (a resposta leva `degraded`/`degradations`; a venda incerta é gravada em `/sales` com `confirmed: false`).
- **Código:** [`utils/http-client.ts`](imd-travel/src/utils/http-client.ts) (`sent`), [`utils/circuit-breaker.ts`](imd-travel/src/utils/circuit-breaker.ts), [`tickets/tickets.service.ts`](imd-travel/src/tickets/tickets.service.ts), [`tickets/tickets.controller.ts`](imd-travel/src/tickets/tickets.controller.ts).
- **Teste:** [`tests/teste-p2-p4.sh`](tests/teste-p2-p4.sh) normal, omissao, crash; [`cenario.sh`](cenario.sh) → [`tests/evidencia-cenarios.txt`](tests/evidencia-cenarios.txt); [`http-client.spec.ts`](imd-travel/src/utils/http-client.spec.ts), [`tickets.service.spec.ts`](imd-travel/src/tickets/tickets.service.spec.ts).

### P5 — Fidelity não essencial

- **Estratégia:** Hanmer: **Queue for Resources** (obrigações aguardam no outbox SQLite; o worker processa lotes quando o Fidelity volta) + **Deferrable Work** (a compra termina sem esperar o bônus) + **Acknowledgement** (crédito incerto é conferido por `GET /points` antes de reenviar o `POST /bonus`). A fila ainda não tem limite global de tamanho.
- **Código:** [`outbox/outbox.service.ts`](imd-travel/src/outbox/outbox.service.ts), [`outbox/outbox.store.ts`](imd-travel/src/outbox/outbox.store.ts).
- **Teste:** [`tests/teste-p5.sh`](tests/teste-p5.sh) cobre `pending`, `uncertain`, reinício e crédito único → [`tests/evidencia-p5.txt`](tests/evidencia-p5.txt); seção 7 do [`testes.sh`](testes.sh) → [`tests/evidencia-testes-fault-tolerant.txt`](tests/evidencia-testes-fault-tolerant.txt); [`outbox.service.spec.ts`](imd-travel/src/outbox/outbox.service.spec.ts).

### P6 — Compra sob Tempo e Resposta

- **Estratégia:** Hanmer: **Expansive Automatic Controls** (caminho alternativo pelo cache quando `/flight` ou `/convert` falha: último preço válido do mesmo voo e dia ou última taxa válida) + **Marked Data** (a resposta marca o uso do dado em cache com `degraded` e `degradations`). O dado só é usado dentro da idade máxima declarada; sem dado recente, 503 antes do `/sell`.
- **Código:** [`tickets/quote-cache.service.ts`](imd-travel/src/tickets/quote-cache.service.ts), [`tickets/tickets.service.ts`](imd-travel/src/tickets/tickets.service.ts).
- **Teste:** [`tests/teste-p6.sh`](tests/teste-p6.sh) → [`tests/evidencia-p6.txt`](tests/evidencia-p6.txt); [`tickets.service.spec.ts`](imd-travel/src/tickets/tickets.service.spec.ts).

### P7 — Falha rápida e volta sozinha

- **Estratégia:** **Circuit Breaker** (opossum), um por endpoint: `flight`, `convert`, `sell`, `bonus` (Nygard, _Release It!_). Hanmer: _Leaky Bucket Counter_ (conta erros numa janela para separar falha persistente de transitória).
- **Código:** [`utils/circuit-breaker.ts`](imd-travel/src/utils/circuit-breaker.ts), `clients/*.service.ts`.
- **Teste:** [`tests/teste-p1-p7.sh`](tests/teste-p1-p7.sh) parte B → [`tests/evidencia-p1-p7.txt`](tests/evidencia-p1-p7.txt).

## Estratégias

### Timeout e prazo total (P1)

- Cada chamada a uma dependência tem um limite próprio. Ao estourar, o `AbortController` **cancela o pedido HTTP** (a conexão é fechada, não fica pendurada na dependência).
- O limite por chamada sozinho não garante P1: as 4 chamadas são sequenciais. Por isso a compra tem um **prazo total** (`BUY_DEADLINE_MS`), e cada chamada usa no máximo `min(limite próprio, tempo que resta do prazo)`.
- Falha técnica de dependência (timeout, conexão recusada, 5xx, circuito aberto) responde **503** com `{ error, dependency, reason }`; `reason` é `timeout`, `unavailable`, `circuit-open` ou `invalid-response` (P2). 404 e 409 continuam sendo respostas de negócio. Falhas no `/flight` ou `/convert` podem usar dados recentes do cache (P6); falhas no `/sell` depois do envio ou no `/bonus` seguem P4 e P5.

### Circuit Breaker (P7)

- **Fechado**: as chamadas passam. Os erros são contados numa janela móvel de `CB_ROLLING_WINDOW_MS`.
- **Aberto**: com pelo menos `CB_VOLUME_THRESHOLD` chamadas na janela e `CB_ERROR_THRESHOLD_PCT`% delas com erro, o breaker abre: a compra falha na hora (~1 ms), **sem chamar a dependência**.
- **Meio-aberto**: depois de `CB_RESET_TIMEOUT_MS`, deixa passar uma chamada de teste. Se der certo, fecha; se falhar, volta a abrir.
- 404/409 não contam como erro. O timeout do próprio opossum fica desligado: o do `http-client` já cancela o pedido de verdade.
- Eventos no log: `cb.open`, `cb.halfOpen`, `cb.close` (campo `dependency`).

### Validação dos valores recebidos (P2)

- O Exchange, sob a falha Resposta, devolve 200 com `rate` zero, negativo, absurdo ou não numérico. A BASELINE gravava essas vendas (`valueBRL` nulo, zero, negativo ou na casa dos bilhões).
- O client do Exchange aceita a taxa só se for `number`, finita e dentro de [`RATE_MIN`, `RATE_MAX`]. Fora disso: evento `rate.rejected` e `DependencyError` com `reason: "invalid-response"`. Sem taxa recente em cache, responde **503**; com taxa válida e recente, a compra pode continuar marcada com `rate-from-cache` (P6).
- A validação fica **dentro** do Circuit Breaker: corrupção persistente abre o circuito do `convert` como um timeout abriria (P7).
- O `/convert` vem antes do `/sell`: uma taxa rejeitada nunca custa um assento.
- O preço do `/flight` passa pela mesma checagem (número finito > 0), e o orquestrador confere de novo `rate` e `valueBRL` antes do `/sell`, de `/sales` e da resposta.

### Uma única chamada ao `/sell` (P3)

- O `POST /sell` não é idempotente, e sob Omissão o AirlinesHub vende e não responde. Reenviar venderia um segundo assento.
- O `/sell` é chamado em um único ponto do `TicketsService`. Nenhum caminho de erro o chama de novo, e não há retry no axios nem no opossum.
- Não há reconciliação nem nova tentativa: a venda omitida não aparece no `/sales` do AirlinesHub, então o resultado fica "desconhecido" (P4).

### Resposta honesta (P4)

O `DependencyError` informa `sent`: se o pedido **pode** ter chegado à dependência.

| Situação                                                                   | `sent`                           |
| -------------------------------------------------------------------------- | -------------------------------- |
| Prazo esgotado antes de enviar, conexão recusada, DNS, circuito aberto     | `false` (com certeza não chegou) |
| Timeout depois de enviar, conexão cortada (`socket hang up`), resposta 5xx | `true` (pode ter chegado)        |

Com isso, o resultado do `/sell` vira o status da compra:

| Status        | Quando                                                                            | `degradations`                                                     |
| ------------- | --------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| **201**       | Venda confirmada pelo AirlinesHub                                                 | `[]` ou combinação de `price-from-cache`, `rate-from-cache`, `bonus-deferred` |
| **200**       | `/sell` enviado sem resposta (`sent: true`): não se sabe se o assento foi vendido | `sell-unconfirmed`, possivelmente com outras degradações                      |
| **503**       | Falha antes do `/sell`, ou `/sell` não enviado (`sent: false`): nada foi vendido  | — (corpo `{ error, dependency, reason }`)                          |
| **404 / 409** | Voo ou dia inexistente / esgotado                                                 | —                                                                  |

- Compra **200**: `transactionId: null`, mas a venda é **tida como feita**: o bônus é creditado e a venda entra em `/sales` **marcada** com `confirmed: false` e `transactionId: null`. Motivo: pelo [modelo de falhas](docs/parte2-especificacao.md#31-o-modelo-de-falhas), a Omissão sempre vende o assento; descartar o registro deixaria assento vendido sem venda nem bônus — exatamente a divergência que o `cenario.sh` acusa. Com a marca, o balanço fecha (omissão: 5/5/5) e quem lê `/sales` distingue venda confirmada de incerta. Fica também o evento `sell.unconfirmed` no log (cid, voo, dia, usuário, motivo).
- Toda linha de `/sales` traz `confirmed` (`true` quando o AirlinesHub respondeu 201).
- Falha do `/bonus` depois da venda confirmada não derruba a compra: **201** com `bonus-deferred` e evento `bonus.deferred`. A fila de reenvio do bônus é o P5.
- Toda resposta de compra traz os campos da Parte 1 mais `degraded` (boolean) e `degradations` (lista).

**Valores de `degradations`:**

| Valor              | Significado                                                                                          |
| ------------------ | ---------------------------------------------------------------------------------------------------- |
| `sell-unconfirmed` | O `/sell` foi enviado e não respondeu: a venda é registrada como não confirmada (`confirmed: false`) |
| `bonus-deferred`   | Venda confirmada, mas o bônus não foi creditado nesta requisição                                     |
| `price-from-cache` | O `/flight` falhou; o preço válido do mesmo voo e dia veio do cache                                  |
| `rate-from-cache`  | O `/convert` falhou ou trouxe taxa inválida; a última taxa válida veio do cache                      |

### Preço e taxa sob falhas (P6)

O IMDTravel guarda em memória somente respostas válidas: o preço por `(flight, day)` por até 1 hora e a última taxa por até 60 segundos. A idade é contada desde a leitura válida; usar o cache não renova esse prazo. Se `/flight` ou `/convert` falhar, inclusive por circuito aberto, a compra usa o dado ainda recente e marca a degradação. A taxa preserva seu `rateAsOf`. Um 404 de voo continua 404; sem dado recente, a compra responde 503 antes de `/sell`. O cache começa vazio após reinício do IMDTravel, então é preciso obter uma resposta válida antes de uma falha contínua.

### Outbox e conciliação do bônus (P5)

- Cada venda confirmada ou tida como feita após uma resposta incerta do `/sell` gera uma obrigação durável em `/data/outbox.sqlite` **antes** do primeiro `POST /bonus`. O banco compartilha o volume `sales-data` com o registro de vendas. O worker busca pendências a cada `OUTBOX_POLL_MS` e retoma automaticamente após reinício do IMDTravel.
- O `POST /bonus` (e a consulta `GET /points` da conciliação) leva o **mesmo `X-Correlation-Id` da compra**, como exige a correlação da Parte 1: a compra pode ser seguida pelo cid nos quatro serviços, inclusive quando o bônus é reenviado mais tarde pelo worker. Cada crédito tem no outbox uma chave interna própria (o `transactionId`, ou `unconfirmed:<uuid>` quando o `/sell` não respondeu); essa chave não vai na rede e não aparece na resposta nem em `/sales`.
- Como o cid pode vir do cliente e se repetir entre compras, a conciliação compara contagens: um crédito incerto é considerado entregue quando `/points` tem mais entradas com aquele cid e valor do que os créditos já entregues no outbox com o mesmo usuário, cid e valor.
- Se o POST falhar **antes do envio** (conexão recusada, circuito aberto ou prazo já esgotado), o crédito volta a `pending` e é reenviado depois. Se o POST **pode ter chegado**, fica `uncertain`: o worker consulta `GET /points?user=` e marca `delivered` quando encontra o CID com o valor esperado.
- Se o GET confirmar que o Fidelity ficou inacessível e, depois da recuperação, não encontrar o crédito, o worker volta a `pending` e reenvia o POST. Para não prender uma pendência quando o worker perder a janela de crash, um GET bem-sucedido sem entrada também libera o reenvio após `2 × OUTBOX_RETRY_MS` desde a criação do crédito. Falhas do GET, inclusive circuito aberto, não são tratadas como ausência de crédito. Bancos criados pela versão anterior migram os créditos `uncertain` para essa política na primeira abertura.
- Essa regra assume o risco autorizado para o modelo de Crash: após a recuperação, o pedido anterior terminou e `/points` mostra todos os créditos existentes. Para falhas arbitrárias, o contrato atual do Fidelity não garante exatamente uma aplicação sem idempotência por chave no próprio serviço.

## Parâmetros

Todos configuráveis por variável de ambiente, com o padrão declarado no [`docker-compose.yml`](docker-compose.yml).

| Variável                 | Padrão                | Justificativa                                                                                                                                                                        |
| ------------------------ | --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `BUY_DEADLINE_MS`        | 4500                  | P1 exige ≤ 5000 ms; 500 ms de folga para o processamento local e a gravação em `/sales`.                                                                                             |
| `FLIGHT_TIMEOUT_MS`      | 1000                  | O `/flight` sadio responde em poucos ms; 1 s é folga larga e deixa prazo para as chamadas seguintes.                                                                                 |
| `CONVERT_TIMEOUT_MS`     | 1000                  | Idem para o `/convert`.                                                                                                                                                              |
| `PRICE_CACHE_MAX_AGE_MS` | 3600000               | Preço de `(flight, day)` é determinístico; limita por quanto tempo a última leitura válida pode ser usada.                                                                          |
| `RATE_CACHE_MAX_AGE_MS`  | 60000                 | Limita a idade da última taxa válida usada quando o Exchange falha.                                                                                                                  |
| `SELL_TIMEOUT_MS`        | 2000                  | O `/sell` normal leva 300–900 ms (`SELL_MAX_MS`): mais do dobro de margem, para uma venda lenta mas normal não ser tratada como falha.                                               |
| `BONUS_TIMEOUT_MS`       | 1000                  | O Crash recusa a conexão na hora; o limite cobre o Fidelity pausado (aceita a conexão e não responde).                                                                               |
| `POINTS_TIMEOUT_MS`      | 1000                  | Limita cada consulta de conciliação, fora do caminho crítico da compra.                                                                                                              |
| `OUTBOX_DB_PATH`         | `/data/outbox.sqlite` | Mantém as obrigações no volume persistente.                                                                                                                                          |
| `OUTBOX_POLL_MS`         | 5000                  | Intervalo entre buscas por créditos pendentes.                                                                                                                                       |
| `OUTBOX_RETRY_MS`        | 5000                  | Intervalo mínimo até nova tentativa ou consulta de conciliação.                                                                                                                      |
| `OUTBOX_BATCH_SIZE`      | 25                    | Limita o trabalho de cada rodada do worker.                                                                                                                                          |
| `HTTP_TIMEOUT_MS`        | 3500                  | Limite padrão para uma chamada que não declare o seu.                                                                                                                                |
| `CB_VOLUME_THRESHOLD`    | 5                     | Mínimo de chamadas antes de julgar a dependência. Com 10 (valor inicial), o breaker **nunca abria**: 10 timeouts de 1 s em sequência não cabiam na janela padrão de 10 s do opossum. |
| `CB_ERROR_THRESHOLD_PCT` | 50                    | Metade das chamadas com erro indica falha persistente, não um erro isolado.                                                                                                          |
| `CB_ROLLING_WINDOW_MS`   | 20000                 | Precisa ser maior que o tempo de juntar as amostras no pior caso (5 × 1 s de timeout).                                                                                               |
| `CB_RESET_TIMEOUT_MS`    | 10000                 | Da ordem das janelas de falha (10–15 s). Com o breaker aberto, a dependência recebe no máximo 1 chamada de teste a cada 10 s.                                                        |
| `RATE_MIN`               | 5.0                   | Limite inferior garantido pelo contrato do Exchange (`EXCHANGE_MIN`); P2 exige rejeitar taxa abaixo de 5,0.                                                                          |
| `RATE_MAX`               | 6.0                   | Limite superior garantido pelo contrato do Exchange (`EXCHANGE_MAX`); P2 exige rejeitar taxa acima de 6,0.                                                                           |

Os limites do pior caso somam 1000 + 1000 + 2000 = 4000 ms até o `/sell`, abaixo do prazo de 4500 ms; o prazo total corta o que passar disso.

## Como rodar os testes da Parte 2

```
docker compose up -d --build --wait
./testes.sh                     # regressão da Parte 1, sem falhas (40/40)
./tests/teste-p1-p7.sh          # P1 e P7 com as falhas ligadas; desliga tudo no fim
./tests/teste-p2-p4.sh          # P2, P3 e P4 nas condições do cenario.sh; desliga tudo no fim
./tests/teste-p5.sh             # P5: outbox SQLite, reinício, reenvio e crédito único
./tests/teste-p6.sh             # P6 com cache aquecido, falhas de Tempo e Resposta e taxa vencida
(cd imd-travel && pnpm test)    # testes unitários (vitest)
./cenario.sh normal             # e tempo | omissao | resposta | crash — script de referência
```

Execute os scripts separadamente: eles recriam serviços e reiniciam o IMDTravel. [`tests/teste-p5.sh`](tests/teste-p5.sh) verifica os estados `pending` e `uncertain` no SQLite, reinicia o IMDTravel, aguarda a recuperação do Fidelity e confirma um único crédito em `/points`. [`tests/teste-p6.sh`](tests/teste-p6.sh) aquece o cache antes de injetar as falhas, verifica as compras degradadas e comprova que a taxa vencida impede o `/sell`; durante esse teste, a idade máxima da taxa é reduzida temporariamente para 30 s e restaurada no fim.

O [`cenario.sh`](cenario.sh) é o script de referência que injeta as falhas descritas na [especificação da Parte 2](docs/parte2-especificacao.md#31-o-modelo-de-falhas). A tabela abaixo registra uma execução em [`tests/evidencia-cenarios.txt`](tests/evidencia-cenarios.txt), não uma garantia de status fixo para toda execução:

| Cenário         | BASELINE (assentos/vendas/bônus) | FAULT-TOLERANT                     | Balanço                 |
| --------------- | -------------------------------- | ---------------------------------- | ----------------------- |
| normal          | 5/5/5                            | 5 × 201 — 5/5/5                    | ✓                       |
| tempo (1, 3)    | 5/5/5, ~3,8 s                    | 3 × 503 em ~1 s + 2 × 201 — 2/2/2  | ✓                       |
| omissao (1, 5)  | 5 × 500 — **5/0/0**              | 5 × 200 `sell-unconfirmed` — 5/5/5 | ✓                       |
| resposta (1, 0) | 201 com valor errado             | 5 × 503 `invalid-response` — 0/0/0 | ✓                       |
| crash (1, 10)   | 5 × 500 — **5/0/0**              | 5 × 201 `bonus-deferred` — 5/5/0   | ⚠ bônus: reenvio é o P5 |

**Limites do `cenario.sh` para P5 e P6:**

- **P5 (`crash`)**: o balanço lê `/points` logo após o Fidelity voltar, antes de aguardar a conciliação e o reenvio assíncronos do outbox. Por isso, `5/5/0` nessa leitura não prova perda definitiva dos bônus. Com `p=1`, novas tentativas também podem disparar outra janela de crash enquanto a falha estiver ligada. Use `./tests/teste-p5.sh` para verificar a persistência, a recuperação e o crédito único após desligar a falha.
- **P6 (`tempo` e `resposta`)**: o script reinicia o IMDTravel e liga a falha antes das compras; o cache em memória começa vazio. Com `p=1`, pode não haver uma leitura válida para usar durante a falha, então respostas 503 são esperadas. Use `./tests/teste-p6.sh` para aquecer preço e taxa com os serviços saudáveis, ligar cada falha sem reiniciar o IMDTravel e verificar o limite de idade dos dados.

# Parte 3 — Demonstração

Objetivo: explicar os mecanismos de tolerância a falhas da Parte 2 mostrando o código, e provar que funcionam rodando as versões `BASELINE` e `FAULT-TOLERANT` com as quatro falhas ligadas ao mesmo tempo, com o mesmo procedimento e os mesmos parâmetros. O IMDTravel não muda nesta parte. A especificação é do professor e não está neste repositório.

Trabalho na branch `parte3`: cada membro cria a sua branch a partir dela e junta de volta em `parte3`; no fim, `parte3` vai para `main`. As tags `BASELINE` e `FAULT-TOLERANT` não podem ser movidas nem apagadas.

## Como rodar a execução comparativa

Requer Docker com Compose, `git`, `curl` e `jq`. Na raiz do repositório:

```
./evidencias/executar.sh BASELINE         # ~3 min
./evidencias/executar.sh FAULT-TOLERANT   # ~3 min
./evidencias/comparar.sh                  # tabela em evidencias/comparacao.md
```

O mesmo script roda as duas versões; só muda o argumento. Para cada uma, ele:

1. extrai o código do IMDTravel da tag escolhida (`git archive`), sem mexer na árvore de trabalho;
2. derruba o ambiente anterior e apaga os volumes (estado limpo: vendas, outbox, estoque e pontos zerados);
3. sobe o [`evidencias/docker-compose.yml`](evidencias/docker-compose.yml) (projeto `imdtravel-p3`, porta 18080), com as dependências na imagem `parte2` e as quatro falhas ligadas;
4. dispara as compras em ritmo fixo, uma a cada `INTERVALO_MS`, sem esperar a anterior (concorrência > 1, e o mesmo ritmo nas duas versões);
5. espera `ESPERA_FINAL_S` e coleta `/sales`, o estoque, os pontos e os logs dos quatro serviços;
6. calcula o resumo, separa trechos de log de cada mecanismo e derruba o ambiente (`MANTER=1` o deixa de pé).

Saídas em `evidencias/<VERSAO>/`:

| Arquivo | Conteúdo |
| --- | --- |
| `compras.csv`, `compras.jsonl` | uma linha por compra: `X-Correlation-Id`, status HTTP, tempo, corpo da resposta |
| `sales.json`, `estoque.json`, `pontos.json`, `health.json` | estado final do IMDTravel, do AirlinesHub e do Fidelity |
| `logs/*.jsonl` | logs dos quatro serviços |
| `resumo.json`, `resumo.txt` | as medidas da comparação, os parâmetros e a máquina |
| `trechos.txt` | o caminho de uma compra por mecanismo, seguido pelo `X-Correlation-Id` nos quatro serviços |

Para testar outros valores sem sobrescrever as evidências, passe as variáveis no ambiente (ex.: `COMPRAS=20 FAULT_SELL_P=0.2 ./evidencias/executar.sh BASELINE`): a saída vai para `evidencias/calibracao/<VERSAO>/`, e `./evidencias/comparar.sh calibracao` compara essas rodadas.

## Parâmetros da execução

Definidos em [`evidencias/parametros.env`](evidencias/parametros.env), iguais nas duas versões. O `comparar.sh` avisa se as duas execuções usaram parâmetros diferentes.

| Parâmetro | Valor | Observação |
| --- | --- | --- |
| `FAULT_*_P` (as quatro falhas) | 0.1 | na rodada registrada, cada falha abriu de 3 a 7 janelas por execução |
| `FAULT_*_TTL_SEC` | 5 | |
| `COMPRAS` | 120 | a especificação exige ≥ 100 |
| `INTERVALO_MS` | 500 | 120 compras em ~60 s |
| `PRAZO_MS` | 5000 | prazo total da compra (P1), usado para contar as compras além do prazo |
| `CURL_MAX_TIME` | 30 | acima disso a compra conta como "sem resposta" |
| `ESPERA_FINAL_S` | 60 | tempo para o outbox (P5) terminar antes de contar os bônus |
| Imagens das dependências | tag `parte2` | iguais nas duas versões |

`p` muito alto (ex.: 0.3) deixa as dependências fora do ar quase o tempo todo: as duas versões falham em tudo e o cache da P6 nunca aquece.

## Relatório

[`relatorio/relatorio.pdf`](relatorio/relatorio.pdf) (editável em [`relatorio/relatorio.docx`](relatorio/relatorio.docx); texto também em [`relatorio/relatorio.md`](relatorio/relatorio.md)): os mecanismos e a visão de conjunto, a explicação de cada mecanismo, o procedimento de execução, a comparação das duas versões com as evidências e a avaliação.

## Vídeo

Link: _a definir_

## Checklist

**Base comum** (bloqueia o resto)

- [x] Script `evidencias/executar.sh <BASELINE|FAULT-TOLERANT>`: compose próprio (dependências `parte2` com `FAULT_*`; IMDTravel construído da tag escolhida), estado limpo antes de cada execução, ≥ 100 compras concorrentes, saídas em `evidencias/<versao>/` (CSV por compra, `/sales`, estoque, pontos, logs, resumo) — **Cristovão**
- [ ] Calibrar e fixar `p` e `ttlSec` — **todos** (proposta em uso: `p = 0.1`, `ttlSec = 5`)

**Explicação de cada mecanismo e evidência dele em ação** (nome e padrão Hanmer, falha tratada, como funciona, arquivo:linha, parâmetros, limitações, trecho de log com o `X-Correlation-Id`)

- [ ] P1 Timeout + prazo total; P7 Circuit Breaker — **Matheus**
- [ ] P2 Validação; P3 `/sell` único; P4 Resposta honesta — **Cristovão**
- [ ] P5 Outbox + conciliação do bônus; P6 Cache de preço e taxa — **Tiago**

**Execução e comparação**

- [ ] Rodar as duas versões e guardar as saídas em `evidencias/` — **Cristovão** (rodadas com a proposta; refazer se a calibração mudar)
- [ ] Tabela de comparação: compras tentadas e concluídas, respostas por código, tempo médio/p95/máximo, compras além do prazo, vendas com valor inválido, assentos sem venda, bônus devidos × creditados — **Matheus**
- [ ] Para cada diferença entre as versões, o mecanismo que a explica — **cada um, nos seus mecanismos**

**Relatório e vídeo**

- [ ] Visão de conjunto: caminho de uma compra e ordem em que cada mecanismo age — **Tiago**
- [ ] Procedimento de execução (ferramenta, parâmetros, máquina) — **Cristovão**
- [ ] Avaliação: o que melhorou, o que não melhorou e por quê — **todos; Tiago junta**
- [ ] Relatório em PDF no repositório — **Tiago**
- [ ] Vídeo de 17–23 min, todos falando, com uma execução real das duas versões; gravação e edição — **Matheus**
- [ ] README: como rodar contra cada versão, parâmetros usados e link do vídeo — **Cristovão** (falta o link do vídeo)
