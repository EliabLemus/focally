<div align="center">

<img src="https://raw.githubusercontent.com/EliabLemus/focally/main/Sources/Focally/Assets.xcassets/AppIcon.appiconset/icon_512x512%402x.png" alt="Focally Icon" width="128">

# Focally

### Your Mac knows when you're in the zone. Now your team does too.

One menu bar app that orchestrates **Do Not Disturb, Slack status, and call presence** — so focus is a state your whole workspace can see.

[![Build](https://github.com/EliabLemus/focally/actions/workflows/ci.yml/badge.svg)](https://github.com/EliabLemus/focally/actions)
[![Release](https://img.shields.io/github/v/release/EliabLemus/focally)](https://github.com/EliabLemus/focally/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue)](https://github.com/EliabLemus/focally)
[![Swift](https://img.shields.io/badge/Swift-5.9-orange)](https://github.com/EliabLemus/focally)
[![License](https://img.shields.io/badge/license-MITNC--1.0-blue)](LICENSE)

**Install:** `brew install --cask focally`

<img src="docs/screenshots/timer.png" alt="Focally timer in a focus session" width="720">

</div>

---

## A look inside

| Timer | Focus Modes |
|---|---|
| ![Timer session](docs/screenshots/timer.png) | ![Focus modes](docs/screenshots/focus-modes.png) |
| **Settings** | **Focus Types** |
| ![Settings](docs/screenshots/settings.png) | ![Focus types](docs/screenshots/focus-types.png) |

---

## The idea

Focus tools track *you*. Focally coordinates *everyone else*.

| When you… | Your Mac… | Your team sees… |
|---|---|---|
| Start a focus timer | DND on, timer running | Your Slack status, per-mode emoji |
| Join a call — **even mid-session** | Presence detected from audio activity | `:google-meet:` / your emoji, automatically |
| Hang up | DND released, status cleared — **guaranteed** | Your normal status, back in seconds |
| Enter a calendar meeting | Calendar detected, no OAuth | Meeting status + DND for video calls |

No subscriptions. No cloud. No account. Local-first, Keychain-sealed.

## Call Detection

The feature nobody else gets right. Focally listens at the **CoreAudio process level**:

- Detects calls from real input activity — Google Meet, Zoom, Teams, Discord, Slack huddles, any browser or app.
- Per-app Slack emoji: map every client to its own status emoji, including an override for **unknown** apps.
- Never pins: presence is keyed on actual voice activity, with a quiet-window guarantee that the call ends when your audio does.
- **Private by design**: detection events are opaque codes, kept in memory only, never persisted — no bundle IDs, titles, URLs, or text leaves your Mac.

## Focus Modes

| Mode | What it does |
|------|-------------|
| 🎯 **Focus Time** | Classic timer (25/45/60/custom min) with DND + Pomodoro + Slack sync |
| 📋 **Meeting** | Fixed-duration session, keeps DND active, syncs Slack |
| 📥 **Inbox** | Quick triage session with separate sound settings |
| ➕ **Custom** | Unlimited modes: any emoji, status, duration, optional Pomodoro |

## Integrations

| Feature | Description |
|---------|-------------|
| Direct System DND | Toggles macOS Do Not Disturb via CFPreferences — zero setup |
| Signed Apple Shortcuts | Pre-signed `.shortcut` backup — one-button install |
| App Intents | Pause / Resume / End Focus via Shortcuts, Spotlight & Siri |
| Slack Status Sync | Status + emoji per focus mode and per call app |
| macOS Calendar | Meeting detection via EventKit, no OAuth |
| Calendar → Slack + DND | Meeting status; DND on for video calls |

## App Features

| Feature | Description |
|---------|-------------|
| Sound system | Per-mode sounds (work, break, completion) with live preview |
| Custom Slack emoji | Workspace emoji rendering with persistent disk cache |
| Session history | Full log of past sessions with analytics |
| Schedule management | Recurring focus blocks |
| Onboarding wizard | Guided first-launch setup |
| Keychain secrets | All tokens sealed in macOS Keychain |

## Installation

### Homebrew (recommended)

```bash
brew tap EliabLemus/focally
brew install --cask focally
```

### Direct download

Grab the DMG from [Releases](https://github.com/EliabLemus/focally/releases/latest), drag **Focally.app** to **Applications**, launch, and grant **Accessibility** when prompted (System Settings → Privacy & Security → Accessibility).

### Updates

```bash
brew update && brew upgrade --cask focally
```

Focally also self-checks every 4 hours — a badge appears in **Settings → About** when a new version ships.

## How it works

**Left-click** the ⏳ icon → focus panel (start, countdown, extend, end).
**Right-click** → settings, quit.

Focus protection is layered: direct CFPreferences first, signed Shortcuts as verified fallback, App Intents for system-wide control.

| Permission | Why | Grant at |
|---|---|---|
| Accessibility | Toggle Do Not Disturb | Privacy & Security → Accessibility |
| Notifications | Session alerts | Notifications → Focally |

## Build from source

Requires Xcode 16+ and macOS 14+.

```bash
git clone https://github.com/EliabLemus/focally.git
cd focally
xcodegen generate
xcodebuild build -scheme Focally -destination 'platform=macOS'
```

**Tech**: Swift 5.9 · SwiftUI · Observation · AppKit · App Intents · NSStatusBar · CoreAudio · CFPreferences · XcodeGen · GitHub Actions

## Contributing

Fork → branch → PR. Keep it minimal — see [CONTRIBUTING.md](CONTRIBUTING.md). By participating you agree to the [Code of Conduct](CODE_OF_CONDUCT.md). Release procedure lives in [docs/RELEASE_GUIDE.md](docs/RELEASE_GUIDE.md).

## Roadmap

Shipped and next live in [CHANGELOG.md](CHANGELOG.md). Current bets:

- [x] Call detection keyed on real voice activity (v0.14.6–0.14.7)
- [x] Calendar-first call detection (v0.14.0–0.14.7; spec in `openspec/changes/archive/`)
- [ ] Multi-workspace Slack support

## License

[MIT](LICENSE)

---

<div align="center">
Made with ⏳ by <a href="https://github.com/EliabLemus">EliabLemus</a>
</div>

---

# 🇪🇸 Español

### Tu Mac sabe cuándo estás en la zona. Ahora tu equipo también.

Una sola app en la barra de menú que orquesta **No Molestar, estado de Slack y presencia en llamadas** — para que el enfoque sea un estado que todo tu workspace puede ver.

[![Build](https://github.com/EliabLemus/focally/actions/workflows/ci.yml/badge.svg)](https://github.com/EliabLemus/focally/actions)
[![Release](https://img.shields.io/github/v/release/EliabLemus/focally)](https://github.com/EliabLemus/focally/releases/latest)

**Instalar:** `brew install --cask focally`

## La idea

Las apps de enfoque te rastrean *a ti*. Focally coordina *a los demás*.

| Cuando tú… | Tu Mac… | Tu equipo ve… |
|---|---|---|
| Inicias un temporizador | DND activo, timer corriendo | Tu estado de Slack con emoji por modo |
| Entrás a una llamada — **aun en sesión** | Presencia detectada por actividad de audio | `:google-meet:` / tu emoji, automático |
| Cuelgas | DND liberado, estado limpiado — **garantizado** | Tu estado normal, en segundos |
| Entrás a una reunión de calendario | Detectada, sin OAuth | Estado de reunión + DND en videollamadas |

Sin suscripciones. Sin nube. Sin cuenta. Local primero, sellado con Keychain.

## Detección de llamadas

La característica que nadie hace bien. Focally escucha a **nivel de proceso en CoreAudio**:

- Detecta llamadas por actividad real de entrada — Meet, Zoom, Teams, Discord, huddles de Slack, cualquier navegador o app.
- Emoji de Slack por app: cada cliente con su propio emoji, incluyendo override para apps **desconocidas**.
- Nunca se queda pegado: la presencia se apoya en actividad real de voz, con ventana de silencio que garantiza el fin de la llamada cuando tu audio termina.
- **Privado por diseño**: los eventos son códigos opacos, solo en memoria, nunca persistidos — sin bundle IDs, títulos, URLs ni texto.

## Modos de enfoque

| Modo | Qué hace |
|------|----------|
| 🎯 **Tiempo de Enfoque** | Temporizador clásico (25/45/60/personalizado min) con DND + Pomodoro + Slack |
| 📋 **Reunión** | Sesión de duración fija, mantiene DND activo, sincroniza Slack |
| 📥 **Bandeja** | Sesión rápida de triage con sonidos separados |
| ➕ **Personalizado** | Modos ilimitados: cualquier emoji, estado, duración, Pomodoro opcional |

## Instalación

```bash
brew tap EliabLemus/focally
brew install --cask focally
```

O descarga el DMG desde [Releases](https://github.com/EliabLemus/focally/releases/latest), arrastra a **Aplicaciones** y otorga **Accesibilidad** cuando se solicite.

**Actualizar:** `brew update && brew upgrade --cask focally` — además Focally se autoverifica cada 4 horas (badge en **Configuración → Acerca de**).

## Cómo funciona

**Clic izquierdo** en ⏳ → panel de enfoque. **Clic derecho** → configuración y salir.

La protección de enfoque es por capas: CFPreferences directo primero, Shortcuts firmados como respaldo verificado, App Intents para control de todo el sistema.

| Permiso | Por qué | Otorgar en |
|---|---|---|
| Accesibilidad | Activar No Molestar | Privacidad y Seguridad → Accesibilidad |
| Notificaciones | Alertas de sesión | Notificaciones → Focally |

## Compilar desde el código fuente

Requiere Xcode 16+ y macOS 14+.

```bash
git clone https://github.com/EliabLemus/focally.git
cd focally
xcodegen generate
xcodebuild build -scheme Focally -destination 'platform=macOS'
```

## Contribuir

Fork → branch → PR. Mantenlo minimalista. Procedimiento de release en [docs/RELEASE_GUIDE.md](docs/RELEASE_GUIDE.md).

## Licencia

[MIT](LICENSE)

---

<div align="center">
Hecho con ⏳ por <a href="https://github.com/EliabLemus">EliabLemus</a>
</div>

---

# 🇧🇷 Português

### Seu Mac sabe quando você está no foco. Agora sua equipe também.

Um único app na barra de menu que orquestra **Não Perturbe, status do Slack e presença em chamadas** — para que o foco seja um estado que todo o seu workspace pode ver.

[![Build](https://github.com/EliabLemus/focally/actions/workflows/ci.yml/badge.svg)](https://github.com/EliabLemus/focally/actions)
[![Release](https://img.shields.io/github/v/release/EliabLemus/focally)](https://github.com/EliabLemus/focally/releases/latest)

**Instalar:** `brew install --cask focally`

## A ideia

Apps de foco rastreiam *você*. O Focally coordina *os outros*.

| Quando você… | Seu Mac… | Sua equipe vê… |
|---|---|---|
| Inicia um temporizador | DND ativo, timer rodando | Seu status do Slack com emoji por modo |
| Entra numa chamada — **mesmo em sessão** | Presença detectada por atividade de áudio | `:google-meet:` / seu emoji, automático |
| Desliga | DND liberado, status limpo — **garantido** | Seu status normal, em segundos |
| Entra numa reunião do calendário | Detectada, sem OAuth | Status de reunião + DND em videochamadas |

Sem assinaturas. Sem nuvem. Sem conta. Local primeiro, selado com Keychain.

## Detecção de chamadas

O recurso que ninguém acerta. O Focally escuta a **nível de processo no CoreAudio**:

- Detecta chamadas por atividade real de entrada — Meet, Zoom, Teams, Discord, huddles do Slack, qualquer navegador ou app.
- Emoji do Slack por app: cada cliente com seu próprio emoji, incluindo override para apps **desconhecidas**.
- Nunca fica preso: a presença se apoia em atividade real de voz, com janela de silêncio que garante o fim da chamada quando seu áudio termina.
- **Privado por design**: eventos são códigos opacos, apenas em memória, nunca persistidos — sem bundle IDs, títulos, URLs ou texto.

## Modos de foco

| Modo | O que faz |
|------|-----------|
| 🎯 **Tempo de Foco** | Temporizador clássico (25/45/60/personalizado min) com DND + Pomodoro + Slack |
| 📋 **Reunião** | Sessão de duração fixa, mantém DND ativo, sincroniza Slack |
| 📥 **Caixa de Entrada** | Sessão rápida de triagem com sons separados |
| ➕ **Personalizado** | Modos ilimitados: qualquer emoji, status, duração, Pomodoro opcional |

## Instalação

```bash
brew tap EliabLemus/focally
brew install --cask focally
```

Ou baixe o DMG de [Releases](https://github.com/EliabLemus/focally/releases/latest), arraste para **Aplicativos** e conceda **Acessibilidade** quando solicitado.

**Atualizar:** `brew update && brew upgrade --cask focally` — o Focally também se autoverifica a cada 4 horas (badge em **Configurações → Sobre**).

## Como funciona

**Clique esquerdo** no ⏳ → painel de foco. **Clique direito** → configurações e sair.

A proteção de foco é em camadas: CFPreferences direto primeiro, Shortcuts assinados como fallback verificado, App Intents para controle de todo o sistema.

| Permissão | Por quê | Conceder em |
|---|---|---|
| Acessibilidade | Ativar Não Perturbe | Privacidade e Segurança → Acessibilidade |
| Notificações | Alertas de sessão | Notificações → Focally |

## Compilar do código-fonte

Requer Xcode 16+ e macOS 14+.

```bash
git clone https://github.com/EliabLemus/focally.git
cd focally
xcodegen generate
xcodebuild build -scheme Focally -destination 'platform=macOS'
```

## Contribuir

Fork → branch → PR. Mantenha minimalista. Procedimento de release em [docs/RELEASE_GUIDE.md](docs/RELEASE_GUIDE.md).

## Licença

[MIT](LICENSE)

---

<div align="center">
Feito com ⏳ por <a href="https://github.com/EliabLemus">EliabLemus</a>
</div>
