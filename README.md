# Rob Run · Loot Bay 4.3 para MTA

Mapa para MTA 1.6 com 1.060 posições, 26 setores de longa distância e carregamento por proximidade. O perfil padrão é `auto`.

![Capa do projeto robrunmtamaps](./capa.png)

## Instalação

1. Coloque `robrunmtamaps.zip` ou a pasta `robrunmtamaps` em `mods/deathmatch/resources`. Use uma única versão. O arquivo `meta.xml` fica na raiz do recurso.
2. No console do servidor, execute `refresh` e depois `start robrunmtamaps`. A dimensão padrão é 7300. O ajuste `dimension` fica em `meta.xml`.
3. No jogo, digite `/lootbay` ou `/tp`. Use `/sairlootbay` para voltar ao ponto de origem.

O recurso mantém os comandos públicos de exploração `/nc` e `/noclip` da versão comunitária. Eles permitem voo e invisibilidade inclusive fora do mapa. Revise essas permissões e o atalho `/tp` antes de integrar a um servidor competitivo.

## Desempenho

| Comando | Comportamento | Maior lado da textura |
| --- | --- | ---: |
| `/lootbayperf auto` | Ajusta alcance e quantidade de objetos pelo tempo dos quadros | 256 px |
| `/lootbayperf baixo` | Prioriza a fluidez em máquinas com pouca memória de vídeo | 128 px |
| `/lootbayperf medio` | Mantém um alcance intermediário fixo | 256 px |
| `/lootbayperf alto` | Amplia o alcance e usa a resolução original | 512 px |

O alcance muda durante a visita. O limite de textura entra em vigor conforme novos modelos carregam. Para aplicar o limite à cena inteira, use `/sairlootbay` e entre de novo. Os arquivos de textura originais continuam disponíveis em todos os perfis. A seleção de mipmaps reduz os dados lidos e enviados ao motor depois do download.

Use `/lootbaystats` para exibir FPS, pior tempo de quadro e contagem de quadros acima de 50 ms nos últimos dois segundos completos. O painel também mostra triângulos ativos, volume dos dicionários de textura (TXDs) montados, solicitações pendentes e o tempo da última atualização de streaming com seu pico na visita. Para comparar perfis, percorra o mesmo trecho duas vezes e separe a primeira passagem, com downloads, da segunda, com cache.

## O que mudou

- A fila prioriza o piso de entrada, os sólidos próximos e o trajeto previsto. A liberação do jogador depende de uma interseção com a colisão da cena. Se ela falhar por 60 segundos, o servidor devolve o jogador à origem.
- O cliente usa os limites conjuntos de cada malha visual e sua colisão. Uma resposta de download atualiza a fila sem reordenar a região inteira. O carregamento, a liberação de modelos e os ajustes de distância são distribuídos entre atualizações.
- O cliente seleciona níveis DXT existentes e mantém até 6 MiB de texturas muito usadas em cache. Quando o motor recusa um TXD compartilhado, tenta importar um dicionário próprio.
- Os 960 arquivos COL3 maiores receberam 96.901 grupos espaciais. Os grupos acrescentam cerca de 2,6 MiB aos arquivos sem compressão. As 3.246.329 faces físicas e seus materiais foram preservados.
- A ordem de índices e vértices foi ajustada em 25 modelos distantes e 30 modelos opacos próximos. A geometria, as cores, as coordenadas UV e os materiais foram mantidos.

## Verificação

Comparação com a versão local 4.2 antes da otimização, usando o mesmo percurso simulado em Lua 5.1 no perfil automático. O teste aguarda 10 segundos na entrada e percorre 1.740 m a 25 m/s em altura fixa, com relógio simulado a 60 Hz e respostas de arquivo em 50 ms.

| Medida | Antes | 4.3 |
| --- | ---: | ---: |
| Arquivos solicitados nos primeiros 10 s | 1.000 | 501 |
| Volume solicitado nos primeiros 10 s | 117,7 MiB | 56,0 MiB |
| Triângulos ativos em média no percurso | 1,35 milhão | 836 mil |
| Dados médios dos TXDs ativos | 158 MiB | 50 MiB |
| Leitura de texturas durante o percurso | 581 MiB | 135 MiB |
| Colisões carregadas a até 12 m nas 349 amostras | 3.159 de 3.159 | 3.159 de 3.159 |
| Pontos com piso local detectado e carregado | 87 de 87 | 87 de 87 |

Os quatro perfis passaram pelas verificações de proximidade desse trajeto. Uma segunda simulação com cubos de 2 m nos centroides das faces de cada COL reduziu os candidatos médios de 5.049 para 527, com 152 testes adicionais de caixas por consulta. Os resultados variam conforme a região. As simulações medem carga de dados e disponibilidade de modelos. FPS, uso real de VRAM e aparência precisam ser avaliados no cliente do MTA.

### Ferramentas do repositório

Use Python 3.12 com `numpy` e `lupa` na raiz do projeto. O otimizador opcional de DFF também usa `meshoptimizer`.

```powershell
python tools/prepare_map.py
python tools/bench_col.py --side 2
python tools/test_streaming.py . --cold
python tools/test_streaming.py . --cold --mode baixo --speed 50 --latency 8 --recycle-ids
python tools/test_streaming.py . --cold --faults --recycle-ids
python -c "from lupa.lua51 import LuaRuntime; LuaRuntime().execute(open('tools/test_visits.lua','rb').read())"
```

O teste com `--faults` simula uma falha de download do piso e uma recusa de TXD compartilhado. O aviso de download nessa execução é esperado. Para comparar duas pastas, passe ambas após `tools/test_streaming.py`.

Após uma nova exportação compatível, `python tools/prepare_map.py --write` regenera `map_bounds.lua` e altera os COL3 grandes ainda sem grupos. Execute em uma cópia. O script espera os modelos estáticos sem rotação desta exportação. Se mudar o ponto de entrada ou o piso, revise `SPAWN_FLOOR` em `map_client.lua` e as coordenadas em `map_server.lua` e nos testes. Para testar a reordenação de DFFs em outra pasta, use `python tools/optimize_dff.py . destino_novo`.
