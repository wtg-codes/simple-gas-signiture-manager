# Signature Manager

Single-script `curl | bash` installer for a Google Apps Script Gmail Signature Manager. Zero environment variables, zero prompts, and no local clone required for the person installing.

All four Apps Script files (`appsscript.json`, `Code.gs`, `template1.html`, and `template2.html`) are embedded directly inside [`sigman-install.sh`](./sigman-install.sh) via quoted heredocs, written to a temporary directory at runtime, pushed via the Apps Script API, and removed automatically on exit.

## Install

Run in Google Cloud Shell (or any terminal with `gcloud`, `jq`, and `curl` authenticated as a Google Workspace admin):

```bash
curl -fsSL https://raw.githubusercontent.com/wtg-codes/simple-gas-signiture-manager/main/sigman-install.sh | bash
```

## Prerequisites

- `gcloud`, `jq`, and `curl` installed
- Active Google Workspace admin account (`gcloud auth list`)
- A linked GCP billing account (`gcloud billing accounts list`)

## What It Provisions

1. Creates a new GCP project (`signature-manager-<timestamp>`) and links your billing account.
2. Enables `admin.googleapis.com`, `gmail.googleapis.com`, `iam.googleapis.com`, and `script.googleapis.com`.
3. Creates a `signature-manager` service account and generates a key for domain-wide delegation.
4. Creates a Google Sheet (`Signature Manager`) with a bound Apps Script project.
5. Pushes `appsscript.json`, `Code.gs`, `template1.html`, and `template2.html` and writes `SA_KEY_JSON`, `ADMIN_EMAIL`, and `DOMAIN` to Script Properties.

## Post-Install Manual Steps

The installer prints the exact values at the end:

1. **Authorize Domain-Wide Delegation** in the [Google Workspace Admin Console](https://admin.google.com/ac/owl/domainwidedelegation) using the printed **Client ID** and scopes:
   - `https://www.googleapis.com/auth/admin.directory.user.readonly`
   - `https://www.googleapis.com/auth/gmail.settings.basic`
2. **Initialize the Sheet**: open the printed Apps Script editor URL, run `setupSheet()` once, and approve the authorization prompt.

## Cleanup

```bash
gcloud projects delete <PROJECT_ID>
```
