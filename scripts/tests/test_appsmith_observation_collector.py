import copy
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_appsmith_deployment as gate_mod  # noqa: E402
import collect_appsmith_deployment_observations as collector  # noqa: E402


class AppsmithObservationCollectorTests(unittest.TestCase):
    def setUp(self):
        self.artifact_bytes = (ROOT / "appsmith/MushroomProcess.json").read_bytes()
        self.artifact = json.loads(self.artifact_bytes)
        self.contract = json.loads(gate_mod.MANIFEST.read_bytes())
        self.bindings = gate_mod.source_bindings(self.artifact, self.contract["datasources"])
        self.profile_ds = {}
        self.observed_ds = []
        installed = copy.deepcopy(self.artifact)
        for idx, ds in enumerate(installed["datasourceList"], start=1):
            name = ds["name"]
            spec = self.contract["datasources"][name]
            ds_id = f"ds-id-{idx}"
            git_sync = f"git-sync-{idx}"
            ds["id"] = ds_id
            ep = (f"10.10.0.{idx}:5432/mp_test" if spec["plugin"] == "postgres-plugin"
                  else f"http://10.10.0.{idx}:810{idx}")
            self.profile_ds[name] = {
                "id": ds_id,
                "gitSyncId": git_sync,
                "endpoint": ep,
            }
            self.observed_ds.append({
                "id": ds_id,
                "name": name,
                "plugin": spec["plugin"],
                "gitSyncId": git_sync,
                "endpoint": ep,
                "verifiedServices": list(spec["services"]),
                "probe": {
                    "action": spec["probe"],
                    "success": True,
                    "readOnly": True,
                    "authenticated": True,
                },
                # Accidental secret must be stripped by collector.
                "bearerToken": "MUST_NOT_LEAK",
            })
            if spec["plugin"] == "restapi-plugin":
                self.observed_ds[-1].update(authenticationType=spec["authentication"], headerNames=[],
                                            headers=[{"key": "X", "value": "MUST_NOT_LEAK"}])
        for action in installed["actionList"]:
            for side in ("unpublishedAction", "publishedAction"):
                ds = (action.get(side) or {}).get("datasource") or {}
                name = ds.get("name")
                if name in self.profile_ds:
                    ds["id"] = self.profile_ds[name]["id"]
        self.installed = installed
        self.profile = {
            "environment": "isolated",
            "productionHosts": ["dankmushrooms.net", "192.0.2.10"],
            "target": {
                "workspaceId": "ws-1",
                "applicationId": "app-1",
                "origin": "https://appsmith-isolated.internal",
                "applicationUrls": ["https://appsmith-isolated.internal/app/mp"],
                "pages": ["Fulfillment", "Inventory & Commerce Mapping"],
                "permissions": ["read:applications", "execute:actions"],
                "public": False,
                "gitConnected": False,
            },
            "datasources": self.profile_ds,
        }

    def test_pre_import_pre_publish_and_post_publish_pass_gate_repeatedly(self):
        for _ in range(2):  # Repeated import/publish stability
            for phase in ("pre-import", "pre-publish", "post-publish"):
                obs = collector.build_observation(
                    phase=phase,
                    artifact_bytes=self.artifact_bytes,
                    profile=self.profile,
                    datasources=self.observed_ds,
                    installed_export=None if phase == "pre-import" else self.installed,
                    operator_access_verified=True,
                    production_egress_blocked=True,
                    synthetic_data_verified=True,
                )
                self.assertNotIn("MUST_NOT_LEAK", json.dumps(obs))
                gate_mod.gate(obs["artifactSha256"], self.contract, self.bindings,
                              self.profile, obs, phase)

    def test_duplicate_datasource_fails_gate(self):
        dup = copy.deepcopy(self.observed_ds)
        dup.append(dict(dup[0], id="ds-dup", name=dup[0]["name"] + " #1"))
        obs = collector.build_observation(
            phase="pre-import",
            artifact_bytes=self.artifact_bytes,
            profile=self.profile,
            datasources=dup,
            operator_access_verified=True,
            production_egress_blocked=True,
            synthetic_data_verified=True,
        )
        with self.assertRaisesRegex(gate_mod.CheckFailed, "Missing or duplicate datasource"):
            gate_mod.gate(obs["artifactSha256"], self.contract, self.bindings,
                          self.profile, obs, "pre-import")


if __name__ == "__main__":
    unittest.main()
