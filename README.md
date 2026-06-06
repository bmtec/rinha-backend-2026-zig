# Rinha de Backend 2026 - Zig

Implementacao experimental para a Rinha de Backend 2026. A API principal roda
em Zig, recebe transacoes, transforma cada payload no vetor definido pelo
desafio, busca os vizinhos mais proximos no conjunto publico de referencias e
responde com a decisao de fraude.

O objetivo deste repositorio e reduzir o caminho critico da requisicao sem usar
payloads do teste como lookup. O `index.bin` e reconstruido durante o build a
partir de `resources/references.json.gz`.

## Arquitetura

```text
k6 / cliente
    |
    v
LB em C, TCP, round-robin simples
    |
    +--> API 1 em Zig -> mmap(/data/index.bin) -> busca vetorial
    |
    +--> API 2 em Zig -> mmap(/data/index.bin) -> busca vetorial
```

A topologia segue a regra do desafio: um load balancer e duas instancias de API.
O balanceador nao interpreta o payload, nao calcula fraude e nao decide
resposta. Ele aceita conexoes TCP na porta `9999`, distribui round-robin e passa
o descritor da conexao para uma das APIs.

As APIs fazem o trabalho de negocio: parse do JSON, vetorizacao, consulta ao
indice e resposta HTTP.

## Stack

- Zig no runtime da API.
- C no load balancer, builder offline, helper de FD-passing e primitivas SIMD.
- Linux amd64.
- AVX2.
- Docker.
- sockets Unix.
- `mmap`.

## Como Replicar

Pre-requisitos:

- Docker com suporte a imagens `linux/amd64`.
- Maquina x86_64 com AVX2 para reproduzir o caminho otimizado.
- Repositorio oficial da Rinha disponivel para rodar o teste.

Passo a passo:

1. Clone este repositorio.

   ```bash
   git clone https://github.com/bmtec/rinha-backend-2026-zig.git
   cd rinha-backend-2026-zig
   ```

2. Confira se o arquivo de referencias existe.

   ```bash
   ls -lh resources/references.json.gz
   ```

3. Construa a imagem. Durante o build, o `index.bin` sera gerado dentro da
   propria imagem.

   ```bash
   docker compose build
   ```

4. Suba os tres servicos.

   ```bash
   docker compose up -d
   ```

5. Rode o teste usando o harness oficial da Rinha.

   ```bash
   cd /caminho/para/rinha-de-backend-2026/test
   docker compose --profile test run --rm k6
   ```

6. Leia o resultado produzido pelo teste.

   ```bash
   python3 -m json.tool test/results.json
   ```

7. Ao terminar, derrube os servicos.

   ```bash
   cd /caminho/para/rinha-backend-2026-zig
   docker compose down
   ```

Para submissao publica, a branch `submission` aponta para uma imagem imutavel
publicada no GHCR. A branch de submissao nao contem codigo-fonte.

## Criacao do `index.bin`

O `index.bin` e criado pelo binario `builder`, executado na etapa `index` do
`Dockerfile`.

Entrada:

- `resources/references.json.gz`
- registros com vetor de referencia e rotulo (`fraud` ou `legit`)

Saida:

- `/data/index.bin`, copiado para a imagem final

Etapas principais:

1. O builder descompacta `references.json.gz`.
2. Faz parse dos vetores e rotulos publicos de referencia.
3. Executa k-means para agrupar os vetores em centroides.
4. Atribui cada vetor ao centroide mais proximo.
5. Ordena os vetores dentro de cada celula.
6. Quantiza os valores para `int16_t`.
7. Calcula limites por celula e por bloco.
8. Escreve o arquivo binario alinhado para leitura por `mmap`.

Parametro padrao usado no build:

```bash
docker build \
  --build-arg CENTROIDS=2048 \
  --build-arg KMEANS_ITERS=15 \
  --build-arg BUILDER_THREADS=0 \
  --build-arg INIT_MODE=rust \
  -t rinha-backend-2026-zig:local .
```

Decisao tecnica: o indice e gerado offline para que as APIs nao gastem CPU com
preparacao no startup. Em execucao, a API apenas mapeia o arquivo, aquece as
paginas e atende requisicoes.

## Decisoes Tecnicas

### API em Zig

Zig foi usado para testar um runtime sem GC, com controle direto sobre buffers,
ponteiros e chamadas de baixo nivel. O hot path evita framework HTTP e evita
serializacao dinamica.

### LB separado

O LB e um processo separado para cumprir a topologia exigida. Ele opera em nivel
TCP e faz round-robin simples. A comunicacao com as APIs usa sockets Unix e
passagem de descritor de arquivo, evitando proxy HTTP dentro do balanceador.

### Helper C minimo

O recebimento de file descriptors via `SCM_RIGHTS` usa um helper C pequeno para
manter a interface com `recvmsg` simples e previsivel. A decisao de negocio fica
na API Zig.

### Parse especializado

O payload do desafio tem estrutura conhecida. A API procura campos especificos e
converte apenas o necessario para vetorizacao. Isso reduz trabalho por
requisicao em comparacao com parser JSON generico.

### Vetores quantizados

Os vetores normalizados sao representados como `int16_t` no indice. Essa escolha
reduz memoria, melhora cache locality e permite calculo de distancia com AVX2.
A ordenacao final dos poucos candidatos e reavaliada em ponto flutuante para
preservar a decisao dos vizinhos mais proximos.

### Busca adaptativa

A busca comeca nas celulas IVF mais proximas. Quando a primeira resposta cai em
uma zona ambigua, a API expande a busca para mais centroides. O caso comum fica
barato e os casos de fronteira recebem mais recall.

### Respostas pre-formatadas

O resultado so pode ter seis valores de `fraud_score`: `0.0`, `0.2`, `0.4`,
`0.6`, `0.8` ou `1.0`. As respostas HTTP completas ficam pre-montadas em
memoria, eliminando formatacao e alocacao por requisicao.

### `mmap` e aquecimento

O indice e aberto com `mmap` em cada API. No startup, a aplicacao toca as
paginas do arquivo para reduzir page faults durante o teste.

## Conformidade

- Um load balancer.
- Duas instancias de API.
- Porta publica `9999`.
- Soma de recursos declarados no compose dentro de `1 CPU` e `350 MB`.
- Sem uso de payloads do teste como lookup.
- Licenca MIT.
