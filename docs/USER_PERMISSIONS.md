# Giving a new user download permissions

The app gates the download button behind the `offline_play` permission, which lives in the user's **Firebase Auth custom claims** (project `music-app-e8267`). Available permissions:

| Permission | Grants |
|---|---|
| `offline_play` | Download songs for offline playback |
| `suggest_playlists` | Suggest playlists |

There is no console UI for custom claims — they are set with the Firebase Admin SDK. Use **Option A** (script) until the server's `/admin` endpoints are properly guarded.

---

## Step 1 — The user signs in

Have the new user install the app and sign in with Google. This creates their Firebase Auth user automatically. (You can verify they exist in Firebase Console → Authentication → Users.)

## Step 2 — Get their UID

Firebase Console → **Authentication → Users** → click the user → copy the **UID** (e.g. `xK3f...9Qw`).

## Step 3 — Set the custom claim (Option A: one-time script, recommended)

### 3.1. Get a service account key (once)

1. Google Cloud Console → **IAM & Admin → Service Accounts** (or Firebase Console → Project settings → Service accounts → *Generate new private key*).
2. Create/download the JSON key and keep it private (never commit it).

### 3.2. Run the script

```bash
npm install firebase-admin --no-save   # once, in any temp folder
export GOOGLE_APPLICATION_CREDENTIALS=/path/to/service-account.json
node -e '
const admin = require("firebase-admin");
admin.initializeApp({ credential: admin.credential.applicationDefault() });
const uid = process.argv[1];
admin.auth().setCustomUserClaims(uid, {
  permissions: ["offline_play", "suggest_playlists"],
}).then(() => admin.auth().getUser(uid).then(u => {
  console.log("claims:", JSON.stringify(u.customClaims));
  process.exit(0);
})).catch(e => { console.error(e.message); process.exit(1); });
' <THE_UID>
```

To grant only downloads, use `["offline_play"]`. To revoke, set `permissions: []` (claims are replaced wholesale, not merged).

## Step 3 — Alternative (Option B: server endpoint — NOT safe yet)

The server exposes:

```
POST   /admin/users/:uid/permissions     body: { "permission": "offline_play" }
DELETE /admin/users/:uid/permissions/:permission
```

⚠️ **These endpoints currently have no auth guard in production** (the `AdminGuard` class exists but is never applied to `AdminController`). Until that's fixed, do not expose them and prefer Option A.

## Step 4 — User refreshes their token

Custom claims only appear in **newly issued** ID tokens. The app refreshes permissions on start, so the user just needs to:

- force-close and reopen the app, or
- sign out and sign back in.

The download button (padlock icon on the player) should now be enabled. If not, sign out/in again — the token may still be cached for up to an hour.

---

## Quick reference

```bash
# Grant
node set-permissions.js <uid>            # with permissions: ["offline_play", ...]

# Check current claims
export GOOGLE_APPLICATION_CREDENTIALS=... && node -e '
const a=require("firebase-admin");a.initializeApp({credential:a.credential.applicationDefault()});
a.auth().getUser(process.argv[1]).then(u=>console.log(u.customClaims))' <uid>
```
