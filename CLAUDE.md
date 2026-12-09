O Easy 3D scanner é um app para iPhone e iPad, cujo objetivo é realizar escaneamento 3D de peças, objetos, carros, rostos, pessoas, animais, etc.
Para atingir esse objetivo o app poderá usar 3 formas de escaneamento 3D de acordo com a disponibilidade de recursos do iPhone:
1. Fotogrametria - Uso do recurso de fotos ou vídeos de um determinado objeto e criar o objeto através da técnica de nuvem de pontos, com inteligencia artificial embarcada.
2. TrueDepth - uso do conjunto de câmera frontal e sensores infravermelhos da Apple usado em iPhones e iPads compatíveis para capturar mapas de profundidade 3D. Bom para capturar rostos. Verificar se é possível usar o trueDepth para capturar objetos sozinho ou se há necessidade de complementar com fotogrametria da camera frontal para melhor precisão.
3. LiDar - uso do sensor de profundidade que usa pulsos de luz laser invisível para medir distâncias de até cerca de 5 metros e mapear ambientes em 3D. Ele fica no módulo da câmera traseira de modelos Pro do iPhone.
4. Se possível utilizar o recurso de inteligencia artificial da Apple Intelligence no proprio iPhone para realizar as nuvens de pontos e toda a modelagem 3D do objeto, separando-o do ambiente e do piso.
5. Caso o desempenho para criar a nuvem de ponto no iPhone seja muito demorado, seria interessante criar uma forma de comunicação (airplay) com um módulo do App para MacOS, para receber as fotos tiradas co o iPhone e enviando em tempo realpara o Mac, de forma que o App do Mac faça todo o processamenteo da nuvem de pontos e tarefas de IA e devolva o objeto 3D pronto.
6. Os formatos de arquivos de exportação dos objetos 3d são: .obj, .fbx, .3ds, .stl, .3mf, .ply
7. O App deverá ser desenvolvido prioritariamente em Swift.
8. O Claude deverá se comunicar comigo apensa em português do Brasil (pt-br) e todos os comentários de código fonte deverão ser também em pt-br.
9. O Claude poderá usar os códigos dos repositórios de referencia do GitHub abaixo ou outros que ele encontrar. Avalie os códigos fontes de terceiros e converta para Swift se não estiver nessa linguagem. 
10. O Easy 3d Scanner também deverá possui um github publico e o app deverá ser distribuido grauitamente na App Store.
11. A meta é criar um aplicativo tão fácil de usar e tão preciso quanto o Qlone e distribuir gratuitamente.

- Apps de referencia na App Store:
https://apps.apple.com/us/app/id1419913995
https://apps.apple.com/us/app/heges/id1382310112
https://apps.apple.com/app/qlone-3d-scanner/id1229460906

- Sites
https://hege.sh/
https://3dscannerapp.com/
https://www.qlone.pro/

- Repositórios de referencia no GitHub:
https://github.com/nghiaho12/Open3D_TrueDepth_registration
https://github.com/StandardCyborg/StandardCyborgCocoa
https://github.com/burakSahinkaya/ObjectScanner
https://github.com/cedanmisquith/SwiftUI-LiDAR
