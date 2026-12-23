"""Regression checks for the deployment gate's identity and environment checks."""

import copy
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from check_appsmith_deployment import CheckFailed, gate, source_bindings


class DeploymentGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.contract = json.loads((ROOT / "appsmith/datasources.json").read_text())
        app = json.loads((ROOT / "appsmith/MushroomProcess.json").read_text())
        cls.bindings = source_bindings(app, cls.contract["datasources"])

    def setUp(self):
        target = dict(origin="https://appsmith.isolated.example.net", workspaceId="workspace", applicationId="app",
                      applicationUrls=["/app/sample"], pages={"page": "/app/sample/page"},
                      permissions=["operators"], public=False, gitConnected=False)
        self.profile = dict(environment="isolated", target=target, datasources={}, productionHosts=["prod.local"])
        self.observed = dict(environment="isolated", target=copy.deepcopy(target), version="v2.4.2",
                             artifactSha256="synthetic", phase="pre-publish", operatorAccessVerified=True,
                             productionEgressBlocked=True, syntheticDataVerified=True, datasources=[])
        for name, spec in self.contract["datasources"].items():
            if not spec["required"]:
                continue
            endpoint = "https://api.isolated.example.net" if spec["plugin"] == "restapi-plugin" else                 "database.isolated.example.net:5432/synthetic"
            self.profile["datasources"][name] = dict(id=name + "-id", gitSyncId=None, endpoint=endpoint)
            self.observed["datasources"].append(dict(
                name=name, id=name + "-id", gitSyncId=None, endpoint=endpoint, plugin=spec["plugin"],
                verifiedServices=spec["services"], probe=dict(action=spec["probe"], success=True,
                                                              readOnly=True, authenticated=True)))
            if spec["plugin"] == "restapi-plugin":
                self.observed["datasources"][-1].update(authenticationType=spec["authentication"], headerNames=["Content-Type"])
        self.observed["bindings"] = {action: self.profile["datasources"][name]["id"]
                                     for action, name in self.bindings["unpublishedAction"].items()}

    def check(self):
        gate("synthetic", self.contract, self.bindings, self.profile, self.observed, "pre-publish")

    def test_reuses_same_profile_and_rejects_changed_action_binding(self):
        self.check()
        self.observed["bindings"]["Fulfillment_apiWooAdmission"] = "another-workspace-id"
        with self.assertRaisesRegex(CheckFailed, "action/datasource bindings differ"):
            self.check()

    def test_rejects_duplicate_and_wrong_plugin(self):
        row = self.observed["datasources"][0]
        duplicate = dict(row, name=row["name"] + " #1", id="different")
        self.observed["datasources"].append(duplicate)
        with self.assertRaisesRegex(CheckFailed, "duplicate datasource"):
            self.check()
        self.observed["datasources"].pop()
        row["plugin"] = "wrong-plugin"
        with self.assertRaisesRegex(CheckFailed, "identity or plugin differs"):
            self.check()

    def test_rejects_rest_credentials_outside_the_encrypted_form(self):
        rows = [row for row in self.observed["datasources"] if row["plugin"] == "restapi-plugin"]
        self.assertEqual({row["authenticationType"] for row in rows}, {"apiKey", "bearerToken"})
        for row in rows:
            saved = dict(row)
            for change in (dict(authenticationType=None), dict(headerNames=None),
                           dict(headerNames=["X-MP-Fulfillment-Token"]), dict(headerNames=["authorization"])):
                row.update(change)
                with self.assertRaisesRegex(CheckFailed, "authentication"):
                    self.check()
                row.update(saved)
            self.check()

    def test_rejects_git_sync_identity_on_unrelated_datasource(self):
        sync_id = self.bindings["gitSyncIds"]["mushroomprocess-commerce-admission"]
        self.observed["datasources"].append(dict(name="other-app", id="other-id", gitSyncId=sync_id))
        with self.assertRaisesRegex(CheckFailed, "Conflicting datasource Git identity"):
            self.check()

    def test_rejects_placeholder_production_endpoint_and_failed_execution(self):
        row = next(row for row in self.observed["datasources"] if row["probe"]["action"] == "Fulfillment_apiWooAdmission")
        reviewed = self.profile["datasources"][row["name"]]
        row["endpoint"] = reviewed["endpoint"] = "https://admission.invalid"
        with self.assertRaisesRegex(CheckFailed, "placeholder"):
            self.check()
        row["endpoint"] = reviewed["endpoint"] = "https://prod.local"
        with self.assertRaisesRegex(CheckFailed, "Production endpoint"):
            self.check()
        row["endpoint"] = reviewed["endpoint"] = "https://admission.isolated.example.net"
        row["probe"]["success"] = False
        with self.assertRaisesRegex(CheckFailed, "successful authenticated read-only probe"):
            self.check()
