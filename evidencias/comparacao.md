| Medida | BASELINE (dc74bf9) | FAULT-TOLERANT (05f57cb) |
|---|---|---|
| Compras tentadas | 120 | 120 |
| Compras concluídas (201) | 49 | 33 |
| Respostas por código | 201: 49, 500: 71 | 200: 16, 201: 33, 503: 71 |
| Tempo de resposta (ms): médio / p95 / máximo | 3290 / 8530 / 9531 | 798 / 2024 / 3024 |
| Compras que passaram do prazo (5000 ms) | 27 | 0 |
| Vendas com valor inválido em `/sales` | 24 | 0 |
| Assentos consumidos sem venda registrada | 71 | 0 |
| Bônus devidos × creditados | 120 × 49 | 49 × 49 |

| Contexto | BASELINE | FAULT-TOLERANT |
|---|---|---|
| Assentos consumidos / vendas em `/sales` | 120 / 49 | 49 / 49 (não confirmadas: 16) |
| `POST /sell` recebidos (máximo por compra) | 120 (1) | 49 (1) |
| Bônus creditados em duplicidade | 0 | 0 |
| Janelas de falha abertas | Tempo (/flight) 7, Omissão (/sell) 6, Resposta (/convert) 7, Crash (/bonus) 5 | Tempo (/flight) 5, Omissão (/sell) 3, Resposta (/convert) 3, Crash (/bonus) 6 |

Parâmetros (iguais nas duas): `COMPRAS=120` `CURL_MAX_TIME=30` `ESPERA_FINAL_S=60` `FAULT_BONUS_P=0.1` `FAULT_BONUS_TTL_SEC=5` `FAULT_CONVERT_P=0.1` `FAULT_CONVERT_TTL_SEC=5` `FAULT_FLIGHT_P=0.1` `FAULT_FLIGHT_TTL_SEC=5` `FAULT_SELL_P=0.1` `FAULT_SELL_TTL_SEC=5` `INTERVALO_MS=500` `PRAZO_MS=5000`. Máquina: Linux 6.12.118+deb13-amd64 x86_64; 16 CPUs; 41 GB.
