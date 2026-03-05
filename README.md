# Automation Vault — Free Tools

Free, production-tested PowerShell scripts for IT teams. No signup, no paywall.

These scripts are maintained by [The Automation Vault](https://automationvault.io) — a library of production-ready IT automation scripts and templates for small-to-mid IT teams.

## Scripts

### [Get-ADHealthCheck.ps1](./Get-ADHealthCheck.ps1)

Quick diagnostic script that checks your Active Directory environment and flags common issues.

**What it checks:**
- Domain controller replication status
- SYSVOL health and share accessibility
- DNS record validation
- FSMO role holder identification
- Stale computer and user accounts
- Password policy compliance
- Group Policy processing health

**Requirements:** PowerShell 5.1+, ActiveDirectory module, run from a domain-joined machine with AD read access.

```powershell
.\Get-ADHealthCheck.ps1
```

Outputs a clean HTML report with pass/fail indicators for each check.

---

### [Get-FreshserviceReport.ps1](./Get-FreshserviceReport.ps1)

Pulls ticket data from the Freshservice API and generates a weekly summary report.

**What it reports:**
- Ticket volume by category and priority
- Resolution times and SLA compliance rates
- Agent workload distribution
- Open ticket aging breakdown
- Week-over-week trend comparison

**Requirements:** PowerShell 5.1+, Freshservice API key.

```powershell
.\Get-FreshserviceReport.ps1 -ApiKey "your-api-key" -Domain "yourcompany"
```

---

## Need more automation?

These free scripts are a sample of what's in our catalog. We build production-ready PowerShell scripts for:

- **Employee onboarding/offboarding** — AD, Exchange, Entra ID, licensing
- **Patch compliance reporting** — WSUS/SCCM ring-based compliance with executive reports
- **M365 tenant hardening** — Security baselines, audit monitoring, incident response
- **Endpoint deployment** — Baseline configs, app deployment, NinjaOne policies

Browse the full catalog at **[automationvault.io](https://automationvault.io)**

## License

These scripts are free to use, modify, and distribute. If you find them useful, consider checking out our [paid tools](https://automationvault.io/#products) — they fund continued development of free resources like these.
