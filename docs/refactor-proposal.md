# Proposta de refatoração — KISS + DRY (pós-revisão 2026-12-28)

Origem: [`review-2026-12-28.md`](review-2026-12-28.md) — 90 findings consolidados (6 P0, 21 P1,
39 P2, 36 P3), 6 deles provados com o binário 0.19.1.

## Princípio

O código está correto onde o problema é difícil e frágil onde o problema é fácil: a matemática de
peças, o motor de range, o md5/checksum e o S3 estão bem testados; o que falta é uma regra única
para as coisas repetidas — fim de corpo HTTP, nome de arquivo seguro, tamanho com sufixo, bit do
bitfield, handshake BEP 10. Cada P0/P1 da revisão nasceu de uma dessas cópias ter evoluído
sozinha. Então a refatoração não é estética: **unificar é o conserto**.

Duas regras valem para todas as fases:

1. **KISS**: a correção mínima que remove a classe do bug, não o caso. Um helper, uma regra, um
   lugar. Nada de camada de abstração nova quando uma função pura resolve.
2. **DRY onde divergiu**, não onde só parece igual: os pares listados abaixo foram corrigidos em
   um lado e não no outro, e é isso que produziu bug.

Cada fase é um PR que: compila em `make check`; deixa `bash tests/run_tests.sh` com `failed: 0`
e a contagem documentada (`passed: 863+N`); pode ser revertido sem tocar nas fases seguintes;
não renomeia arquivos, não muda a CLI, o formato de sidecar nem códigos de saída — **exceto**
onde o código atual é um trap (101) ou um silêncio (0 com arquivo errado), e aí o novo código é
o que a documentação já promete (2, 7, 18). Teste novo entra junto (endpoint no fixture + caso
no `run_tests.sh`, ou `test` inline).

## Fases

### F1 — "O que chegou é o que foi contado" (P0: truncamento silencioso)
- Findings: R-02 (chunked), R-03 (HEAD 405 → 1 byte), R-01 (0 byte → trap), R-28, R-09.
- Muda: `net.read_line` com fim inequívoco (EOF ≠ linha vazia); `http.read_body` falha em EOF na
  linha de tamanho e em `parse_hex` inválido; `http.range_of(head, from)` +
  `http.check_range(...)` extraídos do webseed e usados por `meta_from`, `transfer_range` e
  `webseed.fetch`; `download.last_byte(total)` com retorno cedo em `total == 0` e um
  `persist_single` para os quatro blocos do caminho streamed.
- Aceite: 0-byte → exit 0 com arquivo vazio (sem "blood trap"); chunked cortado → exit ≠ 0 e
  `.part` não renomeado; HEAD 405 + `Range: 0-0` → sha256 do arquivo == servidor; 206 com
  `Content-Range` de outro offset → exit 7; `read_body_all` com corpo curto → `.None`.
- Risco: médio (toca todo header HTTP); revert de um commit.

### F2 — Nomes que vêm de fora (P0/P1: path traversal)
- Findings: R-06 (`files[].path` do `.torrent`), R-11 (`%2F..%2F` na URL), R-55 (`;` em aspas).
- Muda: `filename.valid_component(s) -> bool` + `filename.sanitize` únicos; `url.filename` passa
  por `sanitize` (fallback `index.html`); `torrent.layout` valida `name` e cada componente de
  `path` (rejeita vazio, `.`, `..`, `/`, `\`, NUL) e `build()` devolve erro; `filename.param`
  com estado de aspas.
- Aceite: URL com `%2F..%2F` → arquivo fica em `-d`; `.torrent` com `path: ["..","x"]` → exit ≠ 0
  e nada escrito fora de `-d`; `filename="a;b.txt"` → `a;b.txt`.
- Risco: baixo-médio (nome incomum de torrent real pode passar a ser recusado; a regra é a mesma
  de `filename.sanitize`, já testada).

### F3 — Nada aborta o processo (classe aritmética e bounds)
- Findings: R-04 (REQUEST underflow), R-05 (`raw[i+6]`), R-15 (`limit.refill`), R-16 (RPC),
  R-24 (bencode/segment/parse_hex), R-41, R-49, R-56, R-59.
- Muda: módulo novo `src/safe.blood` com `mul/add/last_byte/parse_port` em `Option`; todo `+`,
  `*`, `-` sobre entrada externa ou de CLI passa por ele; `limit.parse_size` único (substitui
  `cli.parse_size` e `priority.parse_size`); bounds corrigidos no seeder e no DHT.
- Aceite: matriz `tests/probes_traps.sh` (nenhuma linha pode dar 101): `--seed-ratio=u64MAX`,
  `--chunk-size=…G`, `--disk-cache=…K`, `-Z [MAX-MAX]`, `--bt-prioritize-piece=head=…G`,
  `bencode.parse("1844…:")`, `segment.decode` com contagem u64MAX, RPC com Content-Length hostil
  (daemon vivo depois), peer mandando `REQUEST (0, 20000, 16384)` (processo vivo), datagrama DHT
  de 7 bytes (processo vivo).
- Risco: baixo (guardas aditivas nos caminhos de erro).

### F4 — Motor BitTorrent: prazo por operação, posse e contabilidade
- Findings: R-07 (deadline 60 s vira teto), R-08 (peça venenosa), R-25/R-26 (dupla contagem e
  release de claim alheio), R-29, R-42, R-43, R-44, R-62.
- Muda: deadline recalculado por operação (`net.idle_deadline`) em `work_peer`/`fetch_piece`/
  `seeder.serve`; `Failures` por peça (limite 3) no peer e no webseed com `break`;
  `claim_next` devolve `(idx, owned)` e `release` só solta o que é seu; `mark_done` devolve
  `bool` e o progresso só conta para quem marcou; `pieces.bit_at` único (apaga `peer.has_piece`);
  seeder com `holding` real e `NOT_INTERESTED` liberando slot; `roster_forget` limpa `seen`.
- Aceite: `mark_done` 2× → bytes contados 1×; seeder a 200 KiB/s com 16 MiB e 1 peer → exit 0
  (hoje corta em 60 s); seeder que corrompe uma peça com 2 peers (1 honesto) → completa;
  `claim_next` com bits vazio sem `has_any`.
- Risco: médio-alto (parte mais concorrente); separar 4a (deadline/posse/mark_done) de 4b
  (pex/has_any/bitflow).

### F5 — Transporte HTTP: prazos, head boundary e proxies
- Findings: R-30, R-31, R-32, R-33, R-34, R-35, R-36, R-71, R-72.
- Muda: `send_all` com `send_from`; `take` separa EOF de WouldBlock; `net.dial` reusado no SOCKS;
  `write_all` com deadline e `policy.connect_ms` nos handshakes; `head_end` sobre o head
  concatenado; `*`/`*.x` no bypass; `parse_spec` case-insensitive; 416 terminal; apaga
  `open_conn`/`next_index`/`compact` mortos.
- Aceite: head partido em dois writes → exit 0; proxy que fecha → erro < 1 s (hoje ~20 s);
  `--proxy-bypass='*'` → proxy não vê CONNECT; `--timeout=1000` com servidor que não lê o PUT →
  ≤ ~2 s.
- Risco: médio (socket/timeouts), coberto por B-34/B-16/B-17/B-23 da suíte.

### F6 — Identidade, credenciais e cache
- Findings: R-10 (Authorization em redirect cross-host), R-14 (netrc `default`), R-21 (BEP 10 id),
  R-22 (Clock.now no cache de trackers), R-23 (`private=1` ignorado), R-38 (`event`/`left`),
  R-39 (`action=3`), R-40 (profundidade do bencode), R-37.
- Aceite: 302 para outro host sem `Authorization` (e presente same-origin); `netrc default`
  autentica; peer com id 3 no ut_metadata funciona; tracker local vê `left=0` ao completar;
  `private:1` sem "falling back to the DHT"; UDP action=3 → erro em ≤ 1 s; `l`×100k → erro, sem
  crash.
- Risco: baixo-médio (tracker muda comportamento visível; fixtures locais validam).

### F7 — NNTP e RPC: parar, retomar, não travar
- Findings: R-45 (`parse_tag` laço infinito), R-46 (sidecar inválido), R-47 (dot-unstuffing),
  R-48 (SIGINT), R-54 (accept sem deadline), R-58, R-86.
- Aceite: NZB com `<file subject="x"/ poster="p">` → exit ≠ 0 em < 1 s; sidecar truncado + `-c`
  → reinicia e completa; `nc` ocioso + `getVersion` responde; RPC chunked → erro JSON claro.
- Risco: médio no RPC (ciclo de vida do worker).

### F8 — CLI, fila e limites agregados
- Findings: R-17 (`-j` serial), R-18 (limite agregado por entrada), R-50 (`--listen-port=0`),
  R-51, R-52, R-77, R-78, R-79, R-74..R-76, R-81..R-85.
- Aceite: `-j 1` vs `-j 2` em 2 URLs com 2 s de atraso → ~4 s vs ~2,2 s; 10 entradas de 1 MiB
  com `--max-overall-download-limit=1M` → ≥ 8 s (hoje 0,27 s); `--listen-port=0 --help` → 0;
  `-i list.txt URL` → ambos baixados; `--proxy-bypass=bad` → mensagem cita a regra inválida.
- Risco: médio (timing da fila); separar 8a (limites/paralelismo) de 8b (bordas de CLI).

### F9 — Higiene (opcional, depois de F1–F8)
- Código morto e DRY residual: `cache.age/tick`, `has_any`, `contains_head_end`, `write_all_at`
  duplicado, `progress.render` vs `runlog.percent`, `peer.put_u32` ≡ `seeder.put_be32`.
- Aceite: `grep` dos símbolos apagados = 0 e suíte verde; sem mudança de comportamento.

## Top 10 (o que dói primeiro)

| # | Finding | Sev | Onde | Por que primeiro |
|---|---------|-----|------|------------------|
| 1 | R-02 chunked truncado aceito | P0 | http.blood:365 | perda de dado silenciosa em qualquer corpo chunked |
| 2 | R-03 HEAD 405 → arquivo de 1 byte | P0 | worker.blood:231 | perda de dado com exit 0; provado |
| 3 | R-01 0 byte → trap 101 | P0 | download.blood:995 | crash trivial, provado |
| 4 | R-06 `path` do torrent escapa do `-d` | P0 | torrent.blood:224 | escrita arbitrária vinda de metainfo; provado |
| 5 | R-05 DHT OOB por datagrama | P0 | dht.blood:365 | crash remoto de 7 bytes |
| 6 | R-04 REQUEST underflow no seeder | P0 | seeder.blood:171 | crash remoto; mata quem semeia |
| 7 | R-11 `%2F..%2F` na URL | P1 | url.blood:120 | escrita fora do `-d`; provado |
| 8 | R-15 `limit.refill` overflow | P1 | limit.blood:65 | crash com limite alto e transferência longa; provado |
| 9 | R-07 deadline fixo de 60 s | P1 | torrent_engine.blood:647 | torrent de 1 peer > 60 s termina incompleto |
| 10 | R-18 limite agregado não agregado | P1 | download.blood:365 | `--max-overall-download-limit` não limita o processo |

## Duplicações que já divergiram (o alvo do DRY)

| Duplicação | Cópias | Divergência paga | Unificar em |
|---|---|---|---|
| Laço de leitura de corpo | `worker` ×2, `webseed` | só um valida fim; só um valida `Content-Range` | `http.read_body_into` |
| Nome seguro dentro de `-d` | `filename`, `url`, `torrent` | `..`/`%2F` passam em dois | `filename.valid_component/sanitize` |
| Handshake BEP 10 | `pex`+`torrent_engine`, `metadata` | id comparado com o do par | `extended.handshake/learn_map` |
| Parser de tamanho `K/M/G` | `cli`, `limit`, `priority` | `0` aceito num, rejeitado noutro; overflow nos três | `limit.parse_size` |
| `percent_decode`/`hex_nibble` | magnet, url, filename, checksum, nntp, dht | `+` como espaço só no magnet; inválido → 0 vs −1 | `baria2.text` |
| `bit_at` MSB-first | `pieces`, `torrent_engine`, `peer` | clones em laço e assinaturas diferentes | `pieces.bit_at/set_bit` |
| Regra de limites agregados | `download` ×2, `rpc` | balde novo por entrada | `download.limits_for` |
| Streaming hash 1 MiB | `upload` ×2, `checksum`, `seeder`, `segment` | `at += n` vs `at += want` | `checksum.file_digest` |
| Velocidade `delta*1e9/elapsed` | nntp, download ×2, torrent_engine | overflow nos quatro | `progress.rate` |
| Recusa "torrent sobre proxy" | main, download ×3 | condição diferente em uma | `download.torrent_refusal` |

## O que a suíte não cobre (mapa do risco)

Nenhum dos 6 P0 provados tem teste hoje: o fixture HTTP não tem endpoint de 0 byte, de HEAD 405,
de chunked sem terminador, de 206 sem `Content-Range`; não há `.torrent` hostil nem peer que
manda `REQUEST` inválido. A fase correspondente entra com o caso — o teste é parte do conserto,
não um extra.
