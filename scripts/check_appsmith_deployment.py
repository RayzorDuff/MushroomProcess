#!/usr/bin/env python3
"""Check reviewed, credential-free Appsmith deployment evidence before import or publish."""

import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "appsmith/datasources.json"
PLAIN_HEADERS = {"accept", "content-type"}  # Names that never carry a credential.


class CheckFailed(ValueError):
    """A failure with a safe diagnostic."""


def require(condition, message):
    if not condition:
        raise CheckFailed(message)


def read_private(path):
    with path.open() as stream:
        mode = os.fstat(stream.fileno()).st_mode
        require(stat.S_ISREG(mode) and not mode & 0o077, "Use a private mode-0600 JSON file")
        return json.load(stream)


def source_bindings(app, manifest):
    definitions = {}
    for datasource in app["datasourceList"]:
        name = datasource["name"]
        require(name in manifest, "Undeclared datasource in export")
        require(name not in definitions, f"Duplicate datasource definition for {name}")
        require(datasource["pluginId"] == manifest[name]["plugin"], f"Plugin drift for {name}")
        definitions[name] = datasource["pluginId"]

    sides = {"gitSyncIds": {d["name"]: d["gitSyncId"] for d in app["datasourceList"]}}
    for side in ("unpublishedAction", "publishedAction"):
        bindings = {}
        for action in app["actionList"]:
            datasource = (action.get(side) or {}).get("datasource") or {}
            name = datasource.get("name")
            if name == "UNUSED_DATASOURCE" or action.get("deleted"):
                continue
            require(name in definitions, "Action datasource missing from canonical export or manifest")
            require(manifest[name]["required"], f"Declare {name} required before binding current actions")
            require(action["id"] not in bindings, "Duplicate canonical action identity")
            bindings[action["id"]] = name
        for name, spec in manifest.items():
            if spec["required"]:
                require(bindings.get(spec["probe"]) == name, f"Missing reviewed probe binding for {name}")
        sides[side] = bindings
    return sides


def endpoint(value, plugin):
    if plugin == "restapi-plugin":
        parts = urlsplit(value)
        require(parts.scheme in ("http", "https") and not any(
            (parts.username, parts.password, parts.query, parts.fragment)
        ), "Use a credential-free HTTP base URL")
    else:
        parts = urlsplit("//" + value)
        require(not any((parts.username, parts.password, parts.query, parts.fragment))
                and parts.port and re.fullmatch(r"/[A-Za-z0-9_.-]+", parts.path),
                "Use a credential-free PostgreSQL host:port/database endpoint")
    host = parts.hostname or ""
    require(bool(host) and host not in ("localhost", "example.com", "example.org", "example.net") and not host.endswith((".invalid", ".example", ".test", ".localhost"))
            and not any(marker in host for marker in ("placeholder", "change-me", "your-")),
            "Datasource endpoint is missing or a placeholder")
    return host


def gate(app_sha, contract, bindings, profile, observed, phase):
    manifest = contract["datasources"]
    target = profile["target"]
    for field in ("workspaceId", "applicationId", "applicationUrls", "pages", "permissions"):
        require(bool(target[field]), "Record the complete application identity and permissions")
    require(observed["phase"] == phase, "Use evidence collected for this deployment phase")
    require(profile["environment"] in ("production", "test3", "isolated"), "Unknown deployment environment")
    require(observed["environment"] == profile["environment"], "Deployment environment differs")
    require(observed["version"] == contract["appsmithVersion"], "Appsmith version differs")
    require(observed["artifactSha256"] == app_sha, "Candidate artifact changed")
    require(observed["target"] == target, "Application ID, workspace, URLs or permissions differ")
    endpoint(target["origin"], "restapi-plugin")
    require(target["public"] is False and target["gitConnected"] is False,
            "Expected a private application using the existing-application JSON update")
    require(observed["operatorAccessVerified"] is True, "Check application and datasource execute permissions")

    inventory = observed["datasources"]
    expected = profile["datasources"]
    mandatory = {name for name, spec in manifest.items() if spec["required"]}
    discovered = {row["name"] for row in inventory} & manifest.keys()
    require(mandatory | discovered <= expected.keys() <= manifest.keys(), "Datasource profile is incomplete")
    ids = set()
    for name, approved in expected.items():
        matches = [row for row in inventory if row["name"] == name or row["name"].startswith(name + " #")]
        require(len(matches) == 1 and matches[0]["name"] == name, f"Missing or duplicate datasource {name}")
        row = matches[0]
        spec = manifest[name]
        require(row["id"] == approved["id"] and row["id"] and row["id"] not in ids
                and row["plugin"] == spec["plugin"], f"Datasource identity or plugin differs for {name}")
        ids.add(row["id"])
        require(row["gitSyncId"] == approved["gitSyncId"], f"Datasource Git identity differs for {name}")
        candidate_git_id = bindings["gitSyncIds"].get(name)
        if candidate_git_id:
            require(all(other.get("gitSyncId") != candidate_git_id or other["id"] == row["id"]
                        for other in inventory), f"Conflicting datasource Git identity for {name}")
        if name not in mandatory:
            continue
        require(row["endpoint"] == approved["endpoint"], f"Endpoint differs for {name}")
        host = endpoint(approved["endpoint"], spec["plugin"])
        if name == "mushroomprocess-commerce-admission" and profile["environment"] == "production":
            private_networks = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
            address = ipaddress.ip_address(host)
            require(any(address in ipaddress.ip_network(network) for network in private_networks),
                    "Use the reviewed private IPv4 Appsmith bridge gateway for production admission")
        if spec["plugin"] == "restapi-plugin":
            # Appsmith encrypts the authentication form. A value in the plain header list is stored
            # readable in its database and returned by its API.
            require(row.get("authenticationType") == spec["authentication"],
                    f"Use {spec['authentication']} authentication for {name}")
            names = row.get("headerNames")
            require(isinstance(names, list) and {str(item).lower() for item in names} <= PLAIN_HEADERS,
                    f"Move the plain header credential of {name} into its authentication form")
        require(set(row["verifiedServices"]) == set(spec["services"]), f"Backend checks incomplete for {name}")
        probe = row["probe"]
        require(probe["action"] == spec["probe"] and probe["success"] is True
                and probe["readOnly"] is True and probe["authenticated"] is True,
                f"Missing successful authenticated read-only probe for {name}")

    if profile["environment"] != "production":
        require(observed["productionEgressBlocked"] is True and observed["syntheticDataVerified"] is True,
                "Verify isolated backends and a production egress fence before probing or importing")
        forbidden = set(profile["productionHosts"])
        require(bool(forbidden), "Record the production host/IP deny-set")
        for name, item in expected.items():
            if item.get("endpoint"):
                require(endpoint(item["endpoint"], manifest[name]["plugin"]) not in forbidden,
                        f"Production endpoint used for {name}")
        require(endpoint(target["origin"], "restapi-plugin") not in forbidden, "Production Appsmith origin in test profile")

    if phase != "pre-import":
        side = "publishedAction" if phase == "post-publish" else "unpublishedAction"
        expected_bindings = {action: expected[name]["id"] for action, name in bindings[side].items()}
        require(observed["bindings"] == expected_bindings, "Installed action/datasource bindings differ")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifact", type=Path, default=ROOT / "appsmith/MushroomProcess.json")
    parser.add_argument("--phase", choices=("source", "pre-import", "pre-publish", "post-publish"), default="source")
    parser.add_argument("--profile", type=Path)
    parser.add_argument("--observed", type=Path)
    parser.add_argument("--installed-export", type=Path,
                        help="private fresh server export for resolving installed action bindings")
    args = parser.parse_args()
    try:
        raw = args.artifact.read_bytes()
        contract = json.loads(MANIFEST.read_bytes())
        bindings = source_bindings(json.loads(raw), contract["datasources"])
        if args.phase != "source":
            require(args.profile and args.observed, "Supply private target and fresh deployment evidence")
            profile, observed = read_private(args.profile), read_private(args.observed)
            if args.installed_export:
                installed = source_bindings(read_private(args.installed_export), contract["datasources"])
                side = "publishedAction" if args.phase == "post-publish" else "unpublishedAction"
                records = {row["name"]: row["id"] for row in observed["datasources"]}
                observed["bindings"] = {action: records[name] for action, name in installed[side].items()}
            gate(hashlib.sha256(raw).hexdigest(), contract, bindings, profile, observed, args.phase)
    except (OSError, ValueError, KeyError, TypeError) as error:
        # JSON and urlsplit errors may include private input. Emit only errors defined above.
        message = str(error) if isinstance(error, CheckFailed) else None
        parser.exit(1, (message or "Invalid Appsmith artifact, profile or deployment evidence") + "\n")
    print(f"Appsmith {args.phase} checks passed")


if __name__ == "__main__":
    main()
