# Publishing to GitHub

Step-by-step for pushing this repo to your own GitHub account.

Audience: **you, the project owner**. This is not user-facing.

---

## 1. One-time GitHub setup

If you've never pushed to GitHub from this machine before:

### 1.1 — Install Git

**Windows:** download from [git-scm.com](https://git-scm.com/download/win), default install options.

**Verify:**
```powershell
git --version
```

### 1.2 — Configure your identity

```powershell
git config --global user.name  "Your Name"
git config --global user.email "your-email@example.com"
```

### 1.3 — Authenticate with GitHub

GitHub no longer accepts passwords for `git push`. Two options:

**Option A — Personal Access Token (simplest):**

1. GitHub → Settings → Developer settings → Personal access tokens → Tokens (classic) → **Generate new token (classic)**
2. Name: `local-machine`, Scopes: tick **`repo`**, click Generate
3. Copy the token (starts with `ghp_…`). You'll use it as your password on first push.

**Option B — SSH key:**

```powershell
ssh-keygen -t ed25519 -C "your-email@example.com"
# press Enter for defaults
Get-Content $HOME\.ssh\id_ed25519.pub | Set-Clipboard
```

Then GitHub → Settings → SSH and GPG keys → **New SSH key** → paste.

---

## 2. Create the GitHub repository

1. Open [github.com/new](https://github.com/new) in your browser.
2. Fill in:
   - **Repository name:** `openvpn-control-center` (or whatever)
   - **Description:** *Self-hosted OpenVPN management with live dashboards, per-user remote control, audit logging — built as a ZeroTier alternative.*
   - **Visibility:** Public (or Private if you prefer)
   - **Initialize:** **leave all checkboxes UNCHECKED** (no README, no .gitignore, no LICENSE — we already have those)
3. Click **Create repository**.
4. On the next page, copy the HTTPS URL — looks like `https://github.com/NetSecShyam/openvpn-control-center.git`.

---

## 3. Verify what will be committed (security check)

Before pushing, make sure no secrets are about to be uploaded. The
`.gitignore` already blocks them, but quick double-check:

```powershell
cd C:\Users\shyam.kumar\Documents\Vpn\Openvpn
git init
git add -A
git status
```

Look at the file list. **You should NOT see** any of:
- `*.key` (private keys)
- `*.crt` (certificates)
- `*.ovpn` (client profiles — contain embedded secrets)
- `users.db` / `auth.txt` (credential files)
- `*.htpasswd` (dashboard credentials)
- `*.pem` / `dh.pem` / `ta.key`
- `*.log` files
- `vpn-snapshot-*.txt` (diagnostic dumps from your real server)
- `state.json` (agent state)

**Should be safe to push:**
- All `.sh`, `.py`, `.html` files (the scripts and dashboards)
- `.md` documentation files
- `LICENSE`, `.gitignore`, `requirements.txt`
- `deploy.sh`
- `docs/*.html` and `docs/*.pdf`

If you see anything you shouldn't, stop immediately:

```powershell
git rm --cached --force "path/to/sensitive-file"
# then edit .gitignore to include the pattern, and try git add -A again
```

---

## 4. Push it

```powershell
cd C:\Users\shyam.kumar\Documents\Vpn\Openvpn

# Initialize (if you haven't already)
git init
git branch -M main

# Add everything (respecting .gitignore)
git add -A
git commit -m "Initial commit — Enterprise OpenVPN Control Center"

# Connect to GitHub and push
git remote add origin https://github.com/NetSecShyam/openvpn-control-center.git
git push -u origin main
```

When it prompts for credentials:
- **Username:** your GitHub username
- **Password:** paste the **Personal Access Token** from step 1.3 (NOT your GitHub password)

You should see something like:

```
Counting objects: 45, done.
Delta compression using up to 8 threads.
Compressing objects: 100% (39/39), done.
Writing objects: 100% (45/45), 287.43 KiB | 4.92 MiB/s, done.
Total 45 (delta 5), reused 0 (delta 0)
To https://github.com/NetSecShyam/openvpn-control-center.git
 * [new branch]      main -> main
Branch 'main' set up to track remote branch 'main' from 'origin'.
```

---

## 5. Verify on GitHub

Refresh your repo page. You should see:

- `README.md` rendered as the front page with the architecture diagram
- The folder structure (`server/`, `client/`, `dashboards/`, `legacy-fixes/`, `docs/`)
- The MD docs as clickable files
- The `deploy.sh` highlighted at top level
- License showing as MIT in the right sidebar

---

## 6. Polish the repo's GitHub face

These are optional but make the project look professional.

### 6.1 — Set the "About" sidebar

Repo page → ⚙️ icon next to **About** in the right sidebar:

| Field | Suggested value |
|---|---|
| Description | `Self-hosted OpenVPN management with live dashboards, per-user remote control, on-demand speed tests, and full audit logging — built as a free, in-house alternative to ZeroTier.` |
| Website | leave blank or link to a personal page |
| Topics | `openvpn` `vpn` `aws` `dashboard` `network-monitoring` `bash` `python` `nginx` `ubuntu` `self-hosted` `enterprise` |
| Check | "Releases", "Packages" — leave **unchecked** unless you actively use them |

### 6.2 — Add a screenshot section to README

Take screenshots of your two dashboards (with real data redacted), save
them as `docs/screenshots/live-monitor.png` and
`docs/screenshots/control-center.png`. Add a Screenshots section to
README.md:

```markdown
## Screenshots

| Live Monitor | Control Center |
|---|---|
| ![Live Monitor](docs/screenshots/live-monitor.png) | ![Control Center](docs/screenshots/control-center.png) |
```

Then `git add docs/screenshots/`, `git commit -m "Add screenshots"`,
`git push`.

### 6.3 — Pin the repo to your profile

GitHub profile page → "Customize your pins" → tick this repo. Shows up
prominently when recruiters / colleagues look at your profile.

### 6.4 — Add a GitHub release

Once you're confident the code is stable:

1. Repo page → Releases → Create a new release
2. Tag: `v1.0.0`, Title: `v1.0 — Initial public release`
3. Description: brief changelog and what works
4. Publish

---

## 7. Ongoing — pushing future changes

Whenever you edit something locally:

```powershell
cd C:\Users\shyam.kumar\Documents\Vpn\Openvpn
git status                                  # see what changed
git add <file>                              # or:  git add -A
git commit -m "Fix XYZ"                     # short description in imperative mood
git push
```

### Common commit-message patterns

```
Add dashboard search feature
Fix Windows idle disconnect (TLS reneg)
Update INSTALL.md for Ubuntu 24.04
Bump max-clients default to 1500
Refactor vpn-agent.sh detect_vpn_unit
Remove compression from server.conf for performance
```

Keep messages short and present-tense — `Fix X`, not `Fixed X`.

---

## 8. If something goes wrong on push

### "Remote contains work that you do not have locally"

You initialized the GitHub repo with a README/license. Pull first:

```powershell
git pull origin main --rebase --allow-unrelated-histories
git push
```

### Accidentally committed a secret

```powershell
# Remove the file from the next commit (still on disk)
git rm --cached path/to/secret.key
echo "secret.key" >> .gitignore
git add .gitignore
git commit -m "Remove secret.key from tracking"
git push
```

If the secret was already pushed to GitHub, **rotate it immediately**
(generate new cert / change password) — assume it's been scraped. Then
purge from history with [git-filter-repo](https://github.com/newren/git-filter-repo).

### Forgot the PAT

Regenerate it: GitHub → Settings → Developer settings → Personal access
tokens → revoke old one → generate new one. Update Windows Credential
Manager if it cached the old one.

---

## 9. After publishing — share it

- **LinkedIn** — short post with one screenshot and the repo link
- **CV** — see the project description bullets from earlier in the conversation
- **Reddit r/selfhosted** — community loves OpenVPN alternatives to ZeroTier/Tailscale
- **Hacker News (Show HN)** — "Show HN: Self-hosted ZeroTier alternative built on OpenVPN" — best for Tuesday morning US time

---

## TL;DR

```powershell
cd C:\Users\shyam.kumar\Documents\Vpn\Openvpn
git init
git branch -M main
git add -A
git commit -m "Initial commit — Enterprise OpenVPN Control Center"
git remote add origin https://github.com/NetSecShyam/openvpn-control-center.git
git push -u origin main
```

That's the whole thing. Five commands.
