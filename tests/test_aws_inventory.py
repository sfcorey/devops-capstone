import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/lib"))
from aws_inventory import Inventory, InventoryError
from identity import identity


ACCOUNT = "123456789012"
REGION = "us-east-1"


def tagged(identifier, value, **metadata):
    return {identifier: value, "Tags": [{"Key": key, "Value": val} for key, val in metadata.items()]}


class TestAWSInventory(unittest.TestCase):
    def setUp(self):
        self.config = identity()
        self.inventory = Inventory(self.config, "mock-aws", ACCOUNT, 600)
        self.demo = {"Project": self.config["project"], "Environment": self.config["environment"]}
        self.empty = {
            "describe-vpcs": {"Vpcs": []},
            "list-clusters": {"clusters": []},
            "describe-instances": {"Reservations": []},
            "describe-nat-gateways": {"NatGateways": []},
            "describe-addresses": {"Addresses": []},
            "describe-volumes": {"Volumes": []},
            "describe-load-balancers": {"LoadBalancers": []},
            "describe-target-groups": {"TargetGroups": []},
        }
        self.mock = patch("subprocess.run", side_effect=self.aws)
        self.client = self.mock.start()
        self.addCleanup(self.mock.stop)
        environment = patch.dict(os.environ, {"AWS_REGION": REGION, "AWS_PROFILE": "capstone"})
        environment.start()
        self.addCleanup(environment.stop)

    def aws(self, command, **kwargs):
        service, operation, *params = command[command.index("--cli-read-timeout") + 2:]
        self.assertIn(service, ("ec2", "eks", "elbv2"))
        if operation == "describe-nat-gateways":
            self.assertEqual(params[0], "--filter")
        return subprocess.CompletedProcess(command, 0, json.dumps(self.empty[operation]), "")

    def test_empty_state_rerun_requires_two_complete_inventories(self):
        with patch("time.sleep"):
            self.inventory.wait_until_empty(self.inventory.remaining, "")
        self.assertEqual(self.client.call_count, 2 * len(self.empty))

    def test_rejects_ambiguous_or_stale_vpc(self):
        vpcs = self.empty["describe-vpcs"]["Vpcs"]
        vpcs.extend(tagged("VpcId", f"vpc-{number}", Name=self.config["vpc"], **self.demo)
                    for number in (1, 2))
        with self.assertRaisesRegex(InventoryError, "Ambiguous"):
            self.inventory.vpc_for_teardown()
        vpcs[:] = [tagged("VpcId", "vpc-1", Project=self.config["project"],
                          Name=f"{self.config['project']}-vpc")]
        with self.assertRaisesRegex(InventoryError, "stale"):
            self.inventory.vpc_for_teardown()

    def test_eks_name_collision_without_ownership_fails_closed(self):
        name = self.config["cluster"]
        self.empty["list-clusters"] = {"clusters": [name]}
        self.empty["describe-cluster"] = {"cluster": {"tags": {"Project": "unrelated"}}}
        with self.assertRaisesRegex(InventoryError, "without its ownership tags"):
            self.inventory.clusters()

    def test_lists_all_owned_types_and_excludes_unrelated_resources(self):
        project = self.config["project"]
        cluster = self.config["cluster"]
        cluster_arn = f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/{cluster}"
        self.empty.update({
            "describe-vpcs": {"Vpcs": [
                tagged("VpcId", "vpc-a", Name=self.config["vpc"], **self.demo),
                tagged("VpcId", "vpc-b", Project=project, Environment="test"),
            ]},
            "list-clusters": {"clusters": [cluster]},
            "describe-cluster": {"cluster": {"arn": cluster_arn, "tags": self.demo}},
            "describe-instances": {"Reservations": [{"Instances": [
                tagged("InstanceId", "i-a", **self.demo),
                tagged("InstanceId", "i-b", Project=project, Name="unrelated"),
            ]}]},
            "describe-nat-gateways": {"NatGateways": [tagged("NatGatewayId", "nat-a", **self.demo)]},
            "describe-addresses": {"Addresses": [
                tagged("AllocationId", "eipalloc-a", Project=project, Name=f"{project}-nat-eip-1"),
            ]},
            "describe-volumes": {"Volumes": [
                tagged("VolumeId", "vol-a", **self.demo),
                tagged("VolumeId", "vol-b", Project=project, Environment="test"),
            ]},
            "describe-load-balancers": {"LoadBalancers": [
                {"Type": "application", "LoadBalancerArn": "alb-a", "VpcId": "vpc-a"},
                {"Type": "application", "LoadBalancerArn": "alb-b", "VpcId": "vpc-b"},
            ]},
            "describe-target-groups": {"TargetGroups": [
                {"TargetGroupArn": "tg-a", "VpcId": "vpc-a"},
            ]},
            "describe-tags": {"TagDescriptions": [
                tagged("ResourceArn", "alb-a", **{"elbv2.k8s.aws/cluster": cluster}),
                tagged("ResourceArn", "tg-a", **{"elbv2.k8s.aws/cluster": cluster,
                                                 "ingress.k8s.aws/stack": "stale/name"}),
                tagged("ResourceArn", "alb-b", **{"elbv2.k8s.aws/cluster": "other"}),
            ]},
        })
        self.assertCountEqual(self.inventory.remaining(""),
                              ["vpc-a", cluster_arn, "i-a", "nat-a", "eipalloc-a", "vol-a", "alb-a", "tg-a"])

    def test_legacy_ingress_detectable_without_retained_vpc_id(self):
        project = self.config["project"]
        self.empty["describe-target-groups"]["TargetGroups"] = [{"TargetGroupArn": "old-tg"}]
        self.empty["describe-tags"] = {"TagDescriptions": [
            tagged("ResourceArn", "old-tg", **{"elbv2.k8s.aws/cluster": project,
                                              "ingress.k8s.aws/stack": f"capstone/{project}"}),
        ]}
        self.assertEqual(self.inventory.remaining(""), ["old-tg"])

    def test_ingress_wait_finds_stale_stack_and_shared_backend_group(self):
        cluster = self.config["cluster"]
        self.empty.update({
            "describe-load-balancers": {"LoadBalancers": [
                {"Type": "application", "LoadBalancerArn": "owned-alb", "VpcId": "vpc-a"},
                {"Type": "application", "LoadBalancerArn": "other-alb", "VpcId": "vpc-b"},
            ]},
            "describe-tags": {"TagDescriptions": [
                tagged("ResourceArn", "owned-alb", **{"elbv2.k8s.aws/cluster": cluster,
                                                     "ingress.k8s.aws/stack": "stale/name"}),
            ]},
            "describe-security-groups": {"SecurityGroups": [
                tagged("GroupId", "sg-a", **{"elbv2.k8s.aws/cluster": cluster,
                                                           "elbv2.k8s.aws/resource": "backend-sg"}),
            ]},
        })
        group = self.empty["describe-security-groups"]["SecurityGroups"][0]
        group["VpcId"] = "vpc-a"
        self.assertEqual(self.inventory.ingress_remaining("vpc-a"), ["sg-a", "owned-alb"])

    def test_aws_failure_fails_verification(self):
        self.client.side_effect = None
        self.client.return_value = subprocess.CompletedProcess([], 254, "", "AccessDenied")
        with self.assertRaisesRegex(InventoryError, "AccessDenied"):
            self.inventory.wait_until_empty(self.inventory.remaining, "")

    def test_malformed_or_incomplete_discovery_is_not_empty(self):
        self.empty["describe-vpcs"]["Vpcs"] = {}
        with self.assertRaisesRegex(InventoryError, "Invalid Vpcs"):
            self.inventory.wait_until_empty(self.inventory.remaining, "")
        self.empty["describe-vpcs"] = {"Vpcs": [], "NextToken": "missing-page"}
        with self.assertRaisesRegex(InventoryError, "Incomplete"):
            self.inventory.wait_until_empty(self.inventory.remaining, "")

    def test_incomplete_elb_tags_are_not_empty(self):
        self.empty["describe-target-groups"]["TargetGroups"] = [{"TargetGroupArn": "tg-a"}]
        self.empty["describe-tags"] = {"TagDescriptions": []}
        with self.assertRaisesRegex(InventoryError, "ELB tag inventory"):
            self.inventory.wait_until_empty(self.inventory.remaining, "")


if __name__ == "__main__":
    unittest.main()
