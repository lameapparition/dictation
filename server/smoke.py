"""Smoke-тест: загрузка gigaam-v4-e2e-rnnt int8 на CPU + распознавание."""
import time

import onnx_asr

t0 = time.monotonic()
model = onnx_asr.load_model(
    "gigaam-v4-e2e-rnnt",
    quantization="int8",
    providers=["CPUExecutionProvider"],
)
print(f"load: {time.monotonic() - t0:.1f}s; languages: {getattr(model, 'supported_languages', None)}")

t0 = time.monotonic()
text = model.recognize("tests/example.wav")
dt = time.monotonic() - t0
print(f"recognize short: {dt:.2f}s (RTF={11.29 / dt:.1f}x)")
print("text:", text)

vad = onnx_asr.load_vad("silero-vad")
vm = model.with_vad(vad)
t0 = time.monotonic()
segments = list(vm.recognize("tests/long_example.wav"))
dt = time.monotonic() - t0
print(f"recognize long (VAD): {dt:.2f}s, segments: {len(segments)} (RTF={71.25 / dt:.1f}x)")
for s in segments[:3]:
    print(f"  [{s.start:.2f}-{s.end:.2f}] {s.text[:80]}")