# Corvid

A native agent harness for local models, built around Personas: agents you define (a programmer, a tutor, an expert on anything) that each keep one ongoing conversation with you. A Swift server on your Mac (or a Linux VM) runs the agent loop; a SwiftUI app (iOS, iPadOS, macOS) streams from it.

```
SwiftUI app ──SSE──▶ corvid-server (Hummingbird) ──▶ oMLX / Ollama (OpenAI-compatible)
                                                    └─▶ Anthropic (Claude, Messages API)
                         └─ SwiftAgentCore (agent loop, tools, providers)
```

- `Sources/CorvidShared` – wire types used by both sides
- `Sources/CorvidClient` – API + streaming client with automatic resume
- `Sources/CorvidServer` – the server:
  - `Server/` – entry point, configuration, HTTP routes
  - `Personas/` – persona and memory storage, the system prompt
  - `Runs/` – the run manager, history trimming and summaries, mapping events for the app
  - `Scheduling/` – reminders, scheduled tasks, push notifications
  - `Providers/` – model providers and their API keys
  - `Tools/` – tools personas can call
- `App/` – SwiftUI app
- `Vendor/SwiftAgentCore` – your fork, as a submodule (branch `harness-changes`)
- `deploy/` – Docker image and Compose file for running the server on a Linux VM

## Setup

```bash
git submodule update --init
```

Start at least one model server:

- **oMLX** (default): start its server from the oMLX app, or run `omlx start`. It listens on `127.0.0.1:8000`.
- **Ollama**: `brew install ollama && ollama serve`, then `ollama pull qwen3:8b`.

- **Anthropic** (Claude): add your key in the app under Settings → Anthropic, or run `scripts/corvid anthropic-key` and paste the key when it asks. It's saved to `anthropic-api-key` in the data directory (readable only by you) and the server restarts.
- **OpenRouter** (hosted, many cheap or free models): add your key in the app under Settings → OpenRouter, or run `scripts/corvid openrouter-key`. Pick a model that supports tool calling (OpenRouter's models page can filter for it), since personas depend on tools. Prompts, file contents and command output go to OpenRouter and the model's host; some free models log them.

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
| `CORVID_PROVIDER` | `omlx` (or `ollama`, `anthropic`, `openrouter`) |
| `CORVID_MODEL` | first model the default provider lists |
| `CORVID_OMLX_URL` | `http://127.0.0.1:8000/v1` |
| `OMLX_API_KEY` | unset (only needed if oMLX requires its API key) |
| `CORVID_OLLAMA_URL` | `http://127.0.0.1:11434/v1` |
| `ANTHROPIC_API_KEY` | unset (Anthropic shows as unavailable) |
| `CORVID_ANTHROPIC_URL` | `https://api.anthropic.com` |
| `OPENROUTER_API_KEY` | unset (OpenRouter shows as unavailable) |
| `CORVID_OPENROUTER_URL` | `https://openrouter.ai/api/v1` |
| `CORVID_ANTHROPIC_EFFORT` | `high` (`low`, `medium`, `high`, `xhigh` or `max`; models before 4.6 ignore it) |
| `CORVID_TOOL_FALLBACK` | `0` (set `1` for models without native tool calling) |
| `CORVID_HISTORY_TOKENS` | `128000` (older turns are dropped past this) |
| `CORVID_DATA_DIR` | `~/Library/Application Support/Corvid` |

Each persona and its conversation is stored as a JSON file under `personas/` in the data directory. Shared memory lives in `memory.json`.

## Claude

Anthropic personas stream from the Messages API with adaptive thinking. The reasoning summary shows like a local model's reasoning does. Within one reply Claude keeps its reasoning across tool calls. Earlier replies are sent back without it, because Corvid stores only text and tool calls. On models that can decline a request (Opus 5.5, Sonnet 5.5 and the Fable models), a declined request is retried on Anthropic's recommended fallback model. If none takes it, the reply ends with a note that Claude declined. Usage is billed to your API key.

## Keep it running and reach it from your phone

`scripts/corvid` installs the server as a launchd agent. It starts at login, restarts if it crashes, and keeps the Mac from idle-sleeping while it runs.

```bash
scripts/corvid install
```

`install` builds a release binary into `~/Library/Application Support/Corvid/bin`, generates a token in `server-token` next to it (readable only by you), and listens on `0.0.0.0:8080`. Other commands are `update` (rebuild and restart), `start`, `stop`, `restart`, `status`, `logs`, `token` (copy the token to the clipboard) and `uninstall`. Logs go to `~/Library/Logs/Corvid/server.log`.

To reach the server away from home, sign in to Tailscale on the Mac and your phone. Then `scripts/corvid status` prints the app URL (`http://<mac>.<tailnet>.ts.net:8080`). Enter that URL in the app's settings, then paste the token with `scripts/corvid token`. The app allows plain HTTP to `ts.net` names because Tailscale already encrypts the traffic.

A laptop still sleeps when you close the lid, unless it's on power with an external display. Leave it open or use a Mac that stays on.

## Run it in the cloud

The server also runs on Linux, so it can live on a small VM (Hetzner, DigitalOcean and similar, about $5–10 a month) and stay up when your Mac is closed. What changes there:

- **Models:** oMLX needs a Mac, and Ollama on a VM without a GPU is too slow to use. Personas on a cloud server use Anthropic or OpenRouter.
- **Computer access:** personas with **Computer** on work inside the server's container (a Linux home folder at `/home/corvid`, kept in `deploy/home`), not on your Mac. `run_command` uses bash.

Everything else (personas, memory, reminders, scheduled tasks, push notifications) works the same.

1. Create an Ubuntu VM with 2 GB of RAM or more (the build needs it), and install Docker and Tailscale on it:

   ```bash
   curl -fsSL https://get.docker.com | sh
   curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up
   ```

2. Clone the repo with its submodule:

   ```bash
   git clone --recurse-submodules <your repo URL> corvid && cd corvid/deploy
   ```

3. To bring your existing personas and settings, copy the Mac's data directory into `deploy/data` (run this on the Mac):

   ```bash
   rsync -a --exclude bin/ ~/Library/Application\ Support/Corvid/ <vm>:corvid/deploy/data/
   ```

   That includes the server token, so the app keeps working with the token it already has, as well as your API keys and APNs key. To start fresh instead, skip this step. A new token is written to `deploy/data/server-token` on first start, and you can add API keys from the app.

4. Set your time zone, since reminders and scheduled tasks use it, then build and start:

   ```bash
   echo "TZ=America/Phoenix" > .env
   docker compose up -d --build
   ```

   `.env` can also set `CORVID_PROVIDER` (default `anthropic`) and `CORVID_MODEL`. The container restarts on its own after crashes and reboots.

5. Put it on your tailnet over HTTPS. It only listens on the VM's localhost, so nothing is open to the internet:

   ```bash
   sudo tailscale serve --bg 8080
   ```

6. In the app's settings, enter `https://<vm>.<tailnet>.ts.net` and the token (`cat data/server-token`).

To update, `git pull --recurse-submodules && docker compose up -d --build`. Logs are in `docker compose logs -f`. If the Mac server was set up with `scripts/corvid install`, run `scripts/corvid uninstall` on the Mac once the VM works, so reminders don't fire from both.

## Letting a persona use your Mac

Turn on **Computer** under *Can Use* in a persona's settings. It's off for every persona until you do. That persona can then:

- list folders and read text files anywhere your user account can reach (`list_directory`, `read_file`)
- edit and create files (`edit_file`, `write_file`)
- run shell commands through `zsh -lc` (`run_command`)

Every edit, new file and command waits for you on an approval card, which shows the exact command or change. Files that usually hold secrets (`~/.ssh`, keychains, browser profiles, `.env`, `*.pem` and similar) can't be read directly. The persona has to ask through `run_command`, so you see and approve the request. Commands run as you, without `sudo`, and stop after 120 seconds unless the persona asks for up to 600.

macOS keeps Desktop, Documents, Downloads, Mail and other folders private until you allow access. To let personas work there, add whatever launches the server (Terminal, iTerm, or the `corvid-server` binary) under System Settings → Privacy & Security → Full Disk Access, then restart the server.

Anyone holding `CORVID_TOKEN` can start runs and approve requests, so use a long token if the server is reachable from other devices.

## Reminders, scheduled tasks and notifications

Personas with **Reminders & tasks** on (it's on by default) can schedule things for you, once or repeating (hourly, daily, weekdays, weekly, monthly):

- **Reminders** (`set_reminder`): "remind me at 5 to call Mom". At that time the message is added to the chat and sent as a notification.
- **Tasks** (`schedule_task`): "every weekday at 8, give me the Phoenix weather". At that time the persona runs the instructions with its usual tools, and its reply becomes the notification. If a step needs your approval, you get a notification asking for it.

Times are in the server's time zone (on a VM, the `TZ` you set). If the persona is in the middle of a reply when something comes due, it waits until the reply is done. If the server was off at that time, the item runs once when the server starts again, and missed repeats are skipped. You can see, pause and delete scheduled items in Settings → Scheduled, or in a persona's settings. Schedules are saved in `schedules.json` in the data directory.

Notifications go out through Apple Push Notification service (APNs), so they reach your phone even when the app is closed. One-time setup:

1. On developer.apple.com, go to Certificates, Identifiers & Profiles → Keys, create a key with **Apple Push Notifications service (APNs)** turned on, and download the `.p8` file. Note its Key ID and your Team ID (shown under Membership).
2. On the Mac: `scripts/corvid apns-key ~/Downloads/AuthKey_XXXXXXXXXX.p8`. It asks for the IDs, saves `apns.json` and `apns-key.p8` (readable only by you) in the data directory, and restarts the server.
3. Run the app from Xcode. With automatic signing, Xcode turns on Push Notifications for the app ID. The app asks for notification permission the first time a persona schedules something, or from Settings → Notifications. Settings also has **Send Test Notification**.

Builds run from Xcode use APNs' sandbox; release builds use production. Without a key, scheduled items still run and show in the chat, but nothing is pushed.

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
| GET | `/api/schedules?persona=:id` | reminders and scheduled tasks |
| PATCH / DELETE | `/api/schedules/:id` | pause or resume (`isPaused`) / delete |
| POST | `/api/devices` | register an APNs device token |
| GET | `/api/notifications` | whether push is set up, and how many devices |
| POST | `/api/notifications/test` | send a test push |

## Tests

```bash
swift test
```
