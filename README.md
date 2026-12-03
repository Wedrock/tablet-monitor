# Tablet Monitor

Transforma um tablet Android num monitor de verdade do Mac pelo cabo USB. Os toques no tablet viram mouse no Mac.
Feito e testado com um Galaxy Tab S8; deve funcionar em qualquer tablet com Android 11 ou mais novo
(o app se ajusta à resolução do tablet).

## Instalar (sem compilar)

**Precisa de:** Mac com macOS 13 (Ventura) ou mais novo, Intel ou Apple Silicon; tablet com Android 11+;
um cabo USB que transmita dados (não só carga).

1. **adb no Mac.** Com o [Homebrew](https://brew.sh): `brew install --cask android-platform-tools`
2. **Depuração USB no tablet.** Em Configurações → Sobre o tablet → Informações do software, toque 7 vezes em
   *Número de compilação* para liberar as Opções do desenvolvedor. Depois, em Configurações → Opções do
   desenvolvedor, ligue a **Depuração USB**.
3. **Baixe o app.** Na página de [Releases](../../releases/latest), baixe o `TabletMonitor.zip` e descompacte.
4. **Instale.** No Terminal, rode o instalador que veio no zip:
   ```
   zsh ~/Downloads/TabletMonitor/install.sh
   ```
   Ele copia o app para `~/Applications`, faz ele abrir sozinho a cada login e tira o bloqueio do macOS
   para apps baixados da internet. (Abrir o app com dois cliques não funciona: ele não é assinado pela Apple.)
5. **Conecte o tablet pelo cabo.** Na primeira vez, o tablet pergunta se permite a depuração USB deste
   computador: marque *Sempre permitir* e confirme. O app do tablet é instalado e aberto sozinho.
6. **Libere as permissões no Mac** (veja [Permissões](#permissões-uma-vez-só)) e escolha o modo pelo ícone
   do Tablet Monitor na barra de menus.

Para desinstalar: escolha *Sair* no menu, apague `~/Applications/TabletMonitor.app` e
`~/Library/LaunchAgents/dev.tabletmonitor.mac.plist`, e desinstale o app *Tablet Monitor* do tablet.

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

## Compilar
Precisa das Command Line Tools do Xcode, de um JDK 17 (`JAVA_HOME`) e do Android SDK (`ANDROID_HOME`,
padrão `~/Library/Android/sdk`).
```
./build.sh             # gera build/TabletMonitor.app (universal, com o APK dentro)
./install.sh           # copia para ~/Applications, ativa o início no login e instala o APK
./build.sh --release   # também gera build/TabletMonitor.zip para publicar numa Release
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
