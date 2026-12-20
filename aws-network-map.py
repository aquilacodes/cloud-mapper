#!/usr/bin/env python3
"""
aws-network-map.py - read-only network topology of one AWS region, drawn as a diagram.

Shows VPCs, subnets grouped as public / private (via NAT) / isolated, internet and
NAT gateways, where each subnet's traffic is routed, VPC peering, transit gateways,
VPNs and VPC endpoints. It places what runs in each subnet (EC2, load balancers,
RDS, ECS tasks, Lambda, ...) by reading its network interfaces, and lists security
groups that are open to the whole internet.

Usage:
  aws sso login --profile prod
  python3 aws-network-map.py --profile prod     # Mumbai (ap-south-1) by default
  open prod-network.html                        # Linux: xdg-open

Writes <profile>-network.html (open in a browser; it loads the Mermaid library from
cdn.jsdelivr.net to draw) and <profile>-network.mmd (the diagram source).

Only describe calls are made: nothing in the account is changed.
Needs Python 3.8+ (standard library only) and AWS CLI v2.
"""
import argparse
import html
import json
import os
import re
import subprocess
import sys
from collections import Counter, defaultdict

MAX_NAMES = 5  # names shown per resource kind in a subnet before "+N"


def main():
    p = argparse.ArgumentParser(description="Read-only AWS network topology diagram")
    p.add_argument("--profile", default="prod")
    p.add_argument("--region", default="ap-south-1")
    p.add_argument("--out", help="output file prefix (default: <profile>-network)")
    p.add_argument("--include-unused-default-vpc", action="store_true",
                   help="also draw the default VPC when nothing runs in it")
    args = p.parse_args()
    out = args.out or f"{args.profile}-network"

    env = dict(os.environ, AWS_PAGER="")

    def aws(*cmd):
        full = ["aws", *cmd, "--output", "json", "--region", args.region, "--profile", args.profile]
        r = subprocess.run(full, capture_output=True, text=True, env=env)
        if r.returncode != 0:
            msg = (r.stderr.strip().splitlines() or ["error"])[-1]
            print(f"  skipped {' '.join(cmd[:2])}: {msg}", file=sys.stderr)
            return {}
        return json.loads(r.stdout or "{}")

    ident = aws("sts", "get-caller-identity")
    if not ident:
        sys.exit(f"Not logged in. Run: aws sso login --profile {args.profile}")
    account = ident["Account"]
    print(f"Account {account}, profile {args.profile}, region {args.region}", file=sys.stderr)
    print("Reading network configuration...", file=sys.stderr)

    vpcs = aws("ec2", "describe-vpcs").get("Vpcs", [])
    subnets = aws("ec2", "describe-subnets").get("Subnets", [])
    rts = aws("ec2", "describe-route-tables").get("RouteTables", [])
    igws = aws("ec2", "describe-internet-gateways").get("InternetGateways", [])
    eigws = aws("ec2", "describe-egress-only-internet-gateways").get("EgressOnlyInternetGateways", [])
    nats = aws("ec2", "describe-nat-gateways", "--filter",
               "Name=state,Values=available,pending").get("NatGateways", [])
    pcxs = aws("ec2", "describe-vpc-peering-connections", "--filters",
               "Name=status-code,Values=active,pending-acceptance").get("VpcPeeringConnections", [])
    tgws = [t for t in aws("ec2", "describe-transit-gateways").get("TransitGateways", [])
            if t.get("State") == "available"]
    tgw_atts = [t for t in aws("ec2", "describe-transit-gateway-attachments")
                .get("TransitGatewayAttachments", []) if t.get("State") == "available"]
    vgws = [v for v in aws("ec2", "describe-vpn-gateways").get("VpnGateways", [])
            if v.get("State") != "deleted"]
    vpns = [v for v in aws("ec2", "describe-vpn-connections").get("VpnConnections", [])
            if v.get("State") not in ("deleted", "deleting")]
    cgws = {c["CustomerGatewayId"]: c for c in
            aws("ec2", "describe-customer-gateways").get("CustomerGateways", [])}
    endpoints = [e for e in aws("ec2", "describe-vpc-endpoints").get("VpcEndpoints", [])
                 if e.get("State", "").lower() not in ("deleted", "deleting", "rejected", "failed")]
    enis = aws("ec2", "describe-network-interfaces").get("NetworkInterfaces", [])
    instances = {i["InstanceId"]: i
                 for r in aws("ec2", "describe-instances").get("Reservations", [])
                 for i in r["Instances"]}
    sgs = aws("ec2", "describe-security-groups").get("SecurityGroups", [])

    if not vpcs:
        sys.exit("No VPCs found (or no permission to read them).")

    # ---------- helpers ----------
    def tag_name(obj):
        for t in obj.get("Tags", []) or []:
            if t.get("Key") == "Name" and t.get("Value"):
                return t["Value"]
        return None

    def clean(s):
        return re.sub(r"[^\w .:/@+,=()\-]", " ", str(s)).strip()

    def nid(raw):
        return "n_" + re.sub(r"\W", "_", raw)

    def names_list(items):
        items = sorted(set(items))
        shown = ", ".join(clean(i) for i in items[:MAX_NAMES])
        return shown + (f" +{len(items) - MAX_NAMES}" if len(items) > MAX_NAMES else "")

    vpc_by_id = {v["VpcId"]: v for v in vpcs}
    subnet_by_id = {s["SubnetId"]: s for s in subnets}

    # ---------- what runs where: classify network interfaces ----------
    def classify(eni):
        t = eni.get("InterfaceType", "interface")
        d = eni.get("Description", "") or ""
        req = eni.get("RequesterId", "") or ""
        inst = (eni.get("Attachment") or {}).get("InstanceId")
        if inst:
            i = instances.get(inst, {})
            return "EC2", tag_name(i) or inst
        if t == "nat_gateway" or d.startswith("Interface for NAT Gateway"):
            return "NAT", None
        if t in ("vpc_endpoint", "gateway_load_balancer_endpoint") or d.startswith("VPC Endpoint"):
            return "Endpoint", None
        if t == "transit_gateway":
            return "TGW attachment", None
        if t == "lambda" or d.startswith("AWS Lambda VPC ENI"):
            return "Lambda", None
        if d.startswith("ELB app/"):
            return "ALB", d.split("/")[1]
        if d.startswith("ELB net/"):
            return "NLB", d.split("/")[1]
        if d.startswith("ELB gwy/"):
            return "GWLB", d.split("/")[1]
        if d.startswith("ELB "):
            return "Classic LB", d[4:]
        if d.startswith("RDSNetworkInterface") or "rds" in req:
            return "RDS", None
        if d.startswith("ElastiCache"):
            return "ElastiCache", d.split(" ", 1)[1] if " " in d else None
        if "arn:aws:ecs" in d or "ecs" in req:
            return "ECS task", None
        if d.startswith("Amazon EKS"):
            return "EKS", d.replace("Amazon EKS", "").strip() or None
        if d.startswith("EFS mount target"):
            return "EFS", None
        if "opensearch" in d.lower() or "elasticsearch" in req:
            return "OpenSearch", None
        if t == "api_gateway_managed":
            return "API Gateway", None
        return "Other", None

    in_subnet = defaultdict(lambda: defaultdict(list))  # subnet -> kind -> [names]
    public_ips = Counter()
    sg_users = defaultdict(list)                        # sg -> ["EC2 web-1", ...]
    for e in enis:
        kind, name = classify(e)
        sid = e.get("SubnetId")
        in_subnet[sid][kind].append(name)
        if (e.get("Association") or {}).get("PublicIp"):
            public_ips[sid] += 1
        for g in e.get("Groups", []):
            sg_users[g["GroupId"]].append(f"{kind} {name}" if name else kind)

    # ---------- routing ----------
    main_rt, explicit_rt = {}, {}
    for rt in rts:
        for a in rt.get("Associations", []):
            if a.get("Main"):
                main_rt[rt["VpcId"]] = rt
            elif a.get("SubnetId"):
                explicit_rt[a["SubnetId"]] = rt

    def route_table(sub):
        return explicit_rt.get(sub["SubnetId"]) or main_rt.get(sub["VpcId"])

    TARGET_KEYS = ("GatewayId", "NatGatewayId", "TransitGatewayId", "VpcPeeringConnectionId",
                   "EgressOnlyInternetGatewayId", "NetworkInterfaceId", "InstanceId",
                   "CarrierGatewayId", "LocalGatewayId", "CoreNetworkArn")

    pl_names = {}  # prefix list id -> service (from gateway endpoints)
    for ep in endpoints:
        if ep.get("VpcEndpointType") == "Gateway":
            svc = ep["ServiceName"].split(".")[-1]
            for rt_id in ep.get("RouteTableIds", []):
                pl_names.setdefault(("rt", rt_id, ep["VpcEndpointId"]), svc)

    def routes(rt):
        """[(target_id, destination, blackhole)] excluding local routes."""
        out = []
        for r in (rt or {}).get("Routes", []):
            dest = (r.get("DestinationCidrBlock") or r.get("DestinationIpv6CidrBlock")
                    or r.get("DestinationPrefixListId") or "?")
            target = next((r[k] for k in TARGET_KEYS if r.get(k)), None)
            if not target or target == "local":
                continue
            if dest.startswith("pl-") and target.startswith("vpce-"):
                dest = pl_names.get(("rt", rt["RouteTableId"], target), dest)
            out.append((target, dest, r.get("State") == "blackhole"))
        return out

    def tier(sub):
        rs = routes(route_table(sub))
        defaults = [t for t, d, bh in rs if d in ("0.0.0.0/0", "::/0") and not bh]
        if any(t.startswith("igw-") for t in defaults):
            return "public"
        if any(t.startswith("nat-") for t in defaults):
            return "private"
        return "isolated"

    # ---------- which VPCs to draw ----------
    used_vpcs = {s["VpcId"] for s in subnets if in_subnet.get(s["SubnetId"])}
    draw_vpcs = [v for v in vpcs if not v.get("IsDefault") or v["VpcId"] in used_vpcs
                 or args.include_unused_default_vpc]
    draw_ids = {v["VpcId"] for v in draw_vpcs}

    # ---------- build the Mermaid diagram ----------
    L = ["flowchart LR"]
    edges = []
    nodes_outside = {}  # id -> line, for gateways shared across VPCs
    known_targets = {}  # target id -> mermaid node id

    igw_vpc = {}
    for g in igws:
        for a in g.get("Attachments", []):
            igw_vpc[g["InternetGatewayId"]] = a["VpcId"]
    if any(v in draw_ids for v in igw_vpc.values()):
        nodes_outside["internet"] = '  internet(("Internet")):::ext'

    ep_by_vpc = defaultdict(list)
    for ep in endpoints:
        ep_by_vpc[ep["VpcId"]].append(ep)

    tier_titles = {"public": "Public subnets", "private": "Private subnets (internet via NAT)",
                   "isolated": "Isolated subnets (no internet route)"}

    for v in sorted(draw_vpcs, key=lambda v: (tag_name(v) or "", v["VpcId"])):
        vid = v["VpcId"]
        cidrs = ", ".join(c["CidrBlock"] for c in v.get("CidrBlockAssociationSet", [])
                          if c.get("CidrBlockState", {}).get("State") == "associated") or v.get("CidrBlock", "")
        title = f"VPC {clean(tag_name(v) or '')} · {vid} · {cidrs}" + (" · default" if v.get("IsDefault") else "")
        L.append(f'  subgraph {nid(vid)}["{title}"]')
        L.append("    direction TB")

        for g, gv in igw_vpc.items():
            if gv == vid:
                L.append(f'    {nid(g)}[/"Internet gateway<br/>{g}"\\]:::gw')
                known_targets[g] = nid(g)
                edges.append(f'  {nid(g)} <--> internet')
        for g in eigws:
            for a in g.get("Attachments", []):
                if a.get("VpcId") == vid:
                    gid = g["EgressOnlyInternetGatewayId"]
                    L.append(f'    {nid(gid)}[/"Egress-only IPv6 gateway<br/>{gid}"\\]:::gw')
                    known_targets[gid] = nid(gid)
                    edges.append(f'  {nid(gid)} --> internet')
        for n in nats:
            if n["VpcId"] == vid:
                pub = ", ".join(a.get("PublicIp", "") for a in n.get("NatGatewayAddresses", []) if a.get("PublicIp"))
                host = subnet_by_id.get(n["SubnetId"], {})
                where = clean(tag_name(host) or n["SubnetId"])
                kind = "Private NAT" if n.get("ConnectivityType") == "private" else "NAT gateway"
                L.append(f'    {nid(n["NatGatewayId"])}[["{(kind + " " + clean(tag_name(n) or "")).strip()}<br/>'
                         f'{n["NatGatewayId"]}<br/>in {where}{"<br/>" + pub if pub else ""}"]]:::gw')
                known_targets[n["NatGatewayId"]] = nid(n["NatGatewayId"])
        if ep_by_vpc.get(vid):
            lines = []
            for ep in sorted(ep_by_vpc[vid], key=lambda e: e["ServiceName"]):
                svc = ep["ServiceName"].replace(f"com.amazonaws.{args.region}.", "")
                lines.append(f'{clean(svc)} ({ep.get("VpcEndpointType", "")})')
                known_targets[ep["VpcEndpointId"]] = nid(vid + "_endpoints")
            L.append(f'    {nid(vid + "_endpoints")}["VPC endpoints<br/>{"<br/>".join(lines)}"]:::gw')

        vsubs = [s for s in subnets if s["VpcId"] == vid]
        by_tier = defaultdict(list)
        for s in vsubs:
            by_tier[tier(s)].append(s)
        for t in ("public", "private", "isolated"):
            if not by_tier[t]:
                continue
            L.append(f'    subgraph {nid(vid + "_" + t)}["{tier_titles[t]}"]')
            for s in sorted(by_tier[t], key=lambda s: (s["AvailabilityZone"], tag_name(s) or "")):
                sid = s["SubnetId"]
                label = [f'<b>{clean(tag_name(s) or sid)}</b>',
                         sid, s["CidrBlock"], s["AvailabilityZone"]]
                kinds = in_subnet.get(sid, {})
                for kind in sorted(kinds):
                    if kind in ("NAT", "Endpoint", "TGW attachment"):
                        continue
                    named = [n for n in kinds[kind] if n]
                    if named:
                        label.append(f"{kind}: {names_list(named)}")
                    else:
                        label.append(f"{kind} ×{len(kinds[kind])}")
                if public_ips.get(sid):
                    label.append(f"public IPs: {public_ips[sid]}")
                if len(label) == 4:
                    label.append("<i>empty</i>")
                L.append(f'      {nid(sid)}["{"<br/>".join(label)}"]:::{t}')
            L.append("    end")
        L.append("  end")

    # Peering connections
    for pc in pcxs:
        pid = pc["VpcPeeringConnectionId"]
        req, acc = pc["RequesterVpcInfo"], pc["AccepterVpcInfo"]
        nodes_outside[pid] = f'  {nid(pid)}(["Peering {pid}<br/>{pc["Status"]["Code"]}"]):::link'
        known_targets[pid] = nid(pid)
        for side in (req, acc):
            if side.get("VpcId") in draw_ids and side.get("OwnerId") == account \
                    and side.get("Region", args.region) == args.region:
                edges.append(f'  {nid(side["VpcId"])} --- {nid(pid)}')
            else:
                ext = nid("ext_" + side.get("VpcId", "?"))
                nodes_outside[ext] = (f'  {ext}["Other VPC {side.get("VpcId", "?")}<br/>'
                                      f'account {side.get("OwnerId", "?")} · {side.get("Region", "?")}<br/>'
                                      f'{side.get("CidrBlock", "")}"]:::ext')
                edges.append(f'  {nid(pid)} --- {ext}')

    # Transit gateways
    tgw_ids = {t["TransitGatewayId"] for t in tgws} | {a["TransitGatewayId"] for a in tgw_atts}
    tgw_obj = {t["TransitGatewayId"]: t for t in tgws}
    for tid in tgw_ids:
        t = tgw_obj.get(tid)
        owner = "" if t and t.get("OwnerId") == account else "<br/>shared from another account"
        nodes_outside[tid] = f'  {nid(tid)}{{{{"Transit gateway {clean(tag_name(t) or "") if t else ""}<br/>{tid}{owner}"}}}}:::link'
        known_targets[tid] = nid(tid)
    for a in tgw_atts:
        tid, rtype, rid = a["TransitGatewayId"], a.get("ResourceType"), a.get("ResourceId", "")
        if rtype == "vpc":
            if rid in draw_ids:
                edges.append(f'  {nid(rid)} ---|"attachment"| {nid(tid)}')
            else:
                ext = nid("ext_" + rid)
                nodes_outside[ext] = f'  {ext}["VPC {rid}<br/>account {a.get("ResourceOwnerId", "?")}"]:::ext'
                edges.append(f'  {nid(tid)} --- {ext}')
        elif rtype == "vpn":
            pass  # drawn with the VPN connection below
        else:
            ext = nid("ext_" + (rid or a["TransitGatewayAttachmentId"]))
            label = {"peering": "Peered transit gateway", "direct-connect-gateway": "Direct Connect gateway",
                     "connect": "TGW Connect (SD-WAN)", "tgw-peering": "Peered transit gateway"}.get(rtype, rtype)
            nodes_outside[ext] = f'  {ext}["{label}<br/>{rid}"]:::ext'
            edges.append(f'  {nid(tid)} --- {ext}')

    # Virtual private gateways and VPNs
    for g in vgws:
        gid = g["VpnGatewayId"]
        nodes_outside[gid] = f'  {nid(gid)}[/"Virtual private gateway<br/>{gid}"\\]:::link'
        known_targets[gid] = nid(gid)
        for a in g.get("VpcAttachments", []):
            if a.get("State") == "attached" and a["VpcId"] in draw_ids:
                edges.append(f'  {nid(a["VpcId"])} --- {nid(gid)}')
    for vpn in vpns:
        side = vpn.get("VpnGatewayId") or vpn.get("TransitGatewayId")
        cg = cgws.get(vpn.get("CustomerGatewayId"), {})
        cnode = nid("cgw_" + vpn.get("CustomerGatewayId", vpn["VpnConnectionId"]))
        nodes_outside[cnode] = (f'  {cnode}[("On-premises / remote site {clean(tag_name(cg) or "")}<br/>'
                                f'{cg.get("IpAddress", "")}")]:::ext')
        ups = sum(1 for t in vpn.get("VgwTelemetry", []) if t.get("Status") == "UP")
        tunnels = len(vpn.get("VgwTelemetry", []))
        if side:
            if side not in known_targets:
                nodes_outside[side] = f'  {nid(side)}[/"{side}"\\]:::link'
                known_targets[side] = nid(side)
            edges.append(f'  {known_targets[side]} ---|"VPN {vpn["VpnConnectionId"]} · {ups}/{tunnels} tunnels up"| {cnode}')

    # Routes: subnet -> where its traffic goes (default VPC-local routes are left out)
    for s in subnets:
        if s["VpcId"] not in draw_ids:
            continue
        grouped = defaultdict(list)
        black = set()
        for target, dest, bh in routes(route_table(s)):
            grouped[target].append(dest)
            if bh:
                black.add(target)
        for target, dests in grouped.items():
            if target not in known_targets:
                tn = nid("tgt_" + target)
                nodes_outside[tn] = f'  {tn}["Route target<br/>{clean(target)}"]:::ext'
                known_targets[target] = tn
            label = ", ".join(sorted(set(dests))[:3]) + (f" +{len(set(dests)) - 3}" if len(set(dests)) > 3 else "")
            if target in black:
                edges.append(f'  {nid(s["SubnetId"])} -.-x|"{clean(label)} BLACKHOLE"| {known_targets[target]}')
            else:
                edges.append(f'  {nid(s["SubnetId"])} -->|"{clean(label)}"| {known_targets[target]}')
    # NAT gateways reach the internet through their own subnet's route table
    for n in nats:
        if n["VpcId"] in draw_ids and n.get("ConnectivityType") != "private":
            host = subnet_by_id.get(n["SubnetId"])
            for target, dest, bh in routes(route_table(host)) if host else []:
                if dest == "0.0.0.0/0" and target in known_targets:
                    edges.append(f'  {nid(n["NatGatewayId"])} --> {known_targets[target]}')

    L.extend(nodes_outside.values())
    L.extend(dict.fromkeys(edges))  # drop duplicates, keep order
    L += [
        "  classDef public fill:#e6f4ea,stroke:#1e8e3e,color:#111",
        "  classDef private fill:#e8f0fe,stroke:#1967d2,color:#111",
        "  classDef isolated fill:#f1f3f4,stroke:#5f6368,color:#111",
        "  classDef gw fill:#fef7e0,stroke:#e37400,color:#111",
        "  classDef link fill:#f3e8fd,stroke:#8430ce,color:#111",
        "  classDef ext fill:#ffffff,stroke:#5f6368,stroke-dasharray:4 3,color:#111",
    ]
    mermaid = "\n".join(L) + "\n"

    # ---------- security groups open to the internet ----------
    open_rows = []
    for sg in sgs:
        if sg["VpcId"] not in draw_ids:
            continue
        for perm in sg.get("IpPermissions", []):
            world = [r["CidrIp"] for r in perm.get("IpRanges", []) if r.get("CidrIp") == "0.0.0.0/0"] + \
                    [r["CidrIpv6"] for r in perm.get("Ipv6Ranges", []) if r.get("CidrIpv6") == "::/0"]
            if not world:
                continue
            proto = perm.get("IpProtocol")
            if proto == "-1":
                ports, web = "all traffic", False
            else:
                lo, hi = perm.get("FromPort"), perm.get("ToPort")
                ports = f"{proto} {lo}" if lo == hi else f"{proto} {lo}-{hi}"
                web = proto == "tcp" and lo == hi and lo in (80, 443)
            users = sg_users.get(sg["GroupId"], [])
            open_rows.append((not web, sg["GroupName"], sg["GroupId"], sg["VpcId"], ports,
                              names_list(users) if users else "not attached to anything"))
    open_rows.sort(key=lambda r: (not r[0], r[1]))

    # ---------- write files ----------
    with open(out + ".mmd", "w") as f:
        f.write(mermaid)

    counts = [("VPCs drawn", len(draw_vpcs)),
              ("Subnets", sum(1 for s in subnets if s["VpcId"] in draw_ids)),
              ("NAT gateways", sum(1 for n in nats if n["VpcId"] in draw_ids)),
              ("VPC endpoints", sum(len(ep_by_vpc[v]) for v in draw_ids)),
              ("Peering connections", len(pcxs)),
              ("Transit gateways", len(tgw_ids)),
              ("VPN connections", len(vpns)),
              ("Network interfaces", len(enis))]
    stat_html = "".join(f'<div class="stat"><b>{n}</b><span>{html.escape(k)}</span></div>' for k, n in counts)
    rows_html = "".join(
        f'<tr class="{"warn" if risky else ""}"><td>{"⚠ " if risky else ""}{html.escape(name)}</td>'
        f'<td><code>{gid}</code></td><td><code>{vpc}</code></td><td>{html.escape(ports)}</td>'
        f'<td>{html.escape(users)}</td></tr>'
        for risky, name, gid, vpc, ports, users in open_rows) or \
        '<tr><td colspan="5">No security group allows inbound traffic from the whole internet.</td></tr>'

    page = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>Network map · {account} · {args.region}</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
 body {{ font: 14px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 24px; color: #111; }}
 h1 {{ font-size: 20px; margin: 0 0 4px; }} h2 {{ font-size: 16px; margin: 32px 0 8px; }}
 .sub {{ color: #5f6368; margin-bottom: 16px; }}
 .stats {{ display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 16px; }}
 .stat {{ border: 1px solid #dadce0; border-radius: 8px; padding: 8px 12px; min-width: 110px; }}
 .stat b {{ display: block; font-size: 20px; }} .stat span {{ color: #5f6368; font-size: 12px; }}
 .legend span {{ display: inline-block; margin-right: 14px; font-size: 12px; }}
 .legend i {{ display: inline-block; width: 12px; height: 12px; border: 1px solid; border-radius: 2px; vertical-align: -2px; margin-right: 4px; }}
 .toolbar {{ margin: 12px 0 8px; display: flex; gap: 8px; align-items: center; }}
 button {{ font: inherit; padding: 4px 10px; border: 1px solid #dadce0; border-radius: 6px; background: #fff; cursor: pointer; }}
 #wrap {{ border: 1px solid #dadce0; border-radius: 8px; overflow: auto; max-height: 80vh; padding: 12px; }}
 #diagram {{ transform-origin: 0 0; }}
 table {{ border-collapse: collapse; width: 100%; }} th, td {{ text-align: left; padding: 6px 8px; border-bottom: 1px solid #eee; vertical-align: top; }}
 th {{ font-size: 12px; color: #5f6368; }} tr.warn td {{ background: #fce8e6; }}
 code {{ font-size: 12px; }}
</style></head><body>
<h1>Network map · account {account}</h1>
<div class="sub">Region {args.region} · profile {html.escape(args.profile)} · read-only snapshot</div>
<div class="stats">{stat_html}</div>
<div class="legend">
 <span><i style="background:#e6f4ea;border-color:#1e8e3e"></i>public subnet (route to internet gateway)</span>
 <span><i style="background:#e8f0fe;border-color:#1967d2"></i>private subnet (internet via NAT)</span>
 <span><i style="background:#f1f3f4;border-color:#5f6368"></i>isolated subnet</span>
 <span><i style="background:#fef7e0;border-color:#e37400"></i>gateway / endpoint</span>
 <span><i style="background:#f3e8fd;border-color:#8430ce"></i>peering / transit / VPN</span>
</div>
<div class="toolbar"><button id="zin">Zoom in</button><button id="zout">Zoom out</button><button id="zreset">Reset</button><button id="svg">Download SVG</button></div>
<div id="wrap"><div id="diagram"><pre class="mermaid">{html.escape(mermaid)}</pre></div></div>
<p class="sub">Arrows show where each subnet's route table sends traffic, labelled with the destinations. Routes inside the VPC are left out.</p>
<h2>Security groups open to the whole internet</h2>
<p class="sub">Inbound rules from 0.0.0.0/0 or ::/0. Highlighted rows are anything other than HTTP or HTTPS.</p>
<table><tr><th>Security group</th><th>ID</th><th>VPC</th><th>Ports</th><th>Used by</th></tr>{rows_html}</table>
<script src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
<script>
 mermaid.initialize({{ startOnLoad: true, securityLevel: "strict", maxTextSize: 2000000, maxEdges: 5000,
   flowchart: {{ useMaxWidth: false, htmlLabels: true, curve: "basis" }} }});
 let z = 1; const d = document.getElementById("diagram");
 const set = v => {{ z = Math.max(0.2, Math.min(3, v)); d.style.transform = "scale(" + z + ")"; }};
 document.getElementById("zin").onclick = () => set(z * 1.25);
 document.getElementById("zout").onclick = () => set(z / 1.25);
 document.getElementById("zreset").onclick = () => set(1);
 document.getElementById("svg").onclick = () => {{
   const s = d.querySelector("svg"); if (!s) return;
   const a = document.createElement("a");
   a.href = URL.createObjectURL(new Blob([s.outerHTML], {{ type: "image/svg+xml" }}));
   a.download = "{out}.svg"; a.click();
 }};
</script>
</body></html>
"""
    with open(out + ".html", "w") as f:
        f.write(page)

    for k, n in counts:
        print(f"  {k}: {n}", file=sys.stderr)
    risky = sum(1 for r in open_rows if r[0])
    if risky:
        print(f"  Security group rules open to the internet beyond HTTP/HTTPS: {risky}", file=sys.stderr)
    print(f"Wrote {out}.html and {out}.mmd", file=sys.stderr)


if __name__ == "__main__":
    main()
