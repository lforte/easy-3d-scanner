# Easy 3D Scanner: pipeline COLMAP/ORB + TSDF + textura MVS

Branch de teste: `teste/prototipo-hibrido`

Esta branch reconstrói cabeças e objetos a partir de **fotos TrueDepth** sem depender da fotogrametria da
Apple, que no iPhone só funciona com LiDAR. Ela separa o problema em duas partes, e usa em cada uma a
informação mais precisa:

- **onde estava a câmera** em cada foto: calculado pela **imagem** (pontos de interesse);
- **qual é a forma** do objeto: medida pela **profundidade** do sensor infravermelho.

A versão em Swift foi escolhida para a `main`, onde aparece como **ORB + RANSAC + TSDF**. O resto do app é
descrito no [README da main](https://github.com/lforte/easy-3d-scanner).

## Visão geral

```mermaid
flowchart TD
    A[Fotos HEIC + profundidade TrueDepth + gravidade] --> B[1. Leitura e recorte do objeto]
    B --> C{2. Posição das câmeras}
    C -->|iPhone e Mac| D[Swift: ORB + RANSAC 3D + ajuste por reprojeção]
    C -->|só no Mac| E[COLMAP: SIFT + SfM incremental + escala pela profundidade]
    D --> F[3. Fusão TSDF na GPU]
    E --> F
    F --> G[4. Malha: Surface Nets]
    G --> H[5. Textura: melhor foto + emendas niveladas]
    H --> I[OBJ ou USDZ em metros, em pé]
```

## Como funciona, etapa por etapa

### 1. Leitura e recorte (`CaptureFrameIO`, `DepthFrame`)

Cada HEIC traz um mapa de profundidade 640×480 em metros e a calibração da câmera. O código:

- corrige a distorção da lente na imagem e na profundidade;
- mantém só a faixa de 25 cm a partir do ponto mais próximo, o que elimina o fundo;
- com **"Só a cabeça"** ligado, mantém 28 cm a partir do ponto mais alto. O tronco sai porque se mexe em
  relação à cabeça entre as fotos, e isso duplicaria o rosto.

### 2a. Poses em Swift (`DepthPoseSolver`), no iPhone e no Mac

1. **ORB** em cada foto, só onde há profundidade: cantos FAST, orientação e descritor BRIEF girado de 256 bits.
   São até 3.000 pontos, distribuídos numa grade.
2. **Casamento de todos os pares** de fotos por distância de Hamming, com teste de razão e verificação mútua.
   Acima de 160 fotos, só são testados pares a até 60 fotos de distância na sequência.
3. **RANSAC 3D–3D**: cada ponto casado tem profundidade, então 3 pares bastam para estimar o movimento. Isso
   descarta casamentos errados.
4. **Árvore das ligações mais fortes** para as poses iniciais. Comparar todos os pares acha sozinho os
   momentos em que a pessoa volta à mesma posição.
5. **Ajuste global por reprojeção** (`ReprojectionAdjustment`): todas as poses são corrigidas juntas, com perda
   robusta de Huber e limites de 24, 8 e 4 pixels.

Por que reprojeção e não só ICP? Uma cabeça é quase uma esfera: ao girá-la em torno do centro, a distância
entre as nuvens quase não muda e o ICP "escorrega". Na imagem não há essa ambiguidade, e 1 pixel a 40 cm
corresponde a cerca de 1 mm.

As poses já saem em metros, porque a escala vem do sensor.

### 2b. Poses pelo COLMAP (`ColmapPoseSolver`), só no Mac

Alternativa com fotogrametria clássica: extração SIFT nas fotos em 1920×1440 com máscara do objeto, casamento de
todos os pares (`SiftMatcher`), verificação geométrica e reconstrução incremental com os parâmetros da câmera
fixos. Como o COLMAP não conhece a escala real, `SfMScale` a calcula comparando os pontos com a profundidade.

O COLMAP é um programa externo (licença BSD) e **não roda no iPhone**. No Mac, instale com:

```bash
brew install colmap
```

Se ele não estiver instalado ou falhar, o Mac usa as poses da fotogrametria da Apple (`ApplePoseSolver`).

> O Mac desta branch tem permissões extras para executar o COLMAP do Homebrew. A App Store não aceita isso, e
> por esse motivo o COLMAP ficou fora da `main`.

### 3. Fusão TSDF na GPU (`MetalTSDF`)

O espaço em volta do objeto vira uma grade de até 4 milhões de voxels, com no mínimo 1 mm cada. Cada foto
atualiza, num *compute shader* Metal, a distância de cada voxel até a superfície. A média de dezenas de medidas
reduz o ruído do sensor. O `TSDFVolume` faz a mesma conta na CPU e serve de referência nos testes.

### 4. Malha (`TSDFVolume.extractMesh`)

**Surface Nets**, uma variante dual do *marching cubes*, extrai a superfície. Pedaços soltos são removidos.

### 5. Textura (`PhotoTexturer`)

Segue as ideias do [mvs-texturing](https://github.com/nmoehrle/mvs-texturing) (Waechter et al., 2014), reescritas
em Swift:

1. cada triângulo recebe uma nota em cada foto que o vê, por tamanho e ângulo;
2. escolhe-se uma foto por triângulo, preferindo a mesma dos vizinhos;
3. os recortes das fotos em resolução cheia são montados num atlas;
4. o brilho é igualado entre as fotos e as emendas são niveladas.

## Resultados medidos

Mac mini M4 (16 GB) e iPhone 17. As duas capturas são da mesma pessoa, em dias diferentes.

| | 96 fotos | 186 fotos |
|---|---|---|
| iPhone 17, poses em Swift | **14,2 s** | **25,9 s** |
| Mac M4, poses em Swift | 14,1 s | 27,1 s |
| Mac M4, poses pelo COLMAP | 57,5 s | 166,4 s |
| Fotogrametria da Apple no Mac (referência) | 153,7 s | 190,9 s |
| Fotos aproveitadas em Swift (Mac) | 76 | 167 |

### Pontos fortes

- É o método mais rápido, e o iPhone leva o mesmo tempo que o Mac.
- Funciona em qualquer iPhone com TrueDepth, sem internet.
- O modelo já sai no tamanho real.

### Limitações

- Áreas com poucos detalhes, como a nuca e cabelo curto, geram poucos pontos de interesse. As fotos que não se
  ligam às outras ficam de fora, e pode sobrar um buraco nessa região.
- A malha tem menos detalhe fino que a da fotogrametria, por causa da resolução do sensor (640×480).
- Movimentos rápidos e mudança de expressão atrapalham o alinhamento.

## Como usar

1. Capture no modo **TrueDepth**, girando devagar, a 30–50 cm da câmera.
2. Abra o projeto e vá até **Features em fase de teste**.
3. Escolha **Protótipo híbrido neste aparelho** ou **Protótipo híbrido (Mac)**. No Mac, dá para escolher a
   origem das poses.
4. Ao final, o relatório mostra o tempo de cada etapa.

## Onde está o código

```
Shared/Reconstruction/Hybrid/
  HybridReconstruction.swift     Orquestra as etapas e gera o relatório
  CaptureFrameIO.swift           Lê HEIC, profundidade, calibração e gravidade
  DepthFrame.swift               Recorte do objeto e nuvem de pontos
  ORBFeatures.swift              Detector, descritor e casamento ORB
  RigidAlignment.swift           Ajuste rígido de Horn e RANSAC 3D
  DepthPoseSolver.swift          Poses em Swift
  ReprojectionAdjustment.swift   Ajuste global por reprojeção
  ColmapPoseSolver.swift         Poses pelo COLMAP (Mac)
  SiftMatcher.swift              Casamento SIFT com Accelerate (Mac)
  ApplePoseSolver.swift          Poses pela fotogrametria da Apple (alternativa)
  SfMPoses.swift                 Leitura do modelo COLMAP e cálculo da escala
  MetalTSDF.swift                Fusão na GPU
  TSDFVolume.swift               Fusão na CPU e extração da malha
  PhotoTexturer.swift            Textura
  HybridStudioEngine.swift       Execução no Mac a pedido do iPhone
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
