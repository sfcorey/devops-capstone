"""Read-only AWS discovery for the disposable stack."""

import json
import os
import re
import subprocess
import sys
import time

from identity import identity


class InventoryError(RuntimeError):
    pass


def tags(record, key="Tags"):
    entries = record.get(key, [])
    if isinstance(entries, dict):
        return entries  # EKS represents tags as a map.
    result = {entry["Key"]: entry["Value"] for entry in entries}
    if len(result) != len(entries):
        raise InventoryError("AWS returned duplicate tag keys")
    return result


class Inventory:
    def __init__(self, config, cli, account, timeout):
        self.config = config
        self.cli = cli
        self.account = account
        self.deadline = time.monotonic() + timeout

    def aws(self, *args):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise InventoryError("AWS inventory deadline expired")
        command = [
            self.cli, "--profile", os.environ["AWS_PROFILE"], "--region", os.environ["AWS_REGION"],
            "--no-cli-pager", "--output", "json", "--cli-connect-timeout", "5",
            "--cli-read-timeout", "10", *args,
        ]
        response = subprocess.run(
            command, capture_output=True, text=True, timeout=min(20, remaining),
            env={**os.environ, "AWS_MAX_ATTEMPTS": "1"},
        )
        if response.returncode:
            raise InventoryError(f"{' '.join(args[:2])}: {response.stderr.strip()}")
        result = json.loads(response.stdout)
        if not isinstance(result, dict) or any(result.get(key) for key in ("NextToken", "NextMarker")):
            raise InventoryError(f"Incomplete response from {' '.join(args[:2])}")
        return result

    def demo(self, metadata):
        return (metadata.get("Project") == self.config["project"]
                and metadata.get("Environment") == self.config["environment"])

    def legacy(self, metadata):
        return (self.config["legacy_environmentless_names"]
                and metadata.get("Project") == self.config["project"]
                and "Environment" not in metadata)

    def owned(self, record, legacy_name):
        metadata = tags(record)
        return self.demo(metadata) or (
            self.legacy(metadata) and re.fullmatch(legacy_name, metadata.get("Name", "")) is not None
        )

    def collection(self, key, *args):
        records = self.aws(*args)[key]
        if not isinstance(records, list):
            raise InventoryError(f"Invalid {key} collection from {' '.join(args[:2])}")
        return records

    def ec2(self, operation, key, *filters):
        option = "--filter" if operation == "describe-nat-gateways" else "--filters"
        return self.collection(key, "ec2", operation, option,
                               f"Name=tag:Project,Values={self.config['project']}", *filters)

    def vpcs(self):
        old_name = re.escape(self.config["project"]) + "-vpc"
        return [vpc for vpc in self.ec2("describe-vpcs", "Vpcs") if self.owned(vpc, old_name)]

    def vpc_for_teardown(self):
        vpcs = self.vpcs()
        if len(vpcs) > 1:
            raise InventoryError("Ambiguous VPC discovery for this deployment")
        if not vpcs:
            return ""
        vpc = vpcs[0]
        if not self.demo(tags(vpc)) or tags(vpc).get("Name") != self.config["vpc"]:
            raise InventoryError(f"Owned VPC {vpc['VpcId']} has a stale deployment name")
        if not re.fullmatch(r"vpc-[0-9a-f]+", vpc["VpcId"]):
            raise InventoryError("AWS returned an invalid VPC ID")
        return vpc["VpcId"]

    def clusters(self):
        result = {}
        names = self.collection("clusters", "eks", "list-clusters")
        if len(set(names)) != len(names):
            raise InventoryError("Ambiguous EKS cluster inventory")
        for name in names:
            cluster = self.aws("eks", "describe-cluster", "--name", name)["cluster"]
            metadata = tags(cluster, "tags")
            if name == self.config["cluster"] and not self.demo(metadata):
                raise InventoryError(f"EKS cluster {name} uses the deployment name without its ownership tags")
            if self.demo(metadata) or (self.legacy(metadata) and name == self.config["project"]):
                expected_arn = f"arn:aws:eks:{os.environ['AWS_REGION']}:{self.account}:cluster/{name}"
                if cluster["arn"] != expected_arn:
                    raise InventoryError(f"Ambiguous EKS identity for {name}")
                result[name] = cluster
        return result

    def elb_resources(self, vpcs, clusters, only_vpc=None):
        project = self.config["project"]
        known_clusters = {self.config["cluster"], *clusters}
        known_stacks = {f"{self.config['namespace']}/{self.config['workload']}"}
        if self.config["legacy_environmentless_names"]:
            known_clusters.add(project)
            known_stacks.add(f"capstone/{project}")

        load_balancers = self.collection("LoadBalancers", "elbv2", "describe-load-balancers")
        target_groups = self.collection("TargetGroups", "elbv2", "describe-target-groups")
        candidates = {
            record[key]: record.get("VpcId")
            for records, key in (
                ([lb for lb in load_balancers if lb["Type"] == "application"], "LoadBalancerArn"),
                (target_groups, "TargetGroupArn"),
            )
            for record in records
        }
        if len(candidates) != sum(lb["Type"] == "application" for lb in load_balancers) + len(target_groups):
            raise InventoryError("Duplicate resources in ELB inventory")
        arns = [arn for arn, vpc in candidates.items() if only_vpc is None or vpc == only_vpc]
        for start in range(0, len(arns), 20):
            batch = arns[start:start + 20]
            descriptions = self.collection("TagDescriptions", "elbv2", "describe-tags", "--resource-arns", *batch)
            if sorted(item["ResourceArn"] for item in descriptions) != sorted(batch):
                raise InventoryError("Incomplete or ambiguous ELB tag inventory")
            for item in descriptions:
                arn = item["ResourceArn"]
                metadata = tags(item)
                if (metadata.get("elbv2.k8s.aws/cluster") in known_clusters
                        and (metadata.get("ingress.k8s.aws/stack") in known_stacks
                             or candidates[arn] in vpcs)):
                    yield arn

    def ingress_remaining(self, vpc):
        if not re.fullmatch(r"vpc-[0-9a-f]+", vpc):
            raise InventoryError("Invalid VPC for ingress cleanup verification")
        cluster_names = [self.config["cluster"]]
        if self.config["legacy_environmentless_names"]:
            cluster_names.append(self.config["project"])
        groups = self.collection(
            "SecurityGroups", "ec2", "describe-security-groups", "--filters",
            f"Name=vpc-id,Values={vpc}", f"Name=tag:elbv2.k8s.aws/cluster,Values={','.join(cluster_names)}",
        )
        security_groups = []
        for group in groups:
            metadata = tags(group)
            if (group["VpcId"] == vpc and metadata.get("elbv2.k8s.aws/cluster") in cluster_names
                    and ("ingress.k8s.aws/stack" in metadata or metadata.get("elbv2.k8s.aws/resource") == "backend-sg")):
                security_groups.append(group["GroupId"])
        return [*security_groups, *self.elb_resources({vpc}, (), only_vpc=vpc)]

    def remaining(self, previous_vpc):
        project = re.escape(self.config["project"])
        vpcs = [vpc["VpcId"] for vpc in self.vpcs()]
        if previous_vpc and previous_vpc not in vpcs:
            tracked = self.collection("Vpcs", "ec2", "describe-vpcs", "--filters",
                                      f"Name=vpc-id,Values={previous_vpc}")
            if tracked and [vpc["VpcId"] for vpc in tracked] != [previous_vpc]:
                raise InventoryError("Ambiguous response for the previously verified VPC")
            if tracked:
                vpcs.append(previous_vpc)
        clusters = self.clusters()
        instances = [
            instance for reservation in self.ec2("describe-instances", "Reservations",
                                                  "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped")
            for instance in reservation["Instances"]
        ]
        resources = [*vpcs, *(cluster["arn"] for cluster in clusters.values())]
        for records, key, legacy_name in (
            (instances, "InstanceId", project + "-eks-worker"),
            (self.ec2("describe-nat-gateways", "NatGateways", "Name=state,Values=pending,available,deleting,failed"),
             "NatGatewayId", project + r"-nat-[12]"),
            (self.ec2("describe-addresses", "Addresses"), "AllocationId", project + r"-nat-eip-[12]"),
            (self.ec2("describe-volumes", "Volumes"), "VolumeId", project + "-eks-worker-root"),
        ):
            resources.extend(record[key] for record in records if self.owned(record, legacy_name))
        if len(set(resources)) != len(resources):
            raise InventoryError("Duplicate resources in AWS inventory")
        resources.extend(self.elb_resources(set(vpcs) | ({previous_vpc} - {""}), clusters))
        return resources

    def wait_until_empty(self, discover, *args):
        empty = False
        while time.monotonic() < self.deadline:
            resources = discover(*args)
            if not resources and empty:
                return
            empty = not resources
            if resources:
                print("Capstone resources still visible: " + ", ".join(resources), file=sys.stderr)
            time.sleep(min(5, max(0, self.deadline - time.monotonic())))
        raise InventoryError("Timed out waiting for two empty AWS inventories")


def main():
    sys.stdout.reconfigure(newline="\n")
    operation, cli, account, *args = sys.argv[1:]
    waiting = operation in ("verify", "verify-ingress")
    inventory = Inventory(identity(), cli, account, 600 if waiting else 90)
    if operation == "vpc":
        print(inventory.vpc_for_teardown())
    elif operation == "verify":
        inventory.wait_until_empty(inventory.remaining, *args)
    elif operation == "verify-ingress":
        inventory.wait_until_empty(inventory.ingress_remaining, *args)
    elif operation == "cluster-guard":
        stale = inventory.clusters().keys() - {inventory.config["cluster"]}
        if stale:
            raise InventoryError(f"Owned EKS cluster has a stale deployment name: {', '.join(sorted(stale))}")
    else:
        raise InventoryError(f"Unknown inventory operation: {operation}")


if __name__ == "__main__":
    try:
        main()
    except (InventoryError, KeyError, ValueError, TypeError, OSError, subprocess.TimeoutExpired) as error:
        sys.exit(f"AWS ownership verification failed: {error}")
