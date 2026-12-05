"""Replace the azure-openai API's policy using Azure Resource Manager."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    if len(sys.argv) != 4:
        sys.exit("Usage: apply-policy.py RESOURCE_GROUP APIM_NAME POLICY.xml")
    group, service, policy = sys.argv[1:]
    cli = shutil.which("az")
    if not cli:
        sys.exit("Install the Azure CLI and sign in before applying a policy.")
    service_id = subprocess.check_output(
        [cli, "apim", "show", "-g", group, "-n", service, "--query", "id", "-o", "tsv"],
        text=True,
    ).strip()
    url = f"{service_id}/apis/azure-openai/policies/policy?api-version=2024-05-01"
    properties = {"format": "rawxml", "value": Path(policy).read_text(encoding="utf-8")}
    with tempfile.TemporaryDirectory() as directory:
        body = Path(directory) / "policy.json"
        body.write_text(json.dumps({"properties": properties}), encoding="utf-8")
        subprocess.run([cli, "rest", "--method", "put", "--url", url,
                        "--body", f"@{body}", "-o", "none"], check=True)


if __name__ == "__main__":
    main()
