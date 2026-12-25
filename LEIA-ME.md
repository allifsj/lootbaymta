# Loot Bay para MTA:SA

Recurso para servidor e cliente MTA:SA 1.6.0. A cidade externa usa os modelos e materiais do projeto Blender, colisões COL e água nativa do MTA.

## Instalação

1. Copie a pasta inteira `loot_bay_mta` para `mods/deathmatch/resources` do servidor.
2. No console do servidor, execute `refresh` e depois `start loot_bay_mta`.
3. Entre no servidor com um personagem vivo e a pé. Aguarde o download do recurso e execute `/lootbay`.
4. Execute `/sairlootbay` para retornar à posição e dimensão anteriores.

A entrada mantém o personagem parado até o cliente detectar a colisão da pista. Se a confirmação falhar, o servidor o devolve ao ponto de origem. Use `debugscript 3` no cliente para identificar DFF, COL ou TXD que falharem ao carregar.

## Integração

- Reserve a dimensão 7300 para este recurso. A cidade mantém X e Y do Blender e recebe +1100 em Z para ficar acima do terreno padrão do San Andreas. A água nativa fica em Z 1099,7 nessa dimensão.
- O cliente carrega até 180 modelos próximos, em lotes de até cinco a cada 100 ms, e libera modelos e texturas fora da área de uso, ao sair da cidade ou ao parar o recurso. A distância visível varia conforme o ajuste gráfico do jogador.
- A entrega cobre a cidade externa e suas pontes. As cenas de interiores e de catálogo têm coordenadas locais sobrepostas no Blender.
- Para homologar em jogo, teste entrada e saída, percorra as pontes e ruas a pé, entre na água e retorne à orla. Confira o log do cliente e o comportamento durante deslocamento rápido.
