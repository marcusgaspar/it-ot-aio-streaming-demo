"""Gerador de carga para estresse (DAT-006/PER-003). RATE msgs/s no topico ruidoso.
   RATE=2000 python loadgen.py
"""
import json, os, time
from common import connect, now_iso, uns_root
rate = int(os.environ.get("RATE", "500")); topic = os.environ.get("TOPIC") or f"{uns_root()}/loadgen01/raw"
c = connect(client_id=os.environ.get("MQTT_CLIENT_ID", "loadgen01")); c.loop_start(); seq = 0
while True:
    t0 = time.time()
    for _ in range(rate):
        seq += 1; c.publish(topic, json.dumps({"seq": {"Value": seq, "SourceTimestamp": now_iso()}, "v": {"Value": seq % 100}}), qos=1)
    time.sleep(max(0, 1 - (time.time() - t0)))
