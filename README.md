# Easy 3D Scanner

<table>
  <tr>
    <td align="center"><img src="docs/icones/iphone.png" width="128" alt="Ícone do app de iPhone e iPad: patinho metade nuvem de pontos, metade pronto, sobre o tapete"><br><b>iPhone e iPad</b></td>
    <td align="center"><img src="docs/icones/mac.png" width="128" alt="Ícone do app de Mac: patinho metade malha vazada, metade malha com textura, sobre o tapete"><br><b>Mac (Studio)</b></td>
  </tr>
</table>

Escaneamento 3D gratuito e de código aberto para iPhone e iPad, com um app companheiro para Mac
(**Easy 3D Scanner Studio**) que faz a reconstrução em qualidade máxima.

Meta: ser tão fácil de usar e tão preciso quanto os melhores scanners da App Store, e 100% gratuito.

## Modos de escaneamento

| Modo | Sensor | Como funciona | Melhor para |
|---|---|---|---|
| **Fotogrametria** | Câmera traseira | Em aparelhos com LiDAR usa a captura guiada do **Object Capture** da Apple (caixa delimitadora, disparo automático, aviso de volta completa). Sem LiDAR, captura por intervalo. Com o **Tapete Easy3D**, qualquer iPhone ganha cobertura guiada, disparo automático e escala real. | Objetos com textura, peças, calçados, estátuas |
| **TrueDepth** | Câmera frontal + infravermelho | *Rosto instantâneo*: malha facial do ARKit colorida. *Cabeça/objeto*: fotos HEIC com **mapa de profundidade TrueDepth embutido**, reconstruídas no próprio iPhone (14–40 s) ou no Mac em qualidade máxima. | Rostos, bustos |
| **LiDAR** | Sensor LiDAR (modelos Pro) | Reconstrução de cena do ARKit em tempo real, colorida com as imagens da câmera; remove piso/paredes pela classificação semântica do ARKit. | Carros, móveis, pessoas, ambientes |
| **Turntable** | Câmera traseira, iPhone parado | Disparo automático enquanto o objeto gira. A IA do Vision **recorta o objeto do fundo** em cada foto (o fundo parado confundiria a fotogrametria). Com o **Tapete Easy3D**, detecta a volta completa sozinho. | Peças pequenas, miniaturas |

### Tapete Easy3D (marcador impresso)

Nos modos **Fotogrametria** e **Turntable** você pode colocar o objeto sobre o **Tapete Easy3D**, que o
próprio app gera em PDF (A4/Carta ou A3). Há dois desenhos:

- **Xadrez** (padrão): 5 × 7 casas de 36 mm (A4) ou 54 mm (A3). Cada casa branca tem um código próprio, e as pretas
  têm formas coloridas, inclusive no centro. Como o app identifica cada código sozinho, basta ver um pedaço do tapete:
  um objeto alto pode esconder o resto. As casas de tamanho conhecido dão a escala do modelo.
- **Anel** (o antigo): continua aceito, para quem já imprimiu.

- **Durante a captura**: o app calcula a posição da câmera em relação ao tapete, mostra um radar com 4 alturas
  (rente, baixa, média e alta) × 24 ângulos, fotografa sozinho cada ângulo novo e avisa quando uma volta termina.
- **Quando o objeto esconde o tapete**: a posição é mantida por até 25 s pelo rastreamento do ARKit, e o disparo
  automático continua.
- **Máscara de cada foto**: tudo fora do tapete e do volume acima dele é ignorado (combinado com o
  recorte do Vision). O tapete entra na máscara de propósito, porque a textura dele ajuda a alinhar as fotos.
- **Depois da reconstrução**: as posições de câmera calculadas pela fotogrametria (`.poses`) são
  comparadas com as medidas pelo tapete. Isso dá **escala real em metros**, deixa o modelo em pé
  (piso = tapete) e **remove o tapete/piso** automaticamente. Se o erro do ajuste for alto, o alinhamento
  é descartado e o modelo fica como antes.

Cada foto ganha um arquivo `IMG_0001.mat.json` com a pose da câmera e os intrínsecos. Esses arquivos
também vão para o Mac quando o processamento é remoto.

### Câmera, nitidez e foco

- **Câmera fixa**: o app não troca de lente (nem para a macro) no meio da captura. Você escolhe a câmera.
- **Controles manuais**: foco, ISO, tempo de exposição, balanço de branco e, nos aparelhos com abertura variável
  (iOS 27), a abertura. Cada um pode ficar automático ou travado.
- **Fotos borradas são refeitas**: a nitidez de cada foto é medida na hora.
- **Empilhamento de foco**: várias fotos com focos diferentes são alinhadas e combinadas numa só, na GPU. Precisa de
  mão firme ou tripé; se as fotos não combinarem, o app fica com a mais nítida.

### Editor: escala e impressão 3D

- **Definir escala**: toque em dois pontos de distância conhecida (ou deixe o app marcar a altura, a largura, a
  profundidade ou a maior medida) e digite o valor real. O editor diz se o tamanho atual foi medido ou é só estimado.
- **Fechar para impressão 3D**: tapa a base e os buracos mantendo a textura e confere se a malha ficou fechada
  (*watertight*). Nuvens de pontos e malhas defeituosas têm a superfície refeita. É um método geométrico: ele não
  inventa detalhes do que a câmera não viu, como fazem os serviços de IA generativa.

### TrueDepth: três formas de processar

As mesmas fotos podem ser processadas de três jeitos. Você captura uma vez e pode comparar os resultados:

| Onde | Método | Como alinha as fotos | Tempo com 96 fotos |
|---|---|---|---|
| iPhone | **ORB + RANSAC + TSDF** | Compara todas as fotos entre si pelos detalhes da imagem e ajusta tudo pela reprojeção | 14 s |
| iPhone | **ORB + ICP + Grafo de poses + TSDF** | Alinha as fotos vizinhas também pela forma, fecha a volta e otimiza o conjunto | 41 s |
| Mac | **Fotogrametria + profundidade** | Object Capture da Apple, com a profundidade TrueDepth e uma máscara que isola a cabeça em cada foto | 158 s |

*Medido num iPhone 17 e num Mac mini M4.*

- Os dois métodos do iPhone funcionam **sem LiDAR, sem Mac e sem internet**. A fotogrametria da Apple no iPhone
  exige LiDAR, por isso eles foram escritos do zero em Swift e Metal.
- O primeiro é mais rápido. O segundo aproveita mais fotos em áreas com poucos detalhes, como a nuca.
- Nos dois, a profundidade é fundida num volume **TSDF**, a malha sai por *Surface Nets* e cada parte recebe a
  textura da melhor foto, com emendas niveladas. O modelo sai no tamanho real.
- O Mac continua sendo a referência de qualidade, com mais detalhes finos e a malha mais fechada.
- A opção **Só a cabeça** vale para o iPhone e para o Mac. O tronco se mexe em relação à cabeça entre as fotos, e
  os dois juntos podem deformar o nariz e a nuca. Desligue para escanear um objeto ou o busto inteiro.
- No Mac, a máscara sai da profundidade de cada foto (`HeadMask`): os 26 cm de cima da pessoa. Se menos de 90% das
  fotos se alinharem (nas de costas só aparece cabelo), ele tenta de novo com 40 cm, até os ombros, e fica com o
  recorte que alinhar mais fotos. Essa segunda tentativa custa cerca de 35 s.
- Ao terminar, o iPhone mostra um relatório com o tempo de cada etapa.

A malha do ARKit (*Rosto instantâneo*) tem só cerca de 1.220 vértices e cobre apenas o rosto, mas fica pronta na hora.

### Branches de estudo

Os métodos foram desenvolvidos e comparados em branches separadas, cada uma com um README que explica o pipeline:

| Branch | Pipeline |
|---|---|
| [`teste/prototipo-hibrido`](https://github.com/lforte/easy-3d-scanner/tree/teste/prototipo-hibrido) | COLMAP (Mac) ou ORB + reprojeção, com TSDF na GPU |
| [`teste/pipeline-3d-scanner`](https://github.com/lforte/easy-3d-scanner/tree/teste/pipeline-3d-scanner) | ORB + ICP + grafo de poses + TSDF |
| [`teste/filtro-profundidade`](https://github.com/lforte/easy-3d-scanner/tree/teste/filtro-profundidade) | Fotogrametria da Apple com máscara de profundidade em cada foto |

## Inteligência artificial embarcada

- **Object Capture / PhotogrammetrySession** (RealityKit): alinhamento de fotos, nuvem de pontos,
  malha, textura e separação automática do objeto (`isObjectMaskingEnabled`), tudo com ML on-device.
- **Vision – `VNGenerateForegroundInstanceMaskRequest`**: segmentação de primeiro plano no Neural Engine (turntable e tapete).
  Toque no objeto na tela para escolher qual deles escanear; no LiDAR, o toque escolhe a parte da malha.
- **ARKit – rastreamento de imagem**: reconhece o tapete de anel. O xadrez usa um detector próprio, em Swift.
- **ARKit – classificação de malha**: identifica piso, parede e teto para isolar o objeto no LiDAR.
- **Apple Intelligence (Foundation Models)** é um modelo de *linguagem*; ele não gera nuvens de pontos.
  O papel dele no futuro pode ser nomear/descrever modelos automaticamente.

## Processamento no Mac (no lugar de AirPlay/AirDrop)

O AirPlay só transmite áudio/vídeo. O AirDrop não tem API para apps: só funciona pela folha de
compartilhamento, com toques do usuário a cada envio, e não permite acompanhar o progresso nem
devolver o modelo pronto. O Easy 3D Scanner usa **Bonjour + TCP (Network.framework)**, com Wi‑Fi
ponto a ponto habilitado (a mesma tecnologia de rádio do AirDrop):

1. Abra o **Easy 3D Scanner Studio** no Mac (mesma rede Wi‑Fi).
2. No iPhone, toque em **Mac** e escolha o computador.
   O app mostra a rede dos dois lados e avisa se ela for de 2,4 GHz. O iOS não deixa um app escolher a banda: para
   mais velocidade, conecte os dois aparelhos na rede de 5 GHz.
3. Ao processar um projeto, escolha **Processar no Mac**: as fotos são enviadas, o Mac reconstrói em
   qualidade *completa* (indisponível no iPhone) e devolve o USDZ pronto.

O Studio também processa pastas de fotos locais e exporta em todos os formatos.

## Formatos de exportação

`OBJ` (+MTL+textura) · `FBX` binário 7.4 · `3DS` · `STL` binário (mm) · `3MF` (mm, cores por vértice) · `PLY` binário (malha ou nuvem de pontos)

OBJ e PLY não guardam a unidade no arquivo, então o app deixa escolher: **metros** (Blender, Unity, AR)
ou **milímetros** (fatiadores como Bambu Studio, PrusaSlicer e Cura).

Todos os exportadores são escritos em Swift puro, sem SDKs de terceiros. Exportações com vários
arquivos (OBJ, FBX/3DS com textura) são entregues também em `.zip`.

## Estrutura do código

```
Shared/            Código comum ao iOS e macOS
  Model/           ScanMesh (malha neutra), MeshSolidifier (fecha o modelo), ScanMode, MeshLoader (ModelIO), PLYReader
  Export/          OBJ, FBX, 3DS, STL, 3MF, PLY
  Reconstruction/  PhotogrammetryEngine, ObjectMasker (IA de recorte), HeadMask (só a cabeça)
    DepthFusion/   Reconstrução TrueDepth no iPhone: ORB, RANSAC, ICP, grafo de poses, TSDF (Metal), textura
  Marker/          Tapete Easy3D: desenho/PDF, pose por foto, máscara, cobertura, alinhamento
  Network/         ScanLink: protocolo iPhone ⇄ Mac
  Viewer/          Cena SceneKit (cores por vértice, textura, nuvem de pontos)
  Util/            BinaryWriter, ZipWriter (DEFLATE + CRC32)
iOS/               App do iPhone/iPad (captura, biblioteca, visualizador, exportação)
  AppIcon.icon     Ícone em camadas (Icon Composer)
macOS/             Easy 3D Scanner Studio (servidor e processamento)
  AppIcon.icon     Ícone em camadas (Icon Composer)
Tests/             Testes dos exportadores, do tapete e da reconstrução (rodam no Mac)
```

## Como compilar

Requisitos: Xcode 26+ e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
open Easy3DScanner.xcodeproj
```

- Defina seu *Team* em Signing & Capabilities e, se quiser, troque os bundle IDs em `project.yml`.
- A captura exige um **aparelho físico** (o simulador não tem câmera, LiDAR nem TrueDepth).
- O app do Mac é só para **Apple Silicon**: a leitura de malhas usa `Float16`, que não existe no macOS para Intel.
- Os ícones são arquivos `AppIcon.icon`, que abrem no **Icon Composer** (vem com o Xcode). O sistema gera deles as
  aparências clara, escura, tingida e transparente. Se o ícone não aparecer no app, atualize o XcodeGen (testado com o 2.46).
- iOS 18+ / macOS 15+. A reconstrução no iPhone só fica disponível quando `PhotogrammetrySession.isSupported`
  é verdadeiro (pela documentação da Apple, aparelhos com LiDAR e chip A14 ou mais novo). Nos demais, o
  app oferece o processamento no Mac (Apple Silicon). As fotos TrueDepth são processadas em qualquer aparelho
  com Face ID.

Testes:

```bash
xcodebuild test -project Easy3DScanner.xcodeproj -scheme Easy3DScannerMac -destination 'platform=macOS'
```

## Próximos passos

- Onboarding com animações e capturas de tela para a App Store
- Validar o Tapete Easy3D em aparelhos reais (detecção, máscara, escala) e ajustar os limites
- Gravidade em cada foto (`PhotogrammetrySample.gravity`) também nas capturas sem tapete
- Gravação contínua de profundidade TrueDepth (vídeo), para ter mais quadros e alinhamento mais estável
- Teste de oclusão na colorização do LiDAR
- Edição de malha: recorte por caixa, preenchimento de buracos, decimação
- Fila de vários trabalhos e retomada de conexão no Studio

## Referências

- [StandardCyborgCocoa](https://github.com/StandardCyborg/StandardCyborgCocoa) – fusão TrueDepth
- [mvs-texturing](https://github.com/nmoehrle/mvs-texturing) – escolha de fotos e nivelamento de emendas da textura
- [Open3D_TrueDepth_registration](https://github.com/nghiaho12/Open3D_TrueDepth_registration) – registro ICP
- [ObjectScanner](https://github.com/burakSahinkaya/ObjectScanner) e [SwiftUI-LiDAR](https://github.com/cedanmisquith/SwiftUI-LiDAR) – exemplos de LiDAR
- Apple: *Object Capture*, *ARKit Scene Reconstruction*, *Vision*

## Licença

MIT — veja [LICENSE](LICENSE).
