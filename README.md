# Rinha Backend 2026 Zig Try

Experimento local para avaliar uma API em Zig usando a mesma topologia da submissão:
um load balancer TCP simples, duas instâncias de API e índice reconstruído no build
a partir das referências públicas.

Este repositório não foi criado remoto e não deve ser usado para preview sem decisão
explícita.

## Arquitetura

client -> LB C com FD passing -> API Zig -> mmap do index.bin

O LB não lê payload, não calcula score e só distribui round-robin entre as duas
APIs. O índice é gerado no Dockerfile a partir de `resources/references.json.gz`.

## Rodar local

```bash
docker compose build
docker compose up -d
```
