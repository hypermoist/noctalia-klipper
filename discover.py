#!/usr/bin/env python3
"""Find Moonraker (Klipper) instances on the local network.

Two sources, merged and de-duplicated by URL:
  * mDNS  - `avahi-browse` for `_moonraker._tcp` (Moonraker's [zeroconf] component)
  * scan  - a TCP connect sweep of the local IPv4 subnets on the Moonraker port,
            confirmed with GET /server/info so random services are not reported

Prints one JSON object on stdout:
  {"printers": [{"url", "host", "port", "name", "state", "app", "source", "auth"}], "subnets": [...], "errors": [...]}

Only the Python standard library is used.
"""

import argparse
import concurrent.futures
import ipaddress
import json
import shutil
import socket
import subprocess
import sys
import urllib.error
import urllib.request

SKIP_IFACE_PREFIXES = ("lo", "docker", "br-", "veth", "virbr", "vnet", "tun", "tap", "wg", "tailscale", "zt", "podman", "cni", "flannel", "kube")
MAX_HOSTS_PER_SUBNET = 1024  # wider subnets are narrowed to the /24 around our own address


def local_subnets():
    subnets = []
    try:
        out = subprocess.run(["ip", "-4", "-o", "addr", "show", "scope", "global"], capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.SubprocessError):
        return subnets
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        iface, cidr = parts[1], parts[3]
        if iface.startswith(SKIP_IFACE_PREFIXES):
            continue
        try:
            itf = ipaddress.ip_interface(cidr)
        except ValueError:
            continue
        net = itf.network
        if net.num_addresses > MAX_HOSTS_PER_SUBNET:
            net = ipaddress.ip_interface(f"{itf.ip}/24").network
        subnets.append(str(net))
    return subnets


def http_json(url, api_key, timeout):
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    if api_key:
        req.add_header("X-Api-Key", api_key)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def probe(host, port, api_key, timeout):
    """Confirm a Moonraker at host:port. Returns a printer dict or None."""
    base = f"http://{host}:{port}" if ":" not in host else f"http://[{host}]:{port}"
    printer = {"url": base, "host": host, "port": port, "name": host, "state": "", "app": "Klipper", "auth": False}
    try:
        info = http_json(base + "/server/info", api_key, timeout).get("result", {})
    except urllib.error.HTTPError as err:
        if err.code in (401, 403):
            printer["auth"] = True
            printer["state"] = "unauthorized"
            return printer
        return None
    except (OSError, ValueError):
        return None
    if "klippy_state" not in info and "moonraker_version" not in info:
        return None
    printer["state"] = info.get("klippy_state", "")
    try:
        pinfo = http_json(base + "/printer/info", api_key, timeout).get("result", {})
        printer["name"] = pinfo.get("hostname") or host
        printer["app"] = pinfo.get("app") or "Klipper"
        printer["state"] = pinfo.get("state") or printer["state"]
    except (OSError, ValueError):
        pass
    return printer


def port_open(host, port, timeout):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def mdns(timeout):
    found = []
    if not shutil.which("avahi-browse"):
        return found
    try:
        out = subprocess.run(["avahi-browse", "-rtpk", "_moonraker._tcp"], capture_output=True, text=True, timeout=timeout).stdout
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode() if isinstance(exc.stdout, bytes) else (exc.stdout or "")
    except OSError:
        return found
    for line in out.splitlines():
        # =;iface;proto;name;type;domain;hostname;address;port;txt
        f = line.split(";")
        if len(f) >= 9 and f[0] == "=" and f[2] == "IPv4":
            try:
                found.append((f[7], int(f[8]), f[3]))
            except ValueError:
                pass
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7125)
    ap.add_argument("--subnet", action="append", default=[])
    ap.add_argument("--api-key", default="")
    ap.add_argument("--connect-timeout", type=float, default=0.4)
    ap.add_argument("--no-mdns", action="store_true")
    ap.add_argument("--no-scan", action="store_true")
    args = ap.parse_args()

    errors = []
    results = {}
    subnets = args.subnet or local_subnets()

    candidates = set()
    mdns_names = {}
    if not args.no_mdns:
        for host, port, name in mdns(4):
            candidates.add((host, port))
            mdns_names[(host, port)] = name

    if not args.no_scan:
        hosts = []
        for s in subnets:
            try:
                net = ipaddress.ip_network(s, strict=False)
            except ValueError:
                errors.append(f"bad subnet {s}")
                continue
            if net.num_addresses > MAX_HOSTS_PER_SUBNET * 4:
                errors.append(f"subnet {s} too large, skipped")
                continue
            hosts.extend(str(h) for h in net.hosts())
        with concurrent.futures.ThreadPoolExecutor(max_workers=192) as pool:
            for host, ok in zip(hosts, pool.map(lambda h: port_open(h, args.port, args.connect_timeout), hosts)):
                if ok:
                    candidates.add((host, args.port))

    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
        futures = {pool.submit(probe, h, p, args.api_key, 2.5): (h, p) for h, p in candidates}
        for fut in concurrent.futures.as_completed(futures):
            printer = fut.result()
            if not printer:
                continue
            key = futures[fut]
            printer["source"] = "mdns" if key in mdns_names else "scan"
            if printer["name"] == printer["host"] and key in mdns_names:
                printer["name"] = mdns_names[key]
            results[printer["url"]] = printer

    printers = sorted(results.values(), key=lambda p: tuple(int(x) if x.isdigit() else 0 for x in p["host"].split(".")))
    json.dump({"printers": printers, "subnets": subnets, "errors": errors}, sys.stdout)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
