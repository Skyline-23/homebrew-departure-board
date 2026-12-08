Departure Board 0.7.9 fixes API-key entry and explains provider quota failures on macOS.

- Paste and select API keys with standard keyboard shortcuts in the companion app and screen-saver settings, replacing the saved-key mask cleanly.
- Trim surrounding whitespace before storing a replacement key.
- Save a key and check its connection without closing Settings.
- Show exhausted API-unit quotas separately from request counts, including the reset time supplied by RapidAPI.
- Wait until the provider quota resets instead of retrying every hour after a known quota exhaustion. Manual rechecks remain available with a short cooldown.

The macOS download is Developer ID signed and notarized. Windows 11 x64 and ARM64 remain unsigned previews with signed update feeds.
