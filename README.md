# Easy 3D Scanner

Escaneamento 3D gratuito e de código aberto para iPhone e iPad, com um app companheiro para Mac
(**Easy 3D Scanner Studio**) que faz a reconstrução em qualidade máxima.

Meta: ser tão fácil de usar e tão preciso quanto os melhores scanners da App Store, e 100% gratuito.

## Modos de escaneamento

| Modo | Sensor | Como funciona | Melhor para |
|---|---|---|---|
| **Fotogrametria** | Câmera traseira | Em aparelhos com LiDAR usa a captura guiada do **Object Capture** da Apple (caixa delimitadora, disparo automático, aviso de volta completa). Sem LiDAR, captura por intervalo. Com o **Tapete Easy3D**, qualquer iPhone ganha cobertura guiada, disparo automático e escala real. | Objetos com textura, peças, calçados, estátuas |
| **TrueDepth** | Câmera frontal + infravermelho | *Rosto instantâneo*: malha facial do ARKit colorida. *Cabeça/objeto*: fotos HEIC com **mapa de profundidade TrueDepth embutido** + fotogrametria. | Rostos, bustos |
| **LiDAR** | Sensor LiDAR (modelos Pro) | Reconstrução de cena do ARKit em tempo real, colorida com as imagens da câmera; remove piso/paredes pela classificação semântica do ARKit. | Carros, móveis, pessoas, ambientes |
| **Turntable** | Câmera traseira, iPhone parado | Disparo automático enquanto o objeto gira. A IA do Vision **recorta o objeto do fundo** em cada foto (o fundo parado confundiria a fotogrametria). Com o **Tapete Easy3D**, detecta a volta completa sozinho. | Peças pequenas, miniaturas |

### Tapete Easy3D (marcador impresso)

Nos modos **Fotogrametria** e **Turntable** você pode colocar o objeto sobre o **Tapete Easy3D**, um
marcador circular que o próprio app gera em PDF (A4/Carta de 18 cm ou A3 de 27 cm). O desenho é
original: um anel codificado de 48 setores, um anel de formas aleatórias e uma área central lisa.

- **Durante a captura**: o ARKit reconhece o tapete e calcula a posição da câmera em relação a ele. O
  app mostra um radar com 3 alturas × 24 ângulos, fotografa sozinho cada ângulo novo e avisa quando
  uma volta termina. No turntable o tapete gira junto com o objeto, então a volta completa é
  detectada automaticamente.
- **Máscara de cada foto**: tudo fora do tapete e do volume acima dele é ignorado (combinado com o
  recorte do Vision). O tapete entra na máscara de propósito, porque a textura dele ajuda a alinhar as fotos.
- **Depois da reconstrução**: as posições de câmera calculadas pela fotogrametria (`.poses`) são
  comparadas com as medidas pelo tapete. Isso dá **escala real em metros**, deixa o modelo em pé
  (piso = tapete) e **remove o tapete/piso** automaticamente. Se o erro do ajuste for alto, o alinhamento
  é descartado e o modelo fica como antes.

Cada foto ganha um arquivo `IMG_0001.mat.json` com a pose da câmera e os intrínsecos. Esses arquivos
também vão para o Mac quando o processamento é remoto.

### O TrueDepth sozinho basta para objetos?

Não para alta precisão. A malha do ARKit Face Tracking tem só ~1.220 vértices e cobre apenas o rosto.
Para cabeças completas e objetos, o app combina **fotos da câmera frontal + profundidade TrueDepth**
(alcance útil de ~20–60 cm) na fotogrametria: a profundidade melhora o alinhamento e dá escala real.

## Inteligência artificial embarcada

- **Object Capture / PhotogrammetrySession** (RealityKit): alinhamento de fotos, nuvem de pontos,
  malha, textura e separação automática do objeto (`isObjectMaskingEnabled`), tudo com ML on-device.
- **Vision – `VNGenerateForegroundInstanceMaskRequest`**: segmentação de primeiro plano no Neural Engine (turntable e tapete).
- **ARKit – rastreamento de imagem**: reconhece o Tapete Easy3D e mede a pose da câmera em relação a ele.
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
  Model/           ScanMesh (malha neutra), ScanMode, MeshLoader (ModelIO), PLYReader
  Export/          OBJ, FBX, 3DS, STL, 3MF, PLY
  Reconstruction/  PhotogrammetryEngine, ObjectMasker (IA de recorte)
  Marker/          Tapete Easy3D: desenho/PDF, pose por foto, máscara, cobertura, alinhamento
  Network/         ScanLink: protocolo iPhone ⇄ Mac
  Viewer/          Cena SceneKit (cores por vértice, textura, nuvem de pontos)
  Util/            BinaryWriter, ZipWriter (DEFLATE + CRC32)
iOS/               App do iPhone/iPad (captura, biblioteca, visualizador, exportação)
macOS/             Easy 3D Scanner Studio (servidor e processamento)
Tests/             Testes dos exportadores e do tapete (rodam no Mac)
```

## Como compilar

Requisitos: Xcode 26+ e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
open Easy3DScanner.xcodeproj
```

- Defina seu *Team* em Signing & Capabilities e, se quiser, troque os bundle IDs em `project.yml`.
- A captura exige um **aparelho físico** (o simulador não tem câmera, LiDAR nem TrueDepth).
- iOS 18+ / macOS 15+. A reconstrução no iPhone só fica disponível quando `PhotogrammetrySession.isSupported`
  é verdadeiro (pela documentação da Apple, aparelhos com LiDAR e chip A14 ou mais novo). Nos demais, o
  app oferece o processamento no Mac (Apple Silicon).

Testes:

```bash
xcodebuild test -project Easy3DScanner.xcodeproj -scheme Easy3DScannerMac -destination 'platform=macOS'
```

## Próximos passos

- Ícone do app, onboarding com animações e capturas de tela para a App Store
- Validar o Tapete Easy3D em aparelhos reais (detecção, máscara, escala) e ajustar os limites
- Gravidade em cada foto (`PhotogrammetrySample.gravity`) também nas capturas sem tapete
- Registro ICP de vários quadros TrueDepth (fusão de profundidade) sem depender da fotogrametria
- Teste de oclusão na colorização do LiDAR
- Edição de malha: recorte por caixa, preenchimento de buracos, decimação
- Fila de vários trabalhos e retomada de conexão no Studio

## Referências

- [StandardCyborgCocoa](https://github.com/StandardCyborg/StandardCyborgCocoa) – fusão TrueDepth
- [Open3D_TrueDepth_registration](https://github.com/nghiaho12/Open3D_TrueDepth_registration) – registro ICP
- [ObjectScanner](https://github.com/burakSahinkaya/ObjectScanner) e [SwiftUI-LiDAR](https://github.com/cedanmisquith/SwiftUI-LiDAR) – exemplos de LiDAR
- Apple: *Object Capture*, *ARKit Scene Reconstruction*, *Vision*

## Licença

MIT — veja [LICENSE](LICENSE).
