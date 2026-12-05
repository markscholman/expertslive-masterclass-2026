"""Run the Part C DNS-link experiment from the participant's workstation."""

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import tempfile
from datetime import datetime, timedelta, timezone
from urllib.parse import urlsplit


def main():
    env = os.environ
    group = env.get("RG", "rg-pe-latency-lab")
    cli = shutil.which("az")
    if not cli:
        raise ValueError("Install Azure CLI before running Part C.")
    account = [cli, "account", "show", "--query", "id", "-o", "tsv"]
    if env.get("AZURE_SUBSCRIPTION_ID"):
        account.extend(["--subscription", env["AZURE_SUBSCRIPTION_ID"]])
    subscription = subprocess.check_output(account, text=True).strip()

    def az(*args):
        return subprocess.check_output([cli, *args, "--subscription", subscription,
                                       "--only-show-errors", "-o", "json"], text=True)

    def pause():
        if env.get("NONINTERACTIVE") != "1":
            input("Press Enter to continue. ")

    def setting(key, default):
        return env.get(key) or default

    policy = setting("FW_POLICY", "azfwpolicy-pelab")
    collection = setting("RCG", "pelab-app-rules")
    hub = setting("HUB_VNET", "vnet-hub")
    zone = setting("BLOB_ZONE", "privatelink.blob.core.windows.net")
    link = setting("HUB_DNS_LINK", "link-to-" + hub)
    user = setting("ADMIN_USER", "azureuser")
    client = env["CLIENT_IP"]
    near, far = env["NEAR_FQDN"], env["FAR_FQDN"]
    accounts = json.loads(az("storage", "account", "list", "-g", group))
    by_host = {urlsplit(a["primaryEndpoints"]["blob"]).hostname: a for a in accounts}
    if near == far or any(host not in by_host for host in (near, far)):
        raise ValueError("Use both distinct Blob hostnames from this deployment.")
    if any(by_host[host].get("publicNetworkAccess") != "Disabled" for host in (near, far)):
        raise ValueError("Part C requires both storage accounts to disable public network access.")
    if not re.fullmatch(r"[a-zA-Z0-9._-]+", client) or client.startswith("-"):
        raise ValueError("Use the deployed client VM IP or hostname.")
    ssh = ["ssh", *shlex.split(setting("SSH_OPTS", "-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10")),
           "-o", "BatchMode=yes", user + "@" + client]
    links = ["network", "private-dns", "link", "vnet"]
    link_args = ["-g", group, "-z", zone, "-n", link]
    original = json.loads(az(*links, "show", *link_args))
    if (original["virtualNetwork"]["id"].split("/")[-1].lower() != hub.lower()
            or original.get("registrationEnabled") is not False):
        raise ValueError("Expected the lab's existing registration-disabled hub link.")
    route = json.loads(az("network", "route-table", "route", "show", "-g", group,
                          "--route-table-name", setting("ROUTE_TABLE", "rt-client-to-fw"),
                          "-n", "pe-subnet-to-fw"))
    fw = json.loads(az("network", "firewall", "show", "-g", group, "-n", setting("FW_NAME", "azfw-pelab")))
    fw_ip = setting("FW_IP", fw["ipConfigurations"][0]["privateIPAddress"])
    if route["nextHopType"] != "VirtualAppliance" or route["nextHopIpAddress"] != fw_ip:
        raise ValueError("Complete the summary route step in Part B first.")
    rcg = ["-g", group, "--policy-name", policy, "--rule-collection-group-name", collection]
    prefix = json.loads(az("network", "vnet", "subnet", "show", "-g", group, "--vnet-name",
                           setting("VNET", "vnet-pelab"), "-n", setting("CLIENT_SUBNET", "snet-client")))["addressPrefix"]
    existing = json.loads(az("network", "firewall", "policy", "rule-collection-group", "show",
                             "-g", group, "--policy-name", policy, "-n", collection))["ruleCollections"]
    matches = [c for c in existing if c["name"] == "allow-blob"]
    if matches:
        rules = matches[0]["rules"]
        if not (matches[0]["action"]["type"] == "Allow" and len(rules) == 1
                and rules[0]["ruleType"] == "ApplicationRule" and set(rules[0]["targetFqdns"]) == {near, far}
                and rules[0]["sourceAddresses"] in ([prefix], ["*"])
                and {"protocolType": "Https", "port": 443} in rules[0]["protocols"]
                and not rules[0].get("terminateTLS")):
            raise ValueError("The existing allow-blob collection differs from this exercise.")
    else:
        az("network", "firewall", "policy", "rule-collection-group", "collection",
           "add-filter-collection", *rcg, "--name", "allow-blob", "--collection-priority", "1000",
           "--action", "Allow", "--rule-name", "allow-blob-fqdn", "--rule-type", "ApplicationRule",
           "--source-addresses", prefix, "--target-fqdns", near, far, "--protocols", "Https=443")

    storage = by_host[near]
    container = "lab1-dns-probe"
    az("storage", "container-rm", "create", "-g", group, "--storage-account", storage["name"],
       "-n", container, "--public-access", "off")

    def expect(status, error_code=""):
        # List only this container. Send the signed URL to curl through SSH stdin.
        body = {"canonicalizedResource": f"/blob/{storage['name']}/{container}", "signedResource": "c",
                "signedPermission": "l", "signedProtocol": "https",
                "signedExpiry": (datetime.now(timezone.utc) + timedelta(minutes=12)).strftime("%Y-%m-%dT%H:%M:%SZ")}
        with tempfile.TemporaryDirectory() as directory:
            body_file = os.path.join(directory, "sas-request.json")
            with open(body_file, "w", encoding="utf-8") as file:
                json.dump(body, file)
            sas = json.loads(az("rest", "--method", "post", "--uri",
                            storage["id"] + "/listServiceSas?api-version=2023-05-01",
                            "--body", "@" + body_file))["serviceSasToken"].lstrip("?")
        if not sas or any(c in sas for c in '\r\n"'):
            raise ValueError("Invalid service SAS response.")
        config = f'url = "https://{near}/{container}?restype=container&comp=list&{sas}"\n'
        deadline = time.monotonic() + 360
        while True:
            result = subprocess.run(ssh + ["curl -sS -H 'x-ms-version: 2023-11-03' -D - -o /dev/null "
                                           "--max-time 15 --config -"], input=config, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            codes = re.findall(r"^HTTP/\S+ (\d{3})", result.stdout, re.M)
            service = re.search(r"^x-ms-error-code:\s*([^\r\n]+)", result.stdout, re.I | re.M)
            actual = service.group(1).strip() if service else ""
            print(f"{near}: HTTP {codes[-1] if codes else 'no response'} {actual}", flush=True)
            if result.returncode:
                raise RuntimeError(f"VM probe failed (ssh/curl exit {result.returncode}).")
            if codes and codes[-1] == status and actual == error_code:
                return
            if time.monotonic() >= deadline:
                raise RuntimeError(f"Expected HTTP {status} {error_code} after DNS convergence.")
            time.sleep(10)

    print("Hub DNS link present. Check the authenticated baseline.", flush=True)
    expect("200")
    pause()
    print("Removing the hub link. The spoke link stays active.", flush=True)
    try:
        az(*links, "delete", *link_args, "--yes")
        expect("403", "AuthorizationFailure")
        pause()
    finally:
        print("Restoring the hub DNS link.", flush=True)
        az(*links, "create", *link_args, "--virtual-network", original["virtualNetwork"]["id"],
           "--registration-enabled", "false")
    expect("200")
    print("Compare far TCP RTT with Parts A and B.", flush=True)
    subprocess.run(ssh + ["sudo mtr -T -P 443 -c 20 --report --no-dns " + shlex.quote(far)], check=True)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
