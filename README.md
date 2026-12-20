# Paper Swing Trader (NSE — Cloud via GitHub Actions)

Runs automatically in the cloud on **GitHub Actions** (even when your laptop is completely off) every **weekday (Mon–Fri) at 6:00 PM IST** (`12:30 UTC`).

- **Live Dashboard:** [journal.md](./journal.md)
- **Trade Ledger:** [ledger.csv](./ledger.csv)
- **Strategy Settings:** [config.json](./config.json)
- **Universe:** Official Nifty 50 + Nifty Midcap 50 ([watchlist.csv](./watchlist.csv))
- **Scanner Script:** [scanner.ps1](./scanner.ps1) (cross-platform: Windows PowerShell 5.1 & Linux `pwsh` 7, zero external dependencies)

## One-Time Cloud Setup (2 minutes)

1. Go to **https://github.com/new** and create an **empty Private repository** (e.g., `paper-swing-trader` — do **not** check "Add README").
2. Push this folder to GitHub:
   ```powershell
   cd "C:\Users\MADHAVAN\.gemini\antigravity\scratch\paper-swing-trader"
   git remote add origin https://github.com/<YOUR-USERNAME>/paper-swing-trader.git
   git push -u origin main
   ```
3. Open your new repo on GitHub → **Actions** tab → confirm workflows are enabled.
4. Click **Paper Swing Trader (Daily NSE Check)** → **Run workflow** once to test it immediately in the cloud.

After that, it runs automatically every weekday at **6:00 PM IST** (GitHub cron can run a few minutes past the exact hour under load), updates `journal.md`, `ledger.csv`, and `scans/`, and posts each day's summary to the Actions run page. You can check it anytime from the **GitHub mobile app** or browser.

> *Educational paper-trading simulation only — not SEBI-registered investment advice.*
