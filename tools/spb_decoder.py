"""Decodificador Sparkplug B -> UNS JSON (roda como pod no cluster, listener interno com SAT) - INT-002 / MOD-004.
Mantem o mapa alias->nome dos BIRTH, valida a sequencia (seq 0-255) e republica no UNS no MESMO formato do conector OPC UA:
   <UNS_ROOT>/transportador02/raw   {"<metrica>":{"SourceTimestamp":..,"Value":..}}
NDEATH/DDEATH -> evento em .../transportador02/evt  (perda do produtor visivel para TI).
Alternativa produto: modulo WASM customizado em data flow graph (AIO WASM SDK) publicado no ACR.
"""
import json, os, datetime
import sparkplug_b_pb2 as spb
from common import connect, pub_props, now_iso, uns_root, spb_group

UNS = uns_root()
aliases, last_seq = {}, {}

def ts(ms): return datetime.datetime.fromtimestamp(ms / 1000, datetime.timezone.utc).isoformat().replace("+00:00", "Z")

def on_msg(cl, u, m):
    parts = m.topic.split("/")             # spBv1.0/group/TYPE/node[/device]
    if len(parts) < 4: return
    mtype, node = parts[2], parts[3]; dev = parts[4] if len(parts) > 4 else node
    p = spb.Payload(); p.ParseFromString(m.payload)
    if mtype in ("NBIRTH", "DBIRTH"):
        for x in p.metrics:
            if x.name: aliases[(dev, x.alias)] = x.name
    if mtype in ("NDEATH", "DDEATH"):
        cl.publish(f"{UNS}/{dev}/evt", json.dumps({"type": mtype, "node": node, "device": dev, "time": now_iso()}), qos=1,
                   properties=pub_props(subject=dev, type="spb-death"))
        return
    if mtype == "DDATA":
        prev = last_seq.get(node); last_seq[node] = p.seq
        gap = prev is not None and p.seq != (prev + 1) % 256
        out = {}
        for x in p.metrics:
            name = x.name or aliases.get((dev, x.alias), f"alias_{x.alias}")
            val = x.float_value if x.datatype == spb.Float else x.double_value if x.datatype == spb.Double else x.long_value or x.int_value
            out[name] = {"SourceTimestamp": ts(x.timestamp or p.timestamp), "Value": val}
        cl.publish(f"{UNS}/{dev}/raw", json.dumps(out), qos=1, retain=True,
                   properties=pub_props(subject=dev, source=f"spb:{node}", spb_seq=p.seq, spb_seq_gap=str(gap).lower()))

c = connect(client_id="spb-decoder", on_message=on_msg)
c.subscribe(f"spBv1.0/{spb_group()}/#", qos=1)
c.loop_forever()
