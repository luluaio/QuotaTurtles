# QuotaTurtles

> Sorry, I'm broke. 🥲 I can't afford the **Apple Developer Program**, so **installation takes a few extra steps**.

QuotaTurtles brings your AI coding tools to the Mac desktop as tiny animated turtles. 🐢 See how much quota each account has left, when it resets, and whether the agent is working. Click a turtle for details, or open the menu bar icon to manage them all.

Each account has its own status. Working turtles stay awake and can keep working from the nest if you send them home. Idle turtles can fall asleep. When an account runs out of quota, its turtle becomes an egg until the quota resets.

QuotaTurtles supports English and Simplified Chinese. It follows the system language by default, and you can change it in settings.

## English walkthrough

https://github.com/user-attachments/assets/35ea2e44-ded6-47e4-b02e-7f0fd032bf52

[Download the full video in 1080p](https://github.com/luluaio/QuotaTurtles/releases/download/v0.1.0/QuotaTurtles-EN-Grok-DJ-Full.mp4)

## Install 0.1.0

Download the [universal macOS ZIP](https://github.com/luluaio/QuotaTurtles/releases/download/v0.1.0/QuotaTurtles-0.1.0-macOS-universal-preview.zip), unzip it, and drag **QuotaTurtles.app** into **Applications**. The app and its bundled screen saver support Apple Silicon and Intel on macOS 14 or later. You can install the ZIP without Xcode.

This preview uses ad hoc signing and has yet to be notarized by Apple. Gatekeeper may block the first launch. After verifying the download against the SHA-256 file on the release page, try opening the app and check whether **System Settings → Privacy & Security** offers **Open Anyway**. A managed Mac may require administrator approval. You can also build the app from source.

On first launch, click the turtle in the menu bar to open settings. To read Gemini desktop usage limits or keep turtles away from text fields, allow QuotaTurtles under **System Settings → Privacy & Security → Accessibility**. Then open **Usage limits** in the Gemini app. Grant this permission separately on each Mac where you use these features.

## Build from source

Use an Apple Silicon or Intel Mac running macOS 14 or later with the Xcode Command Line Tools.

```bash
xcode-select --install
git clone https://github.com/luluaio/QuotaTurtles.git
cd QuotaTurtles
./scripts/build_app.sh --install
open /Applications/QuotaTurtles.app
```

The script makes a release build and packages the app and screen saver in `dist/`. By default it creates or reuses the local self-signed certificate **QuotaTurtles Local Dev**, signs with its fingerprint, and verifies the signature. macOS may ask you to authorize signing on the first run. The script limits access to the temporary signing key to `codesign`. If you already have an untrusted certificate with the same name, verify its fingerprint before running `./scripts/setup_signing_cert.sh --trust-existing SHA1`. Set `QUOTATURTLES_SIGN_IDENTITY` to use an existing, trusted signing identity.

When moving from an ad hoc build to a locally signed build, you may need to grant Accessibility permission again. Keep the signing certificate, its private key, and the installation path for future local updates. Use `codesign -dr - /Applications/QuotaTurtles.app` to check the app's designated requirement before and after a reinstall. For a temporary build, run `ALLOW_ADHOC=1 ./scripts/build_app.sh` without `--install`.

To build and open the app without installing it, run:

```bash
./scripts/build_app.sh
open dist/QuotaTurtles.app
```

Use the installed app bundle for launch at login. QuotaTurtles runs from the menu bar without a Dock icon.

## What the turtles show

The turtles live in a transparent, click-through overlay, so you can continue using the windows underneath. Shell colors identify providers. Codex is orange, Antigravity purple, Gemini blue, Grok nearly black, xAI cyan, Grok Bot pink, and custom providers green.

The bar shows the percentage of quota remaining. It is green above 50%, yellow from 20% through 50%, and red below 20%. Each account shows its tightest quota window by default. You can switch to one turtle per window.

At zero quota, the turtle becomes an egg in the nest with a live countdown such as `⏳ Respawns in 3h 12m`. It hops when its quota resets. If the data goes stale or a request fails, the turtle turns gray and shows a question mark.

## Menu and settings

Click the turtle in the menu bar to see each account's remaining quota, reset time, and last refresh. The menu also lets you refresh now, show or hide the turtles, switch quota window views, open settings, or quit.

Settings live in `~/Library/Application Support/QuotaTurtles/config.json`. Tokens are stored in `secrets.json` in the same directory with file permissions set to `600`. The app keeps full tokens out of its interface and logs.

- The default refresh interval is 60 seconds.
- Proxy settings are blank by default. A shortcut fills in `http://127.0.0.1:7897` for Clash. Requests to `127.0.0.1` bypass the proxy.
- You can disable each provider or individual account.
- QuotaTurtles reads the Codex, Gemini, and Grok CLI login files in place. If a token expires, sign in again with the relevant CLI. Antigravity tokens from **Add account** are saved in QuotaTurtles' own `secrets.json` and are refreshed there.

## Add accounts

**Codex.** QuotaTurtles looks for `auth.json` in `~/.codex*` directories and in `~/.config/codex`. You can add more home directories, such as `~/.codex_alt`, in settings. It calls the same usage endpoint as the Codex CLI's `/status`, `GET https://chatgpt.com/backend-api/wham/usage`, with bearer authorization and the `ChatGPT-Account-Id` header. If the token expires, run `codex` again to sign in.

**Antigravity.** QuotaTurtles can use your existing `agy` or Antigravity login. Choose **Add account** and select another Google account in your browser to add it. OAuth client settings can come from your local Antigravity installation, settings, or the `ANTIGRAVITY_OAUTH_CLIENT_ID` and `ANTIGRAVITY_OAUTH_CLIENT_SECRET` environment variables. It checks `retrieveUserQuotaSummary` first, then falls back to `retrieveUserQuota` and `fetchAvailableModels`. Gemini and Claude/GPT models have separate five-hour and weekly windows.

**Gemini.** The desktop usage reader uses macOS Accessibility and the **Usage limits** settings page. The CLI integration reads `~/.gemini/oauth_creds.json` and supports additional `GEMINI_CLI_HOME` directories. If a consumer Gemini CLI account has migrated to Antigravity, use the Antigravity integration. Workspace and Code Assist Standard accounts can still use the CLI integration. Sign in through Gemini CLI to renew its credentials.

**Grok.** QuotaTurtles reads `~/.grok/auth.json` and queries `https://cli-chat-proxy.grok.com/v1/billing?format=credits`. You can also enter a SuperGrok token in settings. Run `grok login` when your CLI token expires.

**xAI.** Use a Management API key and Team ID from the xAI console. Prepaid credit balances arrive as negative cents, so `"-1000"` represents $10 in credit. The turtle's bar is full at $20 by default. You can change that display scale in settings.

**Grok Bot and custom providers.** Supply your own quota data as described in [Manual JSON](#manual-json).

**CodexBar fallback.** This is off by default. If you enable it and have `codexbar` installed, QuotaTurtles can run `codexbar usage --json --provider <id> --all-accounts` when a provider's direct request fails.

The quota request formats draw on the public documentation of [CodexBar](https://github.com/steipete/CodexBar) and [tinybar](https://github.com/ThiloReintjes/tinybar). Both projects are MIT-licensed. QuotaTurtles implements its own integrations.

## Manual JSON

Place `*.json` files in `~/Library/Application Support/QuotaTurtles/manual/`. QuotaTurtles creates a placeholder `grok-bot.json` on first run. Its turtle stays gray until you supply real values. The display updates when a file changes.

```json
{
  "provider": "Grok Bot",
  "providerId": "grok-bot",
  "account": "default",
  "accountId": "default",
  "plan": null,
  "windows": [
    {
      "id": "weekly",
      "name": "Weekly",
      "remainingPercent": 40,
      "usedPercent": null,
      "resetsAt": "2026-12-08T00:00:00Z",
      "credits": null
    }
  ],
  "updatedAt": "2026-12-01T07:00:00Z",
  "error": null,
  "note": "Replace these example values with current quota data."
}
```

`remainingPercent` ranges from 0 to 100. If you provide only `usedPercent`, QuotaTurtles calculates the remainder as `100 - usedPercent`. For `resetsAt` and `updatedAt`, use ISO 8601 timestamps or Unix seconds. A stale `updatedAt` or a populated `error` marks the data unavailable. The default stale threshold is six hours. Set `provider` to the name of the tool you want to display.

## Quota reminders

When a weekly or monthly reset is near and plenty of quota remains, the turtle displays a reminder and sends a macOS notification. By default, it reminds you 24 hours before reset with at least 40% remaining, then again six hours before reset with at least 25% remaining.

You can change both thresholds in settings. Each tier fires once per quota window and reset. Reminders apply to weekly and monthly windows. Use the menu to mute a turtle's reminders until its next reset.

## Agent handoffs

When one agent hands a task to another, its turtle walks over and delivers a message. Agents can queue up to brief the same worker, and a worker can delegate to another agent in turn. Custom providers get a green turtle with the name you supply.

The event types are `delegate` for a handoff, `working` for starting work, `done` for completion, `failed` for failure, and `chat` for a message without movement.

```json
{
  "type": "delegate",
  "from": { "provider": "Antigravity", "account": "work" },
  "to": { "provider": "Codex", "account": "alice" },
  "text": "Add the missing tests",
  "ts": "2026-12-01T07:00:00Z"
}
```

Use a provider ID such as `codex`, `antigravity`, `gemini`, `grok`, `grok-bot`, `xai`, `claude`, or `cursor`, or supply your own. Set `account` to the matching account label. Omitting it selects that provider's first turtle.

### Send events

QuotaTurtles accepts events locally through either of these routes.

1. Drop a `*.json` file in `~/Library/Application Support/QuotaTurtles/events/`. QuotaTurtles removes it after processing or renames it with a `.json.bad` extension if parsing fails.
2. Send the JSON payload to `POST http://127.0.0.1:47823/event`. The endpoint listens on the loopback interface.

The event script tries HTTP first and then writes a file. It works with the Bash 3.2 bundled with macOS.

```bash
./scripts/quotaturtles-event --type delegate \
  --from 'Antigravity:work' --to 'Codex:alice' --text 'Add the missing tests'

./scripts/quotaturtles-event --type delegate \
  --from 'Codex:alice' --to 'Gemini:bob' --text 'Try another model'

./scripts/quotaturtles-event --type working --to 'Claude Code:main' --text 'Updating the menu'
./scripts/quotaturtles-event --type failed --to 'openclaw:main' --text 'Build failed'
```

The installed app includes the same script at `QuotaTurtles.app/Contents/Resources/quotaturtles-event`.

### Automatic activity detection

QuotaTurtles checks the process tree about every eight seconds. It uses `ps`, `proc_pidinfo`, and `proc_pidpath` to confirm parent-child relationships and executable paths, skipping shells and terminal wrappers. For example, if Codex launches `agy`, `gemini`, or `claude`, the Codex turtle can walk over to the other agent. When the worker process exits, its turtle finishes the task.

QuotaTurtles also reads the current day's Codex session logs at `~/.codex/sessions/YYYY/MM/DD/*.jsonl`. New prompts can appear in the worker turtle's speech bubble. Session completion or failure marks the end of the task. Recent changes in Antigravity's conversation or brain files under `~/.gemini/antigravity/`, or a running `agy` process, can put the Antigravity turtle to work.

You can turn off agent handoffs and idle roaming in settings.

## Development and testing

Run the app's self-test to check the provider parsers and app behavior.

```bash
/Applications/QuotaTurtles.app/Contents/MacOS/QuotaTurtles --self-test
```

With full Xcode installed, you can also run the XCTest suite with `swift test`.

## Build a universal distribution package

Run `./scripts/package_release.sh --preview` to build a universal ZIP with a SHA-256 checksum file. To build a signed and notarized release, set `QUOTATURTLES_SIGN_IDENTITY` to your Developer ID Application signing identity and `QUOTATURTLES_NOTARY_PROFILE` to your notarytool keychain profile. Then run `./scripts/package_release.sh --notarized`. The script signs both bundles, submits the app to Apple for notarization, staples the ticket, and checks the result with Gatekeeper.

## License

[MIT](LICENSE)
