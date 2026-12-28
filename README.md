

![Capa do projeto robrunmtamaps](./capa.png)

## Instalação

1. Coloque `robrunmtamaps.zip` ou a pasta `robrunmtamaps` em `mods/deathmatch/resources`. Use uma única versão. O arquivo `meta.xml` fica na raiz do recurso.
2. No console do servidor, execute `refresh` e depois `start robrunmtamaps`. A dimensão padrão é 7300. O ajuste `dimension` fica em `meta.xml`.
3. No jogo, digite `/lootbay` ou `/tp`. Use `/sairlootbay` para voltar ao ponto de origem.

O recurso mantém os comandos públicos de exploração `/nc` e `/noclip` da versão comunitária. Eles permitem voo e invisibilidade inclusive fora do mapa. Revise essas permissões e o atalho `/tp` antes de integrar a um servidor competitivo.

## Entrada no mapa · versão 4.4

Ao usar `/lootbay` ou `/tp`, o jogador vê uma barra de progresso e aguarda as três etapas abaixo. Use `/sairlootbay` para cancelar a qualquer momento.

1. O cliente solicita e verifica os 3.408 arquivos do mapa. São cerca de 435 MiB de arquivos descompactados em uma instalação sem cache. A duração da primeira entrada depende da conexão e do computador.
2. O cliente prepara as texturas, as colisões e as malhas em lotes. Cria as 1.060 posições detalhadas e os 26 modelos de longa distância. As duas posições que usam a mesma malha compartilham o ID.
3. Após preparar todos os modelos, o cliente verifica a colisão do piso de entrada. Só então o servidor libera o jogador.

Enquanto o jogador permanece na ilha, o recurso mantém os 1.085 IDs de modelo, os 1.009 arquivos de colisão e os dicionários de textura em memória. O MTA cuida da presença física e do desenho dos objetos conforme a distância. Nas versões que oferecem a [API de referências do motor](https://wiki.multitheftauto.com/wiki/EngineStreamingRequestModel), o recurso também solicita uma referência explícita a cada modelo. A distância de desenho continua limitada para evitar renderizar a cidade inteira de uma vez.

Ao sair, o recurso libera a cena em lotes. Os arquivos já verificados continuam em cache durante a sessão. Ao voltar, o cliente prepara a cena novamente. Em caso de falha persistente, ausência de chão ou dois minutos sem progresso, o servidor retorna o jogador ao ponto de origem. Uma transferência longa pode continuar enquanto houver progresso.

## Desempenho

O pré-carregamento integral usa mais memória e aumenta o tempo de entrada. Em máquinas com pouca memória, selecione `/lootbayperf baixo` antes de entrar. A troca de perfil durante uma visita altera o alcance das malhas. A resolução de textura muda na próxima entrada após `/sairlootbay`.

| Comando | Distância de desenho | Texturas | Dados dos TXDs |
| --- | --- | ---: | ---: |
| `/lootbayperf auto` | Adaptativa, perfil padrão | até 256 px | 56,55 MiB |
| `/lootbayperf baixo` | Curta | até 128 px | 14,65 MiB |
| `/lootbayperf medio` | Intermediária | até 256 px | 56,55 MiB |
| `/lootbayperf alto` | Ampliada | até 512 px | 110,08 MiB |

As 1.314 texturas são divididas em 261 dicionários (TXDs) compartilhados. Se o motor recusar uma importação, o cliente tenta um dicionário separado com as texturas necessárias ao modelo. Os volumes acima medem apenas os dados dos TXDs na execução normal. Geometria, colisões, cópias internas do motor e outros recursos também consomem memória.

`/lootbaystats` exibe FPS, tempo máximo de quadro e quadros acima de 50 ms na última janela completa de dois segundos. Mostra também a quantidade de modelos preparados, setores distantes ativos, TXDs e downloads pendentes.

## Verificação

A simulação em Lua 5.1 verificou todos os arquivos, modelos, materiais, posições e colisões no momento da liberação do jogador. O percurso de teste foi de 1.740 m a 25 m/s, com 349 amostras. Os quatro perfis passaram por 3.159 verificações de colisão próxima e pelos 87 pontos da rota onde existe piso na altitude testada.

| Operações do recurso durante o percurso em modo automático | 4.3 | 4.4 |
| --- | ---: | ---: |
| Solicitações de arquivo após estabilizar a entrada | 1.598 | 0 |
| Modelos DFF carregados no percurso | 805 | 0 |
| Dados de textura lidos durante o percurso | cerca de 135 MiB | 0 MiB |

O teste registra chamadas feitas pelo recurso. O motor ainda decide o que renderizar a cada quadro. A simulação não mede FPS reais, tempo de download, uso total de RAM ou VRAM. O ZIP também foi verificado com inicialização e reinicialização em um servidor MTA 1.6 local.

### Ferramentas do repositório

Use Python 3.12 com `numpy` e `lupa` na raiz do projeto. O otimizador opcional de DFF também usa `meshoptimizer`.

```powershell
python tools/prepare_map.py
python tools/bench_col.py --side 2
python tools/test_streaming.py . --cold
python tools/test_streaming.py . --cold --mode baixo --speed 50 --latency 8 --recycle-ids
python tools/test_streaming.py . --cold --faults --recycle-ids
python tools/test_streaming.py . --legacy
python tools/test_streaming.py . --cold --interrupt --recycle-ids
python -c "from lupa.lua51 import LuaRuntime; LuaRuntime().execute(open('tools/test_visits.lua','rb').read())"
```

O teste com `--faults` simula uma falha de download do piso e uma recusa de TXD compartilhado. O aviso de download nessa execução é esperado. Para comparar duas pastas, passe ambas após `tools/test_streaming.py`.

Após uma nova exportação compatível, `python tools/prepare_map.py --write` regenera `map_bounds.lua` e `map_texture_batches.lua` e altera os COL3 grandes ainda sem grupos. Execute em uma cópia. O script espera os modelos estáticos sem rotação desta exportação. Se mudar o ponto de entrada ou o piso, revise `SPAWN_FLOOR` em `map_client.lua` e as coordenadas em `map_server.lua` e nos testes. Para testar a reordenação de DFFs em outra pasta, use `python tools/optimize_dff.py . destino_novo`.
