# AgentHarness

A native agent harness for local models. A Swift server on your Mac runs the agent loop; a SwiftUI app (iOS, iPadOS, macOS) streams from it.

```
SwiftUI app ──SSE──▶ harness-server (Hummingbird) ──▶ oMLX / Ollama (OpenAI-compatible)
                         └─ SwiftAgentCore (agent loop, tools, providers)
```

- `Sources/HarnessShared` – wire types used by both sides
- `Sources/HarnessClient` – API + streaming client with automatic resume
- `Sources/HarnessServer` – server, run manager, chat storage, tools
- `App/` – SwiftUI app
- `Vendor/SwiftAgentCore` – your fork, as a submodule (branch `harness-changes`)

## Setup

```bash
git submodule update --init
```

Start at least one model server:

- **oMLX** (default): start its server from the oMLX app, or run `omlx start`. It listens on `127.0.0.1:8000`.
- **Ollama**: `brew install ollama && ollama serve`, then `ollama pull qwen3:8b`.

The New Chat button's menu lists every model from each running provider.

## Run the server

```bash
swift run harness-server
```

| Variable | Default |
|---|---|
| `HARNESS_HOST` | `127.0.0.1` |
| `HARNESS_PORT` | `8080` |
| `HARNESS_TOKEN` | unset (no auth) |
| `HARNESS_PROVIDER` | `omlx` (or `ollama`) |
| `HARNESS_MODEL` | first model the default provider lists |
| `HARNESS_OMLX_URL` | `http://127.0.0.1:8000/v1` |
| `OMLX_API_KEY` | unset (only needed if oMLX requires its API key) |
| `HARNESS_OLLAMA_URL` | `http://127.0.0.1:11434/v1` |
| `HARNESS_TOOL_FALLBACK` | `0` (set `1` for models without native tool calling) |
| `HARNESS_DATA_DIR` | `~/Library/Application Support/AgentHarness` |

Chats are stored as JSON files under the data directory.

## Run the app

Open `App/AgentHarness.xcodeproj`, set your team under Signing, and run on a simulator or your Mac. The default server URL is `http://127.0.0.1:8080`.

## From your phone

1. Install Tailscale on the Mac and the phone.
2. Start the server with a token: `HARNESS_TOKEN=<something long> swift run harness-server`
3. Expose it over HTTPS on your tailnet: `tailscale serve --bg 8080`
4. In the app's settings, enter the `https://<mac>.<tailnet>.ts.net` address and the token.

## API

| Method | Path | |
|---|---|---|
| GET | `/api/models` | models from each provider |
| GET / POST | `/api/chats` | list / create |
| GET / DELETE | `/api/chats/:id` | detail (includes `activeRunID`) / delete |
| PUT | `/api/chats/:id/model` | switch the chat's provider and model |
| POST | `/api/chats/:id/messages` | start a run, returns `runID` |
| GET | `/api/runs/:id/events?after=N` | SSE stream, resumable |
| POST | `/api/runs/:id/cancel` | stop a run |

## Tests

```bash
swift test
```
