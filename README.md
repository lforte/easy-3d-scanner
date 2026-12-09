# Easy 3D Scanner

Escaneamento 3D gratuito e de código aberto para iPhone e iPad, com um app companheiro para Mac
(**Easy 3D Scanner Studio**) que faz a reconstrução em qualidade máxima.

Meta: ser tão fácil de usar e tão preciso quanto os melhores scanners da App Store, e 100% gratuito.

## Modos de escaneamento

| Modo | Sensor | Como funciona | Melhor para |
|---|---|---|---|
| **Fotogrametria** | Câmera traseira | Em aparelhos com LiDAR usa a captura guiada do **Object Capture** da Apple (caixa delimitadora, disparo automático, aviso de volta completa). Sem LiDAR, captura por intervalo e reconstrói no Mac. | Objetos com textura, peças, calçados, estátuas |
| **TrueDepth** | Câmera frontal + infravermelho | *Rosto instantâneo*: malha facial do ARKit colorida. *Cabeça/objeto*: fotos HEIC com **mapa de profundidade TrueDepth embutido** + fotogrametria. | Rostos, bustos |
| **LiDAR** | Sensor LiDAR (modelos Pro) | Reconstrução de cena do ARKit em tempo real, colorida com as imagens da câmera; remove piso/paredes pela classificação semântica do ARKit. | Carros, móveis, pessoas, ambientes |
| **Turntable** | Câmera traseira, iPhone parado | Disparo automático enquanto o objeto gira. A IA do Vision **recorta o objeto do fundo** em cada foto (o fundo parado confundiria a fotogrametria). | Peças pequenas, miniaturas |

### O TrueDepth sozinho basta para objetos?

Não para alta precisão. A malha do ARKit Face Tracking tem só ~1.220 vértices e cobre apenas o rosto.
Para cabeças completas e objetos, o app combina **fotos da câmera frontal + profundidade TrueDepth**
(alcance útil de ~20–60 cm) na fotogrametria: a profundidade melhora o alinhamento e dá escala real.

## Inteligência artificial embarcada

- **Object Capture / PhotogrammetrySession** (RealityKit): alinhamento de fotos, nuvem de pontos,
  malha, textura e separação automática do objeto (`isObjectMaskingEnabled`), tudo com ML on-device.
- **Vision – `VNGenerateForegroundInstanceMaskRequest`**: segmentação de primeiro plano no Neural Engine (turntable).
- **ARKit – classificação de malha**: identifica piso, parede e teto para isolar o objeto no LiDAR.
- **Apple Intelligence (Foundation Models)** é um modelo de *linguagem*; ele não gera nuvens de pontos.
  O papel dele no futuro pode ser nomear/descrever modelos automaticamente.

## Processamento no Mac (no lugar de "AirPlay")

O AirPlay só transmite áudio/vídeo e não tem API para troca de arquivos entre apps. O Easy 3D Scanner
usa **Bonjour + TCP (Network.framework)** — a mesma descoberta automática que o AirPlay usa por baixo:

1. Abra o **Easy 3D Scanner Studio** no Mac (mesma rede Wi‑Fi).
2. No iPhone, toque em **Mac** e escolha o computador.
3. Ao processar um projeto, escolha **Processar no Mac**: as fotos são enviadas, o Mac reconstrói em
   qualidade *completa* (indisponível no iPhone) e devolve o USDZ pronto.

O Studio também processa pastas de fotos locais e exporta em todos os formatos.

## Formatos de exportação

`OBJ` (+MTL+textura) · `FBX` binário 7.4 · `3DS` · `STL` binário (mm) · `3MF` (mm, cores por vértice) · `PLY` binário (malha ou nuvem de pontos)

Todos os exportadores são escritos em Swift puro, sem SDKs de terceiros. Exportações com vários
arquivos (OBJ, FBX/3DS com textura) são entregues também em `.zip`.

## Estrutura do código

```
Shared/            Código comum ao iOS e macOS
  Model/           ScanMesh (malha neutra), ScanMode, MeshLoader (ModelIO), PLYReader
  Export/          OBJ, FBX, 3DS, STL, 3MF, PLY
  Reconstruction/  PhotogrammetryEngine, ObjectMasker (IA de recorte)
  Network/         ScanLink: protocolo iPhone ⇄ Mac
  Viewer/          Cena SceneKit (cores por vértice, textura, nuvem de pontos)
  Util/            BinaryWriter, ZipWriter (DEFLATE + CRC32)
iOS/               App do iPhone/iPad (captura, biblioteca, visualizador, exportação)
macOS/             Easy 3D Scanner Studio (servidor e processamento)
Tests/             Testes dos exportadores (rodam no Mac)
```

## Como compilar

Requisitos: Xcode 26+ e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
xcodegen generate
open Easy3DScanner.xcodeproj
```

- Defina seu *Team* em Signing & Capabilities e, se quiser, troque os bundle IDs em `project.yml`.
- A captura exige um **aparelho físico** (o simulador não tem câmera, LiDAR nem TrueDepth).
- iOS 18+ / macOS 15+. Reconstrução no iPhone exige aparelho com LiDAR; no Mac, Apple Silicon.

Testes:

```bash
xcodebuild test -project Easy3DScanner.xcodeproj -scheme Easy3DScannerMac -destination 'platform=macOS'
```

## Próximos passos

- Ícone do app, onboarding com animações e capturas de tela para a App Store
- Turntable com detecção automática de volta completa (pelo ângulo estimado)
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
