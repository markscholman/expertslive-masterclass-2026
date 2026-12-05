# Lab 1: The Private Endpoint latency illusion

Measure TCP latency from one Australian VM to two Blob storage accounts, one in Australia East
and one in Germany West Central. Both names resolve into the same private-endpoint subnet.
Part A compares endpoint placement, Part B redirects traffic with user-defined routes, and
Part C tests whether the firewall can resolve the private Blob address.

---

## What you'll learn

A private endpoint connects a private IP in your VNet to an approved service connection.
This deployment also creates DNS zone groups and links. Read the DNS answers, the client NIC's
effective routes and the application's response to understand what happened at each layer.

## Architecture / topology

### Part A — the latency reveal (default, VPN-free)

```
                          Region A (e.g. Australia East)
   ┌──────────────────────────────────────────────────────────┐
   │  vnet-pelab 10.20.0.0/16                                   │
   │                                                            │
   │   snet-client 10.20.1.0/24      snet-pe 10.20.2.0/24       │
   │   ┌──────────────┐              ┌──────────────────────┐   │
   │   │  vm-client   │              │ pe-near-blob 10.20.2.x│──┼──► NEAR storage (Region A)
   │   │ (Ubuntu+mtr) │  ──route──►  │ pe-far-blob  10.20.2.y│──┼──► FAR  storage (Region B)
   │   └──────────────┘              └──────────────────────┘   │       e.g. Germany West Central
   │                                                            │
   │   privatelink.blob.core.windows.net  (linked)              │
   └──────────────────────────────────────────────────────────┘

   Both PEs are LOCAL NICs in snet-pe. Their data planes go to different regions.
```

See [`private-endpoint-latency-diagram.svg`](./private-endpoint-latency-diagram.svg)
for the slide-ready version (simple topology).

### Parts B/C — hub + Azure Firewall (opt-in, `DEPLOY_FIREWALL=1`)

```
   HUB  vnet-hub 10.30.0.0/16                 SPOKE  vnet-pelab 10.20.0.0/16
   ┌──────────────────────────────┐  peering  ┌──────────────────────────────┐
   │  AzureFirewallSubnet          │◄─────────►│  snet-client  10.20.1.0/24    │
   │  10.30.0.0/24                 │           │    vm-client (+ rt-client-to-fw)
   │    azfw-pelab  10.30.0.x/.y   │           │  snet-pe      10.20.2.0/24    │
   │  + firewall policy            │           │    pe-near-blob / pe-far-blob │
   └──────────────────────────────┘           └──────────────────────────────┘
   privatelink.blob...  linked to BOTH VNets (the AzFW-app-rule DNS dependency).
```

See [`private-endpoint-firewall-diagram.svg`](./private-endpoint-firewall-diagram.svg)
for the firewall-path version (the route lie and the proxy).

### Two topologies for Part A

The default **simple topology** (`main.bicep`) keeps both PEs local to the client to
keep deploy time short and cost low. An alternative **cross-region topology**
(`main-cross-region.bicep`) puts both PE NICs in the *remote* region, which produces a
more dramatic angle. Both use the same two storage regions.

| Topology | Setup | What you see |
|---|---|---|
| **Simple** (default) | Local AU VM → both PEs local → AU storage (short) and German storage (long) | Long latency despite a *local* PE — the PE NIC is local but the data plane still travels to Germany. |
| **Cross-region** (`TOPOLOGY=cross-region`) | Client in Region A (AU) → both PE NICs in Region B (DE) → AU storage (short) and DE storage (long) | Short latency (~3–5 ms) to AU storage despite a *remote* PE in Germany — the long-distance "wow". |

Cross-region is **Part A only** — Parts B/C are tied to the simple topology and the
deploy script refuses `TOPOLOGY=cross-region` together with `DEPLOY_FIREWALL=1`.

---

## Prerequisites

- **Azure CLI (`az`)** logged in to a subscription you can deploy into (`az login`).
- Permission to create a VNet, VM, public IP, 2 storage accounts, 2 private endpoints,
  and a private DNS zone (plus a hub VNet + Azure Firewall for Parts B/C).
- An **SSH key pair**. If you don't have one at `~/.ssh/id_rsa.pub`, the deploy script
  generates one for you.
- **Outbound internet** from your machine — the deploy script auto-detects your public
  IP and locks inbound SSH on the VM's NSG to just that `/32`.
- For Parts B/C you also drive the demo from your machine via SSH to the VM, so a
  working `ssh` client is needed.

There is **no VPN gateway** and no on-prem simulation — the single-client design gets
the same reveal with a fraction of the resources and deploy time.

**macOS / bash note:** the deploy/cleanup and on-VM scripts are written for stock-macOS
bash 3.2, so they run as-is on a Mac. On **Windows**, use the PowerShell 7 variants
(`deploy.ps1` / `cleanup.ps1`); native PowerShell drivers are included for Parts B/C (see [What you'll see](#what-youll-see--run-it-yourself)).

---

## Cost — read this first

Part A is **pennies per hour**. The only meaningful cost in the whole lab is **Azure
Firewall (~$1.25/hr)**, and it is **opt-in** via `DEPLOY_FIREWALL=1` — Part-A-only
attendees never pay it. Approximate pay-as-you-go rates while the lab is up:

| Resource | Qty | Rough cost |
|---|---|---|
| Client VM (Standard_B1s) | 1 | ~$0.0132 / hr |
| Standard public IP (client) | 1 | ~$0.005 / hr |
| Private endpoints | 2 | ~$0.01 / hr each + data processing |
| Storage accounts (idle) | 2 | negligible |
| Private DNS zone | 1 | negligible |
| **Azure Firewall (Standard)** *(Parts B/C only)* | 1 | **~$1.25 / hr + ~$0.016/GB processed** |
| Standard public IP (firewall) *(Parts B/C only)* | 1 | ~$0.005 / hr |

So **Part A alone is a few cents to a couple of dollars**. With the firewall on for
Parts B/C, the December 2026 Australia East retail deployment meters were **$1.25/hour Standard** and **$1.75/hour Premium**, plus data and supporting resources. Run [cleanup](#cleanup) promptly afterward so the
firewall, PEs, and public IPs stop billing.

> The firewall tier defaults to `Standard`. `Premium` (`FIREWALL_TIER=Premium`) costs
> more — stick with `Standard` unless you specifically want the Premium features.

---

## Deploy

Set `AZURE_SUBSCRIPTION_ID` to the intended subscription ID before starting. The deploy,
routing and cleanup drivers pin the subscription at startup. Keep the same value and
resource group for every command in the rehearsal. Part C requires Python 3.8+ on your
workstation, the Azure CLI firewall extension, and permissions for private container creation
and the storage account's `listServiceSas` action. It creates a private probe container in
the near account and requests short-lived, list-only access to that container.


From this lab directory. The deploy script checks prereqs, generates an SSH key if
needed, detects your public IP for the SSH NSG rule, creates the resource group, runs
the Bicep deployment, and **prints the exact next commands** (the client VM IP, both
storage FQDNs, and the ready-to-paste reveal command).

### Default (simple topology, Part A only)

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
chmod +x deploy.sh cleanup.sh
./deploy.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./deploy.ps1
```
</details>

Defaults: `near = australiaeast`, `far = germanywestcentral`. Give cloud-init ~2 minutes
after the deploy finishes to install `mtr` on the VM before you run Part A.

### Change the regions for a bigger gap

Pick a "near" region close to where you are and a "far" region on the other side of the
planet — the bigger the physical distance, the bigger the latency gap.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
LOCATION=westeurope FAR_LOCATION=australiaeast ./deploy.sh
# or
LOCATION=eastus FAR_LOCATION=southeastasia ./deploy.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./deploy.ps1 -Location westeurope -FarLocation australiaeast
# or
./deploy.ps1 -Location eastus -FarLocation southeastasia
```
</details>

### Cross-region topology (Part A only)

Client in Region A, **both PE NICs in Region B**, one storage account in each region,
cross-region VNet peering, DNS zone linked to both VNets. With default regions the AU
storage FQDN answers in ~3–5 ms even though its PE NIC lives in Germany, while the
German storage FQDN answers in ~250+ ms.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
TOPOLOGY=cross-region ./deploy.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./deploy.ps1 -Topology cross-region
```
</details>

### Add the firewall for Parts B/C

This stands up `vnet-hub` (`10.30.0.0/16`) with an `AzureFirewallSubnet`, Azure Firewall
(`azfw-pelab`) + firewall policy, bidirectional peering to `vnet-pelab`, an empty route
table `rt-client-to-fw`, and the hub DNS zone link. Adds ~5–10 min and ~$1.25/hr.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
DEPLOY_FIREWALL=1 ./deploy.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./deploy.ps1 -DeployFirewall 1
```
</details>

### Environment-variable / parameter overrides

Everything is configurable. Bash uses environment variables; PowerShell uses named
parameters (or the same env vars).

| Env var (bash) | PowerShell param | Default | Purpose |
|---|---|---|---|
| `TOPOLOGY` | `-Topology` | `simple` | `simple` or `cross-region`. Cross-region is Part A only. |
| `RG` | `-Rg` | `rg-pe-latency-lab` | Resource group name. |
| `LOCATION` | `-Location` | `australiaeast` | "Near" region: client + both PEs (simple) / just the client (cross-region). |
| `FAR_LOCATION` | `-FarLocation` | `germanywestcentral` | "Far" storage region (simple) / both PE NICs + far storage (cross-region). |
| `VM_SIZE` | `-VmSize` | `Standard_B1s` | Client VM size. |
| `ADMIN_USER` | `-AdminUser` | `azureuser` | VM admin username. |
| `SSH_KEY` | `-SshKey` | `~/.ssh/id_rsa.pub` | Public key path; generated if missing. |
| `DEPLOY_FIREWALL` | `-DeployFirewall` | `0` | `1` adds the hub + Azure Firewall for Parts B/C (simple topology only). |
| `FIREWALL_TIER` | `-FirewallTier` | `Standard` | `Standard` or `Premium`. |
| `ALLOWED_CIDR` | `-AllowedCidr` | *(auto-detected)* | Source CIDR allowed inbound SSH. Auto-detected from your public IP; set it if detection fails. |

---

## What you'll see — run it yourself

The deploy output gives you the `CLIENT_IP`, `NEAR_FQDN`, and `FAR_FQDN` you'll plug in
below. `lab-on-vm.sh` runs **on the Linux client VM** (always bash); the from-laptop
Parts B/C include both Bash and PowerShell drivers.

### Part A — the latency reveal

Run the bundled on-VM script over SSH (deploy.ps1/deploy.sh print this exact line with
your values filled in):

```bash
ssh azureuser@<CLIENT_IP> 'sudo lab-on-vm.sh <NEAR_FQDN> <FAR_FQDN>'
```

**Step 1 — watch DNS.** The script runs `dig` against both blob FQDNs. **Both** resolve
to addresses in the same private-endpoint subnet. Check for `10.20.2.x` in the simple
topology or `10.30.1.x` in the cross-region topology.

**Step 2 — watch latency.** The script runs `mtr -T -P 443 -c 20 --report` against each
FQDN — a TCP SYN to port 443, exactly what a real TLS data-plane connection opens with.
In the December 2026 rehearsal, all 20 destination probes answered in each case.

| Endpoint placement | Australian storage mean RTT | German storage mean RTT |
|---|---:|---:|
| Simple, both endpoints in Australia East | 1.4 ms | 256.4 ms |
| Cross-region, both endpoints in Germany West Central | 2.3 ms | 267.0 ms |

The ordering followed the storage region in both runs. These are sample measurements.
A silent intermediate hop gives no hop identity. If either destination has no replies,
the comparison is inconclusive.

### Part B — "your routes might be lying" (firewall, opt-in)

Requires the firewall deploy (`DEPLOY_FIREWALL=1`). Run from **your machine** (the
script drives `az` locally and SSHes to the VM for traceroute):

```bash
RG=rg-pe-latency-lab CLIENT_IP=<CLIENT_IP> ADMIN_USER=azureuser \
  ./scripts/part-b-routes.sh
```

> On Windows / PowerShell 7+: run the native port instead —
> `./scripts/part-b-routes.ps1 -ClientIp <CLIENT_IP> -Rg rg-pe-latency-lab`
> (the same `$env:` variables also work). Or use `bash ./scripts/part-b-routes.sh`
> from WSL or Git Bash.

**Step 1 — read the truth.** `az network nic show-effective-route-table -n nic-client`
shows the injected `/32` `InterfaceEndpoint` routes, one per PE. Check the **Source** and **State** columns as the script changes the routes.

| Client route configuration | Effective routes in the rehearsal | Far mean RTT, Standard / Premium |
|---|---|---|
| Before association | Two active system endpoint /32s | 265.3 / 255.2 ms |
| User /32 for each endpoint | User /32s active via 10.30.0.4, system /32s invalid | 1.6 / 2.1 ms |
| PE subnet policy `RouteTableEnabled`, one 10.20.2.0/24 UDR | User /24 active via the firewall, system /32s invalid | 2.1 / 2.1 ms |

Both routed states returned a local TCP response while HTTPS failed with the empty firewall
policy. The traces showed the PE address. Read the effective next hop alongside the probe.
This topology contains no VPN gateway or vHub. Virtual WAN can show PE /32s in hub effective routes.
[Microsoft's hub-and-spoke routing guidance](https://learn.microsoft.com/en-us/azure/architecture/networking/guide/private-link-hub-spoke-network)

The PE VNet here is **10.20.0.0/16**. A Standard rehearsal with a **10.0.0.0/8** UDR left
both endpoint /32s active and returned a 270.0 ms far RTT. With route policies enabled, use a
matching prefix at least as specific as the PE VNet address space.
[Private endpoint network policies](https://learn.microsoft.com/en-us/azure/private-link/disable-private-endpoint-network-policy)

### Part C — "the firewall is a proxy" (stretch, opt-in)

Reuses the Part B firewall. Run from **your machine** (needs both FQDNs):

```bash
RG=rg-pe-latency-lab CLIENT_IP=<CLIENT_IP> ADMIN_USER=azureuser \
  FAR_FQDN=<FAR_FQDN> NEAR_FQDN=<NEAR_FQDN> \
  ./scripts/part-c-firewall.sh
```

> On Windows / PowerShell 7+: run the native port instead —
> `./scripts/part-c-firewall.ps1 -Rg rg-pe-latency-lab -ClientIp <CLIENT_IP> -FarFqdn <FAR_FQDN> -NearFqdn <NEAR_FQDN>`
> (the same `$env:` variables also work). Or use `bash ./scripts/part-c-firewall.sh`
> from WSL or Git Bash.

Part C uses the same near account, container and operation throughout. Run Part B first.
The driver allows the two Blob FQDNs over HTTPS from the client subnet, using the existing
firewall policy. It lists the private probe container from the VM using normal DNS.

| Hub private DNS link | Expected authenticated container listing |
|---|---|
| Present, before the change | HTTP 200 |
| Removed, spoke link still present | HTTP 403 with Storage error `AuthorizationFailure` |
| Restored | HTTP 200 |

The driver retries while DNS converges and restores the hub link on failure during the
missing-link test. If the process is forcibly terminated while the link is absent, re-create
the registration-disabled link to `vnet-hub` before rerunning. The control was verified on
Standard and Premium. An anonymous request to the Blob root returned HTTP 400 in both states.

The final TCP/443 probe to far storage averaged **2.0 ms** on each tier. It was already fast
before HTTPS was allowed. A TCP SYN carries no SNI. The HTTPS application rule matches SNI
with `terminateTLS=false`. TLS decryption requires separate Premium inspection configuration.
The hub link supplies private DNS in this topology. A custom resolver can also provide it.
[Firewall rule processing](https://learn.microsoft.com/en-us/azure/firewall/rule-processing) ·
[TLS inspection](https://learn.microsoft.com/en-us/azure/firewall/premium-features)

## Cleanup

`cleanup.sh` / `cleanup.ps1` deletes the **entire resource group**, so the hub VNet and
Azure Firewall go with it — no separate teardown for Parts B/C. Do this promptly so the
firewall, PEs, and public IPs stop billing.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
RG=rg-pe-latency-lab ./cleanup.sh      # prompts; type the RG name to confirm
# or, scripted (skip the prompt):
RG=rg-pe-latency-lab CONFIRM=1 ./cleanup.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./cleanup.ps1 -Rg rg-pe-latency-lab    # prompts; type the RG name to confirm
# or, scripted (skip the prompt):
./cleanup.ps1 -Confirm1 1
# env-var equivalent:
$env:CONFIRM='1'; ./cleanup.ps1
```
</details>

Deletion runs in the background (`--no-wait`). Verify later with
`az group show -n rg-pe-latency-lab`. If the deploy script generated a fresh SSH key for
you, it printed the `rm` commands to delete it after cleanup if you don't want to keep
it.

---

### Files in this lab

| File | Purpose |
|---|---|
| `main.bicep` | Part A infrastructure — simple topology (VNet, VM, 2 storage, 2 PEs, DNS) + opt-in wiring of `firewall.bicep`. |
| `main-cross-region.bicep` | Part A cross-region topology — client in Region A, both PE NICs in Region B. Part A only (no firewall). |
| `firewall.bicep` | Parts B/C infrastructure (hub VNet, `AzureFirewallSubnet`, Azure Firewall + policy, peering, route table, hub DNS link). Deployed only when `deployFirewall=true`. |
| `cloud-init.yaml` | Bootstraps the VM: installs `mtr` / `dig` / `traceroute` / `curl`, drops the reveal script at `/usr/local/bin/lab-on-vm.sh`. |
| `deploy.sh` / `deploy.ps1` | az-CLI wrapper: prereqs, IP detection, SSH key, deploy (honors `DEPLOY_FIREWALL=1`), prints next steps for Parts A/B/C. |
| `cleanup.sh` / `cleanup.ps1` | Deletes the whole resource group (firewall included). |
| `scripts/lab-on-vm.sh` / `.ps1` | Part A: readable copy of the on-VM latency reveal script (runs on the client VM). |
| `scripts/part-b-routes.sh` / `.ps1` | Part B: "your routes might be lying" — effective routes, legacy `/32` UDR, then `RouteTableEnabled` + summary UDR. Runs from your machine. |
| `scripts/part-c-firewall.sh` / `.ps1` | Part C: DNS-link removal and restoration, signed Blob listing, and far TCP RTT. Both invoke `part-c-firewall.py`. Runs from your machine. |
| `private-endpoint-latency-diagram.svg` | Part A slide diagram (control-vs-data-plane). |
| `private-endpoint-firewall-diagram.svg` | Parts B/C slide diagram (hub + firewall path, the route lie, the proxy). |

---

## Troubleshooting / FAQ

**Q: I ran Part A but `mtr` isn't found / the command fails.**
**A:** cloud-init needs ~2 minutes after the deploy finishes to install `mtr`. Wait and
retry the SSH command.

**Q: The deploy failed with "Could not detect your public IP."**
**A:** IP auto-detection couldn't reach the detection endpoints. Pass your CIDR
explicitly: `ALLOWED_CIDR=x.x.x.x/32 ./deploy.sh` (bash) or
`./deploy.ps1 -AllowedCidr x.x.x.x/32` (PowerShell).

**Q: SSH to the VM times out.**
**A:** The NSG only allows inbound SSH from the IP detected at deploy time. If your
public IP changed (e.g. you moved networks), re-deploy or update the NSG rule /
`ALLOWED_CIDR`.

**Q: Does the same result apply to Front Door Premium?**
Azure Front Door has its own Private Link path. Microsoft recommends choosing a region
near the origin to reduce the latency of additional inter-region hops.
[Front Door Private Link](https://learn.microsoft.com/en-us/azure/frontdoor/private-link)

**Q: Does single-digit TCP RTT confirm the firewall allowed HTTPS?**
Use the authenticated container listing and its Storage error code. Azure Firewall can answer
a TCP probe even when the policy denies the application request.
[Azure Firewall FAQ](https://learn.microsoft.com/en-us/azure/firewall/firewall-faq)

**Q: Parts B/C say the firewall wasn't found.**
**A:** You deployed Part A only. Re-deploy with `DEPLOY_FIREWALL=1` (bash) /
`-DeployFirewall 1` (PowerShell) to add the hub + Azure Firewall.

**Q: I tried `TOPOLOGY=cross-region DEPLOY_FIREWALL=1` and the deploy refused.**
**A:** That combination is intentionally blocked — Parts B/C are tied to the simple
topology. Run the simple topology for the routes/firewall demos.

---

## Further reading

- Azure Private Link / Private Endpoint DNS and routing behavior (Microsoft Learn).
- Private Endpoint network policies (`RouteTableEnabled`, GA Aug 2022) for forcing PE
  traffic through a hub firewall.
- Azure Firewall application rules, SNI-based proxying, and the Explicit Proxy feature.
