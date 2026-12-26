# Loot Bay para MTA:SA

Recurso standalone para servidor e cliente **MTA:SA 1.6.0+**. A cidade externa utiliza modelos DFF, texturas TXD otimizadas, colisões COL3 e água nativa do MTA em uma dimensão reservada, com **download sob demanda**.

## Instalação

1. Copie a pasta completa deste recurso para `mods/deathmatch/resources/` do servidor (por exemplo, renomeada como `loot_bay_map`).
2. No console do servidor, execute `refresh` e depois `start loot_bay_map` (ou o nome da pasta escolhida).
3. Entre no servidor com um personagem vivo e a pé e execute `/lootbay`.
4. Execute `/sairlootbay` para retornar à posição, rotação, interior e dimensão anteriores.

> **Download sob demanda:** ao conectar no servidor, o jogador baixa apenas ~120 KB de scripts. Os arquivos da cidade (`2.318` arquivos, ~1,17 GB no total após deduplicação de TXDs) são baixados progressivamente via `downloadFile` somente para quem entra em `/lootbay` e apenas para as áreas visitadas, ficando em cache local do MTA. Para servidores públicos, recomenda-se ainda assim usar um servidor HTTP externo (`httpdownloadurl` / FastDL) no `mtaserver.conf` para downloads mais rápidos.

## Estrutura dos arquivos

- `meta.xml` — Manifesto do recurso MTA (todos os assets configurados com `download="false"`).
- `map_server.lua` — Controle da dimensão, água nativa, entrada/saída e comandos.
- `map_client.lua` — Streaming dinâmico de modelos/colisões/texturas e download sob demanda.
- `map_data.lua` — Posicionamento, raio, colisão, transparência e TXD de cada bloco (`obj_0001`..`obj_1060`).
- `models/` — Modelos `.dff` e colisões `.col` (`obj_0001`..`obj_1060`).
- `textures/` — Pacotes de texturas `.txd` agrupados (`pack_001.txd`..`pack_249.txd`).

## Comandos

- `/lootbay` — Entra na cidade de Loot Bay (personagem vivo e a pé).
- `/sairlootbay` — Sai de Loot Bay (ou cancela o carregamento inicial) e retorna ao ponto de origem.

A entrada mantém o personagem congelado até o cliente baixar e confirmar a colisão da pista no ponto de entrada. Se a confirmação falhar em até 60 segundos, o servidor devolve o jogador ao ponto de origem. Use `debugscript 3` no cliente para inspecionar eventuais falhas de download ou carregamento.

## Configuração e Integração

- **Dimensão reservada:** padrão `7300`. Pode ser alterada sem editar código pela configuração `dimension` no `meta.xml` ou no painel Admin (`1` a `65535`).
- **Coordenadas:** a cidade mantém X e Y originais e recebe `+1100` em Z para ficar acima do terreno padrão de San Andreas. A água nativa fica em `Z = 1099.7` nessa dimensão.
- **Streaming e memória no cliente:** carrega dinamicamente até 180 modelos próximos por vez (com LOD adaptado ao raio de cada bloco até o limite seguro de 300 m) usando TXDs agrupados por proximidade (máx. 8 MB por arquivo) para reduzir VRAM e chamadas de `engineLoadTXD`. Libera modelos, colisões, texturas e oclusões ao sair da cidade, trocar de dimensão ou parar o recurso.
- **Testes recomendados:** valide entrada e saída com `/lootbay` e `/sairlootbay`, primeira visita com download sob demanda, segunda visita via cache local, morte/respawn dentro da cidade, teleporte externo para outra dimensão, travessia das pontes e entrada/saída da água.
