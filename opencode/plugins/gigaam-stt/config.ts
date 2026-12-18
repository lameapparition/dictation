import { readFile } from "node:fs/promises"
import { homedir } from "node:os"
import path from "node:path"

export type CaptureConfig = {
  ffmpegPath: string
  inputFormat: string
  input: string
  sampleRate: number
  channels: number
  maxSeconds: number
  minBytes: number
}

export type ProviderConfig = {
  type: "openai-compatible"
  endpoint: string
  model: string
  apiKeyEnv: string
  apiKeyFile: string
  language: string
  timeoutSeconds: number
}

export type OutputConfig = {
  appendTrailingSpace: boolean
}

export type GigaamSttConfig = {
  keybind: string
  configPath: string
  capture: CaptureConfig
  provider: ProviderConfig
  output: OutputConfig
}

const isMac = process.platform === "darwin"

export function defaultConfigDirectory(): string {
  const xdg = process.env.XDG_CONFIG_HOME
  return xdg !== undefined && xdg.trim().length > 0
    ? path.join(xdg, "opencode")
    : path.join(homedir(), ".config", "opencode")
}

export function defaults(): GigaamSttConfig {
  return {
    keybind: "ctrl+r",
    configPath: path.join(defaultConfigDirectory(), "gigaam-stt.json"),
    capture: {
      ffmpegPath: "ffmpeg",
      // macOS captures through avfoundation; Linux through PulseAudio (PipeWire compatible).
      inputFormat: isMac ? "avfoundation" : "pulse",
      input: isMac ? ":0" : "default",
      sampleRate: 16000,
      channels: 1,
      maxSeconds: 120,
      minBytes: 4096,
    },
    provider: {
      type: "openai-compatible",
      endpoint: "http://127.0.0.1:8100/v1/audio/transcriptions",
      model: "gigaam-v4-e2e-rnnt",
      apiKeyEnv: "",
      apiKeyFile: "",
      language: "",
      timeoutSeconds: 120,
    },
    output: {
      appendTrailingSpace: true,
    },
  }
}

const asText = (value: unknown, fallback: string): string =>
  typeof value === "string" && value.trim().length > 0 ? value.trim() : fallback

const asOptionalText = (value: unknown, fallback: string): string =>
  typeof value === "string" ? value.trim() : fallback

const asPositive = (value: unknown, fallback: number): number =>
  typeof value === "number" && Number.isFinite(value) && value > 0 ? value : fallback

const asNonNegative = (value: unknown, fallback: number): number =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : fallback

const asBoolean = (value: unknown, fallback: boolean): boolean => (typeof value === "boolean" ? value : fallback)

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
}

function resolveConfigPath(value: string, configPath: string): string {
  if (value.length === 0 || path.isAbsolute(value)) return value
  return path.join(path.dirname(configPath), value)
}

function isPrivateHost(hostname: string): boolean {
  const h = hostname.toLowerCase()
  if (["localhost", "127.0.0.1", "::1", "[::1]"].includes(h)) return true
  if (/^127\.\d+\.\d+\.\d+$/.test(h)) return true
  if (/^10\.\d+\.\d+\.\d+$/.test(h)) return true
  if (/^192\.168\.\d+\.\d+$/.test(h)) return true
  if (/^172\.(1[6-9]|2\d|3[01])\.\d+\.\d+$/.test(h)) return true
  return h.endsWith(".local")
}

export function secureEndpoint(value: string): string {
  let url: URL
  try {
    url = new URL(value)
  } catch {
    throw new Error(`Invalid STT endpoint: ${value}`)
  }
  if (url.username.length > 0 || url.password.length > 0) {
    throw new Error("STT endpoint must not include credentials")
  }
  if (url.protocol === "https:") return value
  if (url.protocol === "http:" && isPrivateHost(url.hostname)) return value
  throw new Error("STT endpoint must use HTTPS unless it points to a private/local host")
}

export async function loadConfig(options: Readonly<Record<string, any>>): Promise<GigaamSttConfig> {
  const base = defaults()
  const configPath = asText(options.configPath, base.configPath)

  let file: Record<string, unknown> = {}
  try {
    const raw = await readFile(configPath, "utf8")
    file = record(JSON.parse(raw))
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code
    if (code !== "ENOENT") {
      const message = error instanceof Error ? error.message : String(error)
      throw new Error(`Cannot parse gigaam-stt config ${configPath}: ${message}`)
    }
  }

  const capture = record(file.capture)
  const provider = record(file.provider)
  const output = record(file.output)
  const endpoint = secureEndpoint(asText(provider.endpoint, base.provider.endpoint))

  return {
    keybind: asText(options.keybind, asText(file.keybind, base.keybind)),
    configPath,
    capture: {
      ffmpegPath: asText(capture.ffmpegPath, base.capture.ffmpegPath),
      inputFormat: asText(capture.inputFormat, base.capture.inputFormat),
      input: asText(capture.input, base.capture.input),
      sampleRate: asPositive(capture.sampleRate, base.capture.sampleRate),
      channels: asPositive(capture.channels, base.capture.channels),
      maxSeconds: asNonNegative(capture.maxSeconds, base.capture.maxSeconds),
      minBytes: Math.max(44, asPositive(capture.minBytes, base.capture.minBytes)),
    },
    provider: {
      type: "openai-compatible",
      endpoint,
      model: asText(provider.model, base.provider.model),
      apiKeyEnv: asOptionalText(provider.apiKeyEnv, base.provider.apiKeyEnv),
      apiKeyFile: resolveConfigPath(asOptionalText(provider.apiKeyFile, base.provider.apiKeyFile), configPath),
      language: asOptionalText(provider.language, base.provider.language),
      timeoutSeconds: asPositive(provider.timeoutSeconds, base.provider.timeoutSeconds),
    },
    output: {
      appendTrailingSpace: asBoolean(output.appendTrailingSpace, base.output.appendTrailingSpace),
    },
  }
}