"""Mensagem sintetica (canario) fim a fim - OPS-005 / PER-003 / DAT-006.
Publica a cada N s em <UNS_CANARY_PREFIX>/<origem> (ex.: <empresa>/_canary/edge) (edge no cluster) com sequencia continua -> no Eventhouse, lacuna de seq = perda; atraso = latencia.
"""
import json, os, time
from common import connect, now_iso, pub_props, canary_prefix
zone = os.environ.get("ZONE", "edge"); every = float(os.environ.get("EVERY_S", "1"))
c = connect(client_id=f"canary-{zone}", clean_start=False, session_expiry=3600); c.loop_start()
seq = int(os.environ.get("START_SEQ", "0"))
while True:
    seq += 1
    c.publish(f"{canary_prefix()}/{zone}", json.dumps({"canary": zone, "seq": seq, "sourceTs": now_iso()}), qos=1,
              properties=pub_props(MessageExpiryInterval=86400))
    time.sleep(every)
