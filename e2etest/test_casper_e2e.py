"""End-to-end test: copy built Casper.app into an ephemeral VM, complete onboarding, and dictate into TextEdit."""

from __future__ import annotations

import re
import time
from pathlib import Path

from tart_vm import TartVM

GUEST_DIR = Path(__file__).parent / "guest"
CASPER_BUNDLE_ID = "io.jeph.Casper"
TEXTEDIT_BUNDLE_ID = "com.apple.TextEdit"
MIC_UID = "io.jeph.CasperTestMic.Device"
SHM_PATH = "/tmp/casper_test_mic.shm"

VOICE_MODEL_LABEL = "Parakeet Ultra"
VOICE_MODEL_ID = "parakeet-ultra-coreml"
LANGUAGE_MODEL_LABEL = "Qwen3 1.7B"
LANGUAGE_MODEL_ID = "Qwen3-1.7B-4bit"


def _normalize(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", text.lower()).strip()


def _install_guest_tools(vm: TartVM) -> None:
    """Compile the virtual mic driver and Swift AX helper inside the ephemeral VM."""
    vm.write_file("/tmp/vmic/mic.c", (GUEST_DIR / "mic.c").read_bytes())
    vm.write_file("/tmp/vmic/Info.plist", (GUEST_DIR / "Info.plist").read_bytes())
    vm.write_file("/tmp/casper-ax.swift", (GUEST_DIR / "ax.swift").read_bytes())

    vm.exec(
        """
set -euo pipefail
mkdir -p /tmp/vmic/CasperTestMic.driver/Contents/MacOS
clang -Wall -Wextra -Werror -bundle -O2 \
  -framework CoreFoundation -framework CoreAudio \
  /tmp/vmic/mic.c -o /tmp/vmic/CasperTestMic.driver/Contents/MacOS/CasperTestMic
cp /tmp/vmic/Info.plist /tmp/vmic/CasperTestMic.driver/Contents/Info.plist
codesign --force --sign - /tmp/vmic/CasperTestMic.driver

echo admin | sudo -S rm -rf /Library/Audio/Plug-Ins/HAL/CasperTestMic.driver
echo admin | sudo -S cp -R /tmp/vmic/CasperTestMic.driver /Library/Audio/Plug-Ins/HAL/
echo admin | sudo -S chown -R root:wheel /Library/Audio/Plug-Ins/HAL/CasperTestMic.driver
echo admin | sudo -S killall coreaudiod

swiftc -O /tmp/casper-ax.swift -o /tmp/casper-ax

for _ in $(seq 1 15); do
  if /tmp/casper-ax set-default-input io.jeph.CasperTestMic.Device 2>/dev/null; then
    exit 0
  fi
  sleep 0.5
done
echo "CasperTestMic device did not appear after coreaudiod restart" >&2
exit 1
""",
        timeout=90,
    )


def _grant_accessibility_tcc(vm: TartVM) -> None:
    """Pre-grant Accessibility and PostEvent for Casper in the VM's TCC database."""
    vm.exec(
        f"""
set -euo pipefail
for svc in kTCCServiceAccessibility kTCCServicePostEvent; do
  echo admin | sudo -S sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" \
    "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, indirect_object_code_identity, flags, last_modified) VALUES ('$svc', '{CASPER_BUNDLE_ID}', 0, 2, 0, 1, NULL, NULL, 0, 'UNUSED', NULL, NULL, CAST(strftime('%s','now') AS INTEGER));"
done
echo admin | sudo -S pkill -9 tccd || true
sleep 1
""",
        timeout=30,
    )


def _prepare_speech_pcm(vm: TartVM, phrase: str) -> int:
    """Synthesize speech with macOS `say` and stage 48 kHz mono Float32 PCM in shared memory."""
    out = vm.exec_text(
        f"""
set -euo pipefail
say -o /tmp/e2e_speech.aiff {phrase!r}
afconvert -f caff -d LEF32@48000 -c 1 /tmp/e2e_speech.aiff /tmp/e2e_speech.caf
python3 - <<'PY'
import mmap, struct

data = open("/tmp/e2e_speech.caf", "rb").read()
idx = data.index(b"data")
chunk_size = struct.unpack(">q", data[idx + 4 : idx + 12])[0]
pcm = data[idx + 16 : idx + 12 + chunk_size] if chunk_size > 0 else data[idx + 16 :]

# Pad with 0.5s leading and 0.5s trailing silence at 48 kHz mono Float32.
pad = b"\\x00" * (4 * 24000)
full = pad + pcm + pad
total_frames = len(full) // 4

with open("{SHM_PATH}", "r+b") as f:
    mm = mmap.mmap(f.fileno(), 16 * 1024 * 1024)
    mm.seek(0)
    mm.write(struct.pack("<QQQQ", 0, 0, 0, 0))
    mm.seek(32)
    mm.write(full)
    mm.seek(0)
    mm.write(struct.pack("<QQQQ", 1, 0, 0, 0))
    mm.close()

print(total_frames)
PY
""",
        timeout=30,
    )
    return int(out.splitlines()[-1].strip())


def _wait_for_models_downloaded(vm: TartVM, *, timeout: float = 300.0) -> None:
    deadline = time.monotonic() + timeout
    speech = ""
    llm = ""
    while time.monotonic() < deadline:
        speech = vm.exec_text(
            f"defaults read {CASPER_BUNDLE_ID} activeSpeechModel 2>/dev/null || true"
        )
        llm = vm.exec_text(
            f"defaults read {CASPER_BUNDLE_ID} activeLanguageModel 2>/dev/null || true"
        )
        if speech == VOICE_MODEL_ID and llm == LANGUAGE_MODEL_ID:
            return
        time.sleep(2.0)
    raise TimeoutError(
        f"Models did not finish downloading within {timeout:.0f}s "
        f"(activeSpeechModel={speech!r}, activeLanguageModel={llm!r})"
    )


def _wait_for_models_loaded(vm: TartVM, *, timeout: float = 60.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        logs = vm.exec_text(
            'log show --last 5m --predicate \'subsystem == "io.jeph.Casper" AND category == "ModelLoader"\' '
            "--info --style compact 2>/dev/null || true"
        )
        if f"Loaded {VOICE_MODEL_ID}" in logs and f"Loaded {LANGUAGE_MODEL_ID}" in logs:
            return
        time.sleep(1.5)
    raise TimeoutError(
        f"Models did not finish loading into memory within {timeout:.0f}s"
    )


def test_setup_and_dictate(app_path: Path, vm: TartVM) -> None:
    # 1. Build virtual mic and Accessibility helper in the fresh VM.
    _install_guest_tools(vm)

    # 2. Copy the built Casper.app directly into the VM's /Applications.
    vm.copy_app(app_path, "/Applications/Casper.app")

    # 3. Pre-grant Accessibility in TCC before launching Casper, then launch.
    _grant_accessibility_tcc(vm)
    vm.exec("open -a /Applications/Casper.app")

    # 4. Walk through all 5 onboarding steps.
    win = "Welcome to Casper"
    vm.exec(f'/tmp/casper-ax wait-step {CASPER_BUNDLE_ID} "{win}" "Step 1 of 5" 30')
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Get Started"')

    vm.exec(f'/tmp/casper-ax wait-step {CASPER_BUNDLE_ID} "{win}" "Step 2 of 5"')
    vm.exec(
        f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "{VOICE_MODEL_LABEL}"'
    )
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Continue"')

    vm.exec(f'/tmp/casper-ax wait-step {CASPER_BUNDLE_ID} "{win}" "Step 3 of 5"')
    vm.exec(
        f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "{LANGUAGE_MODEL_LABEL}"'
    )
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Continue"')

    # Step 4: Accessibility is pre-granted; click real Microphone Allow Access + macOS prompt.
    vm.exec(f'/tmp/casper-ax wait-step {CASPER_BUNDLE_ID} "{win}" "Step 4 of 5"')
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Allow Access"')
    vm.exec('/tmp/casper-ax allow-dialog "Allow" 15')
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Continue" 20')

    # Step 5: Wait for both models to finish downloading, then finish onboarding.
    vm.exec(f'/tmp/casper-ax wait-step {CASPER_BUNDLE_ID} "{win}" "Step 5 of 5"')
    _wait_for_models_downloaded(vm)
    vm.exec(f'/tmp/casper-ax click-button {CASPER_BUNDLE_ID} "{win}" "Finish"')
    assert vm.exec_text(f"defaults read {CASPER_BUNDLE_ID} hasCompletedSetup") == "1"

    # Wait for both Parakeet and Qwen3 to load into memory before dictating.
    _wait_for_models_loaded(vm)

    # 5. Stage synthetic speech audio, open TextEdit, and dictate via Option+Space.
    expected_phrase = "The quick brown fox jumps over the lazy dog."
    total_frames = _prepare_speech_pcm(vm, expected_phrase)

    vm.exec(
        "rm -f /tmp/dictation.txt && touch /tmp/dictation.txt && open -a TextEdit /tmp/dictation.txt"
    )
    deadline = time.monotonic() + 15.0
    while time.monotonic() < deadline:
        if (
            vm.exec(
                f"/tmp/casper-ax read-text {TEXTEDIT_BUNDLE_ID}", check=False
            ).returncode
            == 0
        ):
            break
        time.sleep(0.5)

    vm.exec(
        f"/tmp/casper-ax dictate {TEXTEDIT_BUNDLE_ID} {SHM_PATH} {total_frames}",
        timeout=60,
    )

    # 6. Poll TextEdit until Casper pastes the refined transcription.
    pasted = ""
    deadline = time.monotonic() + 30.0
    while time.monotonic() < deadline:
        pasted = vm.exec_text(f"/tmp/casper-ax read-text {TEXTEDIT_BUNDLE_ID}")
        if pasted:
            break
        time.sleep(0.5)

    assert pasted, "Casper did not paste any text into TextEdit within 30s"
    assert _normalize(pasted) == _normalize(expected_phrase), (
        f"Unexpected dictation output: {pasted!r}"
    )

    # Verify Casper recorded the dictation in its history DB and ran MLX refinement.
    history = vm.exec_text(
        'sqlite3 "$HOME/Library/Application Support/Casper/History.sqlite" '
        '"SELECT text, app FROM dictation ORDER BY id DESC LIMIT 1;"'
    )
    assert TEXTEDIT_BUNDLE_ID in history, (
        f"Expected TextEdit target in history DB, got: {history!r}"
    )
    assert _normalize(expected_phrase) in _normalize(history)

    dictation_logs = vm.exec_text(
        'log show --last 2m --predicate \'subsystem == "io.jeph.Casper" AND category == "Dictation"\' '
        "--info --style compact"
    )
    assert "Refined the transcript" in dictation_logs, (
        f"Expected MLX refinement log, got:\n{dictation_logs}"
    )
