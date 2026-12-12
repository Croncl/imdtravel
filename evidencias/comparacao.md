| Medida | BASELINE (dc74bf9) | FAULT-TOLERANT (05f57cb) |
|---|---|---|
| Compras tentadas | 120 | 120 |
| Compras concluídas (201) | 17 | 19 |
| Respostas por código | 201: 17, 500: 103 | 200: 25, 201: 19, 503: 76 |
| Tempo de resposta (ms): médio / p95 / máximo | 3642 / 9060 / 10057 | 886 / 2033 / 3032 |
| Compras que passaram do prazo (5000 ms) | 36 | 0 |
| Vendas com valor inválido em `/sales` | 11 | 0 |
| Assentos consumidos sem venda registrada | 103 | 0 |
| Bônus devidos × creditados | 120 × 17 | 44 × 44 |

| Contexto | BASELINE | FAULT-TOLERANT |
|---|---|---|
| Assentos consumidos / vendas em `/sales` | 120 / 17 | 44 / 44 (não confirmadas: 25) |
| `POST /sell` recebidos (máximo por compra) | 120 (1) | 44 (1) |
| Bônus creditados em duplicidade | 0 | 0 |
| Janelas de falha abertas | Tempo (/flight) 6, Omissão (/sell) 6, Resposta (/convert) 7, Crash (/bonus) 5 | Tempo (/flight) 6, Omissão (/sell) 3, Resposta (/convert) 3, Crash (/bonus) 7 |

Parâmetros (iguais nas duas): `COMPRAS=120` `CURL_MAX_TIME=30` `ESPERA_FINAL_S=60` `FAULT_BONUS_P=0.1` `FAULT_BONUS_TTL_SEC=5` `FAULT_CONVERT_P=0.1` `FAULT_CONVERT_TTL_SEC=5` `FAULT_FLIGHT_P=0.1` `FAULT_FLIGHT_TTL_SEC=5` `FAULT_SELL_P=0.1` `FAULT_SELL_TTL_SEC=5` `INTERVALO_MS=500` `PRAZO_MS=5000`. Máquina: Linux 6.12.121+deb13-amd64 x86_64; 16 CPUs; 41 GB.
