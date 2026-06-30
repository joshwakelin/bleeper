# bleeper

bleeper turns any supported BLE device into a passive Apple Find My tracker with no app, no subscription a no AirTag. Location reports flow from nearby iPhones through Apple's network into your own AWS infrastructure every 60 seconds.

```
Supported device (BLE)
  └─ Find My advertisement broadcast
       └─ nearby iPhones relay encrypted report to Apple (automatic, no opt-in)
            └─ bleeper polls Apple's API every 60s
                 └─ API Gateway → Lambda → DynamoDB
                      └─ terminal dashboard · live map · history browser
```

Everything is stored: latitude, longitude, signal confidence, status, timestamps, raw encrypted payload, device identity. Nothing is thrown away. Records auto-expire after 1 year.

---

## Supported hardware

| Device | Chip | Battery life (estimate) | Status |
|--------|------|------------------------|--------|
| Adafruit Feather nRF52840 Express | nRF52840 | ~10–14 days (1000mAh LiPo) | ✅ Supported |
| Seeed XIAO nRF52840 | nRF52840 | ~35–60 days (1000mAh LiPo) | 🔜 Coming soon |
| Adafruit Feather nRF52840 Sense | nRF52840 | ~10–14 days (1000mAh LiPo) | 🔜 Coming soon |
| Nordic nRF52840 DK | nRF52840 | — (dev board) | 🔜 Coming soon |
| ESP32 (via BLE) | ESP32 | ~3–5 days (1000mAh LiPo) | 🔜 Coming soon |

Battery estimates assume continuous BLE advertising at the default interval with a dedicated LiPo. Actual life varies with board regulator efficiency and LiPo capacity.

---

## Requirements

- macOS 11+
- Supported hardware (see above)
- Apple ID with SMS 2FA
- AWS account ([free tier](https://aws.amazon.com/free/) — effectively $0/month at normal polling rates)
- Docker Desktop
- Python 3.10+
- Homebrew

---

## Quickstart

```bash
git clone https://github.com/joshwakelin/bleeper
cd bleeper
bash scripts/setup.sh
```

`setup.sh` handles everything: dependencies, Docker, AWS deployment, key generation, firmware flashing, and Apple authentication. After it completes, open the menu anytime with:

```bash
bash scripts/menu.sh
```

---

## Menu

```
  🛰  bleeper
  Apple Find My → AWS tracker

  Status
  ────────────────────────────────────────
  poller    ● running
  anisette  ● running
  last seen ● lat=11.567677 lon=92.238931
  Device plugged in
  ────────────────────────────────────────
  board   ● Feather nRF52840 Express
  serial  27AB9CA6CE3D8042
  key     ● baggy

  Actions
  [1]  Start / stop poller
  [2]  Terminal dashboard
  [3]  Live map  (opens in browser · runs in background)
  [4]  View poller logs
  [5]  Keys  (generate · link · delete · rename)
  [6]  Reflash firmware
  [7]  Deploy / update AWS
  [8]  Setup
  [Q]  Quit
```

---

## Key management

bleeper uses named EC key pairs on the same curve Apple's Find My protocol uses. Each key is bound one-to-one to a physical device by USB serial number.

```
Keys  (generate · link · delete · rename)
────────────────────────────────────────
[1]  keys
     ● plugged in   Feather nRF52840 Express   27AB9CA6CE3D…
[2]  wallet
     ● linked       Feather nRF52840 Express   A1B2C3D4E5F6…
[3]  bike
     ● no device linked
```

- **Generate** — creates a new named key pair, ready to be assigned
- **Link** — binds a plugged-in Feather to a key by USB serial; enforces one-to-one
- **Delete** — removes the key locally and purges all DynamoDB history for that device
- **Rename** — renames the key everywhere (keys.json, devices.json, trackers.json)

---

## Viewer

### Terminal dashboard
```bash
bash scripts/view.sh
```
Live table of all trackers with coordinates, address, confidence, and age. Paginated history browser with grouped stays and full ping-level drill-down.

### Live map
```bash
bash scripts/view.sh --map
# or [3] from the menu
```
Opens `http://localhost:7474`, a Leaflet map that auto-refreshes every 30 seconds. History panel shows clustered stays with individual ping expansion, toggle visibility per group, and signal strength on hover.

---

## How location clustering works

Raw pings from the same physical location are grouped into **stays**:
- Points within **200m** of the group anchor are merged into one stay
- Breaking the radius starts a new group, returning to the same spot later starts a fresh stay, never merges with the old one
- Each stay shows as a scaled circle on the map (radius proportional to ping count), or a small dot for single pings
- Expanding a stay replaces its circle with individual ping dots at exact coordinates

---

## Project structure

```
bleeper/
│
├── poller/
│   ├── poller.py             # Polls Apple API → posts to AWS
│   ├── cluster.py            # Location clustering into stays
│   ├── generate_keys.py      # EC key pair generation
│   ├── keys.json             # Your key pairs (gitignored — back these up)
│   ├── devices.json          # USB serial → key bindings
│   ├── session.json          # Apple session (gitignored)
│   └── requirements.txt
│
├── aws/
│   └── lambda/
│       └── lambda_handler.py # Receives + deduplicates + stores location records
│
├── viewer/
│   ├── view.py               # Terminal dashboard + history browser
│   ├── trackers.json         # Auto-generated from keys.json
│   └── map/
│       ├── server.py         # Local HTTP server for the map
│       └── index.html        # Leaflet map UI
│
├── scripts/
│   ├── menu.sh               # Main menu (start here)
│   ├── setup.sh              # One-time setup
│   ├── deploy.sh             # Deploy / update AWS infrastructure
│   ├── flash.sh              # Flash firmware to a connected Feather
│   ├── start.sh              # Start the poller (foreground / background)
│   ├── view.sh               # Launch terminal dashboard or map
│   └── install_service.sh    # Run poller as a launchd background service
│
├── logs/                     # Gitignored
├── .env                      # Your config (gitignored)
├── .env.example              # Config template
└── .gitignore
```

---

## Configuration

`.env` is created automatically by `setup.sh`. All values are set by the scripts — you rarely need to edit this manually.

| Variable | Default | Description |
|----------|---------|-------------|
| `AWS_ENDPOINT` | — | Set by `deploy.sh` |
| `AWS_REGION` | `us-east-1` | AWS region |
| `POLL_INTERVAL` | `60` | Seconds between Apple API polls |
| `KEYS_FILE` | `poller/keys.json` | Path to your key pairs |
| `ANISETTE_URL` | `http://localhost:6969` | Local anisette server |
| `VENV_DIR` | `.venv` | Python virtual environment path |

---

## DynamoDB schema

Every location report stored contains:

| Field | Description |
|-------|-------------|
| `device_name` | Tracker name (partition key) |
| `sort_key` | Unix timestamp string (sort key) |
| `latitude` / `longitude` | Decimal degrees |
| `confidence` | Apple signal confidence 0–3 |
| `status` | Device status byte |
| `timestamp_iso` | ISO 8601 timestamp |
| `timestamp_unix` | Unix timestamp |
| `timestamp_raw` | Apple Cocoa epoch |
| `poll_time` | When your Mac fetched it |
| `ingested_at` | When Lambda stored it |
| `adv_key_hex` | Advertisement key (hex) |
| `raw_payload_b64` | Full encrypted Apple payload |
| `record_id` | UUID per record |
| `ttl` | Auto-expires after 1 year |

---

## AWS cost

At the default 60-second poll interval with 1–3 trackers, monthly AWS cost is effectively **$0**. DynamoDB on-demand pricing at ~45,000 writes/month works out to roughly $0.00006. Lambda and API Gateway invocations are well within free tier.

---

## Run as a background service

The poller runs in the background automatically when started from the menu. To install it as a persistent launchd service that survives reboots:

```bash
bash scripts/install_service.sh

# Remove
bash scripts/install_service.sh remove
```

Note: the Mac must stay awake for polling to continue. Use `caffeinate` or a Raspberry Pi for true 24/7 operation. We're working on a AWS-based poller that runs on the server, or an option to do so.

---

## Security

- `keys.json` contains your private keys — **never commit or share this file. Keep backups.**
- `session.json` contains your Apple session — treat it like a password
- Your Apple ID credentials are used only to generate `session.json` locally and never leave your machine
- The anisette server runs entirely on your machine
- AWS IAM role is scoped to only the specific DynamoDB table

---

## How it works

Apple's Find My network operates silently on every iPhone. Each iPhone broadcasts encrypted BLE packets and, when it detects a compatible advertisement, uploads an encrypted location report to Apple's servers. The device being tracked never communicates with Apple directly — nearby iPhones do it automatically.

bleeper:
1. Generates a valid EC key pair on SECP224R1 (Apple's curve)
2. Embeds the public key advertisement bytes into BLE firmware on the nRF52840
3. Uses a local [anisette server](https://github.com/dadoum/anisette-v3-server) to authenticate with Apple without needing a macOS SDK
4. Polls Apple's `acsnservice/fetch` endpoint (the same one OpenHaystack uses)
5. Decrypts reports locally with your private key
6. Deduplicates and stores everything in DynamoDB via Lambda

---

## Credits

- [OpenHaystack](https://github.com/seemoo-lab/openhaystack) — TU Darmstadt, reverse engineering of Apple's Find My protocol
- [anisette-v3-server](https://github.com/dadoum/anisette-v3-server) — Apple auth header generation
- [pypush](https://github.com/beeper/pypush) — Apple SRP authentication
- [findmy](https://github.com/malmeloo/findmy.py) — Python Find My library

---

## License

MIT
