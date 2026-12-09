import json
import re
import sys
from pathlib import Path
from string import Template


ROOT = Path(__file__).resolve().parents[2]


def identity():
    data = json.loads((ROOT / "terraform/infrastructure/deployment-identity.json").read_text())
    for key in ("project", "environment", "workload", "aws_cluster_suffix", "aws_vpc_suffix",
                "controller_namespace", "controller_service_account", "argo_namespace"):
        if not re.fullmatch(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*", data[key]):
            raise ValueError(f"Invalid deployment identity field: {key}")
    if not isinstance(data["legacy_environmentless_names"], bool):
        raise ValueError("Invalid legacy environmentless names setting")
    data["namespace"] = f"{data['project']}-{data['environment']}"
    data["application"] = f"{data['namespace']}-{data['workload']}"
    data["chart"] = f"{data['project']}-{data['workload']}"
    data["cluster"] = f"{data['namespace']}-{data['aws_cluster_suffix']}"
    data["vpc"] = f"{data['namespace']}-{data['aws_vpc_suffix']}"
    if len(data["application"]) > 53:
        raise ValueError("Application identity exceeds Helm's release name limit")
    return data


if __name__ == "__main__":
    sys.stdout.reconfigure(newline="\n")
    config = identity()
    if sys.argv[1:] == ["application"]:
        path = ROOT / "gitops/applications" / f"{config['application']}.yaml"
        print(Template(path.read_text()).substitute(config), end="")
    elif sys.argv[1:] == ["shell"]:
        for key in ("project", "environment", "namespace", "workload", "application", "cluster",
                    "controller_service_account", "controller_namespace", "argo_namespace"):
            print(config[key])
    else:
        sys.exit("Expected 'application' or 'shell'")
