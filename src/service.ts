// Service entry point for launchd (macOS), which has no EnvironmentFile= equivalent.
// Usage: node dist/service.js <server.env> <config.yaml>
// The credential file is read with the installer's strict parser and never evaluated
// as shell; its keys are placed in the environment before the gateway starts.
import { closeSync, constants, openSync, readFileSync } from 'node:fs'
import { parseServerKeys } from './scripts/install.js'

function loadCredentials(envFile: string): string[] {
  const fd = openSync(envFile, constants.O_RDONLY | constants.O_NOFOLLOW)
  try { return parseServerKeys(readFileSync(fd, 'utf8')) }
  finally { closeSync(fd) }
}

const [envFile, configPath] = process.argv.slice(2)
let keys: string[] | undefined
try {
  if (envFile && configPath && process.argv.length === 4) keys = loadCredentials(envFile)
} catch { /* reported below without file contents */ }

if (!keys) {
  console.error('Fatal: Unable to load the gateway credential file')
  process.exitCode = 1
} else {
  process.env.CC_GATEWAY_UPSTREAM_API_KEY = keys[0]
  if (keys.length > 1) process.env.CC_GATEWAY_FALLBACK_API_KEYS = JSON.stringify(keys.slice(1))
  else delete process.env.CC_GATEWAY_FALLBACK_API_KEYS
  process.argv.splice(2, process.argv.length - 2, configPath)
  await import('./index.js')
}
