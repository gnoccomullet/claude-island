# Claude Island

Una «Dynamic Island» para el notch del Mac que enseña qué está haciendo Claude, con una pequeña mascota pixelada.

![Animaciones de la mascota](animaciones-mascota.gif)

> Proyecto personal y no oficial. No está afiliado a Anthropic ni respaldado por Anthropic.

## Qué hace

- **Estado de cada sesión** de Claude Code y de los chats de Claude (app o claude.ai en el navegador): pensando, leyendo, escribiendo, ejecutando comandos…
- **Aviso al terminar** con un tick verde, o una exclamación si hubo un error, que se queda hasta que pasas el ratón.
- **Permisos pendientes**: ves el comando entero y puedes pulsar Permitir o Denegar. La isla nunca decide sola.
- **Uso del plan**: límite de 5 horas y semanal, con aviso al pasar del 90 %.
- **Contexto por sesión**, tokens y un resumen del día.
- Sin sonidos. Fija en todos los escritorios y en pantalla completa. Ajustes con clic derecho.

## Requisitos

- macOS 14 o posterior, en un Mac con notch.
- Command Line Tools de Xcode (`xcode-select --install`).
- `jq` para instalar los hooks.

## Instalación

```bash
./build.sh            # compila e instala en ~/Applications
./install-hooks.sh    # añade los hooks a ~/.claude/settings.json (hace copia de seguridad)
open ~/Applications/"Claude Island.app"
```

La primera vez, macOS pedirá permiso de Accesibilidad: hace falta para leer el estado de los chats y el uso en la ventana de Claude.

Para que ese permiso no se pierda en cada compilación, `build.sh` firma con un certificado local llamado «Claude Island Local» si existe en tu llavero; si no, firma ad hoc.

## Desinstalar

```bash
./uninstall.sh
```

## Cómo funciona

- Los **hooks** de Claude Code escriben el estado de cada sesión en `~/Library/Application Support/ClaudeIsland/`.
- Los **chats** y el **uso** se leen de la ventana de Claude (y de las pestañas de claude.ai) con la API de Accesibilidad de macOS. Solo se ve lo que está en pantalla: una ventana minimizada o una pestaña de fondo no se detecta.
- Todo es un único archivo Swift (`Sources/main.swift`) con SwiftUI y AppKit.
