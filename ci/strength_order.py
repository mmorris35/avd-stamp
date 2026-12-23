#!/usr/bin/env python3
"""Strength order gate (A4): the REAL msgraph provider, at the pinned version, plans no change when Graph's order differs.

Graph returns an authentication strength's allowedCombinations in its own order and refuses a PATCH of them (405, live
2026-12-23), so modules/authstrength ignores changes to body.allowedCombinations. That rule lives in the Terraform module,
which the PowerShell fakes can't see. This gate plans a copy of the module against a state file that holds the strength
with the SAME combinations in ANOTHER order:

  terraform plan -refresh=false -detailed-exitcode      must exit 0 (no change)
  the same, on a copy WITHOUT the ignore_changes line   must exit 2 (the twin: the provider would send the PATCH)

Nothing is faked: the provider binary is the one `terraform init -lockfile=readonly` installs from the module's lock file.
The plan runs with no sign-in (AZURE_CONFIG_DIR is an empty folder, every ARM_ and AZURE_ variable is removed) and with
the proxy variables pointed at a closed local port, so a plan that needed the network or a credential fails (exit 1) and
this gate fails with it. Only `terraform init` uses the network, to fetch the pinned provider.

Usage: strength_order.py [--show]      exit 0 when both runs end as they must, else 1.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODULE = os.path.join("modules", "authstrength")
DATA = os.path.join("data", "auth-strength.json")
IGNORE_LINE = "ignore_changes = [body.allowedCombinations]"
STRENGTH_ID = "dddddddd-0000-0000-0000-000000000001"


def cty_tuple(values):
    return ["tuple", ["string"] * len(values)]


def state_for(strength):
    """A Terraform state (version 4) holding the strength as the provider stores it after Graph answered a read:
    the configured body, with allowedCombinations in another order (reversed)."""
    wanted = list(strength["combinations"])
    live = list(reversed(wanted))
    if live == wanted:
        raise SystemExit("FAIL: data holds fewer than two combinations; no other order exists to test")
    body = {"allowedCombinations": live, "description": strength["description"], "displayName": strength["display_name"]}
    body_type = ["object", {"allowedCombinations": cty_tuple(live), "description": "string", "displayName": "string"}]
    output = {"allowed_combinations": live}
    output_type = ["object", {"allowed_combinations": cty_tuple(live)}]
    attributes = {
        "api_version": "v1.0",
        "body": {"type": body_type, "value": body},
        "create_method": None,
        "create_query_parameters": None,
        "delete_query_parameters": None,
        "id": STRENGTH_ID,
        "ignore_missing_property": True,
        "output": {"type": output_type, "value": output},
        "read_query_parameters": None,
        "resource_url": strength["graph_url"] + "/" + STRENGTH_ID,
        "response_export_values": {"allowed_combinations": "allowedCombinations"},
        "retry": None,
        "timeouts": None,
        "update_method": None,
        "update_query_parameters": None,
        "url": strength["graph_url"],
    }
    return {
        "version": 4,
        "terraform_version": "1.15.1",
        "serial": 1,
        "lineage": "5f0e1d2c-0000-4000-8000-00000000a4a4",
        "outputs": {
            "allowed_combinations": {"value": wanted, "type": cty_tuple(wanted)},
            "policy_id": {"value": STRENGTH_ID, "type": "string"},
        },
        "resources": [
            {
                "mode": "managed",
                "type": "msgraph_resource",
                "name": "strength",
                "provider": 'provider["registry.terraform.io/microsoft/msgraph"]',
                "instances": [{"schema_version": 0, "attributes": attributes, "sensitive_attributes": []}],
            }
        ],
        "check_results": None,
    }


def offline_env(empty_dir):
    env = {k: v for k, v in os.environ.items() if not (k.startswith("ARM_") or k.startswith("AZURE_") or k.startswith("TF_VAR_"))}
    env.update({"AZURE_CONFIG_DIR": empty_dir, "CHECKPOINT_DISABLE": "1", "TF_IN_AUTOMATION": "1", "TF_INPUT": "0"})
    return env


def no_network(env):
    closed = "http://127.0.0.1:9"
    out = dict(env)
    for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
        out[k] = closed
    for k in ("NO_PROXY", "no_proxy"):
        out.pop(k, None)
    return out


def plan(work, name, strip_ignore, show):
    """Copies the module and data into work/<name>, writes the state, plans. Returns (exit code, output)."""
    top = os.path.join(work, name)
    module = os.path.join(top, MODULE)
    shutil.copytree(os.path.join(ROOT, MODULE), module, ignore=shutil.ignore_patterns(".terraform", "*.tfstate*"))
    os.makedirs(os.path.join(top, "data"))
    shutil.copy(os.path.join(ROOT, DATA), os.path.join(top, DATA))
    main_tf = os.path.join(module, "main.tf")
    with open(main_tf, encoding="utf-8") as f:
        text = f.read()
    if text.count(IGNORE_LINE) != 1:
        raise SystemExit(f"FAIL: {MODULE}/main.tf must hold the line '{IGNORE_LINE}' exactly once (found {text.count(IGNORE_LINE)})")
    if strip_ignore:
        with open(main_tf, "w", encoding="utf-8") as f:
            f.write(text.replace(IGNORE_LINE, "ignore_changes = []"))
    with open(os.path.join(ROOT, DATA), encoding="utf-8") as f:
        strength = json.load(f)
    with open(os.path.join(module, "terraform.tfstate"), "w", encoding="utf-8") as f:
        json.dump(state_for(strength), f, indent=2)
    empty = os.path.join(top, "empty-azure-config")
    os.makedirs(empty)
    env = offline_env(empty)
    init = subprocess.run(["terraform", f"-chdir={module}", "init", "-backend=false", "-lockfile=readonly", "-input=false", "-no-color"], env=env, capture_output=True, text=True)
    if init.returncode != 0:
        raise SystemExit(f"FAIL: terraform init ({name}) exited {init.returncode}\n{init.stdout}\n{init.stderr}")
    run = subprocess.run(["terraform", f"-chdir={module}", "plan", "-refresh=false", "-detailed-exitcode", "-input=false", "-no-color", "-lock=false"], env=no_network(env), capture_output=True, text=True)
    out = run.stdout + run.stderr
    if show:
        print(f"--- {name}: exit {run.returncode}\n{out}")
    return run.returncode, out


def main(argv):
    show = "--show" in argv
    work = tempfile.mkdtemp(prefix="strength-order-")
    try:
        ok = True
        code, out = plan(work, "module", strip_ignore=False, show=show)
        print(f"module as committed: terraform plan -refresh=false -detailed-exitcode exited {code} (must be 0)")
        if code != 0:
            ok = False
            print(out)
        code, out = plan(work, "twin", strip_ignore=True, show=show)
        print(f"twin without the ignore_changes line: exited {code} (must be 2)")
        if code != 2 or "allowedCombinations" not in out:
            ok = False
            print("the twin must exit 2 AND its plan must name allowedCombinations")
            print(out)
        print("RESULT: " + ("PASS" if ok else "FAIL"))
        return 0 if ok else 1
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
