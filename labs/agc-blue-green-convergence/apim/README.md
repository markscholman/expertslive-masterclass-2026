# APIM as an AI gateway (Track A — continues the AGC lab)

Use Azure API Management to send chat requests to two regional Azure OpenAI deployments.
Verify private endpoint DNS from a VNet client, then exercise the gateway's token limit,
backend pool and circuit breakers. Semantic caching has additional prerequisites.

---

## What you'll learn

This module teaches two foundational AI-networking patterns.

**Pattern 1 — private endpoints for VNet clients.** Each OpenAI account has a
private endpoint in the lab VNet. A client using the linked private DNS zone
resolves the account hostname to that endpoint. The public endpoint is enabled
with a default-deny network ACL. The deploy script allows the Developer gateway's
outbound IP addresses and grants its managed identity the OpenAI User role.

**Pattern 2 — APIM as the AI gateway.** A bare OpenAI endpoint gives you no spend control,
no cross-region resilience, and a single key every client holds. Putting APIM in front turns
the model into a **governed product**, and you'll prove four controls one at a time:

- **Token rate-limiting.** `azure-openai-token-limit` meters the *actual* tokens the model
  reports and caps them per consumer. Request-count rate limiting can't do this — one fat
  prompt outspends a hundred small ones, and tokens are what you actually pay for.
- **Semantic caching.** `azure-openai-semantic-cache-lookup`/`-store` can serve a paraphrase from cache. Each lookup uses embeddings. A hit skips chat generation.
- **Weighted load-balancing.** One deployment has finite tokens-per-minute (TPM). A backend
  **pool** spreads traffic across two OpenAI accounts in two regions (weighted 50/50), and
  the emitted token metric (dimensioned by `Backend ID`) lets you watch the split.
- **Circuit breaker.** 429s happen. A per-backend circuit breaker trips a throttled account
  out of rotation for a cooldown. Record any client-visible failures before and during the trip.

---

## Architecture / topology

```
   Resource group: rg-apim-ai-gw-lab

   ┌──────────────────────────── vnet-apim-ai (10.200.0.0/24) ───────────────────────────┐
   │                                                                                       │
   │   snet-pe (10.200.0.0/26)                       snet-apim (10.200.0.64/26)            │
   │   ┌───────────────────────────────┐             (reserved: optional APIM VNet         │
   │   │ PE -> OpenAI primary  (region A)│              integration / future PEs)           │
   │   │ PE -> OpenAI secondary(region B)│                                                  │
   │   └──────────────┬────────────────┘                                                   │
   │                  │ A-records in privatelink.openai.azure.com (linked to this VNet)     │
   └──────────────────┼────────────────────────────────────────────────────────────────────┘
                      │  (optional) VNet peering ──────►  AKS-managed VNet (the AGC lab)
                      ▼
   APIM (Developer SKU)  ──set-backend-service──►  POOL "openai-pool"  ──►  openai-primary  (region A)
   *.azure-api.net/openai     weighted 50/50 + circuit breaker on 429  └──►  openai-secondary(region B)
        ▲
        │  caller (curl / inference pod) with subscription key
```

The stock Developer gateway reaches the public OpenAI endpoints from its allowed IPs.
For the separate private DNS exercise, run the lookup from a host in the linked VNet.
An AKS pod can use the private endpoints after both VNet peerings and the AKS DNS zone link exist.

## Prerequisites

- **The AKS+AGC lab deployed** (the parent `../` lab) — or at least its resource group name
  handy (`rg-agc-convergence-lab` by default) if you want the optional VNet peering.
- **Azure CLI (`az`) logged in** (`az login`), with rights to create APIM, Cognitive Services
  accounts, Private Endpoints, and **role assignments** (Owner or User Access Administrator —
  the deploy grants the APIM managed identity *Cognitive Services OpenAI User* on both accounts).
- **Regional Standard quota for both deployments.** In each model region check the model
  name, version and SKU, then compare unused quota with the template's requested capacity.
  For example, run `az cognitiveservices usage list -l swedencentral --query "[?name.value=='OpenAI.Standard.gpt-4o'].[currentValue,limit]" -o table`
  and repeat for East US 2. A model may be listed with zero regional Standard quota. Use
  `MODEL_NAME` and `MODEL_VERSION` (or the corresponding PowerShell parameters) to select
  a chat model available in both regions.
- **Python 3** for the policy helper, and **PowerShell 7** if you're on Windows (the `.ps1` scripts require it).

---

## Cost — read this first

APIM Developer is the cost floor here, and it's cheap; OpenAI spend is per token (a demo is
pennies). Approximate pay-as-you-go while the module is up:

| Resource | Qty | Rough cost |
|---|---|---|
| API Management (Developer SKU) | 1 | ~$0.07 / hr |
| Azure OpenAI (PAYG) | 2 | per-token only; demo = pennies |
| Private Endpoints | 2 | ~$0.01 / hr each + data |
| Private DNS zone, VNet, peering | — | negligible |
| (optional) Azure Managed Redis for semantic cache | 1 | **not cheap** — only spin up for the cache demo, tear down after |

The whole module is **well under a dollar/hr** — *unless* you add **Azure Managed Redis** for the
semantic-cache demo. That is the one meaningful add: bring it up only for that segment and
delete it after.

---

## Deploy

APIM Developer SKU takes **~30–45 minutes** to provision — longer than the rest of this module
combined. So the deploy script fires the APIM Bicep **async first** (`--no-wait`), then builds
the fast pieces (OpenAI accounts + PEs + DNS) while APIM bakes, and only waits for APIM near
the end. **Start this at t=0**, right after you kick off the parent `../deploy.*` build, so APIM
is ready by the time you've finished the AGC blue/green work.

The script walks **7 steps** and **waits at Step 5** for APIM. Steps 1–4 (resource group,
async Bicep launch, OpenAI account discovery, private DNS instructions, optional peering) complete in
a few minutes; Step 5 is the long poll for APIM; Steps 6–7 grant the managed identity,
IP-allowlist APIM's outbound IPs on the OpenAI accounts, import the OpenAI OpenAPI spec, create
a demo subscription key, and print the policy runbook.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
cd labs/agc-blue-green-convergence/apim
chmod +x deploy-apim.sh cleanup-apim.sh

# Start this RIGHT AFTER you kick off ../deploy.sh, so APIM bakes in parallel.
./deploy-apim.sh

# Override anything via env vars:
LOCATION=westeurope OPENAI_SECONDARY_LOCATION=francecentral ./deploy-apim.sh

# Peer the APIM VNet to the AKS lab VNet (for the inference-pod stretch):
PEER_AKS_VNET=1 AKS_RG=rg-agc-convergence-lab ./deploy-apim.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
cd labs/agc-blue-green-convergence/apim

# Start this RIGHT AFTER you kick off ../deploy.ps1, so APIM bakes in parallel.
./deploy-apim.ps1

# Override anything via named params:
./deploy-apim.ps1 -Location westeurope -OpenAiSecondaryLocation francecentral

# Peer the APIM VNet to the AKS lab VNet (for the inference-pod stretch):
./deploy-apim.ps1 -PeerAksVnet 1 -AksRg rg-agc-convergence-lab
```
</details>

### Configuration overrides

Every setting is an environment variable (Bash) or a named parameter (PowerShell) with a
sensible default:

| Env var (Bash) | PowerShell param | Default | What it controls |
|---|---|---|---|
| `RG` | `-Rg` | `rg-apim-ai-gw-lab` | Resource group for this module |
| `LOCATION` | `-Location` | `northeurope` | Region for the RG / APIM / VNet |
| `OPENAI_PRIMARY_LOCATION` | `-OpenAiPrimaryLocation` | `swedencentral` | Region A OpenAI account |
| `OPENAI_SECONDARY_LOCATION` | `-OpenAiSecondaryLocation` | `eastus2` | Region B OpenAI account |
| `PUBLISHER_EMAIL` | `-PublisherEmail` | `admin@contoso.com` | APIM publisher email |
| `PUBLISHER_NAME` | `-PublisherName` | `Experts Live Masterclass` | APIM publisher name |
| `MODEL_NAME` | `-ModelName` | `gpt-4o` | Model deployed in both regions |
| `MODEL_VERSION` | `-ModelVersion` | `2024-11-20` | Model version (region-specific!) |
| `PEER_AKS_VNET` | `-PeerAksVnet` | `0` | `1` = peer the APIM VNet to the AKS VNet |
| `AKS_RG` | `-AksRg` | `rg-agc-convergence-lab` | The parent AGC lab's resource group |
| `AKS_NAME` | `-AksName` | `aks-agc-lab` | The parent AGC lab's AKS cluster |
| `OPENAI_API_VERSION` | `-OpenAiApiVersion` | `2024-10-21` | OpenAI data-plane API version (spec import + smoke test) |

When the deploy finishes it prints the **APIM name**, **gateway URL**, both **OpenAI account
names**, the **model deployment name**, and a command that loads the demo key into a shell variable, plus a
ready-to-paste smoke-test `curl` and the four policy-apply commands.

---

## What you'll see — run it yourself

### 0) Baseline — the private-DNS check (Step 3 of the deploy)

Before any policy, prove the network. From a host that can see the private zone (the AKS
cluster if you peered, or anywhere with access to the linked VNet — the deploy prints the
manual command):

```bash
nslookup <openai-primary-name>.openai.azure.com
# Answer in 10.200.0.x — the Private Endpoint. NOT a public IP.
```

Then smoke-test the gateway using the printed command. The baseline policy routes to the pool and authenticates with managed identity. Look for an HTTP 200 response with a completion:

```bash
curl -s "<gateway-url>/openai/deployments/<model-deployment>/chat/completions?api-version=2024-10-21" \
  -H "Ocp-Apim-Subscription-Key: <demo-key>" \
  -H "Content-Type: application/json" \
  -d '{"messages":[{"role":"user","content":"Say hi in 3 words"}]}'
```

> APIM's default subscription-key header on this API is `Ocp-Apim-Subscription-Key`. The native
> Azure OpenAI SDK uses `api-key` — add `api-key` as a subscription header in the Portal if you
> want SDK code to work unchanged.

From the APIM lab directory, use Python 3 to replace the API-level policy for each exercise.
Substitute your group and gateway name. On Windows, use `python` or `py -3` for `python3`.

In the North Europe rehearsal, the same chat request returned 200 with APIM's
outbound IP allowlisted, 403 after its removal from both model accounts, and 200
after restoration. Allow time for ACL and policy changes to reach the gateway.

### 1) Token rate-limit

```sh
python3 apply-policy.py <resource-group> <apim> policies/token-rate-limit.xml
```

**Do this:** fire several chat calls in a row.
**Observe:** the `tokens-per-minute` cap (set in the file — tune it) trips, and the next call
returns **HTTP 429** with a `Retry-After`. The `x-remaining-tokens` / `x-consumed-tokens`
response headers show the meter draining. This caps the tokens you actually pay for, per
consumer — something request-count limiting can't do.

### 2) Semantic cache

The optional template adds a separately billed Azure Managed Redis instance with RediSearch and a
`text-embedding-3-small` deployment on the primary OpenAI account. Run it in the dedicated APIM lab
group after the base deployment completes. The Developer gateway reaches Redis over TLS with an
access key. ARM supplies the key directly to APIM. The gateway uses its managed identity for embeddings.

Check `az provider show -n Microsoft.Cache --query registrationState -o tsv`. If it reports
`NotRegistered`, register it with `az provider register -n Microsoft.Cache --wait` using an
account with subscription-level provider registration permission.

From the `apim` directory, set `RG` and `APIM_NAME` to your rehearsal group and gateway name.

```sh
az deployment group create -g "$RG" --name semantic-cache --template-file semantic-cache.bicep -o none
python3 apply-policy.py "$RG" "$APIM_NAME" policies/semantic-cache.xml
```

Redis defaults to the resource group region. If Azure reports `CacheCapacityUnavailable`, pass
`--parameters location=westeurope` or another supported Redis region to the deployment command.
The template uses the base deployment's default resource names. Pass `apimName` and `primaryName`
as additional parameters if you customized them.

Use the smoke-test request above with the same subscription and chat deployment for each call.
Send “In one sentence, what does DHCP stand for?” and record the completion `id`. Wait a few
seconds for the response to be stored, then try “In one sentence, what is DHCP short for?”
within the 120-second cache lifetime. A hit returns the original completion ID. A question about
a different subject should return a new ID. Repeat the original question after expiry to see a
new completion. APIM request tracing also shows whether the gateway forwarded a chat request.
Latency depends on the network and embeddings service. Cached responses can include the original
token usage.

In rehearsal, the first DHCP question took 1,058 ms. “What is DHCP short for?” with
the same one-sentence instruction took 350 ms, returned the same completion ID,
and had no chat forwarding step in the trace. An exact repeat took 519 ms. The ocean
question took 1,110 ms and produced a different ID. Reordering the DHCP question
also produced a new ID at the default 0.05 threshold. Treat these as sample timings.

The APIM cleanup script removes the optional Redis instance and embeddings deployment with the group.

### 3) Weighted load-balance

```sh
python3 apply-policy.py <resource-group> <apim> policies/load-balance.xml
```

**Do this:** send a stream of calls.
**Observe:** every call now goes at the **pool**; APIM weights 50/50 across the two regional
accounts. Record the regional response header when present. An Application Insights chart additionally requires a linked logger and custom metrics.

### 4) Circuit breaker

```sh
python3 apply-policy.py <resource-group> <apim> policies/circuit-breaker.xml
```

First confirm both regions serve chat requests. For a controlled test, temporarily
reduce the primary lab deployment's capacity, leaving the secondary at its original
capacity. In a **temporary copy** of `circuit-breaker.xml`, replace the inbound
`set-backend-service` element with the following selection and apply that copy:

```xml
<choose>
  <when condition='@(context.Request.Headers.GetValueOrDefault("X-Lab-Load-Primary", "false") == "true")'>
    <set-backend-service backend-id="openai-primary" />
  </when>
  <otherwise><set-backend-service backend-id="openai-pool" /></otherwise>
</choose>
```

1. Call the gateway with `X-Lab-Load-Primary: true` and verify the primary region in
   `x-ms-region`. Send a bounded burst to this path until the primary returns at least
   three 429 responses in a minute. Short prompts may stay within quota.
2. Immediately compare that path with ordinary calls to the pool. Record the status,
   serving region and `Retry-After` on each response. The triggering requests can
   reach the client. A direct call to an open backend can return 503.
3. After the cooldown, sample the pool again. Restore the original deployment capacity
   and reapply the unmodified policy to remove the test header path.

In rehearsal, a 12-request primary burst produced seven completions and five 429s.
Immediate direct probes returned 503, while the next ten pool calls all succeeded
in East US 2. After cooldown the next six pool calls split three per region. Deleting a model deployment produces a different error and does not
exercise this 429 rule.

---

## Cleanup

Deleting the resource group removes APIM, both OpenAI accounts, the PEs, the private DNS zone,
and the VNet. The scripts then **purge** the soft-deleted APIM + OpenAI so a redeploy doesn't
collide with `ServiceAlreadyExistsInSoftDeletedState`.

<details open>
<summary><b>Bash (macOS / Linux)</b></summary>

```bash
./cleanup-apim.sh                 # prompts for confirmation
CONFIRM=1 ./cleanup-apim.sh       # no prompt (scripted)
RG=rg-apim-ai-gw-lab ./cleanup-apim.sh
```
</details>

<details>
<summary><b>PowerShell 7 (Windows)</b></summary>

```powershell
./cleanup-apim.ps1                # prompts for confirmation
./cleanup-apim.ps1 -Confirm1 1    # no prompt (scripted)
$env:CONFIRM='1'; ./cleanup-apim.ps1
./cleanup-apim.ps1 -Rg rg-apim-ai-gw-lab
```
</details>

Cleanup waits for the resource group deletion before purging the captured service
names. Provisioning or dependent network resources can extend the wait.

---

## How it works under the hood

| File | Purpose |
|---|---|
| `main.bicep` | APIM (Developer SKU) + two Azure OpenAI accounts + two Private Endpoints + `privatelink.openai.azure.com` zone & link + APIM backends (two singles + a load-balanced pool with 429 circuit breakers) + the API shell. |
| `deploy-apim.sh` / `deploy-apim.ps1` | Fires APIM **async first**, builds OpenAI/PE/DNS while it bakes, prints the private DNS check, optional VNet peering, waits for APIM, grants the managed identity, IP-allowlists APIM's outbound IPs on the OpenAI accounts, imports the OpenAI spec, creates a demo subscription key, prints the policy runbook. |
| `cleanup-apim.sh` / `cleanup-apim.ps1` | Deletes the module's resource group, then purges the soft-deleted APIM + OpenAI (with the APIM non-deletable-window caveat). |
| `policies/token-rate-limit.xml` | `azure-openai-token-limit` + `azure-openai-emit-token-metric`. |
| `semantic-cache.bicep` | Optional Azure Managed Redis, RediSearch database, embeddings deployment and gateway bindings. |
| `policies/semantic-cache.xml` | `azure-openai-semantic-cache-lookup` + `-store` (+ a guard rate-limit). |
| `policies/load-balance.xml` | `set-backend-service` at the weighted pool + per-backend retry + token metric by Backend ID. |
| `policies/circuit-breaker.xml` | Pool routing + clean 429/`Retry-After` handling; the breaker itself is armed on the backends in `main.bicep`. |

---

## Troubleshooting / FAQ

**Q: My smoke-test `curl` returns 401.**
**A:** You're missing the subscription key, or sending it on the wrong header. This API expects
`Ocp-Apim-Subscription-Key: <demo-key>`. Run the key-loading command printed by the deploy script for the `ai-gw-demo` subscription.

**Q: The smoke test returns a 403 / connectivity error from APIM to OpenAI.**
**A:** The OpenAI accounts default-deny public access; the deploy IP-allowlists APIM's outbound
IPs and waits 60s for the ACL to propagate. If you redeployed APIM (new IPs) or the PATCH was
skipped, re-run the deploy or add APIM's `publicIpAddresses` to each account's `networkAcls`.

**Q: I applied `semantic-cache.xml` but never get a cache hit.**
**A:** That's expected without the prereqs — semantic cache needs an external Redis with vector search
cache **and** an embeddings backend, both **OFF** by default. In the stock rehearsal the gateway accepted the policy and returned HTTP 200 without a configured cache. A successful completion alone does not demonstrate a cache hit. See the policy file header.

**Q: `nslookup` returns a public IP, not 10.200.0.x.**
**A:** You're resolving from a host that can't see the linked private zone. Run it from the
peered AKS cluster (deploy with peering on) or another host on the linked VNet. The stock gateway uses the allowed public path.

**Q: The deploy says it couldn't confirm both OpenAI accounts.**
**A:** Usually capacity/region — confirm your model + version exists in both regions, then check
`az deployment group show -g rg-apim-ai-gw-lab -n <name> --query properties.provisioningState`.

**Q: Why is cleanup still running?**
Check the resource group's activity log for in-progress or failed deletes. The purge
step starts once the group is gone.

### VERIFY-IN-TEST checklist (carried from the code comments)

- **VNet client DNS** resolves each account to its private endpoint. Check the gateway separately with an authenticated chat completion.
- **Model + `ModelVersion`** available in BOTH chosen regions.
- **APIM↔AKS VNet peering** ranges don't overlap (APIM VNet is `10.200.0.0/24`, outside the default AKS
  `10.224.0.0/12` space).
- **Pool backend type + per-backend `circuitBreaker`** accepted on the API version in
  `main.bicep`; if ARM rejects them, bump to a `*-preview` version or create the pool/breakers
  via `az apim` in the deploy script.
- **Semantic cache** needs an external Redis with vector search cache **and** an embeddings backend
  wired up — both OFF by default.
- **OpenAI inference OpenAPI spec** version/URL is current (`OpenAiApiVersion`).

---


## Sources

- Microsoft Learn — [APIM GenAI gateway capabilities](https://learn.microsoft.com/azure/api-management/genai-gateway-capabilities)
- Microsoft Learn — [azure-openai-token-limit policy](https://learn.microsoft.com/azure/api-management/azure-openai-token-limit-policy)
- Microsoft Learn — [azure-openai-semantic-cache-store policy](https://learn.microsoft.com/azure/api-management/azure-openai-semantic-cache-store-policy)
- Microsoft Learn — [azure-openai-emit-token-metric policy](https://learn.microsoft.com/azure/api-management/azure-openai-emit-token-metric-policy)
- Microsoft Learn — [API Management backends (pools + circuit breaker)](https://learn.microsoft.com/azure/api-management/backends)
