# Mixarr

Mixarr adds an audio track your TV can actually play to the files in your Sonarr and Radarr libraries.

Many TVs cannot decode DTS, TrueHD or multichannel Opus. When a file only has those, the TV plays no sound, or the media server has to transcode the audio on every play. Mixarr fixes the file once: it encodes a compatible track (for example AC3 5.1 for an LG 2025 OLED) from the best existing track and adds it to the file. Everything else stays exactly as it was.

## What it does

- **Adds, never replaces.** The original video, audio and subtitle streams are copied without re-encoding. Before the new file replaces the old one, Mixarr compares packet hashes of every original stream. If anything differs, the original is left untouched.
- **Driven by Sonarr/Radarr.** A webhook tells Mixarr about new imports and upgrades. When nothing happens, Mixarr uses no CPU: it does not poll or rescan on a timer.
- **Library view like the \*arrs.** Movies and series, per season and episode, with filters such as "needs tracks". Process one file, a season, a whole series, everything, or turn on automatic processing per connection.
- **Device profiles.** Presets for LG (2020-2025), Samsung, Sony, Apple TV, Chromecast, soundbars over ARC and stereo-only devices. Each preset lists what the device decodes and which track to add. You can edit them or make your own.
- **Keeps the container.** MKV, MP4/M4V, MOV, MPEG-TS, M2TS, MPEG-PS (VOB) and ASF/WMV. MP4 and MOV get their index moved to the front. AVI and ISO are not supported.
- **Tells everyone afterwards.** Sonarr/Radarr rescan the file, and Emby, Jellyfin and Plex refresh the item so they see the new track.
- **Remote workers.** Encoding can run on another machine. A worker connects to the controller and needs the files under the same paths.

## Running it

Mixarr is a single static binary and needs `ffmpeg` and `ffprobe` on the PATH. The Docker image (Alpine) contains both.

```sh
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
docker build --build-arg BIN=zig-out/bin/mixarr -t mixarr .
docker run -d --name mixarr \
  -p 7880:7880 -p 7881:7881 \
  -v /srv/mixarr:/config \
  -v /srv/media/movies:/movies \
  -v /srv/media/tv:/tv \
  mixarr
```

Mount the media at the **same paths** Sonarr and Radarr use. Mixarr opens the paths the \*arrs report and writes the result next to the original.

| Variable | Default | Meaning |
|-|-|-|
| `MIXARR_DATA` | `/config` | Database and settings |
| `MIXARR_HTTP_PORT` | `7880` | Web UI and webhooks |
| `MIXARR_WORKER_PORT` | `7881` | Port remote workers connect to |
| `MIXARR_WEBHOOK_BASE` | from the Host header | URL the \*arrs use to reach Mixarr, e.g. `http://mixarr:7880` |
| `MIXARR_WORKER_ADDR` | from the Host header | `host:port` shown to remote workers |

A remote worker runs the same binary:

```sh
MIXARR_CONTROLLER=mixarr-host:7881 MIXARR_TOKEN=<from the Workers page> mixarr worker
```

`MIXARR_SLOTS` (default 1) sets how many jobs a worker runs at once. `MIXARR_NAME` sets the name it shows in the UI.

## Setup

1. Open the web UI and pick a device profile under **Settings > Profiles**.
2. Under **Settings > Connections**, add each Sonarr/Radarr instance with its URL and API key. Mixarr then reads the library.
3. Add the webhook URL shown there to each \*arr: **Settings > Connect > + > Webhook**, method POST, with the triggers *On Import*, *On Upgrade*, *On Rename* and *On File Delete*.
4. Optionally add Emby, Jellyfin or Plex under **Media servers**. If they see the files under other paths, add a path mapping, one `from=to` per line.
5. Process a single file and check that it plays on your device. Then use **Process all**, or turn on **Process automatically** for the connection.

## Security

Mixarr has **no login yet**. Anyone who can reach port 7880 can use the UI. Only the webhook endpoint is protected, by a token. Keep Mixarr on your LAN or behind a reverse proxy that handles authentication.

## Building and testing

You need Zig 0.17.

```sh
zig build                       # native build
zig build test                  # builds the unit tests; run zig-out/test/mixarr-test on Linux
```

Mixarr uses Linux syscalls directly (epoll, timerfd, pidfd), so it runs on Linux only. It is built for x86_64 and aarch64 with musl.

## License

[Agentic Code License 1.0](LICENSE) or MIT, at your choice. Mixarr was designed by a person and the code was written largely by AI agents.

`SPDX-License-Identifier: LicenseRef-Agentic-Code-1.0 OR MIT`
