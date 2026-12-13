"""Reconcile user service masks during full enforcement, never on bar ticks."""

import json
import os
import re
import subprocess
import tempfile
from pathlib import Path


def ctl(*args):
    result = subprocess.run(["systemctl", "--user", *args], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def change(path, updated, action, unit):
    # Stage before touching systemd. Publish immediately on success, before
    # stop/start, so a failed follow-up cannot lose ownership of a mask.
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        tmp = Path(f.name)
        try:
            for name, restore in sorted(updated.items()):
                f.write(name + ("" if restore else "\tinactive") + "\n")
            f.close()
            if action and ctl(action, unit) is None:
                return False
            tmp.replace(path)
            return True
        finally:
            tmp.unlink(missing_ok=True)


def reconcile(wanted, protected, dry, done, errors):
    path = Path(os.environ["OMCONTROL_DATA_DIR"]) / "masked_services"
    owned = {}
    if not dry:
        try:
            for line in path.read_text().splitlines():
                if line:
                    # Legacy one-name rows restored the unit on release.
                    owned[line.removesuffix("\tinactive")] = not line.endswith("\tinactive")
        except FileNotFoundError:
            pass

    def error(unit, message):
        print(json.dumps({"unit": unit, "error": message}), file=errors)

    for unit in sorted(wanted | owned.keys()):
        if not re.fullmatch(r"[A-Za-z0-9_:@][A-Za-z0-9_.@:-]*\.service", unit):
            error(unit, "invalid unit name")
            continue
        if protected(unit[:-8]):
            print(json.dumps({"pattern": unit, "error": "protected session process"}), file=errors)
            continue
        if not dry:
            load = ctl("show", "--property=LoadState", "--value", unit)
            if load not in ("loaded", "masked"):
                error(unit, "cannot verify unit state")
                continue
        if unit not in wanted:
            updated = owned.copy()
            restore = updated.pop(unit)
            if load != "masked":
                # Someone already released it. Forget ownership without
                # undoing a later decision to keep the service stopped.
                change(path, updated, None, unit)
                owned = updated
                continue
            if not change(path, updated, "unmask", unit):
                error(unit, "unmask failed")
                continue
            owned = updated
            if restore and ctl("start", unit) is None:
                error(unit, "unmasked but start failed")
                continue
            print(json.dumps({"unit": unit, "masked": "no"}), file=done)
            continue

        state = subprocess.check_output(["/bin/sh", str(Path(__file__).with_name("unit-state.sh")),
                                         unit], text=True).strip()
        if not dry:
            if load == "masked" and unit not in owned:
                error(unit, "already masked outside OmaControl")
                continue
            if state not in ("active", "inactive", "failed"):
                error(unit, "unknown or transitional activity state")
                continue
            if load != "masked":
                updated = {**owned, unit: state == "active"}
                if not change(path, updated, "mask", unit):
                    error(unit, "mask failed")
                    continue
                owned = updated
            if ctl("stop", unit) is None:
                error(unit, "masked but stop failed")
                continue
        print(json.dumps({"unit": unit, "masked": "yes", "state": state}), file=done)
