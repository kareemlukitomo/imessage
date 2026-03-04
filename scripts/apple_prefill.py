#!/usr/bin/env python3
"""Apply optional apple.yaml prefills and embedded credentials.

This utility is intentionally tolerant to schema variants so existing local
patch formats can be mapped into the bridge config/state with minimal churn.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Any

import yaml


def _err(msg: str) -> None:
    print(f"[apple-prefill] {msg}", file=sys.stderr)


def _load_yaml(path: Path) -> dict[str, Any]:
    if not path.exists():
        raise FileNotFoundError(f"apple.yaml not found: {path}")
    data = yaml.safe_load(path.read_text())
    if data is None:
        return {}
    if not isinstance(data, dict):
        raise ValueError("apple.yaml root must be a mapping")
    return data


def _deep_merge(dst: dict[str, Any], src: dict[str, Any]) -> dict[str, Any]:
    for key, value in src.items():
        if isinstance(value, dict) and isinstance(dst.get(key), dict):
            _deep_merge(dst[key], value)
        else:
            dst[key] = value
    return dst


def _merge_candidates(root: dict[str, Any], keys: list[str]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key in keys:
        value = root.get(key)
        if isinstance(value, dict):
            _deep_merge(out, value)
    return out


def _pick_nested(root: dict[str, Any], path: tuple[str, ...]) -> Any:
    cur: Any = root
    for part in path:
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def _coerce_json_obj(value: Any, label: str) -> dict[str, Any] | None:
    if value is None:
        return None
    if isinstance(value, dict):
        return value
    if isinstance(value, str):
        stripped = value.strip()
        if not stripped:
            return None
        try:
            parsed = json.loads(stripped)
            if isinstance(parsed, dict):
                return parsed
            raise ValueError(f"{label} parsed to non-object JSON")
        except json.JSONDecodeError:
            p = Path(stripped)
            if p.exists():
                parsed = json.loads(p.read_text())
                if isinstance(parsed, dict):
                    return parsed
                raise ValueError(f"{label} file parsed to non-object JSON")
            raise
    raise ValueError(f"{label} must be mapping, JSON string, or JSON file path")


def _read_text_candidate(value: Any, *, allow_object: bool = False) -> str | None:
    if value is None:
        return None
    if allow_object and isinstance(value, dict):
        return json.dumps(value, separators=(",", ":"), sort_keys=True)
    if isinstance(value, (int, float, bool)):
        return str(value)
    if isinstance(value, str):
        stripped = value.strip()
        if not stripped:
            return None
        p = Path(stripped)
        if p.exists() and p.is_file():
            return p.read_text()
        return value
    return None


def _read_b64_candidate(value: Any) -> str | None:
    text = _read_text_candidate(value)
    if not text:
        return None
    payload = "".join(text.split())
    decoded = base64.b64decode(payload).decode("utf-8")
    return decoded


def _write_file(path: Path, content: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    os.chmod(path, mode)


def _copytree(src: Path, dst: Path) -> None:
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst)


def _normalize_config_patch(root: dict[str, Any]) -> dict[str, Any]:
    patch: dict[str, Any] = {}

    for key in ("config", "config_patch", "bridge_config", "mautrix_config", "mautrix_imessage_config"):
        value = root.get(key)
        if isinstance(value, dict):
            _deep_merge(patch, value)

    nested_cfg = _pick_nested(root, ("bridge", "config"))
    if isinstance(nested_cfg, dict):
        _deep_merge(patch, nested_cfg)

    known_toplevel = [
        "homeserver",
        "appservice",
        "network",
        "backfill",
        "database",
        "encryption",
        "logging",
        "metrics",
        "manhole",
        "provisioning",
    ]
    for key in known_toplevel:
        value = root.get(key)
        if value is not None:
            patch[key] = value

    aliases = _merge_candidates(root, ["prefs", "preferences", "defaults", "apple", "network_prefill"])
    _deep_merge(aliases, root)

    network_aliases = {
        "displayname_template": "displayname_template",
        "cloudkit_backfill": "cloudkit_backfill",
        "backfill_source": "backfill_source",
        "preferred_handle": "preferred_handle",
        "initial_sync_days": "initial_sync_days",
    }
    net_patch: dict[str, Any] = {}
    for source_key, target_key in network_aliases.items():
        value = aliases.get(source_key)
        if value is not None:
            net_patch[target_key] = value
    if net_patch:
        patch.setdefault("network", {})
        if isinstance(patch["network"], dict):
            _deep_merge(patch["network"], net_patch)

    return patch


def cmd_apply_config(args: argparse.Namespace) -> int:
    apple_path = Path(args.apple).expanduser().resolve()
    config_path = Path(args.config).expanduser().resolve()

    root = _load_yaml(apple_path)
    patch = _normalize_config_patch(root)

    if config_path.exists():
        current = yaml.safe_load(config_path.read_text())
        if current is None:
            current = {}
        if not isinstance(current, dict):
            raise ValueError(f"Config at {config_path} is not a mapping")
    else:
        current = {}

    if patch:
        _deep_merge(current, patch)
        config_path.parent.mkdir(parents=True, exist_ok=True)
        config_path.write_text(yaml.safe_dump(current, sort_keys=False))
        _err(f"Applied config prefill from {apple_path} to {config_path}")
    else:
        _err(f"No config patch keys found in {apple_path}, skipping")
    return 0


def _extract_bbctl(root: dict[str, Any]) -> dict[str, Any] | None:
    bbctl = _pick_nested(root, ("credentials", "bbctl"))
    if not isinstance(bbctl, dict):
        bbctl = root.get("bbctl") if isinstance(root.get("bbctl"), dict) else {}

    bbctl_cfg: dict[str, Any] = {}

    direct = _coerce_json_obj(bbctl.get("config_json"), "bbctl.config_json") if bbctl.get("config_json") is not None else None
    if direct is None and bbctl.get("config") is not None:
        direct = _coerce_json_obj(bbctl.get("config"), "bbctl.config")
    if direct is None and root.get("bbctl_config_json") is not None:
        direct = _coerce_json_obj(root.get("bbctl_config_json"), "bbctl_config_json")
    if direct is not None:
        _deep_merge(bbctl_cfg, direct)

    device_id = bbctl.get("device_id") or root.get("bbctl_device_id")
    username = bbctl.get("username") or root.get("bbctl_username")
    access_token = bbctl.get("access_token") or root.get("bbctl_access_token")
    cluster_id = bbctl.get("cluster_id") or root.get("bbctl_cluster_id")

    if any(v is not None for v in (device_id, username, access_token, cluster_id)):
        if device_id is not None:
            bbctl_cfg["device_id"] = str(device_id)
        envs = bbctl_cfg.setdefault("environments", {})
        if not isinstance(envs, dict):
            envs = {}
            bbctl_cfg["environments"] = envs
        prod = envs.setdefault("prod", {})
        if not isinstance(prod, dict):
            prod = {}
            envs["prod"] = prod
        if username is not None:
            prod["username"] = str(username)
        if access_token is not None:
            prod["access_token"] = str(access_token)
        if cluster_id is not None:
            prod["cluster_id"] = str(cluster_id)

    if not bbctl_cfg:
        return None
    return bbctl_cfg


def _extract_bridge_values(root: dict[str, Any]) -> dict[str, Any]:
    bridge = _pick_nested(root, ("credentials", "bridge"))
    if not isinstance(bridge, dict):
        bridge = root.get("bridge") if isinstance(root.get("bridge"), dict) else {}

    out: dict[str, Any] = {}

    candidates = {
        "session_json": [
            bridge.get("session_json"),
            bridge.get("session"),
            bridge.get("session_json_path"),
            root.get("session_json"),
            root.get("bridge_session_json"),
            root.get("session_json_path"),
        ],
        "session_json_b64": [
            bridge.get("session_json_base64"),
            root.get("session_json_base64"),
            root.get("bridge_session_json_base64"),
        ],
        "keystore_plist": [
            bridge.get("keystore_plist"),
            bridge.get("keystore"),
            bridge.get("keystore_plist_path"),
            root.get("keystore_plist"),
            root.get("keystore_plist_path"),
        ],
        "keystore_plist_b64": [
            bridge.get("keystore_plist_base64"),
            root.get("keystore_plist_base64"),
        ],
        "trustedpeers_plist": [
            bridge.get("trustedpeers_plist"),
            bridge.get("trusted_peers_plist"),
            bridge.get("trustedpeers"),
            bridge.get("trustedpeers_plist_path"),
            root.get("trustedpeers_plist"),
            root.get("trustedpeers_plist_path"),
            root.get("trusted_peers_plist"),
        ],
        "trustedpeers_plist_b64": [
            bridge.get("trustedpeers_plist_base64"),
            root.get("trustedpeers_plist_base64"),
        ],
        "config_yaml": [
            bridge.get("config_yaml"),
            bridge.get("bridge_config_yaml"),
            bridge.get("config_yaml_path"),
            root.get("config_yaml"),
            root.get("bridge_config_yaml"),
            root.get("config_yaml_path"),
        ],
        "config_yaml_b64": [
            bridge.get("config_yaml_base64"),
            root.get("config_yaml_base64"),
        ],
        "anisette_dir": [
            bridge.get("anisette_dir"),
            bridge.get("anisette_path"),
            root.get("anisette_dir"),
            root.get("anisette_path"),
        ],
    }

    for key, vals in candidates.items():
        for value in vals:
            if value is None:
                continue
            out[key] = value
            break

    if isinstance(bridge.get("anisette_files"), dict):
        out["anisette_files"] = bridge.get("anisette_files")
    elif isinstance(root.get("anisette_files"), dict):
        out["anisette_files"] = root.get("anisette_files")

    return out


def cmd_apply_credentials(args: argparse.Namespace) -> int:
    apple_path = Path(args.apple).expanduser().resolve()
    root = _load_yaml(apple_path)

    data_dir = Path(args.data_dir).expanduser().resolve()
    xdg_data_home = Path(args.xdg_data_home).expanduser().resolve()
    xdg_config_home = Path(args.xdg_config_home).expanduser().resolve()
    config_path = Path(args.config).expanduser().resolve()

    session_dir = xdg_data_home / "mautrix-imessage"
    bbctl_cfg_path = xdg_config_home / "bbctl" / "config.json"
    anisette_dst = data_dir / "state" / "anisette"

    wrote_any = False

    bbctl_cfg = _extract_bbctl(root)
    if bbctl_cfg:
        bbctl_cfg_path.parent.mkdir(parents=True, exist_ok=True)
        bbctl_cfg_path.write_text(json.dumps(bbctl_cfg, indent=2, sort_keys=True))
        os.chmod(bbctl_cfg_path, 0o600)
        _err(f"Wrote bbctl config: {bbctl_cfg_path}")
        wrote_any = True

    bridge_vals = _extract_bridge_values(root)

    session_text = None
    if "session_json" in bridge_vals:
        value = bridge_vals["session_json"]
        if isinstance(value, dict):
            session_text = json.dumps(value, separators=(",", ":"), sort_keys=True)
        else:
            session_text = _read_text_candidate(value)
    if session_text is None and bridge_vals.get("session_json_b64") is not None:
        session_text = _read_b64_candidate(bridge_vals.get("session_json_b64"))
    if session_text:
        _write_file(session_dir / "session.json", session_text)
        _err(f"Wrote bridge session: {session_dir / 'session.json'}")
        wrote_any = True

    keystore_text = None
    if bridge_vals.get("keystore_plist") is not None:
        keystore_text = _read_text_candidate(bridge_vals.get("keystore_plist"))
    if keystore_text is None and bridge_vals.get("keystore_plist_b64") is not None:
        keystore_text = _read_b64_candidate(bridge_vals.get("keystore_plist_b64"))
    if keystore_text:
        _write_file(session_dir / "keystore.plist", keystore_text)
        _err(f"Wrote keystore: {session_dir / 'keystore.plist'}")
        wrote_any = True

    trustedpeers_text = None
    if bridge_vals.get("trustedpeers_plist") is not None:
        trustedpeers_text = _read_text_candidate(bridge_vals.get("trustedpeers_plist"))
    if trustedpeers_text is None and bridge_vals.get("trustedpeers_plist_b64") is not None:
        trustedpeers_text = _read_b64_candidate(bridge_vals.get("trustedpeers_plist_b64"))
    if trustedpeers_text:
        _write_file(session_dir / "trustedpeers.plist", trustedpeers_text)
        _err(f"Wrote trusted peers: {session_dir / 'trustedpeers.plist'}")
        wrote_any = True

    cfg_text = None
    if bridge_vals.get("config_yaml") is not None:
        cfg_text = _read_text_candidate(bridge_vals.get("config_yaml"))
    if cfg_text is None and bridge_vals.get("config_yaml_b64") is not None:
        cfg_text = _read_b64_candidate(bridge_vals.get("config_yaml_b64"))
    if cfg_text:
        _write_file(config_path, cfg_text)
        _err(f"Wrote bridge config from apple.yaml: {config_path}")
        wrote_any = True

    anisette_src_raw = bridge_vals.get("anisette_dir")
    anisette_src = None
    if anisette_src_raw is not None:
        text = _read_text_candidate(anisette_src_raw)
        if text:
            p = Path(text).expanduser()
            if p.exists() and p.is_dir():
                anisette_src = p.resolve()
    if anisette_src is not None:
        anisette_dst.parent.mkdir(parents=True, exist_ok=True)
        _copytree(anisette_src, anisette_dst)
        _err(f"Copied anisette directory: {anisette_src} -> {anisette_dst}")
        wrote_any = True

    anisette_files = bridge_vals.get("anisette_files")
    if isinstance(anisette_files, dict):
        anisette_written = False
        for rel_path, value in anisette_files.items():
            if not isinstance(rel_path, str):
                continue
            norm = rel_path.replace("\\", "/").lstrip("/")
            target = anisette_dst / norm
            content = _read_text_candidate(value)
            if content is None and isinstance(value, dict) and "base64" in value:
                content = _read_b64_candidate(value.get("base64"))
            if content is None:
                continue
            _write_file(target, content)
            wrote_any = True
            anisette_written = True
        if anisette_written:
            _err(f"Wrote anisette file overrides under: {anisette_dst}")

    if not wrote_any:
        _err(f"No credential payload found in {apple_path}")
    return 0


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Apply apple.yaml config/state prefills")
    sub = parser.add_subparsers(dest="cmd", required=True)

    apply_cfg = sub.add_parser("apply-config", help="Patch bridge config.yaml from apple.yaml")
    apply_cfg.add_argument("--apple", required=True, help="Path to apple.yaml")
    apply_cfg.add_argument("--config", required=True, help="Path to bridge config.yaml")
    apply_cfg.set_defaults(func=cmd_apply_config)

    apply_creds = sub.add_parser("apply-credentials", help="Write credentials/state from apple.yaml")
    apply_creds.add_argument("--apple", required=True, help="Path to apple.yaml")
    apply_creds.add_argument("--data-dir", required=True, help="Bridge DATA_DIR")
    apply_creds.add_argument("--xdg-data-home", required=True, help="XDG_DATA_HOME")
    apply_creds.add_argument("--xdg-config-home", required=True, help="XDG_CONFIG_HOME")
    apply_creds.add_argument("--config", required=True, help="Path to bridge config.yaml")
    apply_creds.set_defaults(func=cmd_apply_credentials)

    return parser


def main() -> int:
    parser = _build_parser()
    args = parser.parse_args()
    try:
        return int(args.func(args))
    except Exception as exc:  # noqa: BLE001
        _err(f"ERROR: {exc}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
