# Easy 3D Scanner: fotogrametria com filtro de profundidade

Branch de teste: `teste/filtro-profundidade`

Esta branch usa o **mesmo motor do app original**, o `PhotogrammetrySession` da Apple rodando no Mac. A
diferença é uma só: cada foto vai acompanhada de uma **máscara** que diz o que é objeto e o que é fundo, feita a
partir da distância medida pela câmera TrueDepth.

O filtro não altera a malha. Ele muda **quais pixels o Mac pode usar** para alinhar as fotos e criar a forma, e
por isso o resultado pode sair diferente do original. O resto do app é descrito no
[README da main](https://github.com/lforte/easy-3d-scanner).

## Visão geral

```mermaid
flowchart TD
    A[Câmera TrueDepth: foto + profundidade] --> B[1. Faixa de distância do objeto]
    B --> C[2. Limpeza da máscara]
    C --> D{Só cabeça?}
    D -->|sim| E[3. Corte de 26 cm a partir do topo]
    D -->|não| F[4. Grava IMG_xxxx.depthmask]
    E --> F
    F -->|Wi-Fi| G[5. Mac: objectMask + profundidade em cada foto]
    G --> H[6. PhotogrammetrySession]
    H --> I[USDZ com textura]
```

## Como funciona, etapa por etapa

### 1. Faixa de distância (`DepthMask.autoRange`)

No automático, o app procura a superfície mais próxima na região central e mantém só o que está até uma certa
distância atrás dela. Também dá para definir a distância máxima à mão. Na tela, o fundo que será removido aparece
em vermelho antes mesmo de a foto ser tirada.

### 2. Limpeza da máscara

O mapa de profundidade tem ruído e falhas, então a máscara passa por quatro ajustes:

- ficam só as partes ligadas ao centro da imagem;
- buracos internos são preenchidos (o infravermelho falha em cabelo escuro e em brilho);
- a borda cresce 1 pixel, para não cortar o contorno;
- máscaras quase vazias são descartadas, e a foto segue inteira.

### 3. Só cabeça (`HeadCrop`)

Mantém **26 cm a partir do ponto mais alto**: a cabeça e o começo do pescoço. A conta é feita em metros, usando a
distância focal da câmera, e vale para qualquer vista: frente, perfil ou costas.

O tronco sai porque a cabeça se move em relação a ele entre as fotos. A fotogrametria supõe um objeto rígido, e
duas partes que se mexem de forma diferente deformam o resultado.

### 4. Gravação e envio

A máscara é gravada ao lado da foto como `IMG_xxxx.depthmask`, na mesma orientação do mapa de profundidade, e vai
para o Mac junto com as fotos.

### 5 e 6. Reconstrução no Mac (`PhotogrammetryEngine`)

Cada foto vira um `PhotogrammetrySample` com imagem, profundidade, gravidade e `objectMask`. Fotos sem máscara
usam o recorte por IA do Vision. Daí em diante, tudo é feito pela Apple: alinhamento, nuvem de pontos, malha e
textura.

## Nariz e nuca deformados: o que era

Os primeiros testes saíram com o nariz esticado e a nuca deformada. Havia duas causas.

**1. O tronco na máscara.** Com a cabeça e o tronco juntos, a captura de 186 fotos continua deformada mesmo com a
máscara certa. Só com a cabeça, as mesmas fotos dão um resultado correto. A explicação mais provável é o movimento
da cabeça em relação ao tronco durante a captura.

**2. Três erros no "Só cabeça" antigo**, já corrigidos:

| Erro | Efeito |
|---|---|
| A largura era limitada pelo retângulo do rosto | De perfil, a nuca ficava fora da máscara |
| Tudo o que estivesse 4 cm à frente do rosto era descartado | Buracos no ombro |
| Uma elipse completava o cabelo | Pedaços da parede entravam e manchavam a testa |

## Resultados medidos

Mac mini M4 (16 GB), qualidade máxima. As duas capturas são da mesma pessoa, no mesmo dia.

| | 96 fotos | 186 fotos |
|---|---|---|
| Original, sem filtro | 153,7 s, correto | 190,9 s, **5 pedaços soltos** |
| Filtro, corpo inteiro | 124,8 s, correto | 285,9 s, nariz e nuca deformados |
| Filtro, só cabeça (atual) | **104,3 s**, forma correta, manchas na nuca | **239,2 s, correto** |

*Os tempos de 186 fotos com filtro foram medidos com duas reconstruções em paralelo. Sozinhas, devem ser menores.*

### Pontos fortes

- Recuperou uma captura que o método original não conseguiu reconstruir.
- O usuário vê na hora o que será removido.
- Processar só a cabeça é mais rápido.

### Limitações

- Precisa do Mac.
- O fundo ainda pode manchar a textura: com 96 fotos, a nuca ficou com manchas coloridas.
- Funciona melhor com a pessoa parada e sem mudar a expressão.
- O TrueDepth mede bem só de perto, então o objeto precisa ficar próximo da câmera.

## Como usar

1. Escolha o modo **TrueDepth** e ligue o **Filtro de Profundidade**.
2. Confira se o fundo está vermelho e o objeto, limpo.
3. Para rostos e cabeças, deixe **Só cabeça** ligado. Para objetos, desligue.
4. Capture girando devagar e envie ao Mac.

## Onde está o código

```
Shared/Reconstruction/DepthMask.swift             Faixa, limpeza, corte da cabeça e gravação da máscara
Shared/Reconstruction/PhotogrammetryEngine.swift  Entrega as máscaras à fotogrametria
iOS/Capture/DepthFilterProcessor.swift            Máscara e sobreposição ao vivo
iOS/Capture/PhotoCaptureView.swift                Controles na tela de captura
Tests/DepthMaskTests.swift                        Testes da máscara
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
