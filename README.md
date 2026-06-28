# Bleeper

Bleeper (or BLEeper) allows tracking of any Bluetooth device via Apple's Find My network and store every location
report to AWS without the overhead of OpenHaystack.

```
Adafruit Feather nRF52840
  └─ BLE advertisement
       └─ nearby iPhones relay to Apple (automatic)
            └─ Bleeper polls Apple's API every 60s
                 └─ API Gateway → Lambda → DynamoDB
```

Everything stored: latitude, longitude, confidence, status, timestamps,
raw encrypted payload, device identity. Nothing thrown away.

---

## Requirements

- macOS 11+
- Adafruit Feather nRF52840 Express
- Apple ID (SMS 2FA)
- AWS account ([free tier](https://aws.amazon.com/free/) works)
- Docker Desktop
- Python 3.10+
- Homebrew

---

## Quickstart

```bash
# 1. Clone
git clone https://github.com/joshwakelin/bleeper
cd bleeper

# 2. Install everything
bash scripts/setup.sh

# 3. Deploy AWS infrastructure
bash scripts/deploy.sh

# 4. Generate your tracker key pair
python3 poller/generate_keys.py

# 5. Flash firmware to your Feather
#    See firmware/README.md

# 6. Start polling
bash scripts/start.sh
```

Location data flows into DynamoDB automatically after full setup.

---

## Project structure

```
bleeper/
│
├── poller/                   # Runs on your Mac
│   ├── poller.py             # Polls Apple → posts to AWS
│   ├── generate_keys.py      # Generates your EC key pair
│   └── requirements.txt
│
├── aws/
│   └── lambda/
│       └── lambda_handler.py # Receives + stores location records
│
├── firmware/
│   └── README.md             # How to flash the Feather
│
├── scripts/
│   ├── setup.sh              # One-time setup (deps, Docker, AWS CLI)
│   ├── deploy.sh             # Deploy/update AWS infrastructure
│   ├── start.sh              # Start the poller
│   └── install_service.sh    # Run poller as a background service
│
├── logs/                     # Gitignored log output
├── .env.example              # Config template (copy to .env)
└── .gitignore
```

---

## Configuration

All config lives in `.env` (gitignored — never committed).

```bash
cp .env.example .env
```

| Variable | Default | Description |
|----------|---------|-------------|
| `AWS_ENDPOINT` | — | Set automatically by `deploy.sh` |
| `AWS_REGION` | `us-east-1` | AWS region |
| `POLL_INTERVAL` | `60` | Seconds between Apple API polls |
| `KEYS_FILE` | `poller/keys.json` | Path to your key pair |
| `ANISETTE_URL` | `http://localhost:6969` | Local anisette server |

---

## DynamoDB record schema

Every location report stored in DynamoDB contains:

| Field | Description |
|-------|-------------|
| `device_name` | Your tracker's name (partition key) |
| `sort_key` | Unix timestamp string (sort key) |
| `latitude` / `longitude` | Decimal degrees |
| `confidence` | Apple confidence value 0–3 |
| `status` | Device status byte |
| `timestamp_iso` | ISO 8601 UTC timestamp |
| `timestamp_unix` | Unix timestamp |
| `timestamp_raw` | Apple Cocoa epoch timestamp |
| `poll_time` | When your Mac fetched it |
| `ingested_at` | When Lambda stored it |
| `adv_key_hex` | Advertisement key (device fingerprint) |
| `raw_payload_b64` | Full encrypted Apple payload |
| `record_id` | UUID per report |
| `ttl` | Auto-expires after 1 year |

---

## Run as a background service

Install the poller as a launchd service so it starts on login and
restarts automatically:

```bash
bash scripts/install_service.sh

# View logs
tail -f logs/poller.log

# Remove service
bash scripts/install_service.sh remove
```

---

## Query your data

```bash
# All records for a device
aws dynamodb query \
  --table-name findmy-locations \
  --key-condition-expression "device_name = :d" \
  --expression-attribute-values '{":d":{"S":"feather-1"}}'

# Most recent location only
aws dynamodb query \
  --table-name findmy-locations \
  --key-condition-expression "device_name = :d" \
  --expression-attribute-values '{":d":{"S":"feather-1"}}' \
  --scan-index-forward false \
  --limit 1
```

---

## How it works

Apple's Find My network works without any app on the iPhones nearby — every
iPhone automatically picks up BLE advertisements matching Apple's offline
finding format and uploads encrypted location reports to Apple's servers.

This project:
1. Generates a valid EC key pair in Apple's format
2. Embeds the public key in Zephyr firmware on the Feather
3. Uses a local [anisette server](https://github.com/dadoum/anisette-v3-server)
   to authenticate with Apple's API without needing an Apple device SDK
4. Polls Apple's `acsnservice/fetch` endpoint directly (what OpenHaystack uses!)
5. Decrypts reports locally with your private key and ships them to AWS

---

## Security notes

- `keys.json` contains your private key — **never share / upload and keep backuops**
- Your Apple ID credentials are used only to generate `session.json` locally. This is why a mac is needed.
- The anisette server runs entirely on **your** machine.
- AWS IAM role is scoped to only the specific DynamoDB table.

---

## Credits

- [OpenHaystack](https://github.com/seemoo-lab/openhaystack) — TU Darmstadt (reverse engineering of Apple's Find My protocol)
- [openhaystack-zephyr](https://github.com/koenvervloesem/openhaystack-zephyr) — Zephyr firmware
- [anisette-v3-server](https://github.com/dadoum/anisette-v3-server) — Apple auth header generation
- [pypush](https://github.com/beeper/pypush) — Apple SRP authentication

---

## License

MIT
