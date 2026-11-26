# Corvid

A native agent harness for local models, built around Personas: agents you define (a programmer, a tutor, an expert on anything) that each keep one ongoing conversation with you. A Swift server on your Mac runs the agent loop; a SwiftUI app (iOS, iPadOS, macOS) streams from it.

```
SwiftUI app ──SSE──▶ corvid-server (Hummingbird) ──▶ oMLX / Ollama (OpenAI-compatible)
                         └─ SwiftAgentCore (agent loop, tools, providers)
```

- `Sources/CorvidShared` – wire types used by both sides
- `Sources/CorvidClient` – API + streaming client with automatic resume
- `Sources/CorvidServer` – server, run manager, chat storage, tools
- `App/` – SwiftUI app
- `Vendor/SwiftAgentCore` – your fork, as a submodule (branch `harness-changes`)

## Setup

```bash
git submodule update --init
```

Start at least one model server:

- **oMLX** (default): start its server from the oMLX app, or run `omlx start`. It listens on `127.0.0.1:8000`.
- **Ollama**: `brew install ollama && ollama serve`, then `ollama pull qwen3:8b`.

Each persona picks its model from any running provider when you create or edit it.

## Run the server

```bash
swift run corvid-server
```

| Variable | Default |
|---|---|
| `CORVID_HOST` | `127.0.0.1` |
| `CORVID_PORT` | `8080` |
| `CORVID_TOKEN` | unset (no auth) |
| `CORVID_PROVIDER` | `omlx` (or `ollama`) |
| `CORVID_MODEL` | first model the default provider lists |
| `CORVID_OMLX_URL` | `http://127.0.0.1:8000/v1` |
| `OMLX_API_KEY` | unset (only needed if oMLX requires its API key) |
| `CORVID_OLLAMA_URL` | `http://127.0.0.1:11434/v1` |
| `CORVID_TOOL_FALLBACK` | `0` (set `1` for models without native tool calling) |
| `CORVID_HISTORY_TOKENS` | `128000` (older turns are dropped past this) |
| `CORVID_DATA_DIR` | `~/Library/Application Support/Corvid` |

Each persona and its conversation is stored as a JSON file under `personas/` in the data directory. Shared memory lives in `memory.json`.

## Run the app

Open `App/Corvid.xcodeproj`, set your team under Signing, and run on a simulator or your Mac. The default server URL is `http://127.0.0.1:8080`.

## From your phone

1. Install Tailscale on the Mac and the phone.
2. Start the server with a token: `CORVID_TOKEN=<something long> swift run corvid-server`
3. Expose it over HTTPS on your tailnet: `tailscale serve --bg 8080`
4. In the app's settings, enter the `https://<mac>.<tailnet>.ts.net` address and the token.

## API

| Method | Path | |
|---|---|---|
| GET | `/api/models` | models from each provider |
| GET / POST | `/api/personas` | list / create (name, instructions, avatar, model, disabled capabilities) |
| GET / PATCH / DELETE | `/api/personas/:id` | detail (includes `activeRunID`) / edit / delete |
| DELETE | `/api/personas/:id/messages` | clear the conversation, keep the persona |
| POST | `/api/personas/:id/messages` | start a run, returns `runID` |
| GET | `/api/runs/:id/events?after=N` | SSE stream, resumable |
| POST | `/api/runs/:id/cancel` | stop a run |

## Tests

```bash
swift test
```
