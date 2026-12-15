# Easy 3D Scanner: pipeline ORB + ICP + grafo de poses + TSDF

Branch de teste: `teste/pipeline-3d-scanner`

Esta branch reconstrói cabeças e objetos **inteiramente no iPhone** a partir de fotos TrueDepth, sem a
fotogrametria da Apple e sem Mac. É a abordagem clássica de reconstrução RGB-D: estimar o movimento entre fotos
vizinhas, refinar pela geometria, fechar a volta e fundir tudo num volume.

O método foi escolhido para a `main`, onde aparece como **ORB + ICP + Grafo de poses + TSDF**. O resto do app é
descrito no [README da main](https://github.com/lforte/easy-3d-scanner).

## Visão geral

```mermaid
flowchart TD
    A[Fotos HEIC + profundidade TrueDepth + gravidade] --> B[1. Alinhamento aproximado]
    B --> C[2. Pontos de interesse: ORB]
    C --> D[3. Casamento + RANSAC 3D]
    D --> E[4. ICP ponto-a-plano + fechamento de laços + grafo de poses]
    E --> F[5. Fusão TSDF + Surface Nets]
    F --> G[6. Textura das fotos em resolução cheia]
    G --> H[OBJ em metros, em pé]
```

## Como funciona, etapa por etapa

Antes de tudo, cada foto é recortada: fica a faixa de 25 cm a partir do ponto mais próximo e, com **"Só a
cabeça"** ligado, os 28 cm de cima. O tronco sai porque se mexe em relação à cabeça, o que duplicava o rosto nos
primeiros testes.

### 1. Alinhamento aproximado

O código aceita poses de câmera do ARKit gravadas ao lado da foto (`IMG_xxxx.pose.json`). **A captura atual do app
não grava esse arquivo**: ela usa a câmera diretamente, sem o ARKit. Sem ele, a primeira estimativa vem do centro
do objeto em cada foto.

### 2. Pontos de interesse (`ORBFeatures`)

ORB escrito em Swift: cantos FAST em 3 escalas, orientação pelo centroide de intensidade e descritor BRIEF girado
de 256 bits. Só entram pontos com profundidade válida, até 1.500 por foto, distribuídos numa grade.

### 3. Casamento e RANSAC (`FeatureMatcher`, `RigidRANSAC`)

Cada foto é comparada com as 3 seguintes. Os descritores são casados por distância de Hamming, com teste de razão
de 0,8 e verificação mútua. O RANSAC 3D–3D estima o movimento com trios de pontos, com tolerância de 8 mm.

### 4. Alinhamento das nuvens (`PointToPlaneICP`, `PoseGraph`)

- **ICP ponto-a-plano**: refina cada ligação usando a superfície inteira, e não só os pontos de interesse. É por
  isso que o método alinha também a nuca e o cabelo, onde há pouca textura.
- **Fechamento de laços**: procura fotos distantes na sequência com vista parecida, pela pose e pela aparência.
  Sem isso, os pequenos erros se somam ao longo da volta.
- **Filtros contra ligações falsas**: uma ligação é recusada se girar a gravidade de forma incoerente (mais de 12°)
  ou se colocar a superfície num espaço que a outra foto viu vazio.
- **Grafo de poses**: todas as poses são otimizadas juntas, com perda robusta. Ligações com erro alto são
  removidas, e fotos que só se ligam por uma conexão ruim são descartadas. É melhor um buraco do que um rosto
  duplicado.

### 5. Malha (`TSDFVolume`)

As profundidades são fundidas num volume TSDF de até 4 milhões de voxels, na CPU. Um voxel só vira superfície se
pelo menos 3 fotos o viram. A malha sai por **Surface Nets** e os pedaços soltos são removidos.

### 6. Textura (`PhotoTexturer`)

Cada triângulo recebe a foto que o vê melhor, com preferência pela mesma foto dos vizinhos. Os recortes em
resolução cheia são montados num atlas, com o brilho igualado entre as fotos.

## Resultados medidos

Mac mini M4 (16 GB) e iPhone 17. As duas capturas são da mesma pessoa, em dias diferentes.

| | 96 fotos | 186 fotos |
|---|---|---|
| iPhone 17 | **40,6 s** | não medido |
| Mac M4 | 35,6 s | 66,6 s |
| Fotogrametria da Apple no Mac (referência) | 153,7 s | 190,9 s |
| Fotos aproveitadas (Mac) | 91 | 145 |
| Erro do grafo de poses (antes → depois) | 5,7 → 2,4 mm | 14,0 → 2,3 mm |
| Superfície com textura | 96% | 96% |

Tempo de cada etapa no Mac, com 96 fotos:

| Etapa | Tempo |
|---|---|
| Leitura e ORB | 2,6 s |
| Casamento e ICP das vizinhas | 7,0 s |
| Fechamento de laços | 1,9 s |
| Grafo de poses | 1,4 s |
| Fusão TSDF | 6,8 s |
| Malha | 0,1 s |
| Textura | 15,9 s |

### Pontos fortes

- Com 96 fotos, aproveita mais imagens que o método por reprojeção (91 contra 76) e fecha a parte de trás da cabeça.
- Funciona em qualquer iPhone com TrueDepth, sem internet.
- O modelo já sai no tamanho real.

### Limitações

- É cerca de três vezes mais lento que o método por reprojeção.
- Em formas quase esféricas, o ICP pode "escorregar" e deslocar um pouco os detalhes do rosto.
- As emendas da textura ainda aparecem. A `main` usa uma versão mais nova, com nivelamento de emendas.

## Como usar

1. Capture no modo **TrueDepth**, girando devagar, a 30–50 cm da câmera.
2. Abra o projeto e vá até **Features em fase de teste**.
3. Escolha reconstruir só a cabeça ou o objeto inteiro e inicie.
4. Ao final, o relatório mostra o tempo de cada etapa.

## Onde está o código

```
Shared/Reconstruction/ScannerPipeline/
  ScannerPipeline.swift       Orquestra as 6 etapas e gera o relatório
  CaptureFrameIO.swift        Lê HEIC, profundidade, calibração e gravidade
  DepthFrame.swift            Recorte do objeto e nuvem de pontos
  ORBFeatures.swift           Detector, descritor e casamento ORB
  RigidAlignment.swift        Ajuste rígido de Horn e RANSAC 3D
  PointToPlaneICP.swift       ICP ponto-a-plano
  PoseGraph.swift             Otimização global das poses
  DepthFusionPipeline.swift   Ajustes da fusão e versão anterior, só com ICP
  TSDFVolume.swift            Fusão e extração da malha
  PhotoTexturer.swift         Textura
```

## Como compilar e testar

Requisitos: Xcode 26+ e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
open Easy3DScanner.xcodeproj
```

Defina o seu *Team* em Signing & Capabilities. A captura exige um iPhone ou iPad com câmera TrueDepth.
Todas as branches usam o mesmo identificador de app: instalar uma substitui a outra no aparelho.

```bash
xcodebuild test -project Easy3DScanner.xcodeproj -scheme Easy3DScannerMac -destination 'platform=macOS'
```

## As branches do projeto

| Branch | Conteúdo |
|---|---|
| [`main`](https://github.com/lforte/easy-3d-scanner) | App completo, com os métodos escolhidos |
| [`teste/filtro-profundidade`](https://github.com/lforte/easy-3d-scanner/tree/teste/filtro-profundidade) | Fotogrametria da Apple com máscara de profundidade |
| [`teste/prototipo-hibrido`](https://github.com/lforte/easy-3d-scanner/tree/teste/prototipo-hibrido) | COLMAP ou ORB + reprojeção, TSDF na GPU e textura no estilo MVS |
| [`teste/pipeline-3d-scanner`](https://github.com/lforte/easy-3d-scanner/tree/teste/pipeline-3d-scanner) | ORB + ICP + grafo de poses + TSDF |

## Licença

MIT. Veja [LICENSE](LICENSE).
