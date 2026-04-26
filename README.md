# LMStudio Glass

A small native macOS desktop widget that watches [LM Studio](https://lmstudio.ai)
in real time. Frosted-glass floating panel with the live tok/sec, a 60-second
sparkline, context-window pressure bar, and tool-mix donut.

Stream-driven. Zero polling. Lives in your menu bar's neighbourhood and tells
you whether the model is actually doing work.

## What you get

- **Native NSVisualEffectView vibrancy** — the same blur Apple's Notification
  Center uses, not a CSS approximation.
- **60s tok/sec sparkline** with smoothed area fill (Swift Charts).
- **Context window pressure bar** that shifts green → amber → red as the
  loaded context fills.
- **Tool-mix donut + legend** — derived from prompt content, shows what your
  agent is *spending its time on*.
- **Last 5 requests** with prompt/output token counts, stop reason, per-call
  tok/s.
- **Status pill** that pulses green during generation, amber during prompt
  processing, grey when idle.
- **Frameless, draggable, floats above other windows.** Stays put across
  Spaces.

All driven by `lms log stream --stats --json` (one long-lived subprocess) plus
a one-shot fetch of `/api/v0/models` for model identity. No polling LM Studio,
no shim, no web dashboard.

## Requirements

- macOS 14 (Sonoma) or later — uses Swift Charts and modern SwiftUI APIs
- Apple Silicon (the build target is `arm64-apple-macos14.0`)
- [LM Studio](https://lmstudio.ai) installed with the `lms` CLI on `$PATH`
  (LM Studio's own developer panel installs this automatically)
- LM Studio's local server running on its default port `127.0.0.1:1234`

## Install

```bash
git clone https://github.com/fishloa/lmstudio-glass.git
cd lmstudio-glass
./build.sh
cp -R build/LMStudioGlass.app /Applications/
open /Applications/LMStudioGlass.app
```

The build script ad-hoc signs the binary so Gatekeeper accepts it for
personal use. No paid Apple Developer account needed.

## Run from the command line (development)

```bash
swiftc LMStudioGlass.swift -o /tmp/lmstudio-glass \
  -target arm64-apple-macos14.0 -parse-as-library -O
/tmp/lmstudio-glass
```

The widget will appear top-right by default; drag from anywhere on the panel
to move it.

## How it works

Two data sources, both from LM Studio's existing CLI/HTTP surface:

1. **`lms log stream --stats --json`** — long-lived NDJSON over stdout. Two
   event types we care about:
   - `llm.prediction.input` — fires when a request lands. The `input` field
     is the full prompt; we count tokens (rough), and scan the trailing
     assistant-message turn for tool-call markers to update the tool-mix
     donut.
   - `llm.prediction.output` — fires when a request finishes. Carries
     `tokensPerSecond`, `timeToFirstTokenSec`, `promptTokensCount`,
     `predictedTokensCount`, `stopReason`. Drives the hero number, sparkline,
     ttft, ctx, and the recent-requests list.
2. **`GET http://127.0.0.1:1234/api/v0/models`** — one-shot at startup for the
   loaded model's id, architecture, quantization, and `loaded_context_length`.

Everything runs in-process. The Swift binary is the consumer — there is no
intermediate file or shim.

## Layout

```
┌─────────────────────────────────────┐
│  gemma-4-26b-a4b-it           ●     │   header + status pill
│  Gemma 4 · MLX · 8bit · 32 768 ctx  │
│                                     │
│           116                       │
│         TOK / SEC                   │   hero
│   ╱╲╱╲   ╱╲    ╱╲     ╱╲╲           │   60s sparkline
│                                     │
│   ttft 5.46s         queue 0        │
│   ctx  ▆▆▆▆▆░░░░ 12 478 / 32 768    │   pressure bar
│                                     │
│   TOOL MIX                          │
│   ◯  bash   41%                     │   donut + legend
│      read   34%                     │
│      write   8%                     │
│      glob    7%                     │
│                                     │
│   LAST 5 REQUESTS                   │
│   ●  17  → 2     eos      116 t/s   │
│   ●  86  → 215   tools     98 t/s   │
│   …                                 │
│                                     │
│   ICO-1645 · 22 calls   up 4m 38s   │
└─────────────────────────────────────┘
```

## Customising

Open `LMStudioGlass.swift` and look near the top of the relevant view:

- **Window position / level**: search for `.level = .floating` to drop it
  behind windows (`.normal`) or pin above everything (`.statusBar`).
- **Tool palette**: `ToolDonut.palette` — five Color literals.
- **Glass tint**: `WidgetView.body` background `ZStack` — change
  `Color.black.opacity(0.18)` for cooler/warmer.
- **Vibrancy material**: `VisualEffect(material: .underWindowBackground)` —
  try `.hudWindow`, `.menu`, `.popover`, `.titlebar` for different blurs.

Recompile with `./build.sh` after any change.

## Known limitations

- Tool-mix is a heuristic regex over the assistant turn in the prompt input.
  It's mostly right for opencode-style calls (`bash{…}`, `read{…}`, `write{…}`,
  `glob{…}`) but can miscount if your agent uses unusual tool names.
- Context window usage is read off `promptTokensCount` from the output event,
  so it lags by one turn (it shows what the *previous* prompt was, not what's
  currently being processed).
- The widget watches the *first* loaded model in `/api/v0/models`. If you have
  multiple models loaded simultaneously and want to pick a specific one, set
  `LMSTUDIO_GLASS_MODEL=<id>` (TODO — open an issue if you want it).

## License

MIT.
