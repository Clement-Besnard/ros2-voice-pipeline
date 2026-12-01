# voice_pipeline

A ROS 2 voice assistant pipeline: microphone → speech-to-text → LLM → spoken reply.

Audio is captured and segmented locally; transcription, generation and synthesis are
offloaded to self-hosted HTTP services (a Whisper server, an [n8n](https://n8n.io) agent
backed by [Ollama](https://ollama.com), and a
[Kokoro](https://github.com/remsky/Kokoro-FastAPI) server), and every stage talks over
plain ROS 2 topics so any node can be swapped or inspected on its own.

- ROS 2 **Lyrical** / Python 3.14, `ament_python` package built with `colcon`
- Workspace root with a single package: `src/voice_pipeline`
- The loop is closed end to end: it listens, answers and speaks

## Architecture

| Topic            | Type                  | Published by | Consumed by          |
| ---------------- | --------------------- | ------------ | -------------------- |
| `/user_text`     | `std_msgs/msg/String` | `stt_node`   | `llm_node`           |
| `/llm_reply`     | `std_msgs/msg/String` | `llm_node`   | `tts_node`           |
| `/tts_speaking`  | `std_msgs/msg/Bool`   | `tts_node`   |  |

### Nodes

**`stt_node`** : captures 16 kHz mono audio with `sounddevice`, calibrates the ambient
noise floor for one second at startup, then uses an RMS threshold with a pre-roll buffer
to cut out utterances. Each segment is sent as a WAV file to an OpenAI-compatible
`/v1/audio/transcriptions` endpoint (faster-whisper) and published on `/user_text`.
Empty or punctuation-only transcripts are dropped as Whisper hallucinations.

**`llm_node`** : subscribes to `/user_text`, POSTs the question to the n8n webhook and
publishes the agent's answer on `/llm_reply`. It does not talk to Ollama directly: the
model, its address and the system prompt all live in the n8n workflow, which also gives
the conversation a memory the node does not have to keep.

**`tts_node`** : subscribes to `/llm_reply` and streams it to a Kokoro
`POST /v1/audio/speech` endpoint as raw 24 kHz mono PCM, playing the chunks as they
arrive on a `sounddevice` output stream. Playback waits for a 200 ms pre-buffer before
starting, so a network hiccup does not cut the voice mid-word, and the time to first
audio is logged. Replies are queued, so a second answer never talks over the first.
While speaking, the node publishes `true` on `/tts_speaking`, and `false` once the queue
has been empty for 300 ms.

## Requirements

- ROS 2 Lyrical with `rclpy`, `std_msgs`, `launch` and `launch_ros`
- Python: `requests`, `numpy`, `sounddevice` (which needs PortAudio, e.g.
  `sudo apt install libportaudio2`)
- An [Ollama](https://ollama.com) server with the generation model pulled
  (`ollama pull qwen3:8b`). n8n is what calls it, not the ROS nodes.
- The speech services, which `docker-compose.yml` provides (see below): a Whisper
  server on `POST /v1/audio/transcriptions` and a
  [Kokoro-FastAPI](https://github.com/remsky/Kokoro-FastAPI) server on
  `POST /v1/audio/speech` with PCM streaming

## Supporting services

`docker-compose.yml` brings up three long-running containers:

| Service    | Host port | What it serves                                     |
| ---------- | --------- | -------------------------------------------------- |
| `speaches` | `8001`    | Whisper, the `stt_url` the `stt_node` calls         |
| `kokoro`   | `8880`    | Kokoro, the `tts_url` the `tts_node` calls          |
| `n8n`      | `5678`    | automation editor and webhooks                      |

Speaches and Kokoro both run on the GPU, and image tags are pinned.

```bash
cp .env.example .env     # then set BIND_ADDR
docker compose up -d
```

`BIND_ADDR` is the address the two services listen on: `127.0.0.1` when the nodes run on
the same machine, the server's VPN address when they do not, `0.0.0.0` to serve every
interface. Neither service authenticates, so `0.0.0.0` belongs on a trusted network
only. The default is `127.0.0.1`, so a missing `.env` fails closed.

Check they are up:

```bash
docker compose ps
```

On a first run the model download is the only step that takes minutes, and `up -d` does
not return until it is over: `speaches` waits for that container to exit 0, so the
prompt coming back means STT can actually serve. To watch the download itself, from
another terminal:

```bash
docker compose logs -f speaches-init
```

If `stt_node` still gets a 404 afterwards, ask the server what it actually holds. An
empty `data` list means the model never landed:

```bash
curl -s http://10.8.0.1:8001/v1/models
```

Then install it by hand, which is exactly what `speaches-init` does:

```bash
curl -X POST http://10.8.0.1:8001/v1/models/Systran/faster-distil-whisper-large-v3
```

### n8n

n8n is where the assistant will eventually trigger things : a spoken request reaching a webhook instead of just an answer.

The account can be declared up front rather than created through the signup form, which
is what the `N8N_OWNER_*` entries in `.env.example` are for.

#### Seeded workflows and credentials

A fresh n8n otherwise comes up empty. The `n8n/` directory in this repository holds what
it should start with, and the one-shot `n8n-init` container loads it on every
`docker compose up`:

```
n8n/
├── bootstrap.sh                   # runs inside the n8n image
├── credentials/ollama.json        # the Ollama connection the nodes use
└── workflows/basic-workflow.json  # POST /webhook/llm -> AI Agent -> Ollama
```

Two consequences:

- Workflows are matched on their fixed `id` and overwritten, so
  anything you change in the browser is **undone** by the next `up`. Export the workflow back
  into `n8n/workflows/` to keep it, or set `N8N_BOOTSTRAP=false` once the browser becomes
  the source of truth.
- **It needs an owner account to already exist**, because the import commands assign what
  they import to the instance owner and only `n8n start` ever creates one. That is why
  `n8n-init` waits for the server to be healthy rather than running before it. With
  `N8N_OWNER_MANAGED=false` and no account created by hand, the bootstrap fails with
  `Failed to find owner` and says what to do.

Once it is up, the seeded workflow answers on:

```bash
curl -N -X POST http://10.8.0.1:5678/webhook/llm -H 'Content-Type: application/json' -d '{"question": "whats the weather in paris today ?", "session_id": "ros-voice"}'
```

Ollama is deliberately not in the stack : it is usually already installed on the machine
holding the GPU, and the pipeline only needs its HTTP endpoint.

## Build

```bash
cd ~/Documents/ROS
colcon build --symlink-install
source install/setup.bash
```

## Run

The whole pipeline at once, with `install/setup.bash` sourced:

```bash
ros2 launch voice_pipeline voice.launch.py
```

Or one node per terminal, which is easier to debug:

```bash
ros2 run voice_pipeline stt_node
```

```bash
ros2 run voice_pipeline llm_node
```

```bash
ros2 run voice_pipeline tts_node
```

Point the nodes at your own servers:

```bash
ros2 run voice_pipeline llm_node --ros-args -p n8n_url:=http://localhost:5678/webhook/llm -p session_id:=desk
```

```bash
ros2 run voice_pipeline stt_node --ros-args -p stt_url:=http://localhost:8001 -p language:=fr
```

```bash
ros2 run voice_pipeline tts_node --ros-args -p tts_url:=http://localhost:8880 -p voice:=af_heart
```

Watch the replies:

```bash
ros2 topic echo /llm_reply
```

Inject text without a microphone:

```bash
ros2 topic pub --once /user_text std_msgs/msg/String "data: 'whats the weather in paris today ?'"
```

Make it speak without the microphone or the LLM:

```bash
ros2 topic pub --once /llm_reply std_msgs/msg/String "data: 'Hello, the pipeline is working.'"
```

Interactive prompt and benchmark:

```bash
python3 src/voice_pipeline/ask.py
```

```bash
python3 src/voice_pipeline/bench.py
```

## Tests

Standard `ament` linters (flake8, pep257, mypy, xmllint, copyright):

```bash
colcon test --packages-select voice_pipeline && colcon test-result --verbose
```

## Roadmap

- [x] Text round trip through ROS (`echo_node`)
- [x] LLM node tuned for spoken-length answers
- [x] Streaming microphone capture with VAD-style segmentation and Whisper transcription
- [x] `tts_node`: speak `/llm_reply` out loud, streamed from Kokoro
- [x] Launch file to bring the whole pipeline up at once
- [ ] Have `stt_node` mute itself on `/tts_speaking`, so the assistant stops hearing itself
- [ ] Wake word / push-to-talk instead of always-on listening, which then becomes the
      conversation boundary in place of the silence timeout
- [ ] Barge-in: cut playback when the user starts talking
- [x] Route `llm_node` through an n8n AI Agent, which brings conversation memory
- [ ] Give that agent tools, so the assistant can act and not only answer
- [ ] Publish `/llm_reply` sentence by sentence as the agent streams, to start speaking
      sooner

## License

MIT
