# Spec original — baria2 em Blood

Fonte: texto original passado no início do projeto (sessão "Implementar baria2 em Blood", 27/12/2026).
Este arquivo é a referência de escopo e regras para trabalhar no repositório. Não é uma
implementação nem uma substituição do código existente.

---

# TASK: Implementar `baria2` (clone minimalista e de alta performance do `aria2`) em Blood

## 1. Contexto e Objetivo
Implementar o `baria2`, um utilitário CLI de download paralelo em **Blood** (`anomalyco/blood`)
inspirado no `aria2c` (https://github.com/aria2/aria2), focado inicialmente em **downloads
HTTP/1.1 multi-conexão com `Range`, retomada (`continue`), performance máxima por padrão e
baixo overhead**, com paridade verificável contra o `aria2c` / `curl`.

### Regra Crítica (NÃO IGNORE)
Blood é uma linguagem pré-alpha (`v0.0.x`). **NÃO assuma que a sintaxe, stdlib, threads ou FFI
de Blood são idênticos ao Rust.**
Antes de escrever qualquer código:
1. Execute `which blood`, `blood --version`, `blood --help` e inspecione exemplos locais de
   FFI, sockets, filesystem e concorrência (threads/async/effects) no ambiente.
2. Se `blood` não estiver instalado, pare e reporte exatamente o que falta em vez de simular
   compilação.
3. Baseie todas as construções da linguagem estritamente no que o compilador instalado
   realmente aceita.

---

## 2. Escopo do MVP (Fase 1 — Obrigatório)

### Flags CLI obrigatórias
Suportar tanto `--flag=valor` quanto `--flag valor` (padrão `aria2c`):
- `<url...>` (uma ou mais URLs posicionais)
- `-x, --max-connection-per-server=<N>` (padrão: `8`; máximo de conexões paralelas por arquivo
  quando o servidor suporta `Accept-Ranges: bytes`)
- `-s, --split=<N>` (padrão: `8`; número de segmentos em que o arquivo será dividido)
- `-c, --continue` (retoma download parcial usando arquivo de controle `.baria2` ou tamanho
  atual do arquivo `.part`)
- `-d, --dir=<DIR>` (diretório de saída; padrão: `.`)
- `-o, --out=<FILE>` (nome do arquivo de saída dentro de `-d/--dir`)
- `-j, --max-concurrent-downloads=<N>` (padrão: `4`; downloads simultâneos quando múltiplas
  URLs são passadas)
- `--min-split-size=<BYTES>` (padrão: `524288` / 512 KiB; não dividir arquivos menores que isso)
- `-q, --quiet` (suprime saída de progresso no `stdout`/`stderr`)

### Funcionalidades de Network e Download
- **Pre-flight (`HEAD`)**:
  - Descobrir `Content-Length` e checar `Accept-Ranges: bytes`.
  - Se o servidor não suportar `Range` ou `Content-Length` for desconhecido, fazer fallback
    limpo para **1 conexão sequencial**.
- **Segmentação (`Range: bytes=start-end`)**:
  - Dividir o arquivo em `split` partes equilibradas respeitando `--min-split-size`.
  - Se `-x` for maior que o limite aceito, fazer clamp seguro e avisar no `stderr` (a menos
    que `-q`).
  - Baixar segmentos em paralelo (threads POSIX `pthread` via FFI ou primitivas nativas de
    concorrência do Blood).
  - Gravar cada segmento no offset correto via `pwrite()` em arquivo pré-alocado (com fallback
    para `.part.<i>` + merge apenas se `pwrite` não estiver disponível/falhar).
- **Retomada (`-c`)**:
  - Salvar estado dos segmentos concluídos em `<arquivo>.baria2` (formato simples: tamanho
    total, ETag/Last-Modified se existir, e ranges pendentes/concluídos).
  - Ao rodar novamente com `-c`, baixar apenas os bytes faltantes e remover o `.baria2` ao
    concluir.
- **Redirects**:
  - Seguir `301`, `302`, `303`, `307`, `308` (limite: 10 saltos).
- **Progresso**:
  - Exibir progresso simples (bytes baixados / total, percentual, velocidade aproximada e
    conexões ativas) com throttling de `100ms–200ms`, respeitando `-q`.
- **Códigos de saída (compatíveis com `aria2c`)**:
  - `0`: Sucesso total
  - `2`: Erro de CLI / flag inválida / timeout
  - `3`: URL malformada ou recurso não encontrado (`404`)
  - `6`: Problema de rede / falha de DNS
  - `7`: Download incompleto / falha de conexão
  - `9`: Espaço em disco insuficiente / erro de escrita
  - `18`: Falha de criação/validação de arquivo (divergência de tamanho vs `Content-Length`)

---

## 3. Fora de Escopo nesta Fase
- BitTorrent / DHT / magnet links
- Metalink
- RPC JSON-RPC (`--enable-rpc`)
- HTTPS/TLS (manter interface de transporte desacoplada para futura Fase 2 com
  `libssl`/`mbedtls`/`rustls-ffi`)
- FTP/SFTP

---

## 4. Arquitetura Sugerida
```text
baria2/
├── Makefile              # Alvo default já compila em release/otimização máxima + strip
├── src/
│   ├── main.blood        # Entrypoint, fila de downloads e exit codes
│   ├── cli.blood         # Parse de flags (--flag=val e --flag val) e Config
│   ├── url.blood         # Parse de URL (scheme, host, port, path, filename)
│   ├── net.blood         # DNS + TCP sockets (FFI POSIX, SO_RCVBUF, TCP_NODELAY)
│   ├── http.blood        # HEAD, GET com Range, redirects e parse de headers
│   ├── segment.blood     # Planejamento de splits, estado .baria2 e retomada (-c)
│   └── worker.blood      # Execução paralela (threads/pthreads), buffers fixos e pwrite
├── tests/
│   ├── run_tests.sh      # Servidor HTTP local com suporte a Range/206, 302 e sem Range
│   └── bench.sh          # Benchmark 100 MiB vs aria2c/curl (tempo, MB/s, RSS)
└── README.md             # Como compilar, rodar, limitações e resultados
```