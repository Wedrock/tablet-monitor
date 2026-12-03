# Tablet Monitor

Transforma um Galaxy Tab S8 num monitor de verdade do Mac pelo cabo USB (adb). Os toques no tablet viram mouse no Mac.

## Monitor nativo
Quando o tablet conecta, o app cria um **monitor virtual do macOS** (`CGVirtualDisplay`,
API privada do CoreGraphics, a mesma base do Sidecar) e transmite a imagem dele. Para o
macOS é um monitor como outro qualquer: aparece em Ajustes → Monitores, tem resolução
Retina própria (padrão 1280×800 pontos = 2560×1600 px, 1:1 com o tablet), recebe janelas
e pode ser o principal, com barra de menus e Dock. A resolução escolhida em Ajustes fica
salva para as próximas conexões.

No menu do app, "Usar o tablet como":
- **Monitor principal** (padrão): barra de menus e Dock no tablet; o monitor do Mac fica à esquerda.
- **Monitor estendido**: o Mac continua principal; o tablet é uma tela extra.
- **Espelhar a tela do Mac**: comportamento antigo, sem monitor virtual.

Se o cabo sair, o monitor some depois de 5 s e as janelas voltam para o Mac. Se o app
fechar ou travar, o macOS remove o monitor na hora. Logo após conectar, o macOS às vezes
reaplica um arranjo antigo (até espelhado); nos primeiros 8 s o app confere e corrige isso.

```
Mac (Swift)                                     Tablet (Kotlin)
ScreenCaptureKit -> H.264 (VideoToolbox)        MediaCodec -> SurfaceView
TCP 127.0.0.1:7070  <== adb reverse (USB) ==>   socket 127.0.0.1:7070
CGEvent (mouse)     <-- toques ---------------  TouchTranslator
```

## Como funciona
- **Mac:** o app fica na barra de menus e é iniciado no login por um LaunchAgent
  (`~/Library/LaunchAgents/dev.tabletmonitor.mac.plist`). A cada 2 s ele consulta
  o `adb devices`. Quando um tablet aparece, ele instala o APK (se ainda não estiver
  instalado), cria o túnel `adb reverse tcp:7070 tcp:7070`, acorda a tela do tablet
  e abre o app.
- **Tablet:** o app fica em tela cheia e na horizontal, mantém a tela ligada e aparece
  por cima da tela de bloqueio. Se perder a conexão, tenta reconectar sozinho.

## Gestos
| Tablet | Mac |
|---|---|
| Toque | Clique (dois toques = duplo clique) |
| Tocar e arrastar | Arrastar |
| Segurar parado | Clique direito |
| Dois dedos | Rolagem |

## Build e instalação
```
./build.sh     # gera build/TabletMonitor.app (com o APK dentro)
./install.sh   # copia para ~/Applications, ativa o início no login e instala o APK
```
O `build.sh` usa um overlay VFS (`mac/toolchain-fix/`) para contornar um bug das
Command Line Tools 16: o módulo `SwiftBridging` está definido em dois arquivos.

## Permissões (uma vez só)
Em Ajustes do Sistema → Privacidade e Segurança, libere o **Tablet Monitor** em:
- **Gravação de Tela**: sem ela, não sai imagem.
- **Acessibilidade**: sem ela, os toques não funcionam.

O app é assinado ad-hoc, então **cada novo build exige liberar as permissões de novo**.

Log: `/tmp/tabletmonitor.log`

## Medir desempenho
`tools/measure.sh <rótulo> <idle|desktop|video> [segundos]` abre uma página de carga no
Safari (`tools/load.html`: rolagem de texto ou tela inteira animada a 60 fps) e junta as
métricas dos dois lados. Antes, ligue as métricas do Mac:
`defaults write dev.tabletmonitor.mac TMStats -bool YES`.
As do tablet vão sempre para o logcat (tag `TMStats`).

- Mac: `cap_ms` (captura → callback), `enc_ms` (codificação), `age_ms` (captura → socket), `mbps`
- Tablet: `arrive_ms` (captura → chegada), `dec_ms` (decodificação), `glass_ms` (captura → quadro
  entregue à tela), `disp_fps`. Os tempos "desde a captura" usam o relógio do Mac, sincronizado por ping.

Ajustes do encoder para testes: `TMMaxFrameDelay` (int, padrão 0) e `TMLowLatencyRC`
(bool, padrão NO: no Intel ele trava sob carga).
