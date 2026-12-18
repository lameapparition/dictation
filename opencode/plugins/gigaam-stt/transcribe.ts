import { readFile } from "node:fs/promises"
import type { ProviderConfig } from "./config"

async function resolveApiKey(provider: ProviderConfig): Promise<string> {
  const apiKeyEnv = provider.apiKeyEnv.trim()
  if (apiKeyEnv.length > 0) {
    const value = process.env[apiKeyEnv]
    if (value === undefined || value.length === 0) {
      throw new Error(`Missing API key: environment variable ${apiKeyEnv} is not set`)
    }
    return value.trim()
  }
  const apiKeyFile = provider.apiKeyFile.trim()
  if (apiKeyFile.length === 0) return ""
  const token = (await readFile(apiKeyFile, "utf8")).trim()
  if (token.length === 0) throw new Error(`STT token file is empty: ${apiKeyFile}`)
  return token
}

export async function transcribe(provider: ProviderConfig, audioPath: string, signal?: AbortSignal): Promise<string> {
  const bytes = await readFile(audioPath)
  const form = new FormData()
  form.append("model", provider.model)
  form.append("file", new Blob([bytes], { type: "audio/wav" }), "recording.wav")
  if (provider.language.length > 0) form.append("language", provider.language)
  form.append("response_format", "json")

  const headers: Record<string, string> = { accept: "application/json" }
  const apiKey = await resolveApiKey(provider)
  if (apiKey.length > 0) headers.authorization = `Bearer ${apiKey}`

  const controller = new AbortController()
  let timedOut = false
  const timer = setTimeout(() => {
    timedOut = true
    controller.abort()
  }, provider.timeoutSeconds * 1000)
  const onAbort = () => controller.abort()
  if (signal !== undefined) {
    if (signal.aborted) controller.abort()
    else signal.addEventListener("abort", onAbort, { once: true })
  }

  let response: Response
  try {
    response = await fetch(provider.endpoint, {
      method: "POST",
      headers,
      body: form,
      signal: controller.signal,
      redirect: "error",
    })
  } catch (error) {
    if (controller.signal.aborted) {
      throw new Error(timedOut ? `Transcription timed out after ${provider.timeoutSeconds}s` : "Transcription cancelled")
    }
    throw error
  } finally {
    clearTimeout(timer)
    signal?.removeEventListener("abort", onAbort)
  }

  if (!response.ok) {
    const body = await response.text().catch(() => "")
    throw new Error(`Transcription request failed (${response.status}): ${body.slice(0, 300)}`)
  }

  let payload: unknown
  try {
    payload = await response.json()
  } catch {
    throw new Error("Transcription response is not valid JSON")
  }
  const payloadRecord =
    payload !== null && typeof payload === "object" && !Array.isArray(payload)
      ? (payload as Record<string, unknown>)
      : {}
  const text = payloadRecord.text
  if (typeof text !== "string") {
    throw new Error("Transcription response did not include text")
  }
  // Empty text is a valid outcome: the server's VAD silence gate returns ""
  // when no speech was detected (prevents hallucinated "Okay."/"Bye").
  return text.trim()
}