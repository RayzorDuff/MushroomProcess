#!/usr/bin/env python3
"""Collect credential-free Appsmith deployment observations for check_appsmith_deployment.py.

Builds the exact pre-import, pre-publish, and post-publish observation packets
expected by `scripts/check_appsmith_deployment.py` from reviewed private server
exports and probe results, preserving existing application and datasource IDs
and never exporting encrypted credentials.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_appsmith_deployment as gate_mod  # noqa: E402


def atomic_write_private(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def extract_action_bindings(installed_export: dict, phase: str) -> dict:
    """Extract {actionId: datasourceId} from an installed Appsmith CE export."""
    side = "publishedAction" if phase == "post-publish" else "unpublishedAction"
    ds_id_by_name = {}
    for ds in installed_export.get("datasourceList", []):
        name = ds.get("name")
        ds_id = ds.get("id") or ds.get("gitSyncId")
        if name and ds_id:
            ds_id_by_name[name] = ds_id
    bindings = {}
    for action in installed_export.get("actionList", []):
        if action.get("deleted"):
            continue
        body = action.get(side) or {}
        ds = body.get("datasource") or {}
        name = ds.get("name")
        if not name or name == "UNUSED_DATASOURCE":
            continue
        ds_id = ds.get("id") or ds_id_by_name.get(name)
        if not ds_id:
            raise gate_mod.CheckFailed(f"Missing datasource ID for action {action.get('id')}")
        bindings[action["id"]] = ds_id
    return bindings


def build_observation(*, phase: str, artifact_bytes: bytes, profile: dict,
                      datasources: list, appsmith_version: str = "v2.4.2",
                      installed_export: dict = None,
                      operator_access_verified: bool = True,
                      production_egress_blocked: bool = False,
                      synthetic_data_verified: bool = False) -> dict:
    """Assemble a credential-free observation packet for check_appsmith_deployment.py."""
    sanitized_ds = []
    for row in datasources:
        # Strip any accidental secret/auth fields; keep only gate-required metadata.
        sanitized_ds.append({
            "id": row["id"],
            "name": row["name"],
            "plugin": row["plugin"],
            "gitSyncId": row["gitSyncId"],
            "endpoint": row.get("endpoint", ""),
            "verifiedServices": list(row.get("verifiedServices", [])),
            "probe": dict(row.get("probe", {})),
        })
        if row["plugin"] == "restapi-plugin":
            # Names and type only. Header values are never recorded.
            sanitized_ds[-1].update(authenticationType=row.get("authenticationType"),
                                    headerNames=[str(name) for name in row["headerNames"]] if isinstance(row.get("headerNames"), list) else None)
    observed = {
        "phase": phase,
        "environment": profile["environment"],
        "version": appsmith_version,
        "artifactSha256": hashlib.sha256(artifact_bytes).hexdigest(),
        "target": dict(profile["target"]),
        "operatorAccessVerified": bool(operator_access_verified),
        "datasources": sanitized_ds,
    }
    if profile["environment"] != "production":
        observed["productionEgressBlocked"] = bool(production_egress_blocked)
        observed["syntheticDataVerified"] = bool(synthetic_data_verified)
    if phase != "pre-import":
        if installed_export is None:
            raise gate_mod.CheckFailed(f"--installed-export is required for {phase}")
        observed["bindings"] = extract_action_bindings(installed_export, phase)
    return observed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--phase", required=True, choices=("pre-import", "pre-publish", "post-publish"))
    parser.add_argument("--artifact", type=Path, default=ROOT / "appsmith/MushroomProcess.json")
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--datasources-observed", type=Path, required=True,
                        help="Private mode-0600 JSON list of observed datasource metadata and probe results")
    parser.add_argument("--installed-export", type=Path,
                        help="Private mode-0600 fresh server export for pre-publish/post-publish bindings")
    parser.add_argument("--appsmith-version", default="v2.4.2")
    parser.add_argument("--operator-access-verified", action="store_true")
    parser.add_argument("--production-egress-blocked", action="store_true")
    parser.add_argument("--synthetic-data-verified", action="store_true")
    parser.add_argument("--verify", action="store_true",
                        help="Immediately validate the collected observation with check_appsmith_deployment.gate")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    artifact_bytes = args.artifact.read_bytes()
    profile = gate_mod.read_private(args.profile)
    datasources = gate_mod.read_private(args.datasources_observed)
    installed = gate_mod.read_private(args.installed_export) if args.installed_export else None

    observed = build_observation(
        phase=args.phase,
        artifact_bytes=artifact_bytes,
        profile=profile,
        datasources=datasources,
        appsmith_version=args.appsmith_version,
        installed_export=installed,
        operator_access_verified=args.operator_access_verified,
        production_egress_blocked=args.production_egress_blocked,
        synthetic_data_verified=args.synthetic_data_verified,
    )
    if args.verify:
        contract = json.loads(gate_mod.MANIFEST.read_bytes())
        bindings = gate_mod.source_bindings(json.loads(artifact_bytes), contract["datasources"])
        gate_mod.gate(observed["artifactSha256"], contract, bindings, profile, observed, args.phase)
    atomic_write_private(args.output, observed)
    print(json.dumps({
        "phase": args.phase,
        "artifactSha256": observed["artifactSha256"],
        "datasources": len(observed["datasources"]),
        "verified": bool(args.verify),
    }, sort_keys=True))


if __name__ == "__main__":
    main()
