"""Invoker MQTT v5 (EVT-004): pede o LKV de um ativo ao lkv-svc via request/reply. Nunca toca a OT.
   python rpc_client.py britador01 [n_requests]
"""
import json, sys, time, uuid, threading
from common import connect, pub_props, lkv_request_topic
asset = sys.argv[1]; n = int(sys.argv[2]) if len(sys.argv) > 2 else 5
got = {}; ev = threading.Event()
def on_msg(cl, u, m):
    got[m.properties.CorrelationData] = (time.perf_counter(), m.payload, dict(m.properties.UserProperty or [])); ev.set()
c = connect(on_message=on_msg); cid = c._client_id.decode()
rt = f"clients/{cid}/lkv/response"; c.subscribe(rt, qos=1); c.loop_start(); time.sleep(1)
for i in range(n):
    corr = uuid.uuid4().bytes; ev.clear(); t0 = time.perf_counter()
    c.publish(lkv_request_topic(), json.dumps({"asset": asset}), qos=1,
              properties=pub_props(ResponseTopic=rt, CorrelationData=corr, MessageExpiryInterval=10))
    if ev.wait(5):
        t1, body, up = got[corr]; print(f"#{i} {1000*(t1-t0):.1f} ms status={up.get('__stat')} {body.decode()[:200]}")
    else: print(f"#{i} timeout")
    time.sleep(0.5)
