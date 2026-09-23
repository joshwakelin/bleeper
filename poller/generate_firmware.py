#!/usr/bin/env python3
"""
poller/generate_firmware.py
Generates Arduino firmware for nRF52840 that dual-advertises on
Apple Find My and/or Google FMDN simultaneously.

Called by flash.sh with the device name and enabled networks.
"""

import base64, hashlib, json, os, sys
from pathlib import Path

SKETCH_TEMPLATE = '''
#include <bluefruit.h>

// bleeper :: firmware for '{device_name}'
// Networks: {networks_label}

{apple_key_decl}
{google_key_decl}

#define APPLE_ENABLED  {apple_enabled}
#define GOOGLE_ENABLED {google_enabled}

void blinkLed(int pin, int n, int on_ms, int off_ms) {{
  for (int i = 0; i < n; i++) {{
    digitalWrite(pin, LOW);  delay(on_ms);
    digitalWrite(pin, HIGH); delay(off_ms);
  }}
}}

// Apple Find My payload: 0x1e=30 bytes, manufacturer specific (0xff), Apple (0x004c)
// Format: len type company_lo company_hi offline_finding_type len status [22 payload bytes] hint
static uint8_t apple_adv_payload[31] = {{
  0x1e, 0xff, 0x4c, 0x00, 0x12, 0x19, 0x00,
  0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
  0x00, 0x00,
}};

// ── Global advertising state ────────────────────────────────────────────────
#if GOOGLE_ENABLED
static uint8_t google_adv_payload[29] = {{
  0x02, 0x01, 0x06,             // Flags AD (LE General, no BR/EDR)
  0x19,                         // Length (25: type + uuid + frame + eid + hashed_flags)
  0x16,                         // AD type: Service Data
  0xAA, 0xFE,                   // Service UUID 0xFEAA (little-endian)
  0x41,                         // FMDN frame type
  0,0,0,0,0,0,0,0,0,0,          // EID bytes 0-9
  0,0,0,0,0,0,0,0,0,0,          // EID bytes 10-19
  0x00,                         // hashed_flags (always 0x00 for static EID)
}};
#endif

#if APPLE_ENABLED
static ble_gap_addr_t apple_addr;

void startAppleAdv() {{
  Bluefruit.Advertising.stop();
  delay(10);

  // Apple requires a specific MAC address derived from the key
  Bluefruit.setAddr(&apple_addr);

  Bluefruit.Advertising.setData(apple_adv_payload, sizeof(apple_adv_payload));
  Bluefruit.Advertising.setType(BLE_GAP_ADV_TYPE_NONCONNECTABLE_NONSCANNABLE_UNDIRECTED);
  Bluefruit.Advertising.setInterval(160, 160);  // 100ms
  Bluefruit.Advertising.setFastTimeout(0);
  Bluefruit.Advertising.start(0);
  Serial.println("Switched to: Apple Find My");
}}
#endif

#if GOOGLE_ENABLED
void startGoogleAdv() {{
  Bluefruit.Advertising.stop();
  delay(10);

  // Google FMDN: EID in payload identifies the device, not the MAC.
  // Use FAST interval (100ms) during our short window so many broadcasts go out —
  // maximizes the chance an infrequent Android background scan catches one.
  // (Zephyr uses 2s for always-on power saving, but we only advertise Google
  //  in short bursts, so fast is better here.)
  Bluefruit.Advertising.setData(google_adv_payload, sizeof(google_adv_payload));
  Bluefruit.Advertising.setType(BLE_GAP_ADV_TYPE_NONCONNECTABLE_NONSCANNABLE_UNDIRECTED);
  Bluefruit.Advertising.setInterval(160, 160);  // 100ms — fast burst
  Bluefruit.Advertising.setFastTimeout(0);
  Bluefruit.Advertising.start(0);
  Serial.println("Switched to: Google FMDN");
}}
#endif

void setup() {{
  Serial.begin(115200);
  delay(500);
  pinMode(LED_RED,  OUTPUT); digitalWrite(LED_RED,  HIGH);
  pinMode(LED_BLUE, OUTPUT); digitalWrite(LED_BLUE, HIGH);
  Serial.println("=== bleeper :: {device_name} ===");
  blinkLed(LED_RED, 3, 200, 200);

  Bluefruit.begin();
  Bluefruit.setTxPower(8);
  Bluefruit.setName("");

#if APPLE_ENABLED
  memcpy(&apple_adv_payload[7], &APPLE_ADV_KEY[6], 22);
  apple_adv_payload[29] = APPLE_ADV_KEY[0] >> 6;

  apple_addr.addr_type = BLE_GAP_ADDR_TYPE_RANDOM_STATIC;
  apple_addr.addr[0] = APPLE_ADV_KEY[5];
  apple_addr.addr[1] = APPLE_ADV_KEY[4];
  apple_addr.addr[2] = APPLE_ADV_KEY[3];
  apple_addr.addr[3] = APPLE_ADV_KEY[2];
  apple_addr.addr[4] = APPLE_ADV_KEY[1];
  apple_addr.addr[5] = APPLE_ADV_KEY[0] | 0xC0;
  Serial.println("Apple Find My: key loaded.");
#endif

#if GOOGLE_ENABLED
  memcpy(&google_adv_payload[8], GOOGLE_EID_KEY, 20);
  Serial.println("Google FMDN: key loaded.");
#endif

  // Start with Apple advertising first (if enabled), else Google
#if APPLE_ENABLED
  startAppleAdv();
#elif GOOGLE_ENABLED
  startGoogleAdv();
#endif

  Serial.println("Running.");
}}

// ── Time-share advertising between Apple and Google ──────────────────────────
// Apple:  20s on, then Google: 10s on, repeat
// Rationale: Apple needs higher frequency; Google uses 2s interval so 10s = 5 broadcasts
#if APPLE_ENABLED && GOOGLE_ENABLED
// Short alternation so infrequent Android background scans still catch Google.
// Google's opportunistic scans are rare; long Apple blocks would starve Google.
// 5s each = balanced 50/50 airtime, short enough that any scan window overlaps both.
// Android background scanner runs a 5s cycle (0.5s active, 4.5s rest).
// To guarantee an Android scan overlaps a Google window, Google must appear
// frequently — not one long window every 30s. 3s Google every 11s means an
// Android scan cycle almost always catches a Google burst.
// Google at 100ms interval = 30 broadcasts per 3s window (plenty for a 0.5s scan).
// Apple still gets ~73% airtime (8s of every 11s) — stays dense for iPhones.
#define APPLE_ADV_MS   8000    // Apple: 8s (majority airtime, dense iPhone net)
#define GOOGLE_ADV_MS  3000    // Google: 3s fast burst, frequent enough to catch Android scans
static uint32_t lastSwitch = 0;
static bool onApple = true;
#endif

// ── Battery monitoring ───────────────────────────────────────────────────────
float readBatteryVoltage() {{
  // Enable the voltage divider (some Feather revisions need this)
  #ifdef PIN_VBAT_ENABLE
  pinMode(PIN_VBAT_ENABLE, OUTPUT);
  digitalWrite(PIN_VBAT_ENABLE, LOW);  // Active low on newer Feathers
  delay(1);
  #endif

  // Read raw ADC — PIN_VBAT uses a 1/2 voltage divider
  float raw = analogRead(PIN_VBAT);
  float voltage = raw * 3.6f / 1024.0f * 2.0f;  // 3.6V ref, 10-bit, x2 divider

  #ifdef PIN_VBAT_ENABLE
  digitalWrite(PIN_VBAT_ENABLE, HIGH);  // Disable divider to save power
  #endif

  return voltage;
}}

int batteryPercent(float voltage) {{
  if (voltage < 3.0f) return -1;   // No battery / unplugged
  if (voltage > 4.2f) return 100;  // Charging / full
  return (int)(((voltage - 3.0f) / (4.2f - 3.0f)) * 100.0f);
}}

static uint32_t lastBatteryReport = 0;

// ── Non-blocking LED heartbeat state ──────────────────────────────────────────
// IMPORTANT: loop() must never block for long stretches. A blocking delay()
// here starves how promptly the USB stack gets serviced, which can make the
// host's "touch 1200" DFU-mode trigger unreliable during reflashing (the
// currently-running firmware has to notice and respond to that signal
// promptly). Everything below uses millis()-based non-blocking timing so
// loop() returns quickly and repeatedly, keeping USB servicing responsive.
static uint32_t ledPhaseStart = 0;
static int ledPhaseStep = 0;         // which blink step we're in
static bool ledIsLow = false;
static int cachedBatteryPct = -1;    // updated every 30s, read cheaply elsewhere

void loop() {{
  uint32_t nowMs = millis();

#if APPLE_ENABLED && GOOGLE_ENABLED
  uint32_t elapsed = nowMs - lastSwitch;
  if (onApple && elapsed >= APPLE_ADV_MS) {{
    startGoogleAdv();
    onApple = false;
    lastSwitch = nowMs;
  }} else if (!onApple && elapsed >= GOOGLE_ADV_MS) {{
    startAppleAdv();
    onApple = true;
    lastSwitch = nowMs;
  }}
#endif

  // Battery report every 30 seconds (analogRead is fast, not blocking)
  if (nowMs - lastBatteryReport > 30000) {{
    float v = readBatteryVoltage();
    cachedBatteryPct = batteryPercent(v);
    if (cachedBatteryPct < 0) {{
      Serial.println("Battery: not detected (USB only)");
    }} else {{
      Serial.print("Battery: ");
      Serial.print(v, 2);
      Serial.print("V  ");
      Serial.print(cachedBatteryPct);
      Serial.println("%");
    }}
    lastBatteryReport = nowMs;
  }}

  // Non-blocking heartbeat LED. Low battery = rapid triple blink pattern,
  // normal = single slow blink — same visual result as before, but built
  // from short millis()-timed steps instead of long delay() calls so
  // loop() keeps returning control frequently.
  bool lowBatt = (cachedBatteryPct >= 0 && cachedBatteryPct < 15);

  if (lowBatt) {{
    // Pattern: (80ms low, 80ms high) x3, then 760ms high (rest)
    static const uint16_t steps[] = {{80, 80, 80, 80, 80, 80, 760}};
    const int numSteps = 7;
    if (nowMs - ledPhaseStart >= steps[ledPhaseStep]) {{
      ledPhaseStart = nowMs;
      ledPhaseStep = (ledPhaseStep + 1) % numSteps;
      ledIsLow = (ledPhaseStep % 2 == 0) && (ledPhaseStep < 6);
      digitalWrite(LED_BLUE, ledIsLow ? LOW : HIGH);
    }}
  }} else {{
    // Pattern: 80ms low, 920ms high
    static const uint16_t steps[] = {{80, 920}};
    if (nowMs - ledPhaseStart >= steps[ledPhaseStep % 2]) {{
      ledPhaseStart = nowMs;
      ledPhaseStep = (ledPhaseStep + 1) % 2;
      digitalWrite(LED_BLUE, (ledPhaseStep == 1) ? LOW : HIGH);
    }}
  }}
}}
'''

def generate(device_name: str, keys_file: str, networks: list[str], out_dir: str) -> str:
    """
    Generate sketch for device_name with given networks enabled.
    networks: list containing 'apple', 'google', or both.
    Returns path to the .ino file.
    """
    keys = json.loads(Path(keys_file).read_text())
    if not isinstance(keys, list):
        keys = [keys]

    key = next((k for k in keys if k.get("name") == device_name), None)
    if not key:
        raise ValueError(f"Key '{device_name}' not found in {keys_file}")

    apple_enabled = "apple" in networks
    google_enabled = "google" in networks
    networks_label = " + ".join(
        (["Apple Find My"] if apple_enabled else []) +
        (["Google FMDN"] if google_enabled else [])
    ) or "none"

    # Apple key bytes
    if apple_enabled:
        adv_hex = key.get("adv_key_hex", "")
        apple_bytes = ", ".join(f"0x{adv_hex[i:i+2]}" for i in range(0, len(adv_hex), 2))
        apple_key_decl = f"static const uint8_t APPLE_ADV_KEY[] = {{ {apple_bytes} }};"
    else:
        apple_key_decl = "// Apple Find My disabled"

    # Google EID — use the provisioned EID from google_provision.py
    # Falls back to SHA256 of private key if not yet provisioned
    if google_enabled:
        google_eid_hex = key.get("google_eid_hex", "")
        if google_eid_hex:
            eid_bytes = bytes.fromhex(google_eid_hex)[:20]
            source = "provisioned"
        else:
            priv_b64   = key.get("private_key", "")
            priv_bytes = base64.b64decode(priv_b64) if priv_b64 else b"\x00" * 28
            eid_bytes  = hashlib.sha256(priv_bytes).digest()[:20]
            source = "derived (run google_provision.py for real EID)"
        google_bytes     = ", ".join(f"0x{b:02x}" for b in eid_bytes)
        google_key_decl  = f"// Google EID source: {source}\n"
        google_key_decl += f"static const uint8_t GOOGLE_EID_KEY[] = {{ {google_bytes} }};"
    else:
        google_key_decl = "// Google FMDN disabled"


    sketch = SKETCH_TEMPLATE.format(
        device_name   = device_name,
        networks_label= networks_label,
        apple_key_decl= apple_key_decl,
        google_key_decl=google_key_decl,
        apple_enabled = "1" if apple_enabled else "0",
        google_enabled= "1" if google_enabled else "0",
    )

    sketch_dir  = Path(out_dir) / device_name
    sketch_dir.mkdir(parents=True, exist_ok=True)
    ino_path = sketch_dir / f"{device_name}.ino"
    ino_path.write_text(sketch)

    return str(ino_path)


if __name__ == "__main__":
    import argparse
    p = argparse.ArgumentParser()
    p.add_argument("device_name")
    p.add_argument("--keys-file", default="poller/keys.json")
    p.add_argument("--networks", nargs="+", default=["apple", "google"])
    p.add_argument("--out-dir", default=os.path.expanduser("~/.bleeper/sketches"))
    args = p.parse_args()

    path = generate(args.device_name, args.keys_file, args.networks, args.out_dir)
    print(f"Sketch written: {path}")