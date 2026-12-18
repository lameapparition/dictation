"""Smoke-тест: загрузка gigaam-v4-e2e-rnnt int8 на CPU + распознавание."""
import time
import wave

import onnx_asr


def wav_duration(path: str) -> float:
    with wave.open(path, "rb") as wf:
        return wf.getnframes() / float(wf.getframerate())


t0 = time.monotonic()
model = onnx_asr.load_model(
    "gigaam-v4-e2e-rnnt",
    quantization="int8",
    providers=["CPUExecutionProvider"],
)
print(f"load: {time.monotonic() - t0:.1f}s; languages: {getattr(model, 'supported_languages', None)}")

short_s = wav_duration("tests/example.wav")
t0 = time.monotonic()
text = model.recognize("tests/example.wav")
dt = time.monotonic() - t0
print(f"recognize short: {dt:.2f}s (RTF={short_s / dt:.1f}x)")
print("text:", text)

long_s = wav_duration("tests/long_example.wav")
vad = onnx_asr.load_vad("silero-vad")
vm = model.with_vad(vad)
t0 = time.monotonic()
segments = list(vm.recognize("tests/long_example.wav"))
dt = time.monotonic() - t0
print(f"recognize long (VAD): {dt:.2f}s, segments: {len(segments)} (RTF={long_s / dt:.1f}x)")
for s in segments[:3]:
    print(f"  [{s.start:.2f}-{s.end:.2f}] {s.text[:80]}")
