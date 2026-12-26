# Security & Privacy Policy

Velora is engineered from the ground up so **your voice, transcripts, and screen context never leave your Mac**.

## Auditable Privacy Guarantees

You do not have to take our word for it — every guarantee can be verified directly against the open-source code and compiled `.app` bundle:

1. **Zero Screen Recording Permission**
   Verify the embedded entitlements of the installed app:
   ```bash
   codesign -d --entitlements :- /Applications/Velora.app
   ```
   The only hardware entitlement is `com.apple.security.device.audio-input` (Microphone). Velora never takes screenshots and never requests Screen Recording access.

2. **Zero Background Network Activity**
   Verify active sockets while dictating (or run Velora in Airplane Mode):
   ```bash
   lsof -i -a -p "$(pgrep -x Velora)"
   ```
   Velora only makes explicit, user-initiated HTTPS requests in two places:
   - Downloading on-device model weights when you click **Download** in the Model Manager (with SHA-256 verification and path-traversal protection).
   - Fetching `https://github.com/0x5446/velora/releases/latest/download/appcast.xml` when you explicitly click **Check for Updates…**.

3. **Password Fields & Password Managers Always Blocked**
   Velora checks `IsSecureEventInputEnabled()`, `kAXSecureTextFieldSubrole`, and known password manager bundle IDs (1Password, Keychain Access, Bitwarden, KeePassXC, Dashlane, etc.) before reading context or recording local learning signals. Voice snippet expansions (which often contain emails, phone numbers, or booking links) are also excluded from local correction journals.

4. **Local-Only Storage**
   - Models: `~/Library/Application Support/Velora/Models/`
   - Personal dictionary, snippets & optional local history: `~/Library/Application Support/Velora/`
   - All local history can be cleared in one click from Settings, or uninstalled completely via `brew uninstall --zap velora`.

## Reporting a Vulnerability

If you discover a security or privacy issue (such as archive extraction traversal, unexpected network egress, credential/clipboard leakage, or privilege escalation):

- **Please do not open a public GitHub issue** with exploit details before a fix is available.
- Use **GitHub Private Vulnerability Reporting** (`Security` → `Report a vulnerability` on `https://github.com/0x5446/velora/security/advisories`).
- We aim to acknowledge reports within 48 hours and ship a verified fix promptly.
