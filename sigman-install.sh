#!/usr/bin/env bash
set -euo pipefail

umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. Preflight & auto-detect account from Cloud Shell / gcloud
for cmd in gcloud jq curl; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: missing required command: $cmd" >&2; exit 1; }
done

ADMIN="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' | head -1)"
[ -n "$ADMIN" ] || { echo "ERROR: no active gcloud account. Run: gcloud auth login" >&2; exit 1; }
DOMAIN="${ADMIN#*@}"

BILLING="$(gcloud billing accounts list --format='value(name)' --limit=1 2>/dev/null | sed 's|billingAccounts/||' || true)"
[ -n "$BILLING" ] || { echo "ERROR: no billing account found." >&2; exit 1; }

echo "==> Account: $ADMIN ($DOMAIN)"

# 2. Write embedded GAS files into temp dir (deleted automatically on EXIT)
cat > "$WORK/appsscript.json" <<'__SIGMAN_EOF__'
{
  "timeZone": "America/New_York",
  "dependencies": {},
  "exceptionLogging": "STACKDRIVER",
  "runtimeVersion": "V8",
  "oauthScopes": [
    "https://www.googleapis.com/auth/spreadsheets.currentonly",
    "https://www.googleapis.com/auth/script.external_request",
    "https://www.googleapis.com/auth/script.container.ui"
  ]
}
__SIGMAN_EOF__

cat > "$WORK/Code.gs" <<'__SIGMAN_EOF__'
// ============================================================
// Signature Manager — Pure Apps Script Backend
// ============================================================

const CONFIG_SHEET = 'Config';
const SIGNATURE_SHEET = 'Signature';
const TEMPLATE_NAMES = ['template1', 'template2'];

// ---------- config ----------

function getConfig_() {
  const props = PropertiesService.getScriptProperties();
  const keyJson = props.getProperty('SA_KEY_JSON');
  const adminEmail = props.getProperty('ADMIN_EMAIL');
  const domain = props.getProperty('DOMAIN');

  if (!keyJson) throw new Error('Missing SA_KEY_JSON in Script Properties.');
  if (!adminEmail) throw new Error('Missing ADMIN_EMAIL in Script Properties.');

  const key = JSON.parse(keyJson);
  return {
    saEmail: key.client_email,
    keyJson: keyJson,
    adminEmail: adminEmail,
    domain: domain || adminEmail.split('@')[1]
  };
}

// ---------- JWT + token ----------

function signJwt_(saEmail, keyJson, scopes, subject) {
  const key = JSON.parse(keyJson);
  const header = { alg: 'RS256', typ: 'JWT' };
  const now = Math.floor(Date.now() / 1000);
  const claim = {
    iss: saEmail,
    scope: scopes.join(' '),
    aud: 'https://oauth2.googleapis.com/token',
    sub: subject,
    iat: now,
    exp: now + 3600
  };

  const unsigned = Utilities.base64EncodeWebSafe(JSON.stringify(header)) + '.' +
                   Utilities.base64EncodeWebSafe(JSON.stringify(claim));
  const sig = Utilities.base64EncodeWebSafe(
    Utilities.computeRsaSha256Signature(unsigned, key.private_key)
  );
  return unsigned + '.' + sig;
}

function getAccessToken_(scopes, subject) {
  const cfg = getConfig_();
  const jwt = signJwt_(cfg.saEmail, cfg.keyJson, scopes, subject);
  const resp = UrlFetchApp.fetch('https://oauth2.googleapis.com/token', {
    method: 'post',
    payload: {
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: jwt
    },
    muteHttpExceptions: true
  });
  const data = JSON.parse(resp.getContentText());
  if (!data.access_token) {
    throw new Error('Token exchange failed: ' + resp.getContentText());
  }
  return data.access_token;
}

// ---------- API helpers ----------

function adminFetch_(path, subject) {
  const cfg = getConfig_();
  const token = getAccessToken_(
    ['https://www.googleapis.com/auth/admin.directory.user.readonly'],
    subject || cfg.adminEmail
  );
  const resp = UrlFetchApp.fetch('https://admin.googleapis.com' + path, {
    headers: { Authorization: 'Bearer ' + token },
    muteHttpExceptions: true
  });
  if (resp.getResponseCode() !== 200) {
    throw new Error('Admin API ' + resp.getResponseCode() + ': ' + resp.getContentText());
  }
  return JSON.parse(resp.getContentText());
}

function gmailFetch_(path, method, payload, subject) {
  const cfg = getConfig_();
  const token = getAccessToken_(
    ['https://www.googleapis.com/auth/gmail.settings.basic'],
    subject || cfg.adminEmail
  );
  const opts = {
    method: method || 'get',
    headers: { Authorization: 'Bearer ' + token },
    muteHttpExceptions: true
  };
  if (payload) {
    opts.contentType = 'application/json';
    opts.payload = JSON.stringify(payload);
  }
  const resp = UrlFetchApp.fetch('https://gmail.googleapis.com' + path, opts);
  if (resp.getResponseCode() !== 200) {
    throw new Error('Gmail API ' + resp.getResponseCode() + ': ' + resp.getContentText());
  }
  return JSON.parse(resp.getContentText());
}

// ---------- templates ----------

function getTemplateHtml_(name) {
  return HtmlService.createHtmlOutputFromFile(name).getContent();
}

function escapeHtml_(s) {
  return String(s || '')
    .replace(/&/g, '\u0026amp;')
    .replace(/</g, '\u0026lt;')
    .replace(/>/g, '\u0026gt;')
    .replace(/"/g, '\u0026quot;')
    .replace(/'/g, '\u0026#39;');
}

function renderTemplate_(html, data) {
  // Inverted sections {{^key}}...{{/key}}
  html = html.replace(/\{\{\^(\w+)\}\}([\s\S]*?)\{\{\/\1\}\}/g, function (m, key, body) {
    return data[key] ? '' : body;
  });
  // Normal sections {{#key}}...{{/key}}
  html = html.replace(/\{\{#(\w+)\}\}([\s\S]*?)\{\{\/\1\}\}/g, function (m, key, body) {
    return data[key] ? body : '';
  });
  // Substitutions {{key}}
  html = html.replace(/\{\{(\w+)\}\}/g, function (m, key) {
    return data[key] != null ? String(data[key]) : '';
  });
  return html;
}

// ---------- sheet setup ----------

function setupSheet() {
  const ss = SpreadsheetApp.getActive();
  let cfg = ss.getSheetByName(CONFIG_SHEET) || ss.insertSheet(CONFIG_SHEET);
  let sig = ss.getSheetByName(SIGNATURE_SHEET) || ss.insertSheet(SIGNATURE_SHEET);

  cfg.clear();
  cfg.getRange('A1:B3').setValues([
    ['Key', 'Value'],
    ['Domain', getConfig_().domain],
    ['Admin Email', getConfig_().adminEmail]
  ]);
  cfg.getRange('A1:B1').setFontWeight('bold');

  sig.clear();
  sig.getRange('A1').setValue('Signature Manager').setFontWeight('bold').setFontSize(14);
  sig.getRange('A2:B10').setValues([
    ['Email', ''],
    ['Template', TEMPLATE_NAMES[0]],
    ['Full Name', ''],
    ['Title', ''],
    ['Phone', ''],
    ['Company', ''],
    ['Website', ''],
    ['Address', ''],
    ['Pronouns', '']
  ]);
  sig.getRange('A2:A10').setFontWeight('bold');
  sig.setColumnWidth(1, 140);
  sig.setColumnWidth(2, 320);

  refreshTemplateList();

  const def = ss.getSheetByName('Sheet1');
  if (def) ss.deleteSheet(def);

  SpreadsheetApp.getUi().alert('Setup complete. Fill in the form and use Signature Manager → Apply Signature.');
}

function refreshTemplateList() {
  const ss = SpreadsheetApp.getActive();
  const sig = ss.getSheetByName(SIGNATURE_SHEET);
  if (!sig) return;

  const rule = SpreadsheetApp.newDataValidation()
    .requireValueInList(TEMPLATE_NAMES, true)
    .setAllowInvalid(false)
    .build();
  sig.getRange('B3').setDataValidation(rule);
  if (TEMPLATE_NAMES.indexOf(sig.getRange('B3').getValue()) === -1) {
    sig.getRange('B3').setValue(TEMPLATE_NAMES[0]);
  }
}

// ---------- menu ----------

function onOpen() {
  SpreadsheetApp.getUi()
    .createMenu('Signature Manager')
    .addItem('Apply Signature', 'applySignature')
    .addItem('Clear Form', 'clearForm')
    .addItem('Refresh Templates', 'refreshTemplateList')
    .addToUi();
}

// ---------- actions ----------

function clearForm() {
  const sig = SpreadsheetApp.getActive().getSheetByName(SIGNATURE_SHEET);
  if (!sig) return;
  sig.getRange('B2').setValue('');
  sig.getRange('B4:B10').setValue('');
}

function applySignature() {
  const sig = SpreadsheetApp.getActive().getSheetByName(SIGNATURE_SHEET);
  const ui = SpreadsheetApp.getUi();
  if (!sig) {
    ui.alert('Run setupSheet() first.');
    return;
  }

  const email = String(sig.getRange('B2').getValue()).trim();
  const templateName = String(sig.getRange('B3').getValue()).trim();
  if (!email) { ui.alert('Enter an email address in B2.'); return; }
  if (!templateName) { ui.alert('Select a template in B3 first.'); return; }

  const answer = ui.alert(
    'Apply signature?',
    'This will replace the Gmail signature for ' + email + '. Continue?',
    ui.ButtonSet.YES_NO
  );
  if (answer !== ui.Button.YES) return;

  try {
    // Directory lookup runs as cfg.adminEmail (admin subject) — admin can read any user's entry
    const user = adminFetch_('/admin/directory/v1/users/' + encodeURIComponent(email));
    const fullName = user.name && user.name.fullName ? user.name.fullName : '';

    const html = getTemplateHtml_(templateName);
    const data = {
      fullName: escapeHtml_(sig.getRange('B4').getValue() || fullName),
      title:    escapeHtml_(sig.getRange('B5').getValue()),
      phone:    escapeHtml_(sig.getRange('B6').getValue()),
      company:  escapeHtml_(sig.getRange('B7').getValue()),
      website:  escapeHtml_(sig.getRange('B8').getValue()),
      address:  escapeHtml_(sig.getRange('B9').getValue()),
      pronouns: escapeHtml_(sig.getRange('B10').getValue()),
      email:    escapeHtml_(email)
    };

    const rendered = renderTemplate_(html, data);

    // Gmail API requires impersonating the target user (subject = email)
    gmailFetch_(
      '/gmail/v1/users/' + encodeURIComponent(email) + '/settings/sendAs/' + encodeURIComponent(email),
      'patch',
      { signature: rendered },
      email
    );

    ui.alert('Signature applied for ' + email + '.');
  } catch (e) {
    ui.alert('Error: ' + e.message);
  }
}
__SIGMAN_EOF__

cat > "$WORK/template1.html" <<'__SIGMAN_EOF__'
<table cellpadding="0" cellspacing="0" border="0" style="font-family:Arial,sans-serif;font-size:13px;color:#333;">
  <tr>
    <td style="padding-right:16px;border-right:2px solid #1a73e8;">
      <strong style="font-size:15px;color:#1a73e8;">{{fullName}}</strong><br>
      {{#title}}<span style="color:#666;">{{title}}</span><br>{{/title}}
      {{#company}}<span style="color:#666;">{{company}}</span>{{/company}}
    </td>
    <td style="padding-left:16px;line-height:1.6;">
      {{#phone}}<div>📞 {{phone}}</div>{{/phone}}
      {{#email}}<div>✉️ <a href="mailto:{{email}}" style="color:#1a73e8;">{{email}}</a></div>{{/email}}
      {{#website}}<div>🌐 <a href="{{website}}" style="color:#1a73e8;">{{website}}</a></div>{{/website}}
      {{#address}}<div>📍 {{address}}</div>{{/address}}
    </td>
  </tr>
</table>
__SIGMAN_EOF__

cat > "$WORK/template2.html" <<'__SIGMAN_EOF__'
<div style="font-family:Georgia,serif;font-size:13px;color:#222;line-height:1.6;">
  <p style="margin:0 0 8px;">
    <strong style="font-size:15px;">{{fullName}}</strong>{{#pronouns}} <span style="color:#888;">({{pronouns}})</span>{{/pronouns}}<br>
    {{#title}}<em>{{title}}</em>{{/title}}{{#company}} · {{company}}{{/company}}
  </p>
  <p style="margin:0;color:#555;">
    {{#phone}}{{phone}} &nbsp;|&nbsp; {{/phone}}
    {{#email}}<a href="mailto:{{email}}" style="color:#222;">{{email}}</a>{{/email}}
    {{#website}} &nbsp;|&nbsp; <a href="{{website}}" style="color:#222;">{{website}}</a>{{/website}}
  </p>
  {{#address}}<p style="margin:4px 0 0;color:#777;font-size:12px;">{{address}}</p>{{/address}}
</div>
__SIGMAN_EOF__

# 3. Provision GCP project, APIs, and service account
PID="signature-manager-$(date +%s)"
echo "==> Creating project $PID..."
gcloud projects create "$PID" --name="Signature Manager" --quiet
gcloud config set project "$PID" --quiet
gcloud billing projects link "$PID" --billing-account="$BILLING" --quiet
gcloud services enable admin.googleapis.com gmail.googleapis.com iam.googleapis.com script.googleapis.com --quiet

SA="signature-manager@${PID}.iam.gserviceaccount.com"
gcloud iam service-accounts create signature-manager --display-name="Signature Manager" --quiet
gcloud iam service-accounts keys create "$WORK/sa-key.json" --iam-account="$SA" --quiet
jq -c . "$WORK/sa-key.json" > "$WORK/sa-key.min.json"
CID="$(gcloud iam service-accounts describe "$SA" --format='value(oauth2ClientId)')"

# 4. Create bound Google Sheet + Apps Script project and push all 4 embedded files
TOK="$(gcloud auth print-access-token)"

echo "==> Creating Google Sheet..."
SHEET="$(curl -sf -X POST https://www.googleapis.com/drive/v3/files \
  -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
  -d '{"name":"Signature Manager","mimeType":"application/vnd.google-apps.spreadsheet"}' | jq -r .id)"

echo "==> Creating bound Apps Script project..."
SCRIPT="$(curl -sf -X POST https://script.googleapis.com/v1/projects \
  -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
  -d "{\"title\":\"Signature Manager\",\"parentId\":\"$SHEET\"}" | jq -r .scriptId)"

echo "==> Pushing appsscript.json, Code.gs, template1.html, template2.html..."
PAYLOAD="$(jq -n \
  --rawfile a  "$WORK/appsscript.json" \
  --rawfile c  "$WORK/Code.gs" \
  --rawfile t1 "$WORK/template1.html" \
  --rawfile t2 "$WORK/template2.html" \
  '{files:[
    {name:"appsscript",type:"JSON",source:$a},
    {name:"Code",type:"SERVER_JS",source:$c},
    {name:"template1",type:"HTML",source:$t1},
    {name:"template2",type:"HTML",source:$t2}]}')"

curl -sf -X PUT "https://script.googleapis.com/v1/projects/$SCRIPT/content" \
  -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
  -d "$PAYLOAD" >/dev/null

echo "==> Writing Script Properties..."
curl -sf -X PUT "https://script.googleapis.com/v1/projects/$SCRIPT?updateMask=scriptProperties" \
  -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
  -d "$(jq -n --arg k "$(cat "$WORK/sa-key.min.json")" --arg a "$ADMIN" --arg d "$DOMAIN" \
    '{scriptProperties:[{key:"SA_KEY_JSON",value:$k},{key:"ADMIN_EMAIL",value:$a},{key:"DOMAIN",value:$d}]}')" >/dev/null

cat <<EOF

============================================================
  Done. Two manual steps left:
============================================================

1. Authorize Domain-Wide Delegation (Admin Console):
   URL:       https://admin.google.com/ac/owl/domainwidedelegation
   Client ID: $CID
   Scopes:    https://www.googleapis.com/auth/admin.directory.user.readonly,https://www.googleapis.com/auth/gmail.settings.basic
   (Wait ~5 minutes for propagation.)

2. Run setupSheet() once from the Apps Script editor and click Allow:
   Sheet:     https://docs.google.com/spreadsheets/d/$SHEET
   Script:    https://script.google.com/d/$SCRIPT/edit

Cleanup later:
   gcloud projects delete $PID
EOF
